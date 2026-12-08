# --- per-PR check -----------------------------------------------------------------------

check_pr() { # pr [sig] [force] [mode] -> processes new feedback for one PR (mode watch|manual; failure pings run regardless)
  local pr="$1" sig="${2:-}" force="${3:-}" mode="${4:-watch}" lock="$1"
  run_lock_acquire "$lock" || return 0   # another run in flight
  local new pf all rc=0 count newest
  new="$(mktemp)" pf="$(mktemp)" all="$(mktemp)"

  if ! fetch_feedback "$pr" >"$all"; then
    log "PR #$pr: couldn't fetch feedback from GitHub — will retry"
    rm -f "$all" "$new" "$pf"; run_lock_release "$lock"; return 0
  fi
  seed_seen "$pr" "$all"
  retry_reset_if_reviewed "$pr" "$all"
  filter_feedback "$pr" "$all" >"$new"
  [ -n "$sig" ] && map_set "$pr" sig "$sig"
  if [ ! -s "$new" ] && [ -n "$force" ] && [ -s "$STATE_DIR/feedback/$pr.jsonl" ]; then
    cp "$STATE_DIR/feedback/$pr.jsonl" "$new"; log "PR #$pr: re-running last round (--force)"
  fi
  handle_review_failure "$pr" "$all" "$mode" "$([ -s "$new" ] && echo 1 || echo 0)" || true
  rm -f "$all"
  if [ ! -s "$new" ]; then rm -f "$new" "$pf"; run_lock_release "$lock"; return 0; fi

  count="$(wc -l <"$new" | tr -d ' ')"
  newest="$(jq -r -s 'map(.ts) | max' "$new")"
  log "PR #$pr: $count new item(s) from $(jq -r -s 'map(.author) | unique | join(", ")' "$new") — agent started"
  cp "$new" "$STATE_DIR/feedback/$pr.jsonl"
  build_prompt "$pr" "$(pr_info "$pr" branch)" "$new" >"$pf"

  run_agent "$pr" "$pf" || rc=$?
  if [ "$rc" -eq 4 ]; then
    [ "$mode" = "manual" ] && echo "PR #$pr: worktree blocked — the branch is checked out in the main checkout; switch it to another branch and retry"
    log "PR #$pr: worktree blocked — feedback stays pending until the branch frees up in the main checkout"
    if [ -z "$(map_get "$pr" blocked_logged)" ]; then
      map_set "$pr" blocked_logged 1   # deterministic block: skip + one notice, no fail_count/escalation
      notify "PR #$pr" "Worktree blocked — switch the main checkout off this PR's branch"
    fi
  elif [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]; then
    log "PR #$pr: feedback stays pending"
  elif [ "$rc" -eq 0 ]; then
    jq -r '.key' "$new" >>"$STATE_DIR/seen/$pr"
    local rounds=$(( $(map_num "$pr" rounds) + 1 ))
    map_set "$pr" rounds "$rounds"; map_set "$pr" fail_count 0; map_del "$pr" gave_up
    map_set "$pr" last_seen_ts "$newest"
    map_set "$pr" last_head_sha "$(git -C "$(map_get "$pr" worktree)" rev-parse HEAD 2>/dev/null || echo '?')"
    log "PR #$pr: round $rounds finished ✓"
    notify "PR #$pr" "Round $rounds finished — $count item(s) addressed"
  else
    local fc=$(( $(map_num "$pr" fail_count) + 1 ))
    map_set "$pr" fail_count "$fc"
    log "PR #$pr: agent run failed (attempt $fc/$MAX_FAILS)"
    if [ "$fc" -ge "$MAX_FAILS" ]; then
      jq -r '.key' "$new" >>"$STATE_DIR/seen/$pr"   # stop retrying this round
      map_set "$pr" fail_count 0; map_set "$pr" gave_up 1
      gh pr comment "$pr" --repo "$(repo)" \
        --body "Automated run failed $MAX_FAILS times for this feedback round — needs manual attention." \
        >>"$LOG_FILE" 2>&1 || true
      log "PR #$pr: gave up on this round after $MAX_FAILS failures; escalated on the PR"
      notify "PR #$pr" "Gave up after $MAX_FAILS failed runs — needs you"
    fi
  fi

  if [ "$rc" -le 1 ]; then map_set "$pr" last_run_at "$(date +%s)"; fi
  rm -f "$new" "$pf" "$STATE_DIR/running/$pr"; run_lock_release "$lock"
}

skip_reason() { # pr -> why the watcher won't auto-run this PR (empty = eligible)
  local pr="$1" state review
  state="$(pr_info "$pr" state)"; review="$(pr_info "$pr" review)"
  if [ -n "$state" ] && [ "$state" != "OPEN" ]; then echo "$state" | tr 'A-Z' 'a-z'; return; fi
  if [ "$(map_get "$pr" paused)" = "1" ]; then echo "paused"; return; fi
  if [ "$MAX_ROUNDS" -gt 0 ] && [ "$(map_num "$pr" rounds)" -ge "$MAX_ROUNDS" ]; then echo "round limit"; return; fi
  if [ "$STOP_ON_APPROVE" = "1" ] && [ "$review" = "APPROVED" ]; then echo "approved"; return; fi
  return 0
}

