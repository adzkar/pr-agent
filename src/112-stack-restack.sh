# --- stack restack engine ---------------------------------------------------------
RST_REWROTE='' RST_HINT=''   # 1 once restack_run_locked pushed a rewrite; retry advice override for restack-only runs, whose user may not want --apply's merge
RST_WT='' RST_LOCKS=() RST_STACK_LOCK=''   # live scratch worktree + owned member/chain lock records — globals because EXIT traps can't see locals

restack_release_locks() { # -> release every lock recorded in RST_LOCKS, then clear the record (idempotent; never touches unrecorded locks)
  local m
  if [ "${#RST_LOCKS[@]}" -gt 0 ]; then
    for m in "${RST_LOCKS[@]}"; do run_lock_release "$m"; done
  fi
  RST_LOCKS=()
}

restack_trap_cleanup() { # EXIT trap for stack executors/restack_run/stack_fork_child — remove the scratch worktree and release locks still recorded as ours
  trap '' INT TERM 2>/dev/null || true   # cleanup runs to completion — a second signal can't re-enter or strand locks
  restack_cleanup "$RST_WT"
  restack_release_locks
  if [ -n "$RST_STACK_LOCK" ]; then
    run_lock_release "$RST_STACK_LOCK"
    RST_STACK_LOCK=''
  fi
  return 0
}

restack_worktree() { # bottom -> create a per-run detached scratch worktree beside the repo, print its path (caller owns removal)
  local rd parent base wt
  rd="$(repo_dir)"
  [ -n "$rd" ] || return 1
  parent="$(dirname "$rd")"; base="$(basename "$rd")"
  wt="$(mktemp -d "$parent/${base}-restack-$1.XXXXXX" 2>/dev/null)" || return 1
  if ! GIT_TERMINAL_PROMPT=0 git -C "$rd" worktree add --detach "$wt" >/dev/null 2>&1; then
    rm -rf "$wt" 2>/dev/null || true
    return 1
  fi
  printf '%s\n' "$wt"
}

restack_cleanup() { # wt -> abort any in-progress rebase/merge and remove the scratch worktree
  if [ -n "${1:-}" ] && [ -d "$1" ]; then
    git -C "$1" rebase --abort >/dev/null 2>&1 || true
    git -C "$1" merge --abort >/dev/null 2>&1 || true
    git -C "$(repo_dir)" worktree remove --force "$1" >/dev/null 2>&1 || rm -rf "$1" 2>/dev/null || true
  fi
  if [ -n "${1:-}" ] && [ "${RST_WT:-}" = "$1" ] && [ ! -d "$1" ]; then RST_WT=''; fi
  return 0
}

restack_plan() { # chain-id -> plan rows: branch \x1f orig-sha \x1f parent-orig-sha \x1f cutoff-sha \x1f d0 ; rc 0 ok / 2 stale cache / 1 error
  # Capture is from freshly fetched origin refs, never the cache; a mismatch against the cached
  # .head means a concurrent push raced us — abort cleanly as stale so the next run re-reads.
  local id="$1" rd base us=$'\x1f' m i rc
  rd="$(repo_dir)"
  [ -n "$rd" ] && git -C "$rd" rev-parse --git-dir >/dev/null 2>&1 || return 1
  base="$(default_base)"
  local members; members="$(chain_members "$id")"
  [ -n "$members" ] || return 1
  local -a ms bs hs os
  local num br bs2 hd ci n=0
  while IFS="$us" read -r num br bs2 hd ci; do
    [ -n "$num" ] || continue
    n=$(( n + 1 )); ms[$n]="$num"; bs[$n]="$br"; hs[$n]="$hd"
  done < <(chain_member_rows $members)
  local -a refs=("$base")
  for m in "${bs[@]}"; do refs+=("$m"); done
  GIT_TERMINAL_PROMPT=0 git -C "$rd" fetch -q origin "${refs[@]}" 2>/dev/null || true
  local d0
  d0="$(git -C "$rd" rev-parse --verify -q "origin/$base" 2>/dev/null || true)"
  [ -n "$d0" ] || return 1
  git -C "$rd" cat-file -e "$d0" 2>/dev/null || return 1
  for i in $(seq 1 "$n"); do
    os[$i]="$(git -C "$rd" rev-parse --verify -q "origin/${bs[$i]}" 2>/dev/null || true)"
    [ -n "${os[$i]}" ] || return 2
    [ "${os[$i]}" = "${hs[$i]}" ] || return 2    # stale cache / concurrent push
    git -C "$rd" cat-file -e "${os[$i]}" 2>/dev/null || return 2
  done
  local parent co
  for i in $(seq 1 "$n"); do
    if [ "$i" -eq 1 ]; then
      parent=''
      co="$(git -C "$rd" merge-base "$d0" "${os[1]}" 2>/dev/null || true)"
      [ -n "$co" ] || return 1
    else
      parent="${os[$(( i - 1 ))]}"
      co="$parent"
    fi
    printf '%s%s%s%s%s%s%s%s%s\n' "${bs[$i]}" "$us" "${os[$i]}" "$us" "$parent" "$us" "$co" "$us" "$d0"
  done
  return 0
}

restack_merge_member() { # wt branch os onto -> merge onto into os in a detached scratch, print the result sha; rc 0 clean / 3 conflict / 1 hard error
  local wt="$1" br="$2" os="$3" onto="$4" rc=0 res
  git -C "$wt" checkout -q --detach "$os" >/dev/null 2>&1 || return 1
  GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 git -C "$wt" merge --no-ff --no-edit "$onto" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -f "$(git -C "$wt" rev-parse --git-path MERGE_HEAD 2>/dev/null)" ]; then
      printf '%s\n' "$br" >"$wt/.restack-conflict" 2>/dev/null || true
      git -C "$wt" merge --abort >/dev/null 2>&1 || true
      return 3
    fi
    git -C "$wt" merge --abort >/dev/null 2>&1 || true
    return 1
  fi
  res="$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
  [ -n "$res" ] || return 1
  printf '%s\n' "$res"
}

restack_rebase_chain() { # wt plan-rows -> result rows: branch \x1f orig \x1f result \x1f skipped|replayed|merged \x1f count ; rc 0 clean / 3 conflict / 1 hard error
  # Merge-carrying members are never flattened: when their replay range contains a merge commit,
  # keep the member intact and merge the rewritten parent into it instead of rebasing that member.
  local wt="$1" plan="$2" us=$'\x1f'
  local br os ps co d0 onto cutoff res mode count rc merges prevres='' prevorig=''
  while IFS="$us" read -r br os ps co d0; do
    [ -n "$br" ] || continue
    if [ -z "$prevres" ]; then onto="$d0"; cutoff="$co"
    else onto="$prevres"; cutoff="$prevorig"; fi
    if git -C "$wt" merge-base --is-ancestor "$onto" "$os" 2>/dev/null; then
      res="$os"; mode=skipped; count=0
    else
      count="$(git -C "$wt" rev-list --count "$cutoff..$os" 2>/dev/null || echo 0)"
      merges="$(git -C "$wt" rev-list --merges --count "$cutoff..$os" 2>/dev/null || echo 0)"
      if [ "$merges" -gt 0 ]; then
        count=1
        rc=0
        res="$(restack_merge_member "$wt" "$br" "$os" "$onto")" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        mode=merged
      else
        rc=0
        GIT_TERMINAL_PROMPT=0 git -C "$wt" rebase --onto "$onto" "$cutoff" "$os" >/dev/null 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then
          # plumbing state, never exit-code or message text: rebase state present -> genuine conflict
          if [ -d "$(git -C "$wt" rev-parse --git-path rebase-merge 2>/dev/null)" ] \
          || [ -d "$(git -C "$wt" rev-parse --git-path rebase-apply 2>/dev/null)" ]; then
            printf '%s\n' "$br" >"$wt/.restack-conflict" 2>/dev/null || true
            git -C "$wt" rebase --abort >/dev/null 2>&1 || true
            return 3
          fi
          git -C "$wt" rebase --abort >/dev/null 2>&1 || true
          return 1
        fi
        res="$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
        [ -n "$res" ] || return 1
        mode=replayed
      fi
    fi
    printf '%s%s%s%s%s%s%s%s%s\n' "$br" "$us" "$os" "$us" "$res" "$us" "$mode" "$us" "$count"
    prevres="$res"; prevorig="$os"
  done < <(printf '%s\n' "$plan")
  return 0
}

restack_merge_chain() { # wt plan-rows -> merge-mode result rows like the rebase leg; rc 0 clean / 3 conflict / 1 hard error
  local wt="$1" plan="$2" us=$'\x1f'
  local br os ps co d0 onto res mode count rc prevres=''
  while IFS="$us" read -r br os ps co d0; do
    [ -n "$br" ] || continue
    if [ -z "$prevres" ]; then onto="$d0"; else onto="$prevres"; fi
    if git -C "$wt" merge-base --is-ancestor "$onto" "$os" 2>/dev/null; then
      res="$os"; mode=skipped; count=0
    else
      count=1
      rc=0
      res="$(restack_merge_member "$wt" "$br" "$os" "$onto")" || rc=$?
      [ "$rc" -eq 0 ] || return "$rc"
      mode=merged
    fi
    printf '%s%s%s%s%s%s%s%s%s\n' "$br" "$us" "$os" "$us" "$res" "$us" "$mode" "$us" "$count"
    prevres="$res"
  done < <(printf '%s\n' "$plan")
  return 0
}

restack_push() { # wt mode(rebase|merge) result-rows -> single atomic push of the changed branches; rc 0 ok (incl. nothing to do) / 1 push failed
  # Rebase-led cascades pin every changed branch with --force-with-lease=<branch>:<orig-sha> —
  # rebased members because they are rewritten, merge-preserved members because the same lease is
  # still the correct stale-remote guard. Merge leg is plain atomic — fast-forward by construction
  # since each merge commit's first parent is the old tip.
  local wt="$1" mode="$2" rows="$3" us=$'\x1f'
  local br os res st co count
  local -a leases specs
  local changed=0
  while IFS="$us" read -r br os res st count; do
    [ -n "$br" ] || continue
    [ "$res" = "$os" ] && continue
    changed=$(( changed + 1 ))
    specs+=("$res:refs/heads/$br")
    if [ "$mode" = "rebase" ]; then leases+=("--force-with-lease=$br:$os"); fi
  done < <(printf '%s\n' "$rows")
  [ "$changed" -gt 0 ] || return 0
  if [ "$mode" = "rebase" ]; then
    GIT_TERMINAL_PROMPT=0 git -C "$wt" push --atomic "${leases[@]}" origin "${specs[@]}" >/dev/null 2>&1
  else
    GIT_TERMINAL_PROMPT=0 git -C "$wt" push --atomic origin "${specs[@]}" >/dev/null 2>&1
  fi
}

restack_repair_worktrees() { # rd result-rows -> repair report lines on stdout; sets global RST_REPAIR_BLOCKED=1 when any worktree is skipped
  # After the atomic push, member worktrees that are clean AND still exactly at the pre-restack sha
  # fast-forward to the rewritten ref. Dirty trees, unpushed local commits, and the user's main
  # checkout are left byte-untouched and flagged — never discard work, never reset the main checkout.
  local rd="$1" rows="$2" us=$'\x1f' br os res st count wt rdreal wtreal
  RST_REPAIR_BLOCKED=0
  rdreal="$(cd "$rd" 2>/dev/null && pwd -P)"
  while IFS="$us" read -r br os res st count; do
    [ -n "$br" ] || continue
    [ "$res" = "$os" ] && continue
    while IFS= read -r wt; do
      [ -n "$wt" ] || continue
      wtreal="$(cd "$wt" 2>/dev/null && pwd -P)"
      if [ "$wt" = "$rd" ] || { [ -n "$rdreal" ] && [ "$wtreal" = "$rdreal" ]; }; then
        echo "  repair skipped: main checkout holds $br — left untouched"
        RST_REPAIR_BLOCKED=1
        continue
      fi
      if [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] \
      && [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$os" ]; then
        GIT_TERMINAL_PROMPT=0 git -C "$wt" fetch -q origin "$br" >/dev/null 2>&1 || true
        if git -C "$wt" reset --hard "origin/$br" >/dev/null 2>&1; then
          echo "  repaired worktree: $(basename "$wt")"
        else
          echo "  repair skipped: $(basename "$wt") reset failed — left untouched"
          RST_REPAIR_BLOCKED=1
        fi
      else
        echo "  repair skipped: $(basename "$wt") is dirty or has local commits — left untouched"
        RST_REPAIR_BLOCKED=1
      fi
    done < <(worktree_holding "$rd" "$br")
  done < <(printf '%s\n' "$rows")
  return 0
}

restack_fail_count() { # bottom key -> register one failure for this key, print the new count
  local bottom="$1" key="$2" n
  if [ "$(map_get "$bottom" stack_fail_key)" = "$key" ]; then
    n=$(( $(map_num "$bottom" stack_fails) + 1 ))
  else n=1; fi
  map_set "$bottom" stack_fail_key "$key"
  map_set "$bottom" stack_fails "$n"
  printf '%s\n' "$n"
}

restack_run() { # chain-id -> acquire ordered member locks, run restack_run_locked, release them (the chain executor lock outlives the rewrite leg)
  # rc 0 restacked (or already current); 2 deferred (locks held / agents live / stale — retry next
  # time, not a failure); 1 hard failure (counted toward backoff); 3 merge-conflict halt (blocked).
  local id="$1" bottom="$1" members m rc=0 sorted held_members=''
  members="$(chain_members "$id")"
  [ -n "$members" ] || { echo "  restack: no such chain" >&2; return 1; }
  if [ "${PRAGENT_STACK_PRELOCKED:-}" = "1" ]; then
    held_members="${PRAGENT_STACK_MEMBERS:-}"   # empty fails closed through the membership comparison below
  fi

  # defer on live agents or foreign-held member locks — never interrupt a review round mid-flight
  # (D6). In a prelocked child the parent-acquired member list is authoritative: those locks are
  # ours, while a drifted-in member with a held lock still defers.
  for m in $members; do
    if [ -f "$STATE_DIR/running/$m" ]; then
      echo "  restack deferred: PR #$m has an agent running"
      return 2
    fi
    if [ -d "$STATE_DIR/locks/$m" ]; then
      case " $held_members " in
        *" $m "*) ;;   # ours — synchronously acquired by the watch parent before fork
        *)
          if run_lock_live "$m"; then
            echo "  restack deferred: PR #$m is busy"
            return 2
          fi ;;
      esac
    fi
  done

  # bash does not run EXIT traps on fatal-signal deaths — convert INT/TERM to ordinary exits so
  # restack_trap_cleanup can drop the scratch worktree and every lock recorded as ours.
  trap restack_trap_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # acquire member locks in ascending PR order, rolling back partial acquisitions on contention.
  # Prelocked children inherit the parent's synchronous acquisition: nothing to mkdir, and the
  # caller's exact member list is the release record so a mid-scan membership drift can't leak a
  # departed member's lock. The chain lock lives in RST_STACK_LOCK across the merge legs.
  sorted="$(printf '%s\n' $members | sort -n | tr '\n' ' ')"
  if [ "${PRAGENT_STACK_PRELOCKED:-}" = "1" ]; then
    RST_STACK_LOCK="stack-$bottom"
    if [ "$held_members" != "$members" ]; then
      echo "  restack deferred: chain membership changed while locked — re-run"
      return 2
    fi
    RST_LOCKS=()
    local pm
    for pm in $held_members; do RST_LOCKS+=("$pm"); done
  else
    RST_LOCKS=()
    if [ "${RST_STACK_LOCK:-}" != "stack-$bottom" ]; then
      if ! run_lock_acquire "stack-$bottom"; then
        echo "  restack deferred: another stack executor is in flight"
        return 2
      fi
      RST_STACK_LOCK="stack-$bottom"
    fi
    local contention='' busy=''
    for m in $sorted; do
      if run_lock_acquire "$m"; then RST_LOCKS+=("$m")
      else contention=1; busy="$m"; break; fi
    done
    if [ -n "$contention" ]; then
      restack_release_locks
      echo "  restack deferred: PR #$busy is busy"
      return 2
    fi
  fi

  restack_run_locked "$id" || rc=$?

  restack_release_locks

  # failure bookkeeping: deferrals are neutral; hard failures count per key toward the blocked key
  if [ "$rc" -eq 1 ]; then
    local key n
    key="$(stack_key "$id")"
    n="$(restack_fail_count "$bottom" "$key")"
    if [ "$n" -ge "$MAX_FAILS" ]; then
      map_set "$bottom" stack_blocked_key "$key"
      map_set "$bottom" stack_phase blocked
      echo "  restack blocked after $MAX_FAILS failures — manual resolution needed, then ${RST_HINT:-re-run 'pr-agent stack --apply'}"
      notify "stack #$bottom" "Restack failed $MAX_FAILS times — needs you"
    fi
  fi
  return "$rc"
}

restack_run_locked() { # chain-id -> capture → rebase → merge fallback → atomic push → repair → state (member locks held)
  local id="$1" us=$'\x1f' bottom="$1" key members rd base wt plan rows rrc=0 mode pushrc=0
  RST_REWROTE=''
  members="$(chain_members "$id")"
  rd="$(repo_dir)"; base="$(default_base)"
  key="$(stack_key "$id")"
  map_set "$bottom" stack_key "$key"   # last attempted key — recorded before any leg can fail

  # idempotency: containment + current bottom means there is nothing to do (re-approval convergence)
  local crc=0 cdetail
  cdetail="$(chain_containment "$id")" || crc=$?
  if [ "$crc" -eq 0 ]; then
    map_set "$bottom" stack_restacked_key "$key"
    map_set "$bottom" stack_key "$key"
    map_set "$bottom" stack_phase restacked
    echo "  restack: chain is already current — nothing to rewrite"
    return 0
  fi

  local crcap=0
  plan="$(restack_plan "$id")" || crcap=$?
  if [ "$crcap" -eq 2 ]; then
    echo "  restack deferred: stale cache or concurrent push — re-run"
    return 2
  elif [ "$crcap" -ne 0 ]; then
    echo "  restack failed: could not capture chain refs"
    return 1
  fi

  wt="$(restack_worktree "$bottom" || true)"
  if [ -z "$wt" ]; then
    echo "  restack failed: could not create scratch worktree"
    return 1
  fi
  RST_WT="$wt"   # publish to the EXIT trap only after the stdout capture completes in this shell

  # committer identity is probed upfront: a missing identity fails mid-rebase with rebase state
  # left behind, which the plumbing check would misread as a conflict — fail fast instead.
  if ! GIT_TERMINAL_PROMPT=0 git -C "$wt" var GIT_COMMITTER_IDENT >/dev/null 2>&1; then
    restack_cleanup "$wt"
    echo "  restack failed: no committer identity — set user.name/user.email"
    log "stack #$bottom: restack aborted — committer identity unknown"
    return 1
  fi

  local d0short
  d0short="$(printf '%s\n' "$plan" | awk -v us="$us" 'NR==1{ split($0,f,us); print substr(f[5],1,8) }')"
  echo "  restack: restacking onto origin/$base (D0=$d0short)"

  local usemerge=''
  if [ "$(map_get "$bottom" stack_rebase_failed_key)" = "$key" ]; then
    usemerge=1   # same key already conflicted in the rebase leg — go straight to merge mode
  fi
  if [ -z "$usemerge" ]; then
    rows="$(restack_rebase_chain "$wt" "$plan")" || rrc=$?
    mode=rebase
    if [ "$rrc" -eq 3 ]; then
      map_set "$bottom" stack_rebase_failed_key "$key"
      echo "  rebase leg conflicted — restarting the cascade in merge mode"
      rows=''; rrc=0
      rows="$(restack_merge_chain "$wt" "$plan")" || rrc=$?
      mode=merge
    fi
  else
    echo "  rebase previously conflicted for this chain state — using merge mode"
    rows="$(restack_merge_chain "$wt" "$plan")" || rrc=$?
    mode=merge
  fi

  if [ "$rrc" -eq 3 ]; then
    # merge-mode conflict: hard halt. Nothing pushed — remote untouched. Block the key, notify, comment.
    local cb; cb="$(cat "$wt/.restack-conflict" 2>/dev/null || true)"
    restack_cleanup "$wt"
    map_set "$bottom" stack_key "$key"
    map_set "$bottom" stack_blocked_key "$key"
    map_set "$bottom" stack_phase blocked
    echo "  restack halted: merge conflict — manual resolution needed"
    if [ "$(map_get "$bottom" stack_commented_key)" != "$key" ]; then
      local body retry='re-run `pr-agent stack --apply` — containment will verify the repair'
      [ -z "$RST_HINT" ] || retry="$RST_HINT"
      body="Restack halted: rebasing and merging both hit a real conflict in this chain (member branch \`$cb\`). Resolve manually:
1. \`git fetch origin\` and check out the conflicting member branch
2. rebase it onto its parent (or \`origin/$base\` for the bottom), resolving conflicts, then force-push
3. rebase each child branch onto its rewritten parent, bottom-up
4. $retry"
      gh pr comment "$bottom" --repo "$(repo)" --body "$body" >>"$LOG_FILE" 2>&1 || true
      map_set "$bottom" stack_commented_key "$key"
    fi
    notify "stack #$bottom" "Restack halted on a merge conflict — manual resolution needed"
    return 3
  fi
  if [ "$rrc" -ne 0 ]; then
    restack_cleanup "$wt"
    echo "  restack failed: cascade error (see log)"
    log "stack #$bottom: restack cascade hard error"
    return 1
  fi

  restack_push "$wt" "$mode" "$rows" || pushrc=$?
  if [ "$pushrc" -ne 0 ]; then
    restack_cleanup "$wt"
    echo "  restack failed: atomic push rejected — nothing was pushed"
    log "stack #$bottom: atomic push rejected"
    return 1
  fi

  # report per-member outcome, then repair member worktrees
  local br os res st count bw=0 npushed=0 pos=0 num line nmerged=0
  while IFS="$us" read -r br os res st count; do
    [ -n "$br" ] && [ "${#br}" -gt "$bw" ] && bw=${#br}
  done < <(printf '%s\n' "$rows")
  for num in $members; do
    pos=$(( pos + 1 ))
    line="$(printf '%s\n' "$rows" | awk -v us="$us" -v p="$pos" 'NR==p{print; exit}')"
    br="$(printf '%s' "$line" | awk -v us="$us" '{ split($0,f,us); print f[1] }')"
    st="$(printf '%s' "$line" | awk -v us="$us" '{ split($0,f,us); print f[4] }')"
    count="$(printf '%s' "$line" | awk -v us="$us" '{ split($0,f,us); print f[5] }')"
    case "$st" in
      skipped)  printf '    #%-*s %-*s %s\n' 2 "$num" "$bw" "$br" "already contained" ;;
      replayed) printf '    #%-*s %-*s %s\n' 2 "$num" "$bw" "$br" "replayed $count commits" ;;
      merged)
        if [ "$mode" = "rebase" ]; then
          printf '    #%-*s %-*s %s\n' 2 "$num" "$bw" "$br" "merged to preserve merge commits"
        else
          printf '    #%-*s %-*s %s\n' 2 "$num" "$bw" "$br" "merged (merge-cascade fallback)"
        fi ;;
    esac
  done
  while IFS="$us" read -r br os res st count; do
    [ -n "$br" ] && [ "$res" != "$os" ] && npushed=$(( npushed + 1 ))
    [ "$st" = "merged" ] && nmerged=$(( nmerged + 1 ))
  done < <(printf '%s\n' "$rows")
  [ "$npushed" -eq 0 ] || RST_REWROTE=1
  if [ "$mode" = "rebase" ]; then
    if [ "$nmerged" -gt 0 ]; then
      echo "  pushed $npushed rewritten branches atomically (force-with-lease; merge-carrying members preserved via merge)"
    else
      echo "  pushed $npushed rewritten branches atomically (force-with-lease)"
    fi
  else
    echo "  pushed $npushed rewritten branches atomically (merge-cascade fallback — history will contain merge commits)"
  fi
  restack_repair_worktrees "$rd" "$rows"
  if [ "${RST_REPAIR_BLOCKED:-0}" = "1" ]; then
    map_set "$bottom" stack_repair_blocked 1
  else
    map_del "$bottom" stack_repair_blocked
  fi
  restack_cleanup "$wt"

  map_set "$bottom" stack_key "$key"
  # $key was computed over pre-rewrite heads, but the push just changed every rewritten head —
  # stamping it here would miss the skip gate once (one idempotent no-op restack) before the
  # no-op path re-stamps. Recompute over a post-push cache so the skip hits immediately; fall
  # back to the pre-rewrite key when the refresh fails (the extra no-op cycle is harmless).
  local postkey=''
  if refresh_prs 0 >/dev/null 2>&1; then postkey="$(stack_key "$id" 2>/dev/null || true)"; fi
  map_set "$bottom" stack_restacked_key "${postkey:-$key}"
  map_set "$bottom" stack_phase restacked
  map_del "$bottom" stack_fails; map_del "$bottom" stack_fail_key
  map_del "$bottom" stack_blocked_key; map_del "$bottom" stack_commented_key
  echo "  restack complete"
  return 0
}

