# --- stacked-pr chains -------------------------------------------------------------
# A chain is a linear sequence of open, same-repo PRs linked next.base == prev.branch,
# bottoming out at the default base. Detection is a pure function of the prs cache —
# no gh calls, no git probes — so the fixture harness can drive it offline. Rows are
# \x1f-delimited (non-whitespace IFS; tab would collapse empty fields and shift columns).

chain_rows() { # -> \x1f rows from the prs cache: number, branch, base, head, state, draft, review, mergeable, ci, cross
  [ -f "$PRS_CACHE" ] || return 0
  jq -r '[(.number // 0 | tostring), (.branch // ""), (.base // ""), (.head // ""), (.state // ""),
          (.draft // false | tostring), (.review // ""), (.mergeable // ""), (.ci // ""), (.cross // false | tostring)]
         | join("\u001f")' "$PRS_CACHE" 2>/dev/null || true
}

chain_inflight() { # -> rows: bottom \x1f members for chains in active merging|verifying phase (read-only map scan)
  [ -f "$MAP_FILE" ] || return 0
  jq -r '(.prs // {}) | to_entries[]
         | select((.value.stack_phase // "") == "merging" or (.value.stack_phase // "") == "verifying")
         | select((.value.stack_members // "") != "")
         | "\(.key)\u001f\(.value.stack_members)"' "$MAP_FILE" 2>/dev/null || true
}

chain_frozen() { # -> rows: bottom \x1f members for active or manually parked chains whose topology must stay frozen (read-only map scan)
  [ -f "$MAP_FILE" ] || return 0
  jq -r '(.prs // {}) | to_entries[]
         | select((.value.stack_phase // "") == "merging" or (.value.stack_phase // "") == "verifying"
                  or (.value.stack_phase // "") == "merge_blocked" or (.value.stack_phase // "") == "merge_refused")
         | select((.value.stack_members // "") != "")
         | "\(.key)\u001f\(.value.stack_members)"' "$MAP_FILE" 2>/dev/null || true
}

chain_merge_blocked_members() { # -> space-separated strays recorded on merge_blocked chains (read-only map scan)
  [ -f "$MAP_FILE" ] || return 0
  jq -r '(.prs // {}) | to_entries[]
         | select((.value.stack_phase // "") == "merge_blocked")
         | .value.stack_strays // ""' "$MAP_FILE" 2>/dev/null | tr '\n' ' ' || true
}

find_chains() { # -> chain records, one per line: chain-id \x1f ordered-member-numbers (bottom first, space separated) \x1f ineligibility-reason-or-empty
  # Structure facts that make this simple: after filtering to open non-cross PRs, the only
  # non-linear linkage is a duplicate head branch or a fork (>= 2 children of one non-default
  # branch). A component with neither is a single path or a single cycle — so clean
  # components emit path records (chains/orphans) and everything else one record per component.
  local db us; db="$(default_base)"; us=$'\x1f'
  local frozen_members='' ifb ifm
  while IFS="$us" read -r ifb ifm; do
    [ -n "$ifb" ] && frozen_members+="$ifm "
  done < <(chain_frozen)
  {
  chain_rows | awk -v us="$us" -v db="$db" -v frozen="$frozen_members" '
    function uf_find(x) { while (uf[x] != x) { uf[x] = uf[uf[x]]; x = uf[x] } return x }
    function uf_union(a, b) { ra = uf_find(a); rb = uf_find(b); if (ra != rb) uf[rb] = ra }
    function emit(id, members, reason) { printf "%s%s%s%s%s\n", id, us, members, us, reason }
    {
      split($0, f, us)
      if (index(" " frozen, " " f[1] " ")) next   # frozen-chain member — topology held until merged or manually resolved
      if (f[5] != "OPEN") next          # closed/merged PRs break linkage
      if (f[10] == "true") next         # cross-repo PRs break linkage
      n++
      num[n] = f[1]; br[n] = f[2]; bs[n] = f[3]
      cnthead[f[2]]++; cntbase[f[3]]++
      byhead[f[2]] = (f[2] in byhead ? byhead[f[2]] " " : "") n
      bybase[f[3]] = (f[3] in bybase ? bybase[f[3]] " " : "") n
    }
    END {
      if (n == 0) exit 0
      for (i = 1; i <= n; i++) uf[i] = i
      for (b in byhead) {               # same head branch -> same node, corrupting
        m = split(byhead[b], arr, " ")
        for (j = 2; j <= m; j++) uf_union(arr[1], arr[j])
      }
      for (b in bybase) {
        m = split(bybase[b], arr, " ")
        if (b != db) for (j = 2; j <= m; j++) uf_union(arr[1], arr[j])   # non-default siblings are a fork
        if (b != db && (b in byhead)) {                                  # parent <-> child linkage (the default base is external)
          pm = split(byhead[b], parr, " ")
          for (j = 1; j <= m; j++) for (k = 1; k <= pm; k++) uf_union(arr[j], parr[k])
        }
      }
      for (i = 1; i <= n; i++) {        # deterministic reason choice: first in cache order
        c = uf_find(i)
        if (!(c in creason) && cnthead[br[i]] >= 2) creason[c] = "duplicate head " br[i]
      }
      for (i = 1; i <= n; i++) {
        c = uf_find(i)
        if (!(c in creason) && bs[i] != db && cntbase[bs[i]] >= 2) creason[c] = "forked at " bs[i]
      }
      for (i = 1; i <= n; i++) { c = uf_find(i); comps[c] = (c in comps ? comps[c] " " : "") i }

      # pass 1: upward walks from default-bottom PRs in clean components -> valid chains
      for (i = 1; i <= n; i++) {
        if (bs[i] != db || (i in visited)) continue   # `in` — reading visited[i] directly would autovivify the key in awk
        c = uf_find(i); if (c in creason) continue
        mlen = 0; cur = i; cyclic = 0
        while (mlen <= n) {
          if ((cur in inwalk) || (cur in visited)) { cyclic = 1; break }
          mlen++; mem[mlen] = cur; inwalk[cur] = 1
          if (br[cur] == db) { cyclic = 1; break }      # a default-branch head closes the walk through the bottom
          if ((cntbase[br[cur]] + 0) != 1) break        # 0 = tip; a fork is never in a clean comp
          split(bybase[br[cur]], carr, " "); cur = carr[1]
        }
        for (j = 1; j <= mlen; j++) delete inwalk[mem[j]]
        if (cyclic) { creason[c] = "cyclic"; continue }
        for (j = 1; j <= mlen; j++) visited[mem[j]] = 1
        if (mlen >= 2) {
          members = ""
          for (j = 1; j <= mlen; j++) members = (j > 1 ? members " " : "") num[mem[j]]
          emit(num[mem[1]], members, ""); compdone[c] = 1
        }
      }

      # pass 2: tip-rooted downward walks in clean components -> orphaned linear segments
      for (i = 1; i <= n; i++) {
        istip = (br[i] == db || (cntbase[br[i]] + 0) == 0)   # the default base is external, not a child edge
        if ((i in visited) || !istip) continue               # tips only: no children
        c = uf_find(i); if (c in creason) continue
        mlen = 0; cur = i; bottomed = 0; trunk = 0
        while (mlen <= n) {
          mlen++; mem[mlen] = cur; visited[cur] = 1
          if (bs[cur] == db) { trunk = 1; break }        # unreachable in practice — defensive
          if ((cnthead[bs[cur]] + 0) != 1) { bottomed = 1; break }   # no open parent: the bottom
          split(byhead[bs[cur]], parr, " "); cur = parr[1]
        }
        if (bottomed && !trunk && mlen >= 2) {
          members = ""
          for (j = mlen; j >= 1; j--) members = (j < mlen ? members " " : "") num[mem[j]]
          emit(num[mem[mlen]], members, "orphaned base " bs[mem[mlen]]); compdone[c] = 1
        }
      }

      # pass 3: one record per remaining component — structural reasons, or pure cycles
      # (a clean component is a path or a cycle; unvisited clean members are cycle members)
      for (c in comps) {
        if (c in compdone) continue
        hasunvis = 0; lowest = ""; members = ""
        m = split(comps[c], arr, " ")
        for (j = 1; j <= m; j++) {
          if (!(arr[j] in visited)) hasunvis = 1
          members = (j > 1 ? members " " : "") num[arr[j]]
          if (lowest == "" || num[arr[j]] + 0 < lowest + 0) lowest = num[arr[j]]
        }
        if (c in creason) emit(lowest, members, creason[c])
        else if (hasunvis) emit(lowest, members, "cyclic")
        # fully visited clean comps with no record are single unstacked PRs — ignored
      }
    }'
  while IFS="$us" read -r ifb ifm; do
    [ -n "$ifb" ] && printf '%s%s%s%s\n' "$ifb" "$us" "$ifm" "$us"
  done < <(chain_frozen)
  } | sort -n
}

chain_members() { # chain-id -> ordered member numbers bottom-first, space separated
  local us=$'\x1f'
  find_chains | awk -v us="$us" -v id="$1" '{ split($0, f, us); if (f[1] == id) { print f[2]; exit } }'
}

chain_member_rows() { # members... -> \x1f rows (number, branch, base, head, ci) in the given member order, one awk pass
  local us=$'\x1f'
  chain_rows | awk -v us="$us" -v members="$*" '
    BEGIN { nm = split(members, mn, " ") }
    {
      split($0, f, us)
      line[f[1]] = f[2] us f[3] us f[4] us f[9]
    }
    END { for (i = 1; i <= nm; i++) if (mn[i] in line) printf "%s%s%s\n", mn[i], us, line[mn[i]] }'
}

chain_gate() { # chain-id [pre-restack|pre-merge] -> per-member readiness rows: number \x1f ok|reason
  # one awk pass — per-member jq forks are far too slow on macOS for a report over several chains
  local id="$1" mode="${2:-pre-restack}" us=$'\x1f' members scope paused
  members="$(chain_members "$id")"
  [ -n "$members" ] || return 0
  scope=" $(targets) "
  paused=" $(jq -r '.prs | to_entries[]? | select((.value.paused // "") == "1") | .key' "$MAP_FILE" 2>/dev/null | tr '\n' ' ' || true) "
  chain_rows | awk -v us="$us" -v mode="$mode" -v members="$members" -v scope="$scope" -v paused="$paused" '
    BEGIN { nm = split(members, mn, " ") }
    {
      split($0, f, us)
      state[f[1]] = f[5]; draft[f[1]] = f[6]; review[f[1]] = f[7]; mergeable[f[1]] = f[8]
    }
    END {
      for (i = 1; i <= nm; i++) {
        m = mn[i]; reason = ""; annot = ""
        if (state[m] != "OPEN") reason = "not open"
        else if (draft[m] == "true") reason = "draft"
        else if (index(paused, " " m " ")) reason = "paused"
        else if (review[m] == "CHANGES_REQUESTED") reason = "changes requested"
        else if (review[m] != "APPROVED") reason = "no approval"
        else if (mergeable[m] == "CONFLICTING") {
          if (mode == "pre-merge" || i == 1) reason = "conflicting"
          else annot = " (conflicting before restack)"
        }
        if (reason == "" && index(scope, " " m " ") == 0) reason = "out of watch scope"
        if (reason != "") printf "%s%s%s\n", m, us, reason
        else printf "%s%s%s\n", m, us, "ok" annot
      }
    }'
}

chain_containment() { # chain-id -> prints the containment detail line; rc 0 holds / 1 broken / 2 indeterminate
  local id="$1" rd base m i rc dbsha us=$'\x1f'
  rd="$(repo_dir)"
  if [ -z "$rd" ] || ! git -C "$rd" rev-parse --git-dir >/dev/null 2>&1; then
    echo "unknown — repo unreadable"; return 2
  fi
  base="$(default_base)"
  local members nm=0
  members="$(chain_members "$id")"
  for m in $members; do nm=$(( nm + 1 )); done
  [ "$nm" -gt 0 ] || { echo "unknown — no members"; return 2; }
  local -a ms bs hs os
  local num br bs2 hd ci
  i=0
  while IFS="$us" read -r num br bs2 hd ci; do
    [ -n "$num" ] || continue
    i=$(( i + 1 )); ms[$i]="$num"; bs[$i]="$br"; hs[$i]="$hd"
    [ -n "$br" ] && [ -n "$hd" ] || { echo "unknown — member #$num missing from the prs cache"; return 2; }
  done < <(chain_member_rows $members)
  [ "$i" -eq "$nm" ] || { echo "unknown — cache changed during read — re-run"; return 2; }
  local -a refs=("$base") specs=()
  for m in "${bs[@]}"; do refs+=("$m"); done
  local r spec batch_ok=1
  for r in "${refs[@]}"; do specs+=("+refs/heads/$r:refs/remotes/origin/$r"); done
  GIT_TERMINAL_PROMPT=0 git -C "$rd" fetch -q origin "${specs[@]}" 2>/dev/null || batch_ok=0
  if [ "$batch_ok" -eq 0 ]; then
    for r in "${refs[@]}"; do
      spec="+refs/heads/$r:refs/remotes/origin/$r"
      GIT_TERMINAL_PROMPT=0 git -C "$rd" fetch -q origin "$spec" 2>/dev/null \
        || { echo "unknown — origin/$r unfetchable"; return 2; }
    done
  fi
  local n=$i
  for i in $(seq 1 "$n"); do
    os[$i]="$(git -C "$rd" rev-parse --verify -q "origin/${bs[$i]}" 2>/dev/null || true)"
    if [ -z "${os[$i]}" ]; then
      echo "unknown — origin/${bs[$i]} unfetchable"; return 2
    fi
    if [ "${os[$i]}" != "${hs[$i]}" ]; then
      echo "unknown — stale cache / concurrent push — re-run"; return 2
    fi
    git -C "$rd" cat-file -e "${hs[$i]}" 2>/dev/null || { echo "unknown — objects missing locally"; return 2; }
  done
  dbsha="$(git -C "$rd" rev-parse --verify -q "origin/$base" 2>/dev/null || true)"
  [ -n "$dbsha" ] || { echo "unknown — origin/$base unfetchable"; return 2; }
  git -C "$rd" cat-file -e "$dbsha" 2>/dev/null || { echo "unknown — objects missing locally"; return 2; }
  rc=0; git -C "$rd" merge-base --is-ancestor "$dbsha" "${hs[1]}" 2>/dev/null || rc=$?
  if [ "$rc" -eq 1 ]; then echo "bottom behind destination — restack needed"; return 1
  elif [ "$rc" -gt 1 ]; then echo "unknown — ancestry probe failed"; return 2; fi
  for i in $(seq 2 "$n"); do
    rc=0; git -C "$rd" merge-base --is-ancestor "${hs[$(( i - 1 ))]}" "${hs[$i]}" 2>/dev/null || rc=$?
    if [ "$rc" -eq 1 ]; then echo "broken at #${ms[$i]} — restack needed"; return 1
    elif [ "$rc" -gt 1 ]; then echo "unknown — ancestry probe failed"; return 2; fi
  done
  echo "holds"; return 0
}

stack_key() { # chain-id -> sha256 of ordered <number>:<head> lines + base:<dest-sha> when resolvable (D7)
  local inp='' ds us=$'\x1f' num br bs2 hd ci
  while IFS="$us" read -r num br bs2 hd ci; do
    [ -n "$num" ] || continue
    inp+="$num:$hd"$'\n'
  done < <(chain_member_rows $(chain_members "$1"))
  ds="$(base_sha "$(default_base)" 2>/dev/null || true)"
  [ -n "$ds" ] && inp+="base:$ds"$'\n'
  printf '%s' "$inp" | shasum -a 256 | awk '{print $1}'
}

chain_gate_verdict() { # gate-output member -> the member's verdict field from captured chain_gate rows
  local us=$'\x1f'
  printf '%s\n' "$1" | awk -v us="$us" -v id="$2" '{ split($0, f, us); if (f[1] == id) print f[2] }'
}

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
      echo "  restack blocked after $MAX_FAILS failures — manual resolution needed, then re-run 'pr-agent stack --apply'"
      notify "stack #$bottom" "Restack failed $MAX_FAILS times — needs you"
    fi
  fi
  return "$rc"
}

restack_run_locked() { # chain-id -> capture → rebase → merge fallback → atomic push → repair → state (member locks held)
  local id="$1" us=$'\x1f' bottom="$1" key members rd base wt plan rows rrc=0 mode pushrc=0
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
      local body
      body="Restack halted: rebasing and merging both hit a real conflict in this chain (member branch \`$cb\`). Resolve manually:
1. \`git fetch origin\` and check out the conflicting member branch
2. rebase it onto its parent (or \`origin/$base\` for the bottom), resolving conflicts, then force-push
3. rebase each child branch onto its rewritten parent, bottom-up
4. re-run \`pr-agent stack --apply\` — containment will verify the repair"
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

chain_idle() { # members... -> 0 when no member has a live running/ marker or a live locks/<pr> owner (D6)
  local m
  for m in "$@"; do
    [ -f "$STATE_DIR/running/$m" ] && return 1
    run_lock_live "$m" && return 1
  done
  return 0
}

stack_acquire_locks() { # bottom members... -> synchronously acquire locks/stack-<bottom> + sorted member locks; rollback + rc 1 on contention
  local bottom="$1"; shift
  local m sorted acquired=''
  sorted="$(printf '%s\n' "$@" | sort -n | tr '\n' ' ')"
  run_lock_acquire "stack-$bottom" || return 1
  for m in $sorted; do
    if run_lock_acquire "$m"; then
      acquired+="$m "
    else
      run_lock_release "stack-$bottom"
      local a
      for a in $acquired; do run_lock_release "$a"; done
      return 1
    fi
  done
  return 0
}

stack_fork_child() { # bottom members... -> the forked watch-mode unit: restack + merge step, lock hygiene by trap
  # owns the parent-acquired locks: member locks release inside restack right after repair when a
  # restack runs, and the exit trap sweeps anything left (early deferral paths and no-restack
  # transitions) plus the stack lock — a crashed child can't hold the chain hostage past the
  # watcher's own startup lock sweep. PRAGENT_STACK_MEMBERS is the parent's exact acquisition
  # list: cache drift must never rewrite the release record or the chain being executed.
  local bottom="$1" m held adopt_failed=''; shift
  held="$*"
  RST_LOCKS=()
  for m in "$@"; do RST_LOCKS+=("$m"); run_lock_claim "$m" || adopt_failed=1; done
  RST_STACK_LOCK="stack-$bottom"
  run_lock_claim "$RST_STACK_LOCK" || adopt_failed=1
  if [ -n "$adopt_failed" ]; then
    # Roll the handoff back before any mutation. A claim failure that left the parent pid in
    # place is still released here; an empty/truncated owner is left ownerless for stale recovery.
    if [ "${#RST_LOCKS[@]}" -gt 0 ]; then
      for m in "${RST_LOCKS[@]}"; do run_lock_release_inherited "$m"; done
    fi
    run_lock_release_inherited "$RST_STACK_LOCK"
    RST_LOCKS=()
    RST_STACK_LOCK=''
    log "stack #$bottom: lock adoption failed — will retry next cycle"
    return 0
  fi
  trap restack_trap_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  PRAGENT_STACK_PRELOCKED=1 PRAGENT_STACK_MEMBERS="$held" stack_merge_run "$bottom" watch || true
}

stack_scan() { # mode(watch) -> advance in-flight chains + fork ready chains bounded by CONCURRENCY
  # Runs before sync_scan in the watch loop so a ready chain claims its bottom PR before main-sync
  # can spawn a redundant agent session. Everything is non-blocking: one transition per chain per
  # cycle, never a sleep-poll — CONCURRENCY slots stay free for normal review rounds.
  [ "$STACK_MERGE" = "auto" ] || return 0
  local us=$'\x1f' ifb ifm line id members reason m gv ready key halted_members

  # 1. advance active in-flight chains first — one non-blocking transition each
  while IFS="$us" read -r ifb ifm; do
    [ -n "$ifb" ] || continue
    while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
    stack_acquire_locks "$ifb" $ifm || continue
    ( stack_fork_child "$ifb" $ifm ) &
  done < <(chain_inflight)

  # 2. discover ready chains over the cycle's already-refreshed cache
  local rows; rows="$(find_chains)"
  [ -n "$rows" ] || return 0
  halted_members="$(chain_merge_blocked_members)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS="$us" read -r id members reason <<<"$line"
    [ -z "$reason" ] || continue          # ineligible structures are report concerns, not watch spam
    # a halted cascade is manual-resolution state — never re-enter it through fresh discovery,
    # including when a merged bottom makes the surviving strays re-chain under a new bottom
    local intersects=''
    for m in $members; do
      case " $halted_members " in *" $m "*) intersects=1; break ;; esac
    done
    [ -z "$intersects" ] || continue
    case "$(map_get "$id" stack_phase)" in merge_blocked|merge_refused) continue ;; esac
    # backoff: blocked keys skip automatic execution — manual --apply is the retry path
    key="$(stack_key "$id" 2>/dev/null || true)"
    if [ -n "$key" ] && [ "$key" = "$(map_get "$id" stack_blocked_key)" ]; then continue; fi
    ready=1
    local gate; gate="$(chain_gate "$id" pre-restack)"
    for m in $members; do
      gv="$(chain_gate_verdict "$gate" "$m")"
      case "$gv" in ok*) ;; *) ready=0 ;; esac
    done
    [ "$ready" -eq 1 ] || continue
    chain_idle $members || continue       # a live agent or held lock anywhere defers the whole chain
    while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
    stack_acquire_locks "$id" $members || continue   # synchronous — no TOCTOU before the fork
    log "stack #$id: auto-merging ready chain ($STACK_STYLE style)"
    ( stack_fork_child "$id" $members ) &
  done <<<"$rows"
}

stack_print_chain() { # id members reason verbose -> print one chain's report block (gate, table, containment)
  local id="$1" members="$2" reason="$3" verbose="$4" us=$'\x1f'
  local m nmem=0 bw=0 nw=0 gate ready=1
  local -a mbr mci
  local num br bs2 hd ci
  while IFS="$us" read -r num br bs2 hd ci; do
    [ -n "$num" ] || continue
    mbr[$num]="$br"; mci[$num]="$ci"
    [ "${#br}" -gt "$bw" ] && bw=${#br}
  done < <(chain_member_rows $members)
  for m in $members; do
    nmem=$(( nmem + 1 ))
    [ "${#m}" -gt "$nw" ] && nw=${#m}
  done
  if [ -n "$reason" ]; then
    echo "chain #$id ($nmem members) — ineligible: $reason"
  else
    gate="$(chain_gate "$id" pre-restack)"
    local v
    for m in $members; do
      v="$(chain_gate_verdict "$gate" "$m")"
      case "$v" in ok*) ;; *) ready=0 ;; esac
    done
    if [ "$ready" = "1" ]; then echo "chain #$id ($nmem members) — ready"
    else echo "chain #$id ($nmem members) — not ready"; fi
  fi
  case "$reason" in
    forked*|cyclic*|duplicate*) ;;   # structural ineligibility prints no member table
    *)
      [ -z "$reason" ] || gate="$(chain_gate "$id" pre-restack)"
      for m in $members; do
        local verdict extra=''
        verdict="$(chain_gate_verdict "$gate" "$m")"
        case "${mci[$m]:-}" in fail|pending) extra="  ci:${mci[$m]}" ;; esac
        printf '  #%-*s %-*s %s%s\n' "$nw" "$m" "$bw" "${mbr[$m]:-?}" "$verdict" "$extra"
      done ;;
  esac
  if [ -z "$reason" ]; then
    local detail
    detail="$(chain_containment "$id" || true)"
    echo "  containment: $detail"
    if [ "$ready" = "1" ]; then
      local style_note=''
      [ "$SRC_STACK_STYLE" = "default" ] && style_note=' (default)'
      echo "  merge style: ${STACK_STYLE}${style_note} — run 'pr-agent stack --apply' to restack + merge"
    fi
    if [ -n "$verbose" ]; then echo "  key: $(stack_key "$id")"; fi
  fi
  echo
}

cmd_stack() { # [--apply [chain-id]] [-v] -> report stacked chains + readiness, or restack + merge with --apply
  need_repo
  local apply='' target='' verbose='' a
  for a in "$@"; do
    case "$a" in
      --apply) apply=1 ;;
      -v|--verbose) verbose=1 ;;
      *) [[ "$a" =~ ^[0-9]+$ ]] && target="$a" || die "usage: pr-agent stack [--apply [chain-id]] [-v]" ;;
    esac
  done
  refresh_prs 0 || die "can't reach GitHub"
  local rows us=$'\x1f' id members reason line shown=0
  rows="$(find_chains)"
  if [ -z "$rows" ]; then
    echo "no chains — no open PRs are stacked on each other"
    return 0
  fi
  if [ -z "$apply" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      IFS="$us" read -r id members reason <<<"$line"
      [ -z "$target" ] || [ "$target" = "$id" ] || continue
      shown=1
      stack_print_chain "$id" "$members" "$reason" "$verbose"
    done < <(printf '%s\n' "$rows")
    if [ -n "$target" ] && [ "$shown" -eq 0 ]; then
      echo "no chain #$target — chain ids are bottom PR numbers"
    fi
    if [ -n "$verbose" ] && [ -z "$(base_sha "$(default_base)" 2>/dev/null || true)" ]; then
      echo "note: destination SHA unresolved — chain keys are members-only"
    fi
    return 0
  fi

  # --apply: restack + merge every ready in-scope chain (or the targeted one)
  local any=0 anyready=0 foundtarget=0 failrc=0 rrc=0 v nmem
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS="$us" read -r id members reason <<<"$line"
    [ -z "$target" ] || [ "$target" = "$id" ] || continue
    any=1
    [ -n "$target" ] && foundtarget=1
    nmem=0; local m
    for m in $members; do nmem=$(( nmem + 1 )); done
    if [ -n "$reason" ]; then
      echo "chain #$id ($nmem members) — ineligible: $reason — skipped"
      continue
    fi
    # in-flight chains (merging/verifying/blocked) resume regardless of the pre-restack gate —
    # members legitimately flip MERGED mid-cascade, which is progress, not a regression
    local gate ready=1 gv phase0
    phase0="$(map_get "$id" stack_phase)"
    case "$phase0" in
      merging|verifying|merge_blocked|merge_refused) ready=1 ;;
      *)
        gate="$(chain_gate "$id" pre-restack)"
        for m in $members; do
          gv="$(chain_gate_verdict "$gate" "$m")"
          case "$gv" in ok*) ;; *) ready=0 ;; esac
        done ;;
    esac
    if [ "$ready" -ne 1 ]; then
      echo "chain #$id ($nmem members) — not ready, skipped"
      for m in $members; do
        gv="$(chain_gate_verdict "$gate" "$m")"
        case "$gv" in ok*) ;; *) echo "  #$m $gv" ;; esac
      done
      continue
    fi
    anyready=1
    echo "chain #$id ($nmem members) — ready"
    rrc=0
    stack_merge_run "$id" manual || rrc=$?
    [ "$rrc" -ne 0 ] && [ "$rrc" -ne 2 ] && failrc=1
  done < <(printf '%s\n' "$rows")
  if [ -n "$target" ] && [ "$foundtarget" -eq 0 ]; then
    echo "chain #$target not found" >&2
    return 1
  fi
  if [ -n "$target" ] && [ "$anyready" -eq 0 ]; then
    echo "chain #$target is not ready" >&2
    return 1
  fi
  if [ "$anyready" -eq 0 ]; then
    echo "no ready chains — nothing to restack" >&2
    return 1
  fi
  return "$failrc"
}

