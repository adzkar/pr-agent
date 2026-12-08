# --- manual per-PR commands ------------------------------------------------------------

need_pr() { [[ "${1:-}" =~ ^[0-9]+$ ]] || die "expected a PR number"; }

gh_err_not_pr() { # gh pr view stderr -> rc 0 iff it means the number is not a pull request (vs repo-level/transport errors)
  case "$1" in *"Could not resolve to a PullRequest"*) return 0 ;; *) return 1 ;; esac
}

need_real_pr() { # N -> need_pr + dies unless the number resolves to a pull request (one gh call — manual commands only)
  need_pr "${1:-}"; need_repo
  local err
  if err="$(gh pr view "$1" --repo "$(repo)" --json number 2>&1 >/dev/null)"; then return 0; fi
  gh_err_not_pr "$err" && die "#$1 is not a pull request on $(repo) — that number may be an issue"
  die "couldn't verify PR #$1 on $(repo): ${err:-gh failed}"
}

cmd_run() { # N [--force]
  need_real_pr "${1:-}"; local force=''
  [ "${2:-}" = "--force" ] && force=1
  refresh_prs 0 || die "can't reach GitHub"
  run_lock_live "$1" && die "PR #$1 is already being processed"
  check_pr "$1" "" "$force" manual
  if [ -e "$STATE_DIR/logs/$1/latest.log" ] && [ "$(map_get "$1" last_run_at)" -ge $(( $(date +%s) - 5 )) ] 2>/dev/null; then
    echo; echo "── agent output ──"; cat "$STATE_DIR/logs/$1/latest.log"
  fi
}

cmd_tell() { # N message... -> send an owner instruction to the PR's session in the background
  need_real_pr "${1:-}"; local pr="$1"; shift
  [ $# -gt 0 ] || die "usage: pr-agent tell N \"message\""
  run_lock_live "$pr" && die "agent is busy on PR #$pr — try again when it finishes"
  refresh_prs 60 || true
  local pf="$STATE_DIR/feedback/$pr.tell.md"
  cat >"$pf" <<EOF
Instruction from the PR owner for PR #$pr ($(repo), branch \`$(pr_info "$pr" branch)\`). You are in the PR's worktree; earlier context is preserved.

$*

Run \`git status\` and \`git fetch origin\` first and re-read files before editing. If you change code: verify per AGENTS.md, commit per topic, push, and summarise what you did in a PR comment.
EOF
  nohup "$SELF" _tell "$pr" "$pf" >/dev/null 2>>"$LOG_FILE" &
  echo "sent to PR #$pr's agent (pid $!) — follow with: pr-agent logs $pr -f"
  if [ "$(map_get "$pr" worktree_blocked)" = "1" ]; then
    echo "note: the worktree is marked blocked — if the branch is still in the main checkout the instruction won't be delivered (watch.log will say so)"
  fi
}

_tell() { # N prompt_file (internal, background)
  local pr="$1" lock="$1" rc=0
  run_lock_acquire "$lock" || { log "PR #$pr: tell skipped — agent busy"; return 0; }
  log "PR #$pr: owner instruction sent to agent"
  run_agent "$pr" "$2" || rc=$?
  if [ "$rc" -eq 0 ]; then log "PR #$pr: instruction handled ✓"; notify "PR #$pr" "Your instruction was handled"
  elif [ "$rc" -eq 1 ]; then log "PR #$pr: instruction run failed (see pr-agent logs $pr)"
  elif [ "$rc" -eq 4 ]; then log "PR #$pr: instruction not delivered — worktree blocked (branch checked out in the main checkout)"; fi
  map_set "$pr" last_run_at "$(date +%s)"
  rm -f "$STATE_DIR/running/$pr"; run_lock_release "$lock"
}

cmd_attach() { # N -> interactive session in the PR's worktree
  need_real_pr "${1:-}"
  local wt sid; wt="$(map_get "$1" worktree)"; sid="$(map_get "$1" session_id)"
  [ -n "$wt" ] && [ -d "$wt" ] || die "PR #$1 has no worktree yet — 'pr-agent run $1' first"
  run_lock_live "$1" && echo "warning: an automated run is in progress on #$1 — the session may be busy" >&2
  cd "$wt"
  # shellcheck disable=SC2046
  if [ -n "$sid" ]; then exec "$DEVIN_BIN" $(devin_flags) -r "$sid"; fi
  echo "PR #$1 has no session yet — opening a new one in $wt" >&2
  exec "$DEVIN_BIN" $(devin_flags)
}

cmd_retry() { # N [--dry-run] -> ping the review bot if its latest review run failed (ignores the backlog cutoff)
  need_real_pr "${1:-}"; map_init
  local pr="$1" mode=manual lock="$1" all rc=0
  [ "${2:-}" = "--dry-run" ] && mode=dry
  run_lock_acquire "$lock" || die "PR #$pr is already being processed — try again when it finishes"
  all="$(mktemp)"
  if ! fetch_feedback "$pr" >"$all"; then rm -f "$all"; run_lock_release "$lock"; die "can't reach GitHub"; fi
  if [ "$mode" != "dry" ]; then seed_seen "$pr" "$all"; retry_reset_if_reviewed "$pr" "$all"; fi
  handle_review_failure "$pr" "$all" "$mode" 0 || rc=$?
  if [ "$rc" -ne 0 ]; then echo "PR #$pr: retry check failed (see watch.log)" >&2
  elif [ -z "$(review_failure_plan "$pr" "$all")" ]; then echo "PR #$pr: no failed review run found (nothing newer than the last failure by the review bot)"
  fi
  rm -f "$all"; run_lock_release "$lock"
}

cmd_peek() {
  need_real_pr "${1:-}"; refresh_prs 60 || true
  local items plan reason
  items="$(pending_feedback "$1")" || die "can't reach GitHub"
  if [ -n "$RETRY" ] && [ "$RETRY" = "1" ]; then
    local allf; allf="$(mktemp)"
    if fetch_feedback "$1" >"$allf" && plan="$(review_failure_plan "$1" "$allf")" && [ -n "$plan" ]; then
      reason="$(jq -r .reason <<<"$plan")"
      case "$reason" in
        "") if [ -f "$STATE_DIR/retry_cutoff" ] && [ "$(jq -r .updated <<<"$plan")" '<' "$(cat "$STATE_DIR/retry_cutoff")" ]; then
              echo "review-run failure $(jq -r .updated <<<"$plan") ($(jq -r .url <<<"$plan")) — pre-cutoff, watcher won't ping; 'pr-agent retry $1'"
            else
              echo "review-run failure $(jq -r .updated <<<"$plan") ($(jq -r .url <<<"$plan")) — ping needed (watcher picks it up, or 'pr-agent retry $1')"
            fi ;;
        *)  echo "review-run failure $(jq -r .updated <<<"$plan") — already handled ($reason)" ;;
      esac
    fi
    rm -f "$allf"
  fi
  [ -n "$items" ] || { echo "PR #$1: no unprocessed feedback"; return 0; }
  echo "$items" | jq -r '"\(.ts)  \(.kind)\(if .path then " \(.path):\(.line)" else "" end)  @\(.author)\n    \((.body // "") | split("\n") | map(select(length > 0)) | .[0] // "" | .[0:140])\n    \(.url)"'
}

cmd_mark_seen() {
  need_real_pr "${1:-}"; refresh_prs 60 || true
  local all n; all="$(mktemp)"
  fetch_feedback "$1" >"$all" || die "can't reach GitHub"
  jq -r '.key' "$all" >"$STATE_DIR/seen/$1"; n="$(wc -l <"$all" | tr -d ' ')"; rm -f "$all"
  map_del "$1" gave_up; map_del "$1" retry_gave_up; map_set "$1" fail_count 0
  echo "PR #$1: marked $n item(s) as handled — won't trigger a run"
}

forget_pr() { # pr -> drop all local state for one PR (map key, seen, feedback, transcripts)
  map_rm "$1"; rm -rf "$STATE_DIR/seen/$1" "$STATE_DIR/feedback/$1".* "$STATE_DIR/logs/$1"
}

cmd_gc() { # [--yes] -> remove worktrees/branches/state for merged & closed PRs and stale non-PR keys
  need_repo; refresh_prs 0 || die "can't reach GitHub"
  local yes='' pr state wt branch rd planned=0; rd="$(repo_dir)"
  [ "${1:-}" = "--yes" ] && yes=1
  for pr in $(jq -r '.prs | keys[]' "$MAP_FILE"); do
    state="$(pr_info "$pr" state)"
    if [ -z "$state" ]; then   # no cached object: keep real PRs the caches missed, forget keys that never were PRs
      local verr
      if verr="$(gh pr view "$pr" --repo "$(repo)" --json number 2>&1 >/dev/null)"; then continue; fi
      gh_err_not_pr "$verr" || { echo "#$pr: couldn't verify — skipping"; continue; }
      if run_lock_live "$pr"; then echo "#$pr (not a pull request): busy, skipping"; continue; fi
      planned=1
      echo "#$pr (not a pull request):"
      if [ -n "$yes" ] && [ -d "$STATE_DIR/locks/$pr" ] && ! run_lock_break_stale "$pr"; then
        echo "  lock busy — keeping state"
        continue
      fi
      echo "  forget session/state"
      [ -z "$yes" ] || forget_pr "$pr"
      continue
    fi
    [ "$state" = "MERGED" ] || [ "$state" = "CLOSED" ] || continue
    run_lock_live "$pr" && { echo "#$pr: busy, skipping"; continue; }
    wt="$(map_get "$pr" worktree)"; branch="$(map_get "$pr" branch)"; planned=1
    echo "#$pr ($state):"
    if [ -n "$wt" ] && [ -d "$wt" ] && [ "$wt" != "$rd" ]; then
      echo "  remove worktree $wt"
      if [ -n "$yes" ] && ! git -C "$rd" worktree remove "$wt"; then
        echo "  ! worktree has uncommitted changes — left in place (inspect: git -C $wt status)"; continue
      fi
    fi
    if [ "$state" = "MERGED" ] && [ -n "$branch" ] && git -C "$rd" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "  delete local branch $branch"
      [ -n "$yes" ] && { git -C "$rd" branch -D "$branch" >/dev/null || echo "  ! couldn't delete $branch"; }
    fi
    echo "  forget session/state"
    if [ -n "$yes" ]; then forget_pr "$pr"; fi
  done
  if [ -n "$yes" ] && [ -f "$PRS_EXTRA" ]; then
    local keep tmp2
    keep="$( { jq -r '.prs | keys[]' "$MAP_FILE" 2>/dev/null || true
               [ -f "$STATE_DIR/targets" ] && tr ' ' '\n' <"$STATE_DIR/targets" || true; } \
             | { grep -E '^[0-9]+$' || true; } | sort -un | jq -Rn '[inputs | tonumber]')"
    tmp2="$(mktemp)"
    jq -c --argjson keep "$keep" 'select(.number as $n | $keep | index($n))' "$PRS_EXTRA" >"$tmp2" \
      && mv "$tmp2" "$PRS_EXTRA" || rm -f "$tmp2"
  fi
  [ -n "$yes" ] && git -C "$rd" worktree prune
  if [ "$planned" -eq 0 ]; then echo "nothing to clean up"
  elif [ -z "$yes" ]; then echo; echo "dry run — re-run with 'pr-agent gc --yes' to apply"; fi
}

cmd_sync() { # [--apply [merged-dep-pr]] — report-only by default
  need_repo; map_init; refresh_prs 0 || die "can't reach GitHub"
  local apply='' depf='' st
  if [ "${1:-}" = "--apply" ]; then apply=1; shift; fi
  depf="${1:-}"
  if [ -n "$depf" ]; then
    need_pr "$depf"
    st="$(gh pr view "$depf" --repo "$(repo)" --json state -q .state 2>/dev/null)"
    [ "$st" = "MERGED" ] || die "PR #$depf is not merged (state: ${st:-unknown}) — pass a merged PR number"
  fi
  if [ -n "$apply" ]; then
    sync_scan apply "$depf"
    echo; echo "done — transcripts: pr-agent logs N"
  else
    sync_scan report "$depf"
    echo; echo "dry run — 'pr-agent sync --apply${depf:+ $depf}' to run it"
  fi
}

cmd_config() {
  local k trunc_note rows_note
  echo "repo:  $(repo 2>/dev/null || echo '—')   state: $STATE_DIR"
  for k in $SETTINGS; do printf '  %-17s %s (%s)\n' "$k" "${!k}" "$(setting_src "$k")"; done
  if [ "$(setting_src TITLE_LINES)" = default ]; then
    trunc_note="titles truncate after $TITLE_LINES line(s) for plain status, uncapped in status -w (mode default)"
  elif [ "$TITLE_LINES" -gt 0 ]; then trunc_note="titles truncate after $TITLE_LINES line(s)"
  else trunc_note="titles uncapped"; fi
  if [ "$TABLE_ROWS" -gt 0 ]; then rows_note="first $TABLE_ROWS PR records (status -w overflow falls to the frame clip)"
  else rows_note="all PR records (status -w keeps every record; overflow falls to the frame clip)"; fi
  echo "display: $trunc_note · $rows_note"
  [ -n "$SETTING_NOTES" ] && printf '  ignored invalid input:%s\n' "$SETTING_NOTES"
  echo "(saved by 'pr-agent on'; override with PR_AGENT_* env vars)"
}

cmd_logs() { # [N] [-f]
  need_repo
  if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
    local f="$STATE_DIR/logs/$1/latest.log"
    [ -e "$f" ] || die "no agent transcript for PR #$1 yet"
    echo "── $(readlink "$f") ──"
    if [ "${2:-}" = "-f" ]; then tail -n 50 -f "$f"; else cat "$f"; fi
  elif [ "${1:-}" = "-f" ]; then tail -f "$LOG_FILE"
  else tail -n 30 "$LOG_FILE"; fi
}

