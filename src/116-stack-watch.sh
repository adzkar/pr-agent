# --- stack watch automation -------------------------------------------------------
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

stack_child_adopt() { # bottom members... -> claim the parent-acquired locks + install the cleanup traps; rc 1 when adoption failed and was rolled back
  # The forked child owns the parent-acquired locks: member locks release inside restack right after
  # repair when a restack runs, and the exit trap sweeps anything left (early deferral paths and
  # no-restack transitions) plus the stack lock — a crashed child can't hold the chain hostage past
  # the watcher's own startup lock sweep.
  local bottom="$1" m adopt_failed=''; shift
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
    return 1
  fi
  trap restack_trap_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

stack_fork_child() { # bottom members... -> the forked STACK_MERGE=auto unit: restack + merge step, lock hygiene by trap
  # PRAGENT_STACK_MEMBERS is the parent's exact acquisition list: cache drift must never rewrite
  # the release record or the chain being executed.
  local bottom="$1" held; shift
  held="$*"
  stack_child_adopt "$bottom" "$@" || return 0
  PRAGENT_STACK_PRELOCKED=1 PRAGENT_STACK_MEMBERS="$held" stack_merge_run "$bottom" watch || true
}

stack_restack_child() { # bottom members... -> the forked STACK_MERGE=on unit: restack only — must never call into the merge orchestration (114)
  local bottom="$1" held rc=0; shift
  held="$*"
  stack_child_adopt "$bottom" "$@" || return 0
  # The parent judged the chain before waiting for a slot: an approval may have been withdrawn or a
  # manual --apply may have started since. Re-judge under the locks, on a fresh cache.
  refresh_prs 0 >/dev/null 2>&1 || return 0
  case "$(map_get "$bottom" stack_phase)" in merging|verifying|merge_blocked|merge_refused) return 0 ;; esac
  chain_ready "$bottom" $held || return 0
  RST_HINT='push the fix — the watcher retries once the branches change'
  PRAGENT_STACK_PRELOCKED=1 PRAGENT_STACK_MEMBERS="$held" restack_run "$bottom" || rc=$?
  # the watcher's stdout is discarded, so results need log(); deferrals (rc 2) and no-ops stay silent
  case "$rc" in
    0) [ -z "$RST_REWROTE" ] || log "stack #$bottom: restacked approved chain (${held// / → })" ;;
    1) log "stack #$bottom: restack failed ($(map_num "$bottom" stack_fails)/$MAX_FAILS)" ;;
    3) log "stack #$bottom: restack halted on a merge conflict — manual resolution needed" ;;
  esac
  return 0
}

chain_ready() { # chain-id members... -> 0 when every member passes the pre-restack gate
  local id="$1" gate m; shift
  gate="$(chain_gate "$id" pre-restack)"
  for m in "$@"; do
    case "$(chain_gate_verdict "$gate" "$m")" in ok*) ;; *) return 1 ;; esac
  done
  return 0
}

STACK_CLAIMED=''   # members handed to restack-only children this poll — sync_scan leaves them alone until the next one

stack_scan() { # mode(watch) -> auto: advance in-flight chains + fork ready chains; on: fork restack-only children for ready, out-of-date chains (both bounded by CONCURRENCY)
  # Runs before sync_scan in the watch loop so a ready chain claims its bottom PR before main-sync
  # can spawn a redundant agent session. Everything is non-blocking: one transition per chain per
  # cycle, never a sleep-poll — CONCURRENCY slots stay free for normal review rounds.
  STACK_CLAIMED=''
  case "$STACK_MERGE" in on|auto) ;; *) return 0 ;; esac
  local us=$'\x1f' ifb ifm line id members reason m key halted_members fetched=''

  # 1. advance active in-flight chains first — one non-blocking transition each (auto only: every
  # in-flight transition is a merge step)
  while IFS="$us" read -r ifb ifm; do
    [ -n "$ifb" ] || continue
    while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
    stack_acquire_locks "$ifb" $ifm || continue
    ( stack_fork_child "$ifb" $ifm ) &
  done < <([ "$STACK_MERGE" != "auto" ] || chain_inflight)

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
    if [ "$STACK_MERGE" = "on" ]; then
      case "$(map_get "$id" stack_phase)" in merging|verifying) continue ;; esac
    fi
    chain_ready "$id" $members || continue
    if [ "$STACK_MERGE" = "on" ] && [ -z "$fetched" ]; then
      # chain keys read the local origin/<base>, which nothing else refreshes when MAIN_SYNC=0 —
      # without this a converged chain would never notice the base moving
      fetch_base "$(default_base)" || true
      fetched=1
    fi
    key="$(stack_key "$id" 2>/dev/null || true)"
    # backoff: blocked keys skip automatic execution — manual --apply is the retry path
    if [ -n "$key" ] && [ "$key" = "$(map_get "$id" stack_blocked_key)" ]; then continue; fi
    # already converged for these exact heads + base: nothing to restack, so no fork
    if [ "$STACK_MERGE" = "on" ] && [ -n "$key" ] && [ "$(map_get "$id" stack_phase)" = "restacked" ] \
       && [ "$key" = "$(map_get "$id" stack_restacked_key)" ]; then continue; fi
    chain_idle $members || continue       # a live agent or held lock anywhere defers the whole chain
    while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
    stack_acquire_locks "$id" $members || continue   # synchronous — no TOCTOU before the fork
    if [ "$STACK_MERGE" = "on" ]; then
      STACK_CLAIMED+="$members "
      ( stack_restack_child "$id" $members ) &
      continue
    fi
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

