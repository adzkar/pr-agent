# --- stack merge orchestration ----------------------------------------------------
repo_merge_caps() { # [refresh] -> "allow_merge_commit allow_auto_merge" from one gh api call, cached in $STATE_DIR/merge_caps (1h TTL; re-probed on demand)
  local f="$STATE_DIR/merge_caps"
  if [ "${1:-}" != "refresh" ] && [ -f "$f" ] && [ $(( $(date +%s) - $(stat -f %m "$f") )) -lt 3600 ]; then
    cat "$f"; return 0
  fi
  local caps
  caps="$(gh api "repos/$(repo)" --jq '[.allow_merge_commit, .allow_auto_merge] | @tsv' 2>/dev/null || true)"
  [ -n "$caps" ] || return 1
  printf '%s\n' "$caps" >"$f"
  printf '%s\n' "$caps"
}

pr_live_state() { # pr -> state from a fresh gh pr view (MERGED/OPEN/CLOSED), empty on error
  gh pr view "$1" --repo "$(repo)" --json state -q .state 2>/dev/null || true
}

pr_live_base() { # pr -> baseRefName from a fresh gh pr view, empty on error
  gh pr view "$1" --repo "$(repo)" --json baseRefName -q .baseRefName 2>/dev/null || true
}

pr_auto_merge_armed() { # pr [sha] -> 0 when GitHub reports an auto-merge request on the PR (and, when pinned, the live head still matches)
  local out
  out="$(gh pr view "$1" --repo "$(repo)" --json autoMergeRequest,headRefOid 2>/dev/null || true)"
  [ -n "$out" ] || return 1
  if [ "$#" -ge 2 ]; then
    jq -e --arg sha "$2" '.autoMergeRequest != null and .headRefOid == $sha' >/dev/null 2>&1 <<<"$out"
  else
    jq -e '.autoMergeRequest != null' >/dev/null 2>&1 <<<"$out"
  fi
}

merge_refusal_countable() { # pr pinned-sha [refresh] -> 0 when a merge refusal is not explained by pending checks or armed auto-merge
  if [ "${3:-}" = "refresh" ]; then refresh_prs 0 >/dev/null 2>&1 || return 1; fi
  local ci mg curhead; ci="$(pr_info "$1" ci)"; mg="$(pr_info "$1" mergeable)"; curhead="$(pr_info "$1" head)"
  [ -n "$curhead" ] && [ -n "$2" ] && [ "$curhead" != "$2" ] && return 0 # a moved head makes the pinned refusal permanent
  [ -n "$ci" ] || return 1          # stale/missing cache evidence stays neutral
  [ "$ci" = "pending" ] && return 1 # checks-in-progress are the intended retry case
  [ "$ci" = "fail" ] && return 0    # failed checks need a head change — an armed auto-merge can't land them
  [ "$mg" = "UNKNOWN" ] && return 1 # GitHub is still computing post-retarget mergeability
  pr_auto_merge_armed "$1" && return 1
  return 0
}

stack_merge_fail_count() { # bottom key -> register one merge refusal for this key, print the new count
  local bottom="$1" key="$2" n
  if [ "$(map_get "$bottom" stack_merge_fail_key)" = "$key" ]; then
    n=$(( $(map_num "$bottom" stack_merge_fails) + 1 ))
  else n=1; fi
  map_set "$bottom" stack_merge_fail_key "$key"
  map_set "$bottom" stack_merge_fails "$n"
  printf '%s\n' "$n"
}

stack_merge_clear_refusals() { # bottom -> clear merge-refusal backoff state after accepted progress
  local bottom="$1"
  map_del "$bottom" stack_merge_fail_key; map_del "$bottom" stack_merge_fails
  map_del "$bottom" stack_merge_commented_key
}

merge_refusal_backoff() { # bottom key label -> rc 0 still retryable, 1 after marking the chain merge_refused
  local bottom="$1" key="$2" label="$3" n body
  n="$(stack_merge_fail_count "$bottom" "$key")"
  if [ "$n" -lt "$MAX_FAILS" ]; then
    echo "  merge: $label refused ($n/$MAX_FAILS) — will retry"
    return 0
  fi
  map_set "$bottom" stack_phase merge_refused
  echo "  merge blocked: $label reached $MAX_FAILS counted refusals — manual resolution needed, then re-run 'pr-agent stack --apply'"
  if [ "$(map_get "$bottom" stack_merge_commented_key)" != "$key" ]; then
    body="Stacked merge blocked: merging \`$label\` reached $MAX_FAILS counted refusals. Automation stopped retrying to avoid spinning on a permanent protection/head-pin refusal. Resolve the refusal, then re-run \`pr-agent stack --apply\` — the resume re-pins the current head."
    gh pr comment "$bottom" --repo "$(repo)" --body "$body" >>"$LOG_FILE" 2>&1 || true
    map_set "$bottom" stack_merge_commented_key "$key"
  fi
  notify "chain #$bottom" "Merge refused ${MAX_FAILS}x — needs you"
  return 1
}

merge_commits_allowed() { # -> 0 unless merge-commit merging is confirmed disallowed; a cached negative re-probes once so a stale cache never hard-refuses
  local caps amc
  caps="$(repo_merge_caps 2>/dev/null || true)"
  amc="$(printf '%s' "$caps" | awk '{print $1}')"
  if [ "$amc" = "false" ]; then
    caps="$(repo_merge_caps refresh 2>/dev/null || true)"
    amc="$(printf '%s' "$caps" | awk '{print $1}')"
  fi
  [ "$amc" != "false" ]   # an unreadable probe stays neutral — the merge attempt itself re-probes
}

merge_park_hard() { # bottom label -> park as merge_refused on a permanent capability refusal; one deduped comment + notify; rc 1
  # Permanent refusals need no backoff counter: merge-commit capability is deterministic until the
  # repo settings change, so the chain parks on the first confirmed refusal instead of spinning.
  local bottom="$1" label="$2" body
  map_set "$bottom" stack_phase merge_refused
  echo "  merge blocked: $label — this repo doesn't allow merge-commit merges; stacked automation can't run here (squash/rebase merging breaks the cascade)"
  echo "  enable merge-commit merging or resolve the chain manually, then re-run 'pr-agent stack --apply'"
  if [ "$(map_get "$bottom" stack_merge_commented_key)" != "hard" ]; then
    body="Stacked merge blocked: this repository doesn't allow merge-commit merges, and squash/rebase merging breaks the stacked cascade. Enable merge-commit merging in the repository settings or resolve the chain manually, then re-run \`pr-agent stack --apply\`."
    gh pr comment "$bottom" --repo "$(repo)" --body "$body" >>"$LOG_FILE" 2>&1 || true
    map_set "$bottom" stack_merge_commented_key hard
  fi
  notify "chain #$bottom" "Merge impossible in this repo — needs you"
  return 1
}

merge_try_tip() { # tip sha -> rc 0 direct-merge accepted, 1 retry-later, 2 hard refusal, 3 auto-merge armed
  # auto-merge first when the repo allows it — GitHub owns the post-restack CI wait (D8);
  # a clean-status rejection (or any --auto failure) falls straight back to a direct merge attempt.
  local tip="$1" sha="$2" caps amc aam
  merge_commits_allowed || return 2
  caps="$(repo_merge_caps)" || caps=''
  amc="$(printf '%s' "$caps" | awk '{print $1}')"
  aam="$(printf '%s' "$caps" | awk '{print $2}')"
  [ "$amc" = "false" ] && return 2
  if [ "$aam" = "true" ]; then
    if gh pr merge "$tip" --repo "$(repo)" --match-head-commit "$sha" --auto --merge >/dev/null 2>&1; then
      echo "  merge: auto-merge armed — waiting for checks …"
      return 3
    fi
    caps="$(repo_merge_caps refresh 2>/dev/null || true)"   # an errored merge attempt re-probes capabilities
    amc="$(printf '%s' "$caps" | awk '{print $1}')"
    [ "$amc" = "false" ] && return 2
    echo "  merge: auto-merge unavailable — trying direct merge"
  fi
  if gh pr merge "$tip" --repo "$(repo)" --match-head-commit "$sha" --merge >/dev/null 2>&1; then
    echo "  merge: direct merge accepted"
    return 0
  fi
  caps="$(repo_merge_caps refresh 2>/dev/null || true)"     # an errored merge attempt re-probes capabilities
  amc="$(printf '%s' "$caps" | awk '{print $1}')"
  [ "$amc" = "false" ] && return 2
  return 1
}

merge_tip() { # chain-id mode(manual|watch) -> tip-style retarget + merge; rc 0 done-or-progressing, 1 halt, 2 retry-later
  # Retargeting is exactly one edit — the tip only. In-flight state is persisted BEFORE the edit so
  # a crash mid-flight still resumes from stack_members. --match-head-commit pins the reviewed sha.
  local id="$1" mode="$2" bottom="$1"
  local members='' tip tipsha origbase base phase firstentry=1
  base="$(default_base)"
  phase="$(map_get "$bottom" stack_phase)"
  case "$phase" in
    merging|verifying|merge_blocked|merge_refused)
      members="$(map_get "$bottom" stack_members)" ;;
  esac
  [ -n "$members" ] || members="$(chain_members "$id")"

  if [ "$phase" = "merging" ] || [ "$phase" = "verifying" ]; then
    firstentry=''
    tip="$(map_get "$bottom" stack_tip_pr)"
    [ -n "$tip" ] || tip="$(printf '%s' "$members" | awk '{print $NF}')"
    tipsha="$(map_get "$bottom" stack_tip_sha)"
    origbase="$(map_get "$bottom" stack_orig_tip_base)"
  else
    # first entry (or merge_refused resume): capture the live tip sha — the resume re-pins the
    # current head — but never overwrite the persisted original base: it records where the tip
    # pointed before the first retarget, and a merge_refused resume re-reads the already-retargeted
    # base, which would corrupt the unwind recipe with a self-referential edit.
    tip="$(printf '%s' "$members" | awk '{print $NF}')"
    tipsha="$(pr_info "$tip" head)"
    origbase="$(map_get "$bottom" stack_orig_tip_base)"
    [ -n "$origbase" ] || origbase="$(pr_info "$tip" base)"
    [ -n "$tipsha" ] || { echo "  merge halted: tip #$tip head unknown — cache stale"; return 1; }
  fi

  # live-state check before ANY mutation — a tip merged or closed by hand since the pre-merge
  # gate ran must surface truthfully; retargeting it would fail the edit and misreport the halt
  # as a retarget error. On first entry nothing is persisted yet either, so a closed tip simply
  # rediscovers as a broken chain on the next report.
  local mstate
  mstate="$(pr_live_state "$tip")"
  if [ "$mstate" = "MERGED" ]; then
    if [ -n "$firstentry" ]; then
      # verification reconstructs the chain from stack_members — persist before transitioning
      map_set "$bottom" stack_members "$members"
      map_set "$bottom" stack_tip_pr "$tip"
      map_set "$bottom" stack_tip_sha "$tipsha"
      map_set "$bottom" stack_orig_tip_base "$origbase"
      map_set "$bottom" stack_merge_style_used tip
    fi
    map_set "$bottom" stack_phase verifying
    map_set "$bottom" stack_verify_started_at "$(date +%s)"
    echo "  merge: #$tip merged — verifying cascade"
    return 0
  fi
  if [ "$mstate" = "CLOSED" ]; then
    echo "  merge halted: #$tip was closed without merging"
    return 1
  fi
  if [ -z "$mstate" ]; then
    [ "$mode" = "watch" ] && return 2
    echo "  merge: could not read #$tip state — re-run 'pr-agent stack --apply' to retry"
    return 2
  fi

  # the tip is confirmed OPEN — persist the in-flight topology, then perform the single retarget.
  # First entry uses the captured base; resume re-reads the live base because a failed gh pr edit
  # on the prior run leaves stack_phase=merging with the tip still on its intermediate base.
  local curb
  if [ -n "$firstentry" ]; then
    map_set "$bottom" stack_members "$members"
    map_set "$bottom" stack_tip_pr "$tip"
    map_set "$bottom" stack_tip_sha "$tipsha"
    map_set "$bottom" stack_orig_tip_base "$origbase"
    map_set "$bottom" stack_merge_style_used tip
    map_set "$bottom" stack_phase merging
    if [ "$phase" = "merge_refused" ]; then
      # the retarget preceded the refusal, so the live base no longer matches origbase — re-read
      # it like any other resume instead of trusting the captured pre-retarget value
      curb="$(pr_live_base "$tip")"
      if [ -z "$curb" ]; then
        [ "$mode" = "watch" ] && return 2
        echo "  merge: could not read #$tip base — re-run 'pr-agent stack --apply' to retry"
        return 2
      fi
    else
      curb="$origbase"
    fi
  else
    curb="$(pr_live_base "$tip")"
    if [ -z "$curb" ]; then
      [ "$mode" = "watch" ] && return 2
      echo "  merge: could not read #$tip base — re-run 'pr-agent stack --apply' to retry"
      return 2
    fi
  fi
  if [ "$curb" != "$base" ]; then
    if ! gh pr edit "$tip" --repo "$(repo)" --base "$base" >/dev/null 2>&1; then
      echo "  merge halted: could not retarget #$tip to $base"
      return 1
    fi
    echo "  merge: retargeted #$tip → $base"
  elif [ -n "$firstentry" ]; then
    echo "  merge: tip #$tip already targets $base"
  fi

  # mergeability regression after retargeting (CODEOWNERS/expanded diff) — halt with the unwind recipe
  refresh_prs 0 >/dev/null 2>&1 || true
  local tipmergeable
  tipmergeable="$(pr_info "$tip" mergeable)"
  if [ "$tipmergeable" = "CONFLICTING" ]; then
    echo "  merge halted: #$tip is CONFLICTING after retarget — CODEOWNERS or expanded-diff block"
    echo "  unwind manually with: gh pr edit $tip --repo $(repo) --base $origbase"
    return 1
  fi

  local trc=0
  if pr_auto_merge_armed "$tip" "$tipsha"; then
    echo "  merge: auto-merge already armed — waiting for checks …"
    trc=3
  else
    merge_try_tip "$tip" "$tipsha" || trc=$?
  fi
  case "$trc" in 0|3) stack_merge_clear_refusals "$bottom" ;; esac
  if [ "$trc" -eq 2 ]; then
    # permanent refusal — park instead of leaving phase=merging to re-fork every watch cycle
    merge_park_hard "$bottom" "#$tip"
    return 1
  fi
  if [ "$trc" -eq 1 ]; then
    if merge_refusal_countable "$tip" "$tipsha" refresh; then
      merge_refusal_backoff "$bottom" "tip:$tip:$tipsha" "#$tip" || return 1
    fi
    if [ "$mode" = "watch" ]; then
      return 2   # retry next cycle — never sleep-poll inside the watcher
    fi
    echo "  merge: waiting for checks / mergeability …"
  fi

  if [ "$mode" = "watch" ]; then return 2; fi

  # manual mode: bounded interactive wait for the tip to land
  local deadline=$(( $(date +%s) + 600 )) st
  while [ "$(date +%s)" -lt "$deadline" ]; do
    st="$(pr_live_state "$tip")"
    if [ "$st" = "MERGED" ]; then
      echo "  merge: #$tip merged"
      map_set "$bottom" stack_phase verifying
      map_set "$bottom" stack_verify_started_at "$(date +%s)"
      return 0
    fi
    if [ "$st" = "CLOSED" ]; then
      echo "  merge halted: #$tip was closed without merging"
      return 1
    fi
    if [ "$trc" -eq 1 ]; then
      trc=0; merge_try_tip "$tip" "$tipsha" >/dev/null 2>&1 || trc=$?
      if [ "$trc" -eq 2 ]; then
        merge_park_hard "$bottom" "#$tip"
        return 1
      fi
    fi
    sleep 5
  done
  echo "  merge: timed out waiting for #$tip — re-run 'pr-agent stack --apply' to resume"
  return 2
}

merge_sequential() { # chain-id mode(manual|watch) -> bottom-up retarget+merge driver; rc like merge_tip
  local id="$1" mode="$2" bottom="$1" base m ms cursha curb rc=0 phase
  base="$(default_base)"
  phase="$(map_get "$bottom" stack_phase)"
  local members=''
  case "$phase" in
    merging|verifying|merge_blocked|merge_refused)
      members="$(map_get "$bottom" stack_members)" ;;
  esac
  [ -n "$members" ] || members="$(chain_members "$id")"
  map_set "$bottom" stack_members "$members"
  map_set "$bottom" stack_merge_style_used sequential
  map_set "$bottom" stack_phase merging   # persist before the first retarget/merge attempt — watch rc-2 resumes in-flight
  for m in $members; do
    ms="$(pr_live_state "$m")"
    [ "$ms" = "MERGED" ] && continue
    if [ -z "$ms" ]; then
      [ "$mode" = "watch" ] && return 2
      echo "  merge: could not read #$m state — re-run 'pr-agent stack --apply' to retry"
      return 2
    fi
    if [ "$ms" != "OPEN" ]; then
      echo "  merge halted: member #$m is $ms — chain diverged"
      return 1
    fi
    cursha="$(pr_info "$m" head)"
    [ -n "$cursha" ] || { echo "  merge halted: member #$m head unknown — cache stale"; return 1; }
    curb="$(pr_live_base "$m")"
    [ -n "$curb" ] || curb="$(pr_info "$m" base)"
    if [ -z "$curb" ]; then
      [ "$mode" = "watch" ] && return 2
      echo "  merge: could not read #$m base — re-run 'pr-agent stack --apply' to retry"
      return 2
    fi
    if [ "$curb" != "$base" ]; then
      if ! gh pr edit "$m" --repo "$(repo)" --base "$base" >/dev/null 2>&1; then
        echo "  merge halted: could not retarget #$m to $base"
        return 1
      fi
      echo "  merge: retargeted #$m → $base"
    fi
    rc=0
    if pr_auto_merge_armed "$m" "$cursha"; then
      echo "  merge: #$m auto-merge already armed — waiting for checks …"
      rc=3
    else
      merge_try_tip "$m" "$cursha" || rc=$?
    fi
    case "$rc" in 0|3) stack_merge_clear_refusals "$bottom" ;; esac
    if [ "$rc" -eq 2 ]; then
      merge_park_hard "$bottom" "#$m"
      return 1
    fi
    if [ "$rc" -eq 1 ]; then
      if merge_refusal_countable "$m" "$cursha" refresh; then
        merge_refusal_backoff "$bottom" "seq:$m:$cursha" "#$m" || return 1
      fi
      [ "$mode" = "watch" ] && return 2
      echo "  merge: waiting for #$m …"
    fi
    if [ "$mode" = "watch" ]; then return 2; fi
    local deadline=$(( $(date +%s) + 600 )) st
    while [ "$(date +%s)" -lt "$deadline" ]; do
      st="$(pr_live_state "$m")"
      [ "$st" = "MERGED" ] && break
      if [ "$st" = "CLOSED" ]; then
        echo "  merge halted: #$m closed without merging"
        return 1
      fi
      if [ "$rc" -eq 1 ]; then
        rc=0; merge_try_tip "$m" "$cursha" >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 2 ]; then
          merge_park_hard "$bottom" "#$m"
          return 1
        fi
      fi
      sleep 5
    done
    st="$(pr_live_state "$m")"
    if [ "$st" != "MERGED" ]; then
      if [ -z "$st" ]; then
        echo "  merge: timed out reading #$m state — re-run 'pr-agent stack --apply' to resume"
      else
        echo "  merge: timed out on #$m — if the repo requires up-to-date branches, sequential style can't proceed"
      fi
      return 2
    fi
    echo "  merge: #$m merged"
  done
  map_set "$bottom" stack_phase verifying
  map_set "$bottom" stack_verify_started_at "$(date +%s)"
  return 0
}

merge_verify_cascade() { # chain-id mode -> verify persisted members reached MERGED; rc 0 all merged, 1 strays (merge_blocked), 2 still waiting/indeterminate
  local id="$1" mode="$2" bottom="$1" phase members='' m st allm=1 strays='' unknown='' started now elapsed
  phase="$(map_get "$bottom" stack_phase)"
  case "$phase" in
    merging|verifying|merge_blocked|merge_refused)
      members="$(map_get "$bottom" stack_members)" ;;
  esac
  [ -n "$members" ] || members="$(chain_members "$id")"
  started="$(map_num "$bottom" stack_verify_started_at)"
  now="$(date +%s)"; elapsed=$(( now - started ))
  local deadline=120
  while :; do
    allm=1; strays=''; unknown=''
    for m in $members; do
      st="$(pr_live_state "$m")"
      if [ -z "$st" ]; then
        allm=0; unknown+="$m "
      elif [ "$st" != "MERGED" ]; then
        allm=0; strays+="$m "
      fi
    done
    [ "$allm" -eq 1 ] && break
    [ "$mode" = "watch" ] && break          # one check per cycle — never sleep in the watcher
    [ "$elapsed" -ge "$deadline" ] && break
    sleep 5
    now="$(date +%s)"; elapsed=$(( now - started ))
  done
  if [ "$allm" -eq 1 ]; then
    map_set "$bottom" stack_phase merged
    map_set "$bottom" stack_merged_at "$(date +%s)"
    map_del "$bottom" stack_verify_started_at
    stack_merge_clear_refusals "$bottom"
    local nmem=0 m2
    for m2 in $members; do nmem=$(( nmem + 1 )); done
    echo "  cascade: all $nmem members merged into $(default_base)"
    echo "  chain #$bottom complete — all $nmem members merged into $(default_base)"
    notify "chain #$bottom" "All $nmem members merged into $(default_base)"
    return 0
  fi
  if [ -z "$strays" ]; then
    # every non-MERGED member was a gh read failure, not a confirmed open stray — never record
    # merge_blocked or post a containment warning on an outage
    [ "$mode" = "watch" ] && return 2
    echo "  cascade verification inconclusive: could not read state for member(s): ${unknown% } — re-run 'pr-agent stack --apply' to retry"
    return 2
  fi
  # still open at the bound — surface loudly with the diagnosis; never auto-close or force
  if [ "$mode" = "watch" ] && [ "$elapsed" -lt "$deadline" ]; then
    return 2   # within the watch cascade window — check again next cycle
  fi
  echo "  cascade incomplete: member(s) still open: $strays"
  echo "  diagnosis: head not contained in $(default_base) — the cascade is GitHub-internal; these members need a manual merge or close decision"
  map_set "$bottom" stack_phase merge_blocked
  map_set "$bottom" stack_strays "$strays"
  if [ "$(map_get "$bottom" stack_commented_key)" != "$(map_get "$bottom" stack_key)" ]; then
    gh pr comment "$bottom" --repo "$(repo)" \
      --body "Stacked merge incomplete: member(s) $strays are still open after the merge landed. Their heads may not be contained in the destination — each needs a manual merge or close decision. Re-run \`pr-agent stack --apply\` after resolving." \
      >>"$LOG_FILE" 2>&1 || true
    map_set "$bottom" stack_commented_key "$(map_get "$bottom" stack_key)"
  fi
  notify "chain #$bottom" "Merge blocked — needs you"
  return 1
}

stack_merge_run_locked() { # chain-id mode(manual|watch) -> orchestration: restack (if needed) → pre-merge gate → style dispatch → verification
  # rc 0 complete-or-progressing, 1 halted, 2 retry-later/deferred. Resumes from stack_phase rather
  # than restarting: restacked skips restack, merging/verifying skip straight to the merge legs.
  # Caller must hold the chain executor lock (stack_merge_run is that locking boundary).
  local id="$1" mode="$2" bottom="$1" phase rrc=0 mrc=0
  phase="$(map_get "$bottom" stack_phase)"

  if [ "$phase" = "merged" ]; then
    echo "chain #$bottom — already merged"
    return 0
  fi
  if [ "$phase" = "merge_blocked" ]; then
    # resume verification: the strays may have been resolved manually — otherwise the cascade
    # check re-halts (the dedup key keeps it to one comment per chain state)
    echo "  chain #$bottom — re-verifying blocked cascade"
    local vrc=0
    merge_verify_cascade "$bottom" "$mode" || vrc=$?
    return "$vrc"
  fi
  if [ "$phase" = "merge_refused" ]; then
    # A parked chain can be completed externally before the resume: recognize a merged tip
    # before any restack/gate work, then let the normal cascade decide whether the chain is done.
    local parked_members parked_tip parked_state parked_vrc=0
    parked_members="$(map_get "$bottom" stack_members)"
    [ -n "$parked_members" ] || parked_members="$(chain_members "$bottom")"
    parked_tip="$(map_get "$bottom" stack_tip_pr)"
    [ -n "$parked_tip" ] || parked_tip="$(printf '%s' "$parked_members" | awk '{print $NF}')"
    parked_state="$(pr_live_state "$parked_tip")"
    if [ "$parked_state" = "MERGED" ]; then
      map_set "$bottom" stack_members "$parked_members"
      map_set "$bottom" stack_tip_pr "$parked_tip"
      map_set "$bottom" stack_phase verifying
      map_set "$bottom" stack_verify_started_at "$(date +%s)"
      echo "  merge: #$parked_tip merged — verifying cascade"
      merge_verify_cascade "$bottom" "$mode" || parked_vrc=$?
      return "$parked_vrc"
    fi
  fi

  # step 1: restack unless already converged for the current key or mid-flight
  case "$phase" in
    merging|verifying) ;;
    *)
      if [ "$phase" != "restacked" ] || [ "$(map_get "$bottom" stack_restacked_key)" != "$(stack_key "$bottom")" ]; then
        rrc=0
        restack_run "$bottom" || rrc=$?
        if [ "$rrc" -ne 0 ]; then return "$rrc"; fi
        # merge_refused is the parked terminal state, not a pre-restack progress marker: a
        # successful re-restack must not erase it or unfreeze the persisted chain topology.
        if [ "$phase" = "merge_refused" ] && [ "$(map_get "$bottom" stack_phase)" = "restacked" ]; then
          map_set "$bottom" stack_phase merge_refused
        fi
      fi ;;
  esac

  # step 2: pre-merge verification — before any merge action, never before the restack itself.
  # Frozen phases resume through their own completion path: merge_blocked verifies above,
  # merge_refused can finish through a merged tip or its recorded merge leg without re-gating.
  case "$(map_get "$bottom" stack_phase)" in
    merging|verifying) ;;
    merge_refused)
      # The member gate is meaningless after a park — a manually completed member legitimately
      # reports non-OPEN — but a still-disabled merge capability must stop before any retarget.
      if ! merge_commits_allowed; then
        merge_park_hard "$bottom" "chain #$bottom"
        return 1
      fi ;;
    *)
      # a just-finished restack may have rewritten the remote heads — the merge pin must come
      # from a post-restack cache in watch mode too, not only in manual runs
      refresh_prs 0 >/dev/null 2>&1 || true
      local gate m gv bad=''
      gate="$(chain_gate "$bottom" pre-merge)"
      for m in $(chain_members "$bottom"); do
        gv="$(chain_gate_verdict "$gate" "$m")"
        case "$gv" in ok*) ;; *) bad+="#$m $gv " ;; esac
      done
      if [ -n "$bad" ]; then
        if printf '%s' "$bad" | grep -q 'no approval\|changes requested'; then
          echo "  merge halted: approval dismissed during restack — re-approve and re-run ($bad)"
        else
          echo "  merge halted: pre-merge gate regression — $bad"
        fi
        return 1
      fi
      local crc=0
      chain_containment "$bottom" >/dev/null 2>&1 || crc=$?
      if [ "$crc" -ne 0 ]; then
        echo "  merge halted: containment no longer holds — concurrent push?"
        return 1
      fi
      if ! merge_commits_allowed; then
        # permanent refusal surfaces before any mutation — persist the topology so the park freezes
        # the chain out of rediscovery instead of re-forking this same halt every watch cycle. The
        # style freezes alongside it: without this key a sequential chain's resume would dispatch
        # on an unset stack_merge_style_used and silently merge tip-style. An existing key is
        # authoritative — re-parks while merges remain disabled must not overwrite it.
        map_set "$bottom" stack_members "$(chain_members "$bottom")"
        local parked_style
        parked_style="$(map_get "$bottom" stack_merge_style_used)"
        [ -n "$parked_style" ] || map_set "$bottom" stack_merge_style_used "$STACK_STYLE"
        merge_park_hard "$bottom" "chain #$bottom"
        return 1
      fi ;;
  esac

  # step 3: style dispatch → verification
  case "$(map_get "$bottom" stack_phase)" in
    verifying)
      merge_verify_cascade "$bottom" "$mode" || mrc=$?
      ;;
    merging|merge_refused)
      if [ "$(map_get "$bottom" stack_merge_style_used)" = "sequential" ]; then
        merge_sequential "$bottom" "$mode" || mrc=$?
      else
        merge_tip "$bottom" "$mode" || mrc=$?
      fi
      [ "$mrc" -eq 0 ] && { merge_verify_cascade "$bottom" "$mode" || mrc=$?; }
      ;;
    *)
      if [ "$STACK_STYLE" = "sequential" ]; then
        merge_sequential "$bottom" "$mode" || mrc=$?
      else
        merge_tip "$bottom" "$mode" || mrc=$?
      fi
      [ "$mrc" -eq 0 ] && { merge_verify_cascade "$bottom" "$mode" || mrc=$?; }
      ;;
  esac
  return "$mrc"
}

stack_merge_run() { # chain-id mode(manual|watch) -> hold the chain executor lock across the whole orchestration, then release it when this process owns it
  # The lock is the mutual-exclusion boundary for every mutation phase, not just the rewrite leg:
  # merging/verifying resumes must defer when a manual apply or watch child is already executing.
  # Prelocked watch children inherit the parent-acquired lock and leave release to their EXIT trap.
  local id="$1" mode="$2" bottom="$1" rc=0 owner=''
  if [ "${PRAGENT_STACK_PRELOCKED:-}" != "1" ]; then
    owner=1
    trap restack_trap_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ "${RST_STACK_LOCK:-}" != "stack-$bottom" ] || [ ! -d "$STATE_DIR/locks/stack-$bottom" ]; then
      if ! run_lock_acquire "stack-$bottom"; then
        echo "  stack deferred: another stack executor is in flight for chain #$bottom"
        return 2
      fi
      RST_STACK_LOCK="stack-$bottom"
    fi
  fi

  stack_merge_run_locked "$id" "$mode" || rc=$?

  if [ -n "$owner" ]; then
    run_lock_release "stack-$bottom"
    [ "${RST_STACK_LOCK:-}" = "stack-$bottom" ] && RST_STACK_LOCK=''
  fi
  return "$rc"
}

