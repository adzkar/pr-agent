# --- map (JSON, jq-managed, lock-protected for concurrent runs) -----------------------

map_init() { [ -f "$MAP_FILE" ] || echo '{"prs":{}}' >"$MAP_FILE"; }

map_prs_json() { # -> map.json's .prs object as compact JSON ('{}' when the file or
                 # shape is missing/invalid/unreadable — concatenated streams included);
                 # batch consumers get one normalized object instead of aborting on torn state
  local out
  out="$(jq -cs '
    (if length == 1 and (.[0] | type) == "object" and (.[0].prs | type) == "object" then .[0].prs else {} end)
    | with_entries(.value |= (if type == "object" then . else {} end))
  ' "$MAP_FILE" 2>/dev/null || true)"
  [ -n "$out" ] || out='{}'
  printf '%s' "$out"
}

with_lock() { # lockdir cmd... -> run cmd while holding a mkdir lock (stale locks broken after ~10s)
  local l="$1" i=0 rc=0; shift
  until mkdir "$l" 2>/dev/null; do
    sleep 0.1; i=$(( i + 1 ))
    if [ "$i" -gt 100 ]; then rmdir "$l" 2>/dev/null || true; i=0; fi
  done
  "$@" || rc=$?
  rmdir "$l" 2>/dev/null || true
  return "$rc"
}

RUN_LOCK_STALE_SECS="${PR_AGENT_LOCK_STALE:-10}"
[[ "$RUN_LOCK_STALE_SECS" =~ ^[0-9]+$ ]] || RUN_LOCK_STALE_SECS=10
RUNNING_TMP_STALE_SECS=10

run_lock_live() { # name -> 0 when locks/<name> belongs to a live owner or is still in its creation window
  local l="$STATE_DIR/locks/$1" owner age
  [ -d "$l" ] || return 1
  owner="$(cat "$l/owner" 2>/dev/null || true)"
  if [ -n "$owner" ]; then kill -0 "$owner" 2>/dev/null; return; fi
  age=$(( $(date +%s) - $(stat -f %m "$l" 2>/dev/null || echo 0) ))
  [ "$age" -lt "${RUN_LOCK_STALE_SECS:-10}" ]
}

run_lock_claim() { # name -> record the current process as the owner of an already-held lock
  local l="$STATE_DIR/locks/$1"
  [ -d "$l" ] || return 1
  sh -c 'echo $PPID' >"$l/owner" 2>/dev/null
}

run_lock_owned() { # name -> 0 when locks/<name>/owner names the current shell process
  local owner
  owner="$(cat "$STATE_DIR/locks/$1/owner" 2>/dev/null || true)"
  [ -n "$owner" ] || return 1
  sh -c '[ "$PPID" = "$1" ]' sh "$owner" 2>/dev/null
}

run_lock_owned_or_parent() { # name -> 0 when locks/<name>/owner names this process or its immediate parent (prelocked handoff cleanup only)
  local owner
  owner="$(cat "$STATE_DIR/locks/$1/owner" 2>/dev/null || true)"
  [ -n "$owner" ] || return 1
  sh -c 'self=$PPID; parent="$(ps -o ppid= -p "$self" 2>/dev/null | tr -d " ")"; [ "$1" = "$self" ] || { [ -n "$parent" ] && [ "$1" = "$parent" ]; }' sh "$owner" 2>/dev/null
}

RUN_LOCK_MUTEX_HELD=0

run_lock_mutex_enter() { # [timeout-secs] -> take the kernel mutex serializing stale run-lock recovery (fd 9; rc 1 when contended/unavailable)
  [ "${RUN_LOCK_MUTEX_HELD:-0}" != "1" ] || return 1
  [ -d "$STATE_DIR/locks" ] || return 1
  { exec 9<>"$STATE_DIR/locks/.mutex"; } 2>/dev/null || return 1
  if ! lockf -s -t "${1:-0}" 9 2>/dev/null; then
    exec 9>&- 2>/dev/null || true
    return 1
  fi
  RUN_LOCK_MUTEX_HELD=1
}

run_lock_mutex_exit() { # -> drop the stale-recovery mutex acquired by run_lock_mutex_enter
  [ "${RUN_LOCK_MUTEX_HELD:-0}" = "1" ] || return 0
  exec 9>&- 2>/dev/null || true
  RUN_LOCK_MUTEX_HELD=0
}

run_lock_break() { # name -> move locks/<name> aside atomically and remove it; rc 0 iff this process won the move
  local l="$STATE_DIR/locks/$1" victim
  victim="$STATE_DIR/locks/.stale.$1.$RANDOM.$RANDOM"
  while [ -e "$victim" ] || [ -L "$victim" ]; do victim="$STATE_DIR/locks/.stale.$1.$RANDOM.$RANDOM"; done
  mv "$l" "$victim" 2>/dev/null || return 1
  rm -rf "$victim" 2>/dev/null || true
  return 0
}

run_lock_break_stale() { # name -> serialized stale check + break; rc 0 iff this process won the break
  local rc=1
  run_lock_mutex_enter || return 1
  if ! run_lock_live "$1"; then
    run_lock_break "$1" && rc=0
  fi
  run_lock_mutex_exit
  return "$rc"
}

run_lock_acquire() { # name -> acquire locks/<name>, serializing stale check/break/recreate/claim against competing breakers
  local l="$STATE_DIR/locks/$1" rc=1
  if mkdir "$l" 2>/dev/null; then
    if run_lock_claim "$1"; then return 0; fi
    return 1
  fi
  run_lock_live "$1" && return 1
  run_lock_mutex_enter || return 1
  if ! run_lock_live "$1"; then
    if run_lock_break "$1" && mkdir "$l" 2>/dev/null; then
      run_lock_claim "$1" && rc=0
    fi
  fi
  run_lock_mutex_exit
  return "$rc"
}

run_lock_release() { # name -> release a lock acquired by run_lock_acquire (idempotent; never removes a re-acquired foreign lock)
  [ -d "$STATE_DIR/locks/$1" ] || return 0
  run_lock_owned "$1" || return 0
  run_lock_break "$1" || true
}

run_lock_release_inherited() { # name -> prelocked-handoff cleanup: serialized release when owned by this process or its immediate parent
  [ -d "$STATE_DIR/locks/$1" ] || return 0
  run_lock_mutex_enter 1 || return 0
  if run_lock_owned_or_parent "$1"; then run_lock_break "$1" || true; fi
  run_lock_mutex_exit
}

with_map_lock() { # cmd... -> run cmd while holding the map lock
  with_lock "$STATE_DIR/map.lock" "$@"
}

map_get() { # pr key -> value or empty
  map_init
  jq -r --arg pr "$1" --arg k "$2" '.prs[$pr][$k] // empty' "$MAP_FILE"
}

_map_jq() { # jq-filter args... -> apply to the map atomically
  local f="$1" tmp; shift; tmp="$(mktemp)"
  jq "$@" "$f" "$MAP_FILE" >"$tmp" && mv "$tmp" "$MAP_FILE"
}
map_set() { map_init; with_map_lock _map_jq '.prs[$pr][$k] = $v' --arg pr "$1" --arg k "$2" --arg v "$3"; }
map_del() { map_init; with_map_lock _map_jq 'del(.prs[$pr][$k])' --arg pr "$1" --arg k "$2"; }
map_rm()  { map_init; with_map_lock _map_jq 'del(.prs[$pr])' --arg pr "$1"; }
map_num() { local v; v="$(map_get "$1" "$2")"; echo "${v:-0}"; }

