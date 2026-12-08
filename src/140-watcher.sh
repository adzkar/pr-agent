# --- watcher ---------------------------------------------------------------------------

pid_is_watcher() { # pid -> 0 when pid is a live `pr-agent _loop` process
  kill -0 "$1" 2>/dev/null && ps -p "$1" -o command= 2>/dev/null | grep -q "_loop"
}

is_running() {
  [ -f "$PID_FILE" ] || return 1
  local pid; pid="$(cat "$PID_FILE")"
  pid_is_watcher "$pid"
}

pr_sig() { # pr -> change signature (updatedAt + head + CI + mergeability)
  jq -r --argjson n "$1" 'select(.number == $n) | "\(.updated)|\(.head)|\(.ci)|\(.mergeable)"' "$PRS_CACHE" | head -1
}

watch_sweep_orphans() { # -> clear dead running markers, stale locks, and stale-break/marker-publish residue while preserving live lock owners/agents
  local lock name victim marker apid tmp tmp_age now
  for lock in "$STATE_DIR"/locks/*; do
    [ -d "$lock" ] || continue
    name="${lock##*/}"
    run_lock_break_stale "$name" || true
  done
  for victim in "$STATE_DIR"/locks/.stale.*; do
    [ -e "$victim" ] || continue
    rm -rf "$victim" 2>/dev/null || true   # victims never become legitimate locks again, even when their owner pid is live
  done
  now="$(date +%s)"
  for tmp in "$STATE_DIR"/running/.tmp.*; do
    [ -f "$tmp" ] || continue
    tmp_age=$(( now - $(stat -f %m "$tmp" 2>/dev/null || echo "$now") ))
    if [ "$tmp_age" -ge "${RUNNING_TMP_STALE_SECS:-10}" ]; then rm -f "$tmp" 2>/dev/null || true; fi
  done
  for marker in "$STATE_DIR"/running/*; do
    [ -f "$marker" ] || continue
    read -r apid _ <"$marker" || apid=''
    [ -n "$apid" ] && kill -0 "$apid" 2>/dev/null && continue
    rm -f "$marker" 2>/dev/null || true
  done
}

watch_loop() {
  cd "$(repo_dir)" 2>/dev/null || cd /   # a deleted launch dir spams getcwd errors on every job
  watch_sweep_orphans   # drop markers orphaned by a previous dead loop; live executors keep their locks
  retry_cutoff >/dev/null   # set once on first start of this version; pre-existing failures stay manual-only
  echo $$ >"$PID_FILE"
  trap 'rm -f "$PID_FILE" "$STATE_DIR/cycle_active"; exit 0' TERM INT
  local cycle=0 pr reason sig gh_down=0 rc model_note=''
  [ -n "$MODEL" ] && model_note=", model=$MODEL"
  log "watcher started (repo=$(repo), every ${INTERVAL}s, mode=$PERM_MODE$model_note, concurrency=$CONCURRENCY)"
  while true; do
    cd "$(repo_dir)" 2>/dev/null || cd /   # keep cwd valid — repo_dir itself may be deleted mid-run
    touch "$STATE_DIR/cycle_active"
    if refresh_prs 0; then
      [ "$gh_down" -eq 1 ] && log "GitHub reachable again"; gh_down=0
      for pr in $(targets); do
        if [ "$(map_get "$pr" worktree_blocked)" = "1" ]; then
          # freeing the branch is a local act pr_sig can't see — re-probe every poll
          # (still_blocked is local-only), skipped PRs included so the flag can't go
          # stale under a pause/limit. rc 2 = indeterminate (repo unreadable): keep
          # the flag and skip — forcing a round would only burn fail_count. Only a
          # confirmed-free probe clears flag + sig so this poll's check runs.
          rc=0; still_blocked "$pr" || rc=$?
          [ "$rc" -eq 1 ] || continue
          map_del "$pr" worktree_blocked; map_del "$pr" blocked_logged; map_del "$pr" sig
        fi
        reason="$(skip_reason "$pr")"
        if [ -n "$reason" ]; then
          if [ "$(map_get "$pr" skip_logged)" != "$reason" ]; then
            map_set "$pr" skip_logged "$reason"
            case "$reason" in
              "round limit") log "PR #$pr: reached $MAX_ROUNDS rounds — auto-runs stopped (pr-agent run $pr to continue)"
                             notify "PR #$pr" "Hit the $MAX_ROUNDS-round limit — needs you" ;;
              approved)      log "PR #$pr: approved — auto-runs stopped"; notify "PR #$pr" "Approved 🎉" ;;
              *)             log "PR #$pr: $reason — skipping" ;;
            esac
          fi
          continue
        fi
        [ -n "$(map_get "$pr" skip_logged)" ] && map_del "$pr" skip_logged
        sig="$(pr_sig "$pr")"
        if [ -n "$sig" ] && [ "$sig" = "$(map_get "$pr" sig)" ] && [ "$(map_num "$pr" fail_count)" -eq 0 ] \
           && [ $(( cycle % FULL_CHECK_EVERY )) -ne 0 ]; then
          continue   # nothing changed on GitHub since the last check
        fi
        while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]; do sleep 2; done
        ( check_pr "$pr" "$sig" || true ) &
      done
      if [ "$STACK_MERGE" = "auto" ]; then stack_scan watch || true; fi
      if [ "$MAIN_SYNC" = "1" ]; then sync_scan watch || true; fi
    elif [ "$gh_down" -eq 0 ]; then
      gh_down=1; log "WARNING can't reach GitHub (gh auth status?) — retrying every ${INTERVAL}s"
    fi
    rm -f "$STATE_DIR/cycle_active"
    date +%s >"$STATE_DIR/last_cycle"
    cycle=$(( cycle + 1 ))
    sleep "$INTERVAL" & wait $! || true
  done
}

LAUNCHD_LABEL="dev.pr-agent.$REPO_SLUG"
LAUNCHD_PLIST="$HOME/Library/LaunchAgents/$LAUNCHD_LABEL.plist"

install_launchd() {
  mkdir -p "$(dirname "$LAUNCHD_PLIST")"
  cat >"$LAUNCHD_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LAUNCHD_LABEL</string>
  <key>ProgramArguments</key><array><string>$SELF</string><string>_loop</string></array>
  <key>WorkingDirectory</key><string>$(repo_dir)</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$PATH</string>
    <key>HOME</key><string>$HOME</string>
    <key>PR_AGENT_REPO</key><string>$(repo)</string>
    <key>PR_AGENT_STATE_DIR</key><string>$STATE_ROOT</string>
    <key>DEVIN_BIN</key><string>$DEVIN_BIN</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$LOG_FILE</string>
</dict>
</plist>
EOF
  plutil -lint "$LAUNCHD_PLIST" >/dev/null || die "generated plist is invalid: $LAUNCHD_PLIST"
  launchctl bootout "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$LAUNCHD_PLIST"
}

canonicalize_devin() { # path -> canonical absolute path on stdout iff it is an executable file
  local dir canon
  dir="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" || return 1
  canon="$dir/$(basename "$1")"
  [ -f "$canon" ] && [ -x "$canon" ] || return 1
  printf '%s\n' "$canon"
}

need_devin() { # -> 0 when $DEVIN_BIN resolves to an executable file; die otherwise.
               # The watcher inherits the on-shell's environment (nohup) or snapshots
               # it into the launchd plist, so a binary unresolvable now is unresolvable
               # for every agent round — fail before any gh call or state write. Bare
               # names use type -P (command -v accepts builtins/functions in bash 3.2);
               # absolute PATH resolutions stay bare because PATH travels with the
               # watcher. A relative resolution comes from a relative PATH entry and
               # would re-resolve against repo/worktree cwds, so it is canonicalized
               # like a path-shaped relative value.
  local notfound="devin CLI not found (DEVIN_BIN=$DEVIN_BIN) — install it or point DEVIN_BIN at the binary; the watcher cannot run agents without it"
  case "$DEVIN_BIN" in
    */*) [ -f "$DEVIN_BIN" ] && [ -x "$DEVIN_BIN" ] || die "$notfound"
         case "$DEVIN_BIN" in
           /*) ;;
           *)  local canon
               canon="$(canonicalize_devin "$DEVIN_BIN")" || die "$notfound"
               DEVIN_BIN="$canon"; export DEVIN_BIN ;;
         esac ;;
    *)   local resolved canon
         resolved="$(type -P "$DEVIN_BIN" 2>/dev/null || true)"
         { [ -n "$resolved" ] && [ -f "$resolved" ] && [ -x "$resolved" ]; } || die "$notfound"
         case "$resolved" in
           /*) ;;
           *)  canon="$(canonicalize_devin "$resolved")" || die "$notfound"
               DEVIN_BIN="$canon"; export DEVIN_BIN ;;
         esac ;;
  esac
}

cmd_on() {
  local use_launchd=0
  if [ "${1:-}" = "--launchd" ]; then use_launchd=1; shift; fi
  is_running && die "already running (pid $(cat "$PID_FILE")) — 'pr-agent off' first"
  need_devin
  detect_repo
  map_init
  local targs n
  if [ $# -eq 0 ] || [ "$1" = "all" ]; then
    targs="all"
  else
    for n in "$@"; do need_real_pr "$n"; done   # validate before the bots prompt and before anything lands in targets
    targs="$*"
  fi
  ensure_bots_init "$(repo)"
  echo "$targs" >"$STATE_DIR/targets"
  save_config
  local what; what="$(cat "$STATE_DIR/targets")"
  if [ "$what" = "all" ]; then what="$(scope_label)"; else what="$(hash_list "$what")"; fi
  if [ "$use_launchd" -eq 1 ]; then
    install_launchd
    echo "watching $what on $(repo) via launchd ($LAUNCHD_LABEL, every $(fmt_dur "$INTERVAL")) — pr-agent status to follow"
  else
    # stdout goes to /dev/null — log() writes the file itself; stray stderr still lands in the log
    nohup "$SELF" _loop >/dev/null 2>>"$LOG_FILE" &
    echo $! >"$PID_FILE"
    echo "watching $what on $(repo) (pid $!, every $(fmt_dur "$INTERVAL")) — pr-agent status to follow"
  fi
}

kill_agents() { # -> terminate running agent processes for this repo
  local m apid
  for m in "$STATE_DIR"/running/*; do
    [ -f "$m" ] || continue
    read -r apid _ <"$m" || apid=''
    rm -f "$m"   # first: run_agent reads a missing marker as "stopped by user"
    [ -n "$apid" ] || continue
    pkill -TERM -P "$apid" 2>/dev/null || true; kill "$apid" 2>/dev/null || true
    echo "killed agent for PR #$(basename "$m") (pid $apid)"
  done
}

cmd_off() {
  local stopped=0
  if [ -f "$LAUNCHD_PLIST" ]; then
    launchctl bootout "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || true
    rm -f "$LAUNCHD_PLIST"; stopped=1; echo "removed launchd job $LAUNCHD_LABEL"
  fi
  if is_running; then
    local pid; pid="$(cat "$PID_FILE")"; kill "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"; stopped=1; echo "stopped watcher (pid $pid)"
  fi
  if [ "${1:-}" = "--now" ]; then
    [ -n "$(ls "$STATE_DIR/running" 2>/dev/null)" ] && stopped=1
    kill_agents
  elif [ -n "$(ls "$STATE_DIR/running" 2>/dev/null)" ]; then
    echo "note: agents still running for $(ls "$STATE_DIR/running" | sed 's/^/#/' | tr '\n' ' ')— they'll finish their round ('pr-agent off --now' to kill)"
  fi
  [ "$stopped" -eq 1 ] || die "not running"
}

