# --- failed review runs ---------------------------------------------------------
# A review bot (any login in BOTS) typically posts a placeholder comment on
# request and edits it into e.g. "Review failed: Devin review run failed." when
# its run crashes — a <!-- bot-in-progress --> marker stays in the body, so
# SKIP_RE keeps it away from the agent. Instead of waking an agent for it, the
# script pings the bot to retry. retry_cutoff (first start of this version)
# protects the existing backlog: only failures newer than the cutoff are
# auto-pinged; older ones need 'pr-agent retry N'.

retry_cutoff() { # -> ISO timestamp stored in $STATE_DIR/retry_cutoff (created once)
  local f="$STATE_DIR/retry_cutoff"
  [ -f "$f" ] || date -u +%FT%TZ >"$f"
  cat "$f"
}

review_failure_plan() { # pr all_file -> {key,url,updated,reviewer,stale[],reason} for the latest bot failure notice, or nothing
  local seen="$STATE_DIR/seen/$1"; [ -f "$seen" ] || seen=/dev/null
  jq -c -s --arg me "$(me)" --arg bots "$EBOTS" --arg re "$RETRY_RE" --rawfile seen "$seen" '
    ($seen | split("\n") | map(select(length > 0) | {(.): true}) | add // {}) as $S
    | ($bots | split(",") | map(gsub("^ +| +$"; "") | ascii_downcase) | map(select(length > 0))) as $B
    | . as $all
    | [ $all[] | select(.kind == "comment" and (((.author // "") | ascii_downcase) as $a | $B | map(. == $a) | any)
                        and ((.body // "") | test($re))) ] as $F
    | if ($F | length) == 0 then empty else
        ($F | max_by(.updated // .ts)) as $L
        | ($L.updated // $L.ts) as $t
        | ($L.author | sub("\\[bot\\]$"; "")) as $who
        | { key: $L.key, url: $L.url, updated: $t, reviewer: $who,
            stale: [ $F[] | select(.key != $L.key and ($S[.key] | not)) | .key ],
            reason: (
              if $S[$L.key] then "seen"
              elif any($all[]; (((.author // "") | ascii_downcase) == (($L.author // "") | ascii_downcase))
                       and .key != $L.key and .ts > $t
                       and (.kind != "comment" or ((.body // "") | test($re) | not))) then "bot-active"
              elif any($all[]; (((.author // "") | ascii_downcase) as $a | $a != "" and $a == ($me | ascii_downcase))
                       and .kind == "comment" and .ts > $t
                       and ((.body // "") | contains("@" + $who))) then "already-pinged"
              else "" end) }
      end' "$2"
}

retry_reset_if_reviewed() { # pr all_file -> clear retry state when the bot produced a real review since the last ping
  [ "$(map_num "$1" retry_count)" -gt 0 ] || return 0
  local last; last="$(map_get "$1" retry_last_ping_ts)"; last="${last:-0000-00-00T00:00:00Z}"
  if jq -e -s --arg bots "$EBOTS" --arg last "$last" '
       ($bots | split(",") | map(gsub("^ +| +$"; "") | ascii_downcase) | map(select(length > 0))) as $B
       | any(.[]; (((.author // "") | ascii_downcase) as $a | $B | map(. == $a) | any)
             and (.kind == "review" or .kind == "line") and .ts > $last)' "$2" >/dev/null; then
    map_set "$1" retry_count 0; map_del "$1" retry_gave_up
    log "PR #$1: bot reviewed again — retry counter reset"
  fi
}

handle_review_failure() { # pr all_file mode(watch|manual|dry) has_other(0|1) -> ping the bot when its latest review run failed
  [ "$RETRY" = "1" ] || return 0
  local pr="$1" all="$2" mode="$3" has_other="$4" plan
  plan="$(review_failure_plan "$pr" "$all")" || return 0
  [ -n "$plan" ] || return 0
  local key url updated reviewer stale reason n ts msg
  key="$(jq -r .key <<<"$plan")"; url="$(jq -r .url <<<"$plan")"
  updated="$(jq -r .updated <<<"$plan")"; reviewer="$(jq -r .reviewer <<<"$plan")"
  stale="$(jq -r '.stale[]' <<<"$plan")"; reason="$(jq -r .reason <<<"$plan")"

  if [ "$mode" != "dry" ]; then
    local k; for k in $stale; do echo "$k" >>"$STATE_DIR/seen/$pr"; done   # older failures made obsolete by the latest
  fi
  case "$reason" in
    seen)
      if [ "$mode" != "manual" ]; then
        [ "$mode" = "dry" ] && echo "PR #$pr: latest review-run failure already handled (seen)"
        return 0
      fi ;;   # an explicit 'pr-agent retry N' re-pings a failure that was already handled
    bot-active|already-pinged)
      if [ "$mode" = "dry" ]; then
        echo "PR #$pr: latest review-run failure already handled ($reason)"
      else
        echo "$key" >>"$STATE_DIR/seen/$pr"
        log "PR #$pr: review-run failure already handled ($reason)"
      fi
      return 0 ;;
  esac
  if [ "$has_other" = "1" ]; then
    # real feedback is going to the agent this round; its step-6 re-review comment pings the bot anyway
    if [ "$mode" = "dry" ]; then
      echo "PR #$pr: review run failed ($url) — retry would be folded into the pending agent round"
    else
      echo "$key" >>"$STATE_DIR/seen/$pr"
      log "PR #$pr: review run failed — retry folded into this agent round"
    fi
    return 0
  fi
  n="$(map_num "$pr" retry_count)"
  if [ "$mode" = "watch" ] && [ "$updated" '<' "$(retry_cutoff)" ]; then
    # pre-existing failure (backlog): watcher stays out of it; key NOT marked seen
    if [ "$(map_get "$pr" retry_skip_logged)" != "$key" ]; then
      map_set "$pr" retry_skip_logged "$key"
      log "PR #$pr: pre-existing review-run failure ignored — run 'pr-agent retry $pr' to ping"
    fi
    return 0
  fi
  if [ "$mode" = "watch" ] && [ "$n" -ge "$RETRY_MAX" ]; then
    echo "$key" >>"$STATE_DIR/seen/$pr"
    map_set "$pr" retry_gave_up 1
    log "PR #$pr: review run failed $RETRY_MAX times in a row — stopped pinging @$reviewer, needs you"
    notify "PR #$pr" "Review run failed ${RETRY_MAX}x in a row — needs you"
    return 0
  fi
  msg="${RETRY_MSG//\{reviewer\}/$reviewer}"
  if [ "$mode" = "dry" ]; then
    echo "PR #$pr: would ping @$reviewer ($msg) — failure $url, count $n/$RETRY_MAX"
    return 0
  fi
  if ts="$(gh api -X POST "repos/$(repo)/issues/$pr/comments" -f body="$msg" --jq .created_at 2>>"$LOG_FILE")"; then
    echo "$key" >>"$STATE_DIR/seen/$pr"
    map_set "$pr" retry_count $(( n + 1 )); map_set "$pr" retry_last_ping_ts "$ts"; map_del "$pr" retry_skip_logged
    log "PR #$pr: review run failed — pinged @$reviewer to retry ($(( n + 1 ))/$RETRY_MAX)"
    notify "PR #$pr" "Review run failed — pinged @$reviewer to retry"
  else
    log "PR #$pr: couldn't post the review-retry ping — will retry next poll"   # key NOT marked seen
  fi
}

