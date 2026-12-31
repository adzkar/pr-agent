# --- main-sync (post-merge catch-up) ----------------------------------------------------
# A PR is "behind" when origin/<base> is not an ancestor of its head. The script detects
# this and hands the merge to the PR's agent session (same session as review rounds);
# unbanner + ready for dep-gated drafts is done by the script AFTER the push is verified,
# tracked via the sync_unblock state machine so partial failures are resumable.

default_base() { # -> the repo's default branch name (cached by detect_repo)
  local b; b="$(cat "$STATE_DIR/base" 2>/dev/null)"
  if [ -z "$b" ]; then
    b="$(gh repo view "$(repo)" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)"
    [ -n "$b" ] && echo "$b" >"$STATE_DIR/base"
  fi
  echo "${b:-main}"
}

fetch_base() { # base -> refresh origin/<base>; 1 on fetch failure
  git -C "$(repo_dir)" fetch -q origin "$1" 2>/dev/null
}

base_sha() { # base -> current remote-tracking sha
  git -C "$(repo_dir)" rev-parse --verify -q "origin/$1" 2>/dev/null
}

branch_head() { # pr -> remote head sha (from the prs cache, live gh fallback)
  local h; h="$(pr_info "$1" head)"
  [ -n "$h" ] || h="$(gh pr view "$1" --repo "$(repo)" --json headRefOid -q .headRefOid 2>/dev/null)"
  echo "$h"
}

pr_behind_base() { # pr basesha -> 0 when the PR head exists and doesn't contain basesha
  local pr="$1" head branch
  head="$(branch_head "$pr")"; [ -n "$head" ] || return 1
  if ! git -C "$(repo_dir)" cat-file -e "$head" 2>/dev/null; then
    branch="$(pr_info "$pr" branch)"
    [ -n "$branch" ] && git -C "$(repo_dir)" fetch -q origin "$branch" 2>/dev/null || true
    git -C "$(repo_dir)" cat-file -e "$head" 2>/dev/null || return 1
  fi
  ! git -C "$(repo_dir)" merge-base --is-ancestor "$2" "$head" 2>/dev/null
}

sync_key() { echo "sync:$1:$2"; }   # head:base — a new base or head re-triggers sync

dep_banner_numbers() { # body -> dep PR numbers named on 'do not review before' lines
  printf '%s\n' "$1" | grep -iE 'do[[:space:]]+not[[:space:]]+review[[:space:]]+before' \
    | grep -oE '#[0-9]+' | tr -d '#' | sort -un | xargs 2>/dev/null || true
}

depf_match() { # pr depN -> 0 when the PR's dep banner lists depN
  local deps; deps="$(dep_banner_numbers "$(pr_info "$1" body)")"
  [ -n "$deps" ] && printf ' %s ' "$deps" | grep -q " $2 "
}

unblock_pending() { # pr -> 0 when it's a draft whose banner deps are ALL merged (live check)
  local deps d st
  [ "$(pr_info "$1" draft)" = "true" ] || return 1
  deps="$(dep_banner_numbers "$(pr_info "$1" body)")"; [ -n "$deps" ] || return 1
  for d in $deps; do
    st="$(gh pr view "$d" --repo "$(repo)" --json state -q .state 2>/dev/null)"
    [ "$st" = "MERGED" ] || return 1
  done
  return 0
}

verify_synced() { # pr basesha -> 0 when the REMOTE branch now contains basesha
  local branch; branch="$(pr_info "$1" branch)"; [ -n "$branch" ] || return 1
  git -C "$(repo_dir)" fetch -q origin "$branch" 2>/dev/null || return 1
  git -C "$(repo_dir)" merge-base --is-ancestor "$2" "origin/$branch" 2>/dev/null
}

apply_unblock() { # pr -> ready a dep-gated draft + strip its banner; resumable via sync_unblock
  local st; st="$(map_get "$1" sync_unblock)"
  [ -n "$st" ] && [ "$st" != "done" ] || return 0
  local info; info="$(gh pr view "$1" --repo "$(repo)" --json state,isDraft,body 2>>"$LOG_FILE")" || return 1
  [ "$(jq -r .state <<<"$info")" = "OPEN" ] || { map_del "$1" sync_unblock; return 0; }
  if [ "$st" = "pending" ]; then
    local deps d dst allm=1
    deps="$(dep_banner_numbers "$(jq -r .body <<<"$info")")"
    if [ -z "$deps" ]; then map_del "$1" sync_unblock; return 0; fi   # banner gone — nothing to do
    for d in $deps; do
      dst="$(gh pr view "$d" --repo "$(repo)" --json state -q .state 2>/dev/null)"
      [ "$dst" = "MERGED" ] || allm=0
    done
    [ "$allm" = "1" ] || { map_del "$1" sync_unblock; return 0; }      # dep un-merged/reopened — drop intent
    if [ "$(jq -r .isDraft <<<"$info")" != "true" ]; then
      map_set "$1" sync_unblock ready                                 # already non-draft — go straight to strip
    elif gh pr ready "$1" --repo "$(repo)" >>"$LOG_FILE" 2>&1; then
      map_set "$1" sync_unblock ready
      log "PR #$1: dependencies merged — marked ready for review"
      notify "PR #$1" "Dependencies merged — marked ready for review"
    else
      log "PR #$1: 'gh pr ready' failed — will retry next poll"; return 1
    fi
  fi
  if [ "$(map_get "$1" sync_unblock)" = "ready" ]; then
    local nb bf; bf="$(mktemp)"
    nb="$(jq -r .body <<<"$info" | grep -vEi 'do[[:space:]]+not[[:space:]]+review[[:space:]]+before' | sed -e '/./,$!d')"
    if [ "$nb" = "$(jq -r .body <<<"$info")" ]; then
      map_set "$1" sync_unblock done; rm -f "$bf"; return 0          # banner already gone
    fi
    printf '%s\n' "$nb" >"$bf"
    if gh pr edit "$1" --repo "$(repo)" --body-file "$bf" >>"$LOG_FILE" 2>&1; then
      map_set "$1" sync_unblock done; log "PR #$1: removed the do-not-review banner"
    else
      log "PR #$1: couldn't strip the banner — will retry next poll"   # stays 'ready', retried later
    fi
    rm -f "$bf"
  fi
}

scan_sync_candidates() { # -> open same-repo PRs targeting the default base, within watch scope
  local t p b; t="$(cat "$STATE_DIR/targets" 2>/dev/null || true)"; b="$(default_base)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then
    jq -r --arg b "$b" --arg pa "$PR_AUTHOR_FILTER" --arg me "$(me)" \
      'select(.state=="OPEN" and .base==$b and (.cross // false | not) and ('"$PR_AUTHOR_JQ"')) | .number' \
      "$PRS_CACHE" 2>/dev/null
  else
    for p in $t; do
      [ "$(pr_info "$p" state)" = "OPEN" ] && [ "$(pr_info "$p" base)" = "$b" ] \
        && [ "$(pr_info "$p" cross)" != "true" ] && echo "$p"
    done
  fi
}

build_sync_prompt() { # pr branch head basesha base -> prompt for the PR's agent session
  local pr="$1" branch="$2" head="$3" bsha="$4" base="$5"
  cat <<EOF
Sync task for PR #$pr ($(repo), branch \`$branch\`, base \`$base\`). You are in the PR's worktree; earlier context is preserved.

\`origin/$base\` moved ahead of this branch — it is missing commits up to $bsha. Bring the branch up to date:

1. Run \`git status\` and \`git fetch origin\` first — abort and explain if the worktree is dirty or on a different branch.
2. Merge with \`git merge origin/$base\` (a merge commit — do NOT rebase).
3. Conflict policy:
   - Translation files (*/assets/lang/*.json): union-merge — keep keys from both sides; for the same key keep the better translation; the result must be valid JSON with no duplicate keys.
   - Generated files (e.g. routeTree.gen.ts): resolve the source conflicts first, then regenerate (backoffice: \`bun run generate:routes\`) — never hand-edit generated output.
   - If the merge touched \`shared-ts/\` and you verify a consumer package, build shared-ts first (\`cd shared-ts && bun run build\`) so consumers typecheck against the new dist.
   - Other files: keep both sides' changes where they coexist; if the right resolution needs a product decision, stop and explain instead of guessing.
4. Verify per the affected subproject's AGENTS.md (e.g. backoffice: \`bun run lint\` and \`bun run build\`). Do NOT push if verification fails — report what failed and leave the state in the worktree.
5. Before pushing, \`git fetch origin\` again: if \`origin/$base\` advanced past $bsha, merge it again and re-verify; if the remote branch moved past $head, stop and report instead of overwriting. Push with \`git push\` — never force-push.

Do not edit the PR body, do not change draft/ready state, and do not request reviewers — the watcher handles unblocking after it verifies your push.
EOF
}

check_sync() { # pr basesha base mode(watch|manual) -> merge the base into the PR branch via its agent session
  local pr="$1" bsha="$2" base="$3" mode="${4:-watch}" lock="$1"
  local head branch key pf rc=0 fails
  if ! run_lock_acquire "$lock"; then
    [ "$mode" = "manual" ] && echo "PR #$pr: busy — an agent run is in progress, try when it finishes"
    return 0
  fi
  head="$(branch_head "$pr")"; branch="$(pr_info "$pr" branch)"; key="$(sync_key "$head" "$bsha")"
  if [ -z "$head" ] || [ -z "$branch" ]; then
    log "PR #$pr: sync skipped — can't resolve head branch/sha"; run_lock_release "$lock"; return 0
  fi
  if [ "$mode" != "manual" ] && [ "$key" = "$(map_get "$pr" sync_blocked_key)" ]; then
    run_lock_release "$lock"; return 0    # this head:base state already failed MAX_FAILS times
  fi
  if [ "$key" = "$(map_get "$pr" sync_done_key)" ]; then
    map_del "$pr" sync_pending; run_lock_release "$lock"; return 0
  fi
  if [ "$key" != "$(map_get "$pr" sync_fail_key)" ]; then map_set "$pr" sync_fail_key "$key"; map_set "$pr" sync_fails 0; fi
  if unblock_pending "$pr"; then map_set "$pr" sync_unblock pending; else map_del "$pr" sync_unblock; fi
  pf="$(mktemp)"; build_sync_prompt "$pr" "$branch" "$head" "$bsha" "$base" >"$pf"
  log "PR #$pr: branch behind origin/$base — sync agent started"
  run_agent "$pr" "$pf" || rc=$?
  rm -f "$pf"
  if [ "$rc" -eq 0 ] && verify_synced "$pr" "$bsha"; then
    map_set "$pr" sync_done_key "$key"; map_set "$pr" sync_fails 0
    map_del "$pr" sync_pending; map_del "$pr" sync_blocked_key; map_del "$pr" sync_blocked
    map_set "$pr" sync_runs $(( $(map_num "$pr" sync_runs) + 1 )); map_set "$pr" last_run_at "$(date +%s)"
    log "PR #$pr: synced with origin/$base ✓"; notify "PR #$pr" "Synced with $base"
    apply_unblock "$pr" || true
  elif [ "$rc" -eq 4 ]; then
    # deterministic local block, not a sync failure — don't burn sync_fails or
    # escalate; sync_pending stays set so the merge retries once the branch frees
    [ "$mode" = "manual" ] && echo "PR #$pr: worktree blocked — the branch is checked out in the main checkout; switch it to another branch and retry"
    if [ -z "$(map_get "$pr" blocked_logged)" ]; then
      map_set "$pr" blocked_logged 1
      log "PR #$pr: sync deferred — worktree blocked (branch checked out in the main checkout)"
      notify "PR #$pr" "Worktree blocked — switch the main checkout off this PR's branch"
    fi
  elif [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]; then
    log "PR #$pr: sync deferred — session busy or stopped"   # sync_pending stays set; retried next poll
  else
    fails=$(( $(map_num "$pr" sync_fails) + 1 )); map_set "$pr" sync_fails "$fails"
    map_set "$pr" last_run_at "$(date +%s)"
    if [ "$fails" -ge "$MAX_FAILS" ]; then
      map_set "$pr" sync_blocked_key "$key"; map_set "$pr" sync_blocked 1; map_del "$pr" sync_pending
      log "PR #$pr: main sync failed $MAX_FAILS times — giving up on this head/base state"
      notify "PR #$pr" "Main sync failed ${MAX_FAILS}x — needs you"
      gh pr comment "$pr" --repo "$(repo)" \
        --body "Couldn't sync this branch with \`$base\` after $MAX_FAILS attempts — needs manual attention." \
        >>"$LOG_FILE" 2>&1 || true
    else
      log "PR #$pr: sync run didn't land the merge (attempt $fails/$MAX_FAILS) — will retry"
    fi
  fi
  rm -f "$STATE_DIR/running/$pr"; run_lock_release "$lock"
}

sync_scan() { # mode(report|apply|watch) [dep-filter-pr] -> detect PRs behind base and act
  local mode="$1" depf="${2:-}" rd pr head branch key bsha base shown=0 extra act t what
  rd="$(repo_dir)"; [ -n "$rd" ] || { log "sync: no repo_dir — run 'pr-agent on' from the repo first"; return 1; }
  base="$(default_base)"
  fetch_base "$base" || { [ "$mode" != "watch" ] && echo "sync: can't fetch origin/$base" >&2; return 1; }
  bsha="$(base_sha "$base")"; [ -n "$bsha" ] || return 1
  # Chain-owned members are excluded in every mode, not only auto: an in-flight or parked cascade
  # owns its members regardless of how it was started — a manual 'stack --apply' under the default
  # off mode runs its merge legs without holding member locks, so this read-only scan is the only
  # thing keeping main-sync out of a live cascade. Stale state is the operator's to clear ('reset').
  local ifm_sync='' ifb_sync ifm_row chain_owned=''
  while IFS=$'\x1f' read -r ifb_sync ifm_row; do
    [ -n "$ifb_sync" ] && ifm_sync+="$ifm_row "
  done < <(chain_frozen)
  for pr in $(scan_sync_candidates); do
    case " $ifm_sync " in *" $pr "*) map_del "$pr" sync_pending; chain_owned+="$pr "; continue ;; esac   # the chain owns the member
    if [ "$(map_get "$pr" paused)" = "1" ]; then map_del "$pr" sync_pending; continue; fi
    # a restack-only child claimed this member in the same poll: a sync queued behind it would start
    # on a stale "behind" verdict once the restack frees its slot — re-evaluate next poll instead
    if [ "$mode" = "watch" ]; then case " ${STACK_CLAIMED:-} " in *" $pr "*) continue ;; esac; fi
    [ -n "$depf" ] && { depf_match "$pr" "$depf" || continue; }
    head="$(branch_head "$pr")"; branch="$(pr_info "$pr" branch)"; key="$(sync_key "$head" "$bsha")"
    if pr_behind_base "$pr" "$bsha"; then
      case "$mode" in
        report)
          shown=$(( shown + 1 )); extra=''
          [ "$(pr_info "$pr" mergeable)" = "CONFLICTING" ] && extra="conflicting"
          [ "$(pr_info "$pr" draft)" = "true" ] && extra="${extra:+$extra, }draft"
          [ "$(pr_info "$pr" review)" = "APPROVED" ] && extra="${extra:+$extra, }approved"
          if [ "$key" = "$(map_get "$pr" sync_blocked_key)" ]; then act="blocked after $MAX_FAILS failed syncs — --apply retries"
          elif [ "$key" = "$(map_get "$pr" sync_done_key)" ]; then act="already synced this state"
          else act="merge origin/$base + verify + push"; fi
          if [ "$key" != "$(map_get "$pr" sync_done_key)" ] && unblock_pending "$pr"; then
            act="$act → mark ready + remove dep banner"
          fi
          printf '#%-5s %-40s %-24s %s\n' "$pr" "${branch:-?}" "${extra:-—}" "$act" ;;
        watch)
          # blocked worktree → check_sync only defers rc 4; skip the prompt/fork churn until it frees
          [ "$(map_get "$pr" worktree_blocked)" = "1" ] && continue
          if [ "$key" != "$(map_get "$pr" sync_done_key)" ] && [ "$key" != "$(map_get "$pr" sync_blocked_key)" ]; then
            map_set "$pr" sync_pending 1
            while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
            ( check_sync "$pr" "$bsha" "$base" watch ) &
          fi ;;
        apply)
          if [ "$key" = "$(map_get "$pr" sync_done_key)" ]; then echo "PR #$pr: already synced with this base — skipping"; continue; fi
          echo "── PR #$pr ($branch) — syncing with origin/$base"
          check_sync "$pr" "$bsha" "$base" manual ;;
      esac
    else
      if [ "$mode" != "report" ]; then
        map_del "$pr" sync_pending
        # not behind, but a draft banner may still be unblocked (or a partial unblock resumed)
        if [ -z "$(map_get "$pr" sync_unblock)" ] && unblock_pending "$pr"; then map_set "$pr" sync_unblock pending; fi
        case "$(map_get "$pr" sync_unblock)" in pending|ready) apply_unblock "$pr" || true ;; esac
      elif unblock_pending "$pr"; then
        shown=$(( shown + 1 ))
        printf '#%-5s %-40s %-24s %s\n' "$pr" "${branch:-?}" "current" "deps merged — would mark ready + remove banner"
      fi
    fi
  done
  # visibility: chain-owned members would otherwise vanish from sync coverage without a trace
  if [ -n "$chain_owned" ] && [ "$mode" != "watch" ]; then
    echo "sync: skipped chain member(s) ${chain_owned% } — owned by an in-flight/parked chain; resume with 'pr-agent stack --apply' or release with 'pr-agent reset'"
  fi
  if [ "$mode" = "report" ] && [ "$shown" -eq 0 ]; then
    t="$(cat "$STATE_DIR/targets" 2>/dev/null || true)"
    if [ "$t" = "all" ] || [ -z "$t" ]; then what="$(scope_label)"; else what="watched PRs"; fi
    echo "$what are current with origin/$base — nothing to sync"
  fi
}

