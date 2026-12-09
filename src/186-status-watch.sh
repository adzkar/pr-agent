# --- status watch loop ------------------------------------------------------------
status_interactive() { # -> 0 when -w can drive the keyboard viewport: usable
                       # input + output TTYs and the terminal controls it needs
  [ -t 0 ] && [ -t 1 ] || return 1
  stty -g >/dev/null 2>&1 || return 1
  term_cols >/dev/null 2>&1 && term_lines >/dev/null 2>&1 || return 1
}

status_tty_restore() { # EXIT-trap terminal restore — reads globals only (function
                       # locals are already unwound when EXIT fires): cancel the
                       # in-flight gather worker subtree (WATCH_WORKER — the
                       # dashboard's own children only, never watcher/agent
                       # processes), the saved termios, cursor visibility, the
                       # alt screen, the watch snapshot + its private TMPDIR.
                       # Idempotent. Emit to /dev/tty, never stdout: nothing may
                       # leak control sequences into a redirected stdout.
  [ "${WATCH_TTY:-0}" = "1" ] || return 0
  WATCH_TTY=0
  trap '' INT TERM HUP 2>/dev/null || true   # cleanup runs to completion — a second
  [ -n "${WATCH_WORKER:-}" ] && { worker_kill "$WATCH_WORKER"; WATCH_WORKER=''; }  # signal can't re-enter
  [ -n "${WATCH_SNAP:-}" ] && rm -f "$WATCH_SNAP" "$WATCH_SNAP.new" "$WATCH_SNAP.done"; WATCH_SNAP=''
  [ -n "${WATCH_TMPD:-}" ] && rm -rf "$WATCH_TMPD"; WATCH_TMPD=''
  [ -n "${STTY_SAVE:-}" ] && stty "$STTY_SAVE" </dev/tty 2>/dev/null
  { tput cnorm 2>/dev/null; tput rmcup 2>/dev/null || printf '\033[?1049l'; } >/dev/tty 2>/dev/null || true
  return 0
}

keybuf_drain() { # -> appends one byte of pending input to KEYBUF, bounded at the
                 # 1s read -t deadline. bash 3.2's `read -n` retries VMIN=0's
                 # zero-byte returns forever, so read -t 1 is the only bounded
                 # read: pending bytes come back instantly, only a genuinely
                 # stalled stream (lone ESC, abandoned partial sequence) pays
                 # the second — never an actual hang.
  local more=''
  IFS= read -rsn1 -t 1 more 2>/dev/null || true
  KEYBUF+="$more"
}

status_key() { # -> KEY: up/down/left/right/pgup/pgdn/top/bot/hmin/hmax/quit/eof/
               # none. One keypress from KEYBUF or stdin (-icanon -echo, ISIG
               # kept): read -t 1 is the 1s poll tick — bash 3.2 gives rc 1 for
               # BOTH timeout and EOF, so a dead/closed stdin is detected by its
               # instant failures: several empty reads inside one wall second
               # mean EOF (real ticks take ~1s each; a WINCH interruption resets
               # the count). ESC opens a small CSI/SS3 decoder — a byte that
               # can't extend a known sequence is left in (or pushed back
               # into) KEYBUF and dispatched as its own key next call, so
               # ESC-then-q still quits.
  KEY=none
  local ch c p='' final=''
  if [ -n "$KEYBUF" ]; then ch="${KEYBUF:0:1}"; KEYBUF="${KEYBUF:1}"
  else
    local rc=0
    IFS= read -rsn1 -t 1 ch 2>/dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
      if [ "${WATCH_RESIZE:-0}" = "1" ]; then KEY_EOF_N=0
      elif [ "$SECONDS" = "${KEY_EOF_S:-x}" ]; then KEY_EOF_N=$(( ${KEY_EOF_N:-0} + 1 ))
      else KEY_EOF_S=$SECONDS; KEY_EOF_N=1; fi
      [ "${KEY_EOF_N:-0}" -gt 5 ] && KEY=eof
      return 0
    fi
  fi
  case "$ch" in
    k) KEY=up ;;    j) KEY=down ;;
    h) KEY=left ;;  l) KEY=right ;;
    g) KEY=top ;;   G) KEY=bot ;;
    0) KEY=hmin ;;  '$') KEY=hmax ;;
    q) KEY=quit ;;
    $'\e')
      keybuf_drain
      case "${KEYBUF:0:1}" in
        '[') KEYBUF="${KEYBUF:1}"
             while [ -z "$final" ]; do
               if [ -z "$KEYBUF" ]; then keybuf_drain; [ -z "$KEYBUF" ] && break; fi
               c="${KEYBUF:0:1}"; KEYBUF="${KEYBUF:1}"
               if [[ "$c" =~ ^[0-9\;?]$ ]]; then p="$p$c"; else final="$c"; fi
             done
             case "$final" in
               A) KEY=up ;;   B) KEY=down ;;
               C) KEY=right ;; D) KEY=left ;;
               H) KEY=top ;;  F) KEY=bot ;;
               '~') case "${p%%;*}" in
                      5) KEY=pgup ;; 6) KEY=pgdn ;;
                      1|7) KEY=top ;; 4|8) KEY=bot ;;
                    esac ;;
               ?) KEYBUF="$final$KEYBUF" ;;   # unknown final — requeue it to
             esac ;;                          # dispatch as its own key next call
        O) KEYBUF="${KEYBUF:1}"
           [ -z "$KEYBUF" ] && keybuf_drain
           c="${KEYBUF:0:1}"; [ -n "$c" ] && KEYBUF="${KEYBUF:1}"
           case "$c" in
             A) KEY=up ;;   B) KEY=down ;;
             C) KEY=right ;; D) KEY=left ;;
             H) KEY=top ;;  F) KEY=bot ;;
             ?) KEYBUF="$c$KEYBUF" ;;
           esac ;;
      esac ;;
  esac
  return 0
}

status_anchor() { # anchor-pr anchor-delta [old-height old-order prev-voff] ->
                  # resolved voff: re-anchors the viewport against the freshly
                  # built ST_REC_* table. Same PR — its new body line plus the
                  # intra-title delta: old-height > 0 scales the delta by
                  # new/old record height (the resize best-effort), 0 keeps it
                  # verbatim (the refresh rule). Evicted — the nearest surviving
                  # successor in the OLD order, then predecessor, then the first
                  # record that order didn't have. prev-voff 0 stays top-
                  # following; an empty build is the defined 0 state.
  local an="$1" ad="${2:-0}" aoc="${3:-0}" oldorder="${4:-}" pvoff="${5:-0}"
  local i n
  [ "$pvoff" -eq 0 ] 2>/dev/null && { echo 0; return; }
  [ "${#ST_REC_N[@]}" -eq 0 ] && { echo 0; return; }
  local all=" ${ST_REC_N[*]} "
  if [ -n "$an" ]; then
    for (( i = 0; i < ${#ST_REC_N[@]}; i++ )); do
      if [ "${ST_REC_N[$i]}" = "$an" ]; then
        n="$ad"
        [ "$aoc" -gt 0 ] 2>/dev/null && [ "$aoc" != "${ST_REC_C[$i]}" ] && \
          n=$(( ad * ${ST_REC_C[$i]} / aoc ))
        [ "$n" -lt 0 ] 2>/dev/null && n=0
        [ "$n" -ge "${ST_REC_C[$i]}" ] && n=$(( ${ST_REC_C[$i]} - 1 ))
        echo $(( ${ST_REC_B[$i]} + n )); return
      fi
    done
    # evicted — nearest surviving successor, then predecessor, in the old order
    local seen=0 nxt='' prv=''
    for n in $oldorder; do
      [ "$n" = "$an" ] && { seen=1; continue; }
      case "$all" in *" $n "*) ;; *) continue ;; esac
      if [ "$seen" -eq 1 ]; then nxt="$n"; break; else prv="$n"; fi
    done
    for n in "$nxt" "$prv"; do
      [ -z "$n" ] && continue
      for (( i = 0; i < ${#ST_REC_N[@]}; i++ )); do
        [ "${ST_REC_N[$i]}" = "$n" ] && { echo "${ST_REC_B[$i]}"; return; }
      done
    done
  fi
  # nothing else survived — the first record the old order didn't have
  for (( i = 0; i < ${#ST_REC_N[@]}; i++ )); do
    n="${ST_REC_N[$i]}"
    case " $oldorder " in *" $n "*) ;; *) echo "${ST_REC_B[$i]}"; return ;; esac
  done
  echo 0
}

anchor_update() { # -> ANCHOR_N/ANCHOR_D/ANCHOR_C covering ST_VOFF in the current
                  # build — the re-anchor identity for the next refresh/resize.
                  # ST_VOFF 0 keeps the top-following no-anchor state; a voff on
                  # the cap row anchors the last record's final line.
  ANCHOR_N=''; ANCHOR_D=0; ANCHOR_C=0
  [ "$ST_VOFF" -le 0 ] && return 0
  local i ai=-1
  for (( i = 0; i < ${#ST_REC_N[@]}; i++ )); do
    if [ "${ST_REC_B[$i]}" -le "$ST_VOFF" ]; then ai=$i; else break; fi
  done
  [ "$ai" -ge 0 ] || return 0
  ANCHOR_N="${ST_REC_N[$ai]}"
  ANCHOR_D=$(( ST_VOFF - ${ST_REC_B[$ai]} ))
  [ "$ANCHOR_D" -ge "${ST_REC_C[$ai]}" ] && ANCHOR_D=$(( ${ST_REC_C[$ai]} - 1 ))
  ANCHOR_C="${ST_REC_C[$ai]}"
}

key_nav() { # KEY -> applies one navigation key to the caller's voff/hoff (bash
            # dynamic scope); rc 0 = a navigation key, 1 = anything else.
            # Bounds come from ST_VREG/ST_MAXVOFF/ST_MAXHOFF — status_view
            # re-clamps at paint time, so out-of-range stops are harmless
  case "$1" in
    up)    voff=$(( voff - 1 )) ;;
    down)  voff=$(( voff + 1 )) ;;
    left)  hoff=$(( hoff - 1 )) ;;
    right) hoff=$(( hoff + 1 )) ;;
    pgup)  voff=$(( voff - (ST_VREG > 1 ? ST_VREG - 1 : 1) )) ;;
    pgdn)  voff=$(( voff + (ST_VREG > 1 ? ST_VREG - 1 : 1) )) ;;
    top)   voff=0 ;;
    bot)   voff=$ST_MAXVOFF ;;
    hmin)  hoff=0 ;;
    hmax)  hoff=$ST_MAXHOFF ;;
    *) return 1 ;;
  esac
}

status_watch() { # every -> the interactive two-axis status viewport (TTYs and
                 # terminal controls already verified). Refresh is asynchronous:
                 # status_gather runs in a single background worker that writes
                 # snap.new and publishes snap.done (the explicit transfer point);
                 # the parent loop only adopts a completed, valid snapshot — so a
                 # delayed, hung, or failing gather never blocks keys, resize,
                 # repaint, q, or a real SIGINT. The worker is bounded at
                 # PR_AGENT_GATHER_TIMEOUT seconds; expiry kills its subtree and
                 # the last good snapshot stays on screen marked stale. Before
                 # the first data lands the skeleton snapshot paints a loading
                 # frame. status_table rebuilds on adoption/resize; status_view
                 # repaints the cached build per keypress — navigation never
                 # fetches, probes, or writes state. Returns on q, EOF, or a
                 # signal; the EXIT trap kills the worker and restores the tty.
  local every="$1"
  local snap skel cols rows frame clipped clip_hint next_gather=0 watch_tmpd
  local voff=0 hoff=0 gather=1 rebuild=1 old_order='' aremode=refresh
  local last_cols='' last_rows='' every_i="${every%.*}"
  local w_pid='' w_deadline=0 w_new='' w_done='' w_rc=0 have_snap=0 last_fail=0
  local g_to live psnap
  STTY_SAVE="$(stty -g 2>/dev/null)" || return 1
  WATCH_TTY=1
  trap status_tty_restore EXIT
  # deferred signals: the trap only sets a flag — the input loop maps it onto
  # the ordinary quit path, so the kill/restore work never runs in signal
  # context (bash 3.2 re-entering wait/process-sub inside a trap segfaults)
  trap 'WATCH_SIG=1' INT TERM HUP
  trap 'WATCH_RESIZE=1' WINCH
  tput smcup 2>/dev/null || printf '\033[?1049h' # alt screen: repaints stay out of scrollback
  tput civis 2>/dev/null || true                # TERM=dumb has no civis — degrade, don't die under set -e
  stty -icanon -echo 2>/dev/null      # VMIN=1 VTIME=0; ISIG kept — ^C stays a signal
  printf '\033[2J'
  # private TMPDIR for the watch's lifetime: every mktemp downstream (the snap,
  # worker .new/.done transfer files, and gather-internal recs/act/refresh tmps)
  # lands inside, so the EXIT trap removes them all even when a signal lands
  # mid-gather
  watch_tmpd="$(mktemp -d)"; WATCH_TMPD="$watch_tmpd"; TMPDIR="$watch_tmpd"; export TMPDIR
  snap="$(mktemp)"; WATCH_SNAP="$snap"; KEYBUF=''
  w_new="$snap.new"; w_done="$snap.done"
  skel="$(mktemp)"; status_skeleton >"$skel" 2>/dev/null || : >"$skel"
  [[ "$every_i" =~ ^[0-9]+$ ]] || every_i=5   # garbage interval -> the -w default
  every_i=$((10#$every_i))                    # digits only, or 008 trips octal math
  [ "$every_i" -lt 1 ] && every_i=1
  g_to="${PR_AGENT_GATHER_TIMEOUT:-60}"       # worker bound — env-tunable, not a
  [[ "$g_to" =~ ^[0-9]+$ ]] || g_to=60; g_to=$((10#$g_to)); [ "$g_to" -lt 1 ] && g_to=60
  # safe ST_* defaults so status_view can paint an empty frame even when no
  # snapshot (or skeleton) has ever built (e.g. jq unusable — q must still work)
  ST_HEAD=() ST_TAIL=() ST_TBL=() ST_FOOT='' ST_MODE=empty ST_GUTTER=0
  ST_VREG=0 ST_MAXVOFF=0 ST_MAXHOFF=0 ST_VOFF=0 ST_HOFF=0
  while true; do
    # refresh deadline -> spawn the one allowed worker (snap.new + snap.done is
    # the transfer mechanism: nothing reads the new snapshot before .done lands)
    if [ "$gather" -eq 1 ] && [ -z "$w_pid" ]; then
      rm -f "$w_new" "$w_done"
      ( set +e
        status_gather 30 >"$w_new" 2>/dev/null
        echo "$?" >"$w_done.tmp"; mv -f "$w_done.tmp" "$w_done" 2>/dev/null || true
      ) </dev/null &
      w_pid=$!; WATCH_WORKER="$w_pid"
      w_deadline=$(( $(date +%s) + g_to ))
      next_gather=$(( $(date +%s) + every_i ))
      gather=0; rebuild=1                    # repaint now: footer flips to refreshing
    fi
    # adopt a completed snapshot, or bound out a worker that overran its deadline
    if [ -n "$w_pid" ] && [ -f "$w_done" ]; then
      w_rc="$(cat "$w_done" 2>/dev/null || echo 1)"; rm -f "$w_done"
      wait "$w_pid" 2>/dev/null || true; w_pid=''; WATCH_WORKER=''
      old_order="${ST_REC_N[*]-}"            # the order the user last saw — the
      if [ "$w_rc" = "0" ] && [ -s "$w_new" ] && snapshot_valid "$w_new"; then
        mv -f "$w_new" "$snap"               # eviction fallback walks it on refresh
        have_snap=1; last_fail=0
      else
        rm -f "$w_new"; last_fail="$(date +%s)"
      fi
      next_gather=$(( $(date +%s) + every_i )); rebuild=1; aremode=refresh
    elif [ -n "$w_pid" ] && [ "$(date +%s)" -ge "$w_deadline" ]; then
      worker_kill "$w_pid"; w_pid=''; WATCH_WORKER=''
      rm -f "$w_new" "$w_done"; last_fail="$(date +%s)"
      next_gather=$(( $(date +%s) + every_i )); rebuild=1
    fi
    cols="$(term_cols)"; rows="$(term_lines)"
    if [ "$WATCH_RESIZE" = "1" ]; then WATCH_RESIZE=0; rebuild=1; aremode=resize
    elif [ "$cols" != "$last_cols" ] || [ "$rows" != "$last_rows" ]; then
      [ -n "$last_cols" ] && { rebuild=1; aremode=resize; }   # WINCH missed — geometry moved
    fi
    last_cols="$cols"; last_rows="$rows"
    # the refresh-state word for the footer: skeleton until first data, then
    # live/refreshing/stale as workers land, run, and miss
    if [ "$have_snap" -eq 0 ]; then
      [ "$last_fail" -gt 0 ] && live=retry || live=loading
    elif [ -n "$w_pid" ]; then live=refreshing
    elif [ "$last_fail" -gt 0 ]; then live=stale
    else live=live; fi
    if [ "$rebuild" -eq 1 ]; then
      psnap=''
      [ "$have_snap" -eq 1 ] && psnap="$snap"
      [ -z "$psnap" ] && [ -s "$skel" ] && snapshot_valid "$skel" && psnap="$skel"
      if [ -n "$psnap" ]; then
        status_table "$psnap" "$cols" "$rows" "$every_i" "$live"
        voff="$(status_anchor "$ANCHOR_N" "$ANCHOR_D" "$([ "$aremode" = resize ] && echo "$ANCHOR_C" || echo 0)" "$old_order" "$voff")"
      fi
      rebuild=0
    fi
    # status_view runs in $() — its ST_HOFF/ST_VOFF clamps die in the subshell,
    # so the watch clamps the locals itself and republishes the applied values
    # (anchor_update and any later meta read ST_VOFF for the visible window)
    [ "$hoff" -lt 0 ] 2>/dev/null && hoff=0
    [ "$hoff" -gt "${ST_MAXHOFF:-0}" ] 2>/dev/null && hoff=${ST_MAXHOFF:-0}
    [ "$voff" -lt 0 ] 2>/dev/null && voff=0
    [ "$voff" -gt "${ST_MAXVOFF:-0}" ] 2>/dev/null && voff=${ST_MAXVOFF:-0}
    frame="$(status_view "$cols" "$every_i" "$hoff" "$voff")"
    ST_HOFF="$hoff"; ST_VOFF="$voff"; anchor_update
    clipped="$(printf '%s\n' "$frame" | cell_ops clip -v cols="$cols" -v rows="$rows")"
    if [[ "$clipped" == *$'\x02'* ]]; then
      clip_hint="make the terminal taller"
      [ "$TABLE_ROWS" -gt 0 ] && clip_hint="lower TABLE_ROWS or make the terminal taller"
      frame="${clipped%%$'\x02'*}"
      frame+="$(trunc "${C_DIM}… ${clipped##*$'\x02'} more lines — ${clip_hint}${C_RESET}" "$cols")"
    else frame="$clipped"; fi
    printf '\033[H%s\033[0m\033[J' "${frame//$'\n'/$'\033[K\n'}"
    while true; do                        # input phase: keys until a repaint,
      status_key                          # resize, worker completion/bound, or
      [ "${WATCH_SIG:-0}" = "1" ] && KEY=quit   # refresh deadline breaks the phase
      case "$KEY" in eof|quit)            # a caught signal quits like q — worker
        [ -n "$w_pid" ] && { worker_kill "$w_pid"; w_pid=''; WATCH_WORKER=''; }
        rm -f "$snap"; return 0 ;; esac   # killed + tty restored, never in a trap
      # apply the key's offset move first so an event break can't swallow it;
      # then worker events and the absolute refresh deadline break BEFORE a
      # plain nav repaint — a sustained key stream must not postpone them
      local nav=0
      key_nav "$KEY" && nav=1
      [ "${WATCH_RESIZE:-0}" = "1" ] && break
      [ -n "$w_pid" ] && [ -f "$w_done" ] && break        # adopt on the next pass
      [ -n "$w_pid" ] && [ "$(date +%s)" -ge "$w_deadline" ] && break
      # deadline breaks only when no worker is out — otherwise this check would
      # fire every pass while a slow gather runs, spinning the repaint loop
      [ -z "$w_pid" ] && [ "$(date +%s)" -ge "$next_gather" ] && { gather=1; break; }
      # nav key → repaint; queued repeats surface on the next iterations —
      # a pending byte makes read -n1 return instantly, so bursts process
      # at full speed without a poll primitive (bash 3.2 has none)
      [ "$nav" -eq 1 ] && break
    done
  done
}

render_status() { # ttl [term-rows [watch-every]] -> status screen: gather (side effects) → snapshot → pure layout
  if ! need_repo 2>/dev/null; then
    printf '%s\n' "${C_BOLD}${C_BLUE}pr-agent${C_RESET}  ${C_DIM}○ never started for this repo${C_RESET}" \
      "cd into a repo and run ${C_BOLD}pr-agent on${C_RESET}"
    return 0
  fi
  local snap rc=0
  snap="$(mktemp)"
  # the gather is silent for as long as the live gh fetch takes — a one-line
  # stderr note keeps an interactive terminal from reading as hung (it stays
  # above the frame; piped stderr is not a terminal and gets nothing)
  [ -t 2 ] && printf '%s\n' "${C_DIM}… gathering status${C_RESET}" >&2
  status_gather "$1" >"$snap" || rc=$?
  if [ "$rc" -eq 0 ]; then status_layout "$snap" "${COLS:-$(term_cols)}" "${2:-}" "${3:-}" || rc=$?; fi
  rm -f "$snap"
  return "$rc"
}

cmd_status() {
  setup_colors
  case "${1:-}" in
    -w|--watch)
      apply_status_defaults watch
      local every="${2:-5}"
      if status_interactive && need_repo 2>/dev/null; then
        status_watch "$every"
      else
        # one readable noninteractive snapshot — no cursor-control bytes, no key
        # waits. Covers redirected streams, missing controls, unwatched repos
        COLS="$(term_cols)"; render_status 30
      fi ;;
    *) COLS="$(term_cols)"; apply_status_defaults plain; render_status 0 ;;
  esac
}

usage() { sed -n '2,/^$/p' "$SELF" | sed -e '/^set /d' -e 's/^# \{0,1\}//'; exit "${1:-1}"; }

