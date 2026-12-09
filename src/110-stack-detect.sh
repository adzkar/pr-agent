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

