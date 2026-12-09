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

