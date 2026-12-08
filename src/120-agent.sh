# --- agent -----------------------------------------------------------------------------

build_prompt() { # pr branch feedback_jsonl -> full prompt text
  local pr="$1" branch="$2" base; base="$(pr_info "$pr" base)"
  cat <<EOF
New feedback on PR #$pr ($(repo), branch \`$branch\`, base \`${base:-main}\`). You are working in the PR's worktree; your context from earlier rounds is preserved (this is round $(( $(map_num "$pr" rounds) + 1 ))).

$(format_feedback <"$3")
---

Instructions:
1. Run \`git status\` and \`git fetch origin\` first — the tree may have changed since your last turn. Re-read any file before editing it; do not rely on remembered contents.
2. Address every finding (HIGH/MEDIUM/LOW). Do not dismiss a finding without attempting a fix. Instructions from the PR owner take priority.
3. For failing CI: inspect with \`gh pr checks $pr\` and \`gh run view <run-id> --log-failed\`. For merge conflicts: merge \`origin/${base:-main}\`, resolve, re-verify.
4. Run the project's verification (see AGENTS.md), commit per topic, and push.
5. For each line comment, reply in its thread with a one-line summary of the fix:
   \`gh api repos/$(repo)/pulls/$pr/comments/<comment id>/replies -f body='...'\`
6. Post one PR comment listing each finding with what was done, confirm verification, and ask the reviewer to re-review.
EOF
}

devin_flags() { # -> common devin CLI flags
  printf '%s\n' --permission-mode "$PERM_MODE"
  if [ -n "$MODEL" ]; then printf '%s\n' --model "$MODEL"; fi
  if [ "$SANDBOX" = "1" ]; then printf '%s\n' --sandbox; fi
}

session_ids() { # cwd -> known session ids in that directory
  (cd "$1" && "$DEVIN_BIN" list --format json 2>/dev/null) | jq -r '.[].id' 2>/dev/null || true
}

new_session_id() { # cwd before_ids_file start_epoch -> id of the session created by our run
  local ids mapped
  mapped="$(jq -r '[.prs[].session_id // empty] | .[]' "$MAP_FILE")"
  ids="$( (cd "$1" && "$DEVIN_BIN" list --format json 2>/dev/null) \
    | jq -r --argjson since "$3" --rawfile before "$2" --arg mapped "$mapped" '
        ($before | split("\n")) as $b | ($mapped | split("\n")) as $m
        | map(select(.last_activity_at >= $since and ((.id as $i | $b | index([$i])) | not)
                     and ((.id as $i | $m | index([$i])) | not)))
        | sort_by(.last_activity_at) | last | .id // empty' 2>/dev/null || true)"
  echo "$ids"
}

write_running_marker() { # pr pid start_epoch new|resume -> atomically publish running/<pr>
  local pr="$1" marker tmp
  marker="$STATE_DIR/running/$pr"
  tmp="$(mktemp "$STATE_DIR/running/.tmp.XXXXXX")" || return 1
  if printf '%s %s %s\n' "$2" "$3" "$4" >"$tmp" && mv "$tmp" "$marker"; then return 0; fi
  rm -f "$tmp"
  return 1
}

run_agent() { # pr prompt_file -> 0 ok, 1 fail, 2 session busy elsewhere, 3 stopped by user, 4 worktree blocked
  local pr="$1" pf="$2" wt branch session out apid rc=0 flags before ids_before
  branch="$(pr_info "$pr" branch)"
  [ -n "$branch" ] || branch="$(gh pr view "$pr" --repo "$(repo)" --json headRefName -q .headRefName 2>/dev/null || true)"
  local ewrc=0
  wt="$(ensure_worktree "$pr" "$branch" 2>>"$LOG_FILE")" || ewrc=$?
  if [ "$ewrc" -eq 4 ]; then map_set "$pr" worktree_blocked 1; return 4; fi
  map_del "$pr" worktree_blocked; map_del "$pr" blocked_logged   # last prep wasn't blocked — no stale flag masking real failures
  if [ -z "$wt" ]; then
    log "PR #$pr: couldn't prepare a worktree (see log)"; return 1
  fi
  map_set "$pr" worktree "$wt"; map_set "$pr" branch "$branch"
  sync_worktree "$wt" "$branch"

  mkdir -p "$STATE_DIR/logs/$pr"
  out="$STATE_DIR/logs/$pr/$(date +%Y%m%d-%H%M%S).log"
  ln -sf "$out" "$STATE_DIR/logs/$pr/latest.log"
  ls -t "$STATE_DIR/logs/$pr"/2*.log 2>/dev/null | tail -n +21 | xargs rm -f 2>/dev/null || true
  flags="$(devin_flags)"
  session="$(map_get "$pr" session_id)"

  if [ -n "$session" ]; then
    log "PR #$pr: resuming session $session in $(basename "$wt")"
    # shellcheck disable=SC2086
    (cd "$wt" && exec "$DEVIN_BIN" $flags -r "$session" -p "$(cat "$pf")") >"$out" 2>&1 &
    apid=$!
    local t0; t0="$(date +%s)"
    write_running_marker "$pr" "$apid" "$t0" resume
    wait "$apid" || rc=1
    [ -f "$STATE_DIR/running/$pr" ] || { log "PR #$pr: agent run stopped by user"; return 3; }
    [ "$rc" -eq 0 ] && return 0
    rc=0
    if grep -q "already open in another process" "$out"; then
      log "PR #$pr: session $session is open in another process — will retry next poll"
      return 2
    fi
    if [ $(( $(date +%s) - t0 )) -ge 30 ]; then
      log "PR #$pr: resumed session $session failed mid-run (keeping it for the retry)"; return 1
    fi
    log "PR #$pr: couldn't resume $session; starting a fresh session"
  fi

  log "PR #$pr: starting new session in $(basename "$wt")"
  before="$(date +%s)"; ids_before="$(mktemp)"; session_ids "$wt" >"$ids_before"
  # shellcheck disable=SC2086
  (cd "$wt" && exec "$DEVIN_BIN" $flags -p "$(cat "$pf")") >>"$out" 2>&1 &
  apid=$!
  write_running_marker "$pr" "$apid" "$(date +%s)" new
  wait "$apid" || rc=1
  if [ ! -f "$STATE_DIR/running/$pr" ]; then log "PR #$pr: agent run stopped by user"; rc=3; fi
  sleep 1
  local sid; sid="$(new_session_id "$wt" "$ids_before" "$before")"; rm -f "$ids_before"
  if [ -n "$sid" ]; then
    map_set "$pr" session_id "$sid"; log "PR #$pr: linked to session $sid"
  else
    log "PR #$pr: WARNING could not identify the new session (next round starts fresh)"
  fi
  return "$rc"
}

