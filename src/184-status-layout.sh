# --- status layout ----------------------------------------------------------------
review_cell() { # reviewDecision isDraft -> sets CELL_T / CELL_C
  if [ "$2" = "true" ]; then CELL_T="draft"; CELL_C="$C_DIM"; return; fi
  case "$1" in
    APPROVED)          CELL_T="✓ approved";     CELL_C="$C_GREEN" ;;
    CHANGES_REQUESTED) CELL_T="✗ changes req."; CELL_C="$C_RED" ;;
    REVIEW_REQUIRED)   CELL_T="◷ needs review"; CELL_C="$C_YELLOW" ;;
    *)                 CELL_T="— no review";    CELL_C="$C_DIM" ;;
  esac
}

state_cell() { # pr gh_state pending -> sets CELL_T / CELL_C and records hint buckets.
               # Pure: reads the record's S_* inputs captured by status_gather
               # (S_AGENT/S_STARTED, S_WTB/S_SB/S_SP, S_SKIP, S_FC, S_RETRYUP, S_GAVEUP,
               # S_ROUNDS) — no marker probes, no map/seen/prs reads.
  local pr="$1" fnow
  case "${S_AGENT:-}" in
    working)
      fnow="${SNOW:-$(date +%s)}"
      CELL_T="↻ agent working $(fmt_ago $(( fnow - S_STARTED )))"; CELL_C="$C_YELLOW$C_BOLD"
      H_WORKING+=" $pr"; return ;;
    interrupted) CELL_T="✗ run interrupted"; CELL_C="$C_RED"; H_DIED+=" $pr"; return ;;
    reading)     CELL_T="↻ reading feedback"; CELL_C="$C_YELLOW"; return ;;
  esac
  case "$2" in
    MERGED) CELL_T="merged — done"; CELL_C="$C_DIM"; return ;;
    CLOSED) CELL_T="closed"; CELL_C="$C_DIM"; return ;;
  esac
  # blocked beats the sync cells — no agent can run while the branch sits in the main checkout;
  # both stay above skip_reason — sync_blocked is a sticky needs-you state for PRs the watcher skips
  if [ "$S_WTB" = "1" ]; then CELL_T="⚠ worktree blocked"; CELL_C="$C_YELLOW"; H_BLOCKED+=" $pr"; return; fi
  if [ "$S_SB" = "1" ]; then CELL_T="✗ main-sync failed — needs you"; CELL_C="$C_RED"; H_SYNCFAIL+=" $pr"; return; fi
  if [ "$S_SP" = "1" ]; then CELL_T="● behind base — sync queued"; CELL_C="$C_CYAN$C_BOLD"; H_PENDING+=" $pr"; return; fi
  case "$S_SKIP" in
    paused)        CELL_T="⏸ paused"; CELL_C="$C_YELLOW"; H_PAUSED+=" $pr"; return ;;
    "round limit") CELL_T="⏸ hit $MAX_ROUNDS-round limit"; CELL_C="$C_RED"; H_LIMIT+=" $pr"; return ;;
    approved)      CELL_T="✓ approved — stopped"; CELL_C="$C_GREEN"; return ;;
  esac
  if [ "${3:-0}" -gt 0 ]; then
    if [ "$S_FC" -gt 0 ]; then
      CELL_T="✗ failed $S_FC/$MAX_FAILS, retrying"; CELL_C="$C_RED"; H_FAILED+=" $pr"
    else
      CELL_T="● $3 new item$([ "$3" -gt 1 ] && echo s || true)"; CELL_C="$C_CYAN$C_BOLD"
    fi
    H_PENDING+=" $pr"; return
  fi
  if [ "$S_RETRYUP" = "1" ]; then CELL_T="✗ review bot failing"; CELL_C="$C_RED"; H_BOTFAIL+=" $pr"; return; fi
  if [ "$S_GAVEUP" = "1" ]; then CELL_T="✗ gave up — needs you"; CELL_C="$C_RED"; H_GAVEUP+=" $pr"; return; fi
  if [ "$S_ROUNDS" -eq 0 ]; then CELL_T="· waiting for review"; CELL_C="$C_DIM"; return; fi
  CELL_T="✓ all feedback handled"; CELL_C="$C_GREEN"
}

recent_event_groups() { # -> watch.log events as collapsed "count<TAB>raw line" groups, oldest first
  { grep -E '^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\] ' "$LOG_FILE" 2>/dev/null || true; } \
    | awk '{ m = substr($0, 23) }
           m == pm { c++; pl = $0; next }
           NR > 1  { print c "\t" pl }
                   { pm = m; pl = $0; c = 1 }
           END     { if (pl != "") print c "\t" pl }'
}

recent_events() { # n width -> last n collapsed groups (on stdin) formatted as activity lines
  local today re='^PR #([0-9]+): (.*)$' cnt line ts msg when tag style
  today="$(date -r "${SNOW:-$(date +%s)}" +%F 2>/dev/null || date +%F)"
  tail -n "$1" \
    | while IFS=$'\t' read -r cnt line; do
        ts="${line:1:19}" msg="${line:22}" tag='' style=''
        if [ "${ts:0:10}" = "$today" ]; then when="${ts:11:5}"
        else when="$(date -j -f %Y-%m-%d "${ts:0:10}" '+%b %d' 2>/dev/null) ${ts:11:5}"; fi
        if [[ "$msg" =~ $re ]]; then tag="#${BASH_REMATCH[1]}"; msg="${BASH_REMATCH[2]}"; fi
        msg="$(printf '%s' "$msg" | sed -E \
          -e 's/^resuming session ([^ ]+) in .*/resumed agent session \1/' \
          -e 's/^starting new session in .*/started a new agent session/' \
          -e 's/^round done at .*/round finished ✓/' \
          -e 's/^1 new feedback item\(s\) since .*/1 new comment → agent started/' \
          -e 's/^([0-9]+) new feedback item\(s\) since .*/\1 new comments → agent started/' \
          -e 's/^mapped to session /linked to session /' \
          -e 's/^watcher started \(.*(interval=|every )([0-9]+)s.*/watcher started (polls every \2s)/' \
          -e 's/^skipped — session busy.*/skipped: session busy, feedback kept pending/')"
        case "$msg" in
          *finished*|*handled*|*[Aa]pproved*|*reachable*) style="$C_GREEN" ;;
          *fail*|*"gave up"*|*WARNING*|*limit*|*"couldn't"*) style="$C_RED" ;;
          *"new item"*|*comment*|*instruction*) style="$C_CYAN" ;;
          *session*|*skipped*|*paused*) style="$C_YELLOW" ;;
          *) style="$C_DIM" ;;
        esac
        [ "$cnt" -gt 1 ] && msg="$msg (×$cnt)"
        printf '  %s  %s  %s\n' "${C_DIM}$(pad "$when" 12)${C_RESET}" "${C_BOLD}$(pad "$tag" 5)${C_RESET}" \
          "${style}$(trunc "$msg" $(( $2 - 25 )))${C_RESET}"
      done
}

render_hint() { # running -> one contextual "what now" line
  local hint
  if [ "$1" -eq 0 ] && [ -n "$H_PENDING" ]; then
    hint="${C_YELLOW}⚠ watcher is off — new feedback on $(hash_list "$H_PENDING") won't be handled.${C_RESET} Start it: ${C_BOLD}pr-agent on${C_RESET}  (or once: ${C_BOLD}pr-agent run $(first_of "$H_PENDING")${C_RESET})"
  elif [ -n "$H_SYNCFAIL" ]; then
    hint="${C_RED}✗ $(hash_list "$H_SYNCFAIL"): couldn't sync the branch with the base ${MAX_FAILS}× in a row.${C_RESET} See ${C_BOLD}pr-agent logs $(first_of "$H_SYNCFAIL")${C_RESET} — retry with ${C_BOLD}pr-agent sync --apply${C_RESET}"
  elif [ -n "$H_GAVEUP" ]; then
    hint="${C_RED}✗ $(hash_list "$H_GAVEUP"): agent failed ${MAX_FAILS}× in a row and was escalated on the PR.${C_RESET} See ${C_BOLD}pr-agent logs $(first_of "$H_GAVEUP")${C_RESET}, then ${C_BOLD}pr-agent run $(first_of "$H_GAVEUP") --force${C_RESET} or fix by hand"
  elif [ -n "$H_BOTFAIL" ]; then
    hint="${C_RED}✗ $(hash_list "$H_BOTFAIL"): the review run failed ${RETRY_MAX}× in a row — pr-agent stopped pinging the bot.${C_RESET} Check the bot, then ${C_BOLD}pr-agent retry $(first_of "$H_BOTFAIL")${C_RESET} — or clear its state: ${C_BOLD}pr-agent reset $(first_of "$H_BOTFAIL")${C_RESET}"
  elif [ -n "$H_LIMIT" ]; then
    hint="${C_RED}⏸ $(hash_list "$H_LIMIT") hit the $MAX_ROUNDS-round limit — the review loop may not be converging.${C_RESET} Continue once: ${C_BOLD}pr-agent run $(first_of "$H_LIMIT")${C_RESET}, or ${C_BOLD}pr-agent attach $(first_of "$H_LIMIT")${C_RESET}"
  elif [ -n "$H_BLOCKED" ]; then
    if [ "$1" -eq 0 ]; then
      hint="${C_YELLOW}⚠ $(hash_list "$H_BLOCKED") blocked — the PR branch is checked out in the main checkout, so no worktree can be made.${C_RESET} Switch that branch, then run it by hand: ${C_BOLD}pr-agent run $(first_of "$H_BLOCKED")${C_RESET}"
    else
      hint="${C_YELLOW}⚠ $(hash_list "$H_BLOCKED") blocked — the PR branch is checked out in the main checkout, so no worktree can be made.${C_RESET} Switch that branch; it proceeds $NEXT_POLL"
    fi
  elif [ -n "$H_DIED" ]; then
    hint="${C_RED}✗ agent run on $(hash_list "$H_DIED") was interrupted.${C_RESET} It retries on the next poll — see ${C_BOLD}pr-agent logs $(first_of "$H_DIED")${C_RESET}"
  elif [ -n "$H_FAILED" ]; then
    hint="${C_RED}✗ last agent run on $(hash_list "$H_FAILED") failed.${C_RESET} It retries $NEXT_POLL — see ${C_BOLD}pr-agent logs $(first_of "$H_FAILED")${C_RESET}"
  elif [ -n "$H_WORKING" ]; then
    hint="${C_YELLOW}↻ agent is addressing feedback on $(hash_list "$H_WORKING").${C_RESET} Follow along: ${C_BOLD}pr-agent logs $(first_of "$H_WORKING") -f${C_RESET}  · steer: ${C_BOLD}pr-agent attach $(first_of "$H_WORKING")${C_RESET}"
  elif [ -n "$H_PENDING" ]; then
    hint="${C_CYAN}● $(hash_list "$H_PENDING") will be picked up $NEXT_POLL.${C_RESET} Or now: ${C_BOLD}pr-agent run $(first_of "$H_PENDING")${C_RESET}"
  elif [ -n "$H_PAUSED" ]; then
    hint="${C_YELLOW}⏸ $(hash_list "$H_PAUSED") paused.${C_RESET} Resume: ${C_BOLD}pr-agent resume $(first_of "$H_PAUSED")${C_RESET}"
  elif [ "$1" -eq 0 ]; then
    hint="${C_DIM}watcher is off, nothing pending.${C_RESET} Start watching: ${C_BOLD}pr-agent on${C_RESET}"
  else
    hint="${C_GREEN}✓ all caught up${C_RESET} — waiting for new review feedback"
  fi
  printf '%s\n' "$hint"
}

status_table() { # snapshot-file cols [term-rows [watch-every [live]]] -> builds the frame's
                  # fixed and scrollable parts into ST_* globals. Pure — renders only
                  # from the snapshot: no gh/Devin calls, no worktree probes, no
                  # config/map/seen writes, so repaints and resizes may rebuild it
                  # freely. ST_HEAD/ST_TAIL = the fixed frame lines (chrome above and
                  # below the table — header, activity, hint); ST_FOOT = the
                  # unterminated -w footer; ST_TBL = the full logical table (top rule
                  # block + every body row + bottom rule) composed at its own width:
                  # core columns at measured cell widths (never squeezed or dropped),
                  # TITLE at min(widest title, cols − gutter) when TITLE_W=0, the pin
                  # verbatim otherwise. The scroll geometry lands in ST_GUTTER,
                  # ST_LOGIW, ST_BODYLINES, ST_VREG (the record-region height — the
                  # rows left for body lines once fixed chrome is paid, activity
                  # shrinking first), ST_MAXVOFF/ST_MAXHOFF; the record anchors come
                  # back as ST_REC_N/ST_REC_B/ST_REC_C/ST_REC_F (+ ST_MORE* cap row).
                  # ST_MODE: table | empty | compact. All settings read the snapshot's
                  # cfg block, never the process env; the clock freezes to .now.
                  # `live` is the watch's refresh state — live|refreshing|stale|
                  # loading|retry — it only shapes the -w footer; plain callers
                  # leave it empty.
  local snap="$1" cols="$2" term_rows="${3:-}" every="${4:-}" live="${5:-}"
  snapshot_valid "$snap" || die "status snapshot incomplete — gather it again"

  # resolved settings + clock frozen to the snapshot so repeated paints stay identical
  local SNOW repo_n upd gh_err watch_lbl w_run w_pid w_launchd w_cyc w_last
  local loading p_ts m_ts
  local PERM_MODE INTERVAL CONCURRENCY MAX_ROUNDS MAX_FAILS RETRY_MAX \
        TABLE_ROWS ACTIVITY_LINES TITLE_W TITLE_LINES reacts extras
  # \x1f is a non-whitespace IFS — empty fields survive the read (tab would collapse them)
  IFS=$'\x1f' read -r SNOW repo_n upd gh_err watch_lbl w_run w_pid w_launchd w_cyc w_last INTERVAL \
                  loading p_ts m_ts \
    <<<"$(jq -r '[.now, .repo, .update, (.gh_error | tostring), .watch,
                 (.watcher.running | tostring), .watcher.pid, (.watcher.launchd | tostring),
                 (.watcher.cycle_active | tostring), (.watcher.last_cycle | tostring),
                 (.watcher.interval | tostring), ((.loading // false) | tostring),
                 ((.pending_ts // 0) | tostring), ((.models_ts // 0) | tostring)] | join("\u001f")' "$snap")"
  IFS=$'\x1f' read -r PERM_MODE extras CONCURRENCY MAX_ROUNDS MAX_FAILS RETRY_MAX reacts \
                 TABLE_ROWS ACTIVITY_LINES TITLE_W TITLE_LINES \
    <<<"$(jq -r '[.cfg.perm_mode, .cfg.extras, (.cfg.concurrency | tostring),
                  (.cfg.max_rounds | tostring), (.cfg.max_fails | tostring),
                  (.cfg.retry_max | tostring), .cfg.reacts, (.cfg.table_rows | tostring),
                  (.cfg.activity_lines | tostring), (.cfg.title_w | tostring),
                  (.cfg.title_lines | tostring)] | join("\u001f")' "$snap")"

  local running=0 badge poll next
  [ "$w_run" = "true" ] && running=1
  H_PENDING='' H_FAILED='' H_GAVEUP='' H_DIED='' H_WORKING='' H_PAUSED='' H_LIMIT='' H_BOTFAIL='' H_SYNCFAIL='' H_BLOCKED='' NEXT_POLL="on the next poll"
  if [ "$running" -eq 1 ]; then
    badge="${C_GREEN}${C_BOLD}● watching${C_RESET}${C_DIM} (pid $w_pid$([ "$w_launchd" = "true" ] && echo ", launchd" || true))${C_RESET}"
    if [ "$w_cyc" = "true" ]; then
      poll="${C_YELLOW}polling GitHub now${C_RESET}"; NEXT_POLL="in the current poll"
    elif [ "$w_last" -gt 0 ] 2>/dev/null; then
      next=$(( w_last + INTERVAL - SNOW ))
      if [ "$next" -le 0 ]; then poll="next poll any second"; NEXT_POLL="any second"
      else poll="next poll in ${C_BOLD}$(fmt_ago "$next")${C_RESET}"; NEXT_POLL="on the next poll (in $(fmt_ago "$next"))"; fi
    else
      poll="first poll starting"
    fi
  else
    badge="${C_RED}${C_BOLD}○ stopped${C_RESET}"
    if [ "$w_last" -gt 0 ] 2>/dev/null; then poll="last poll $(fmt_rel "$w_last")"; else poll="never polled"; fi
  fi

  local line1 line2 gherr_line='' foot_line='' act_hdr=''
  line1="${C_BOLD}${C_BLUE}pr-agent v${VERSION}${C_RESET}  ${badge}   ${C_BOLD}${repo_n}${C_RESET}${upd:+ ${C_YELLOW}· update v$upd${C_RESET}}"
  line2="${C_DIM}watching ${watch_lbl} · every $(fmt_dur "$INTERVAL") · mode ${PERM_MODE}${extras} · ${CONCURRENCY} parallel · max ${MAX_ROUNDS} rounds · reacts to ${reacts} · ${C_RESET}${poll}"
  [ "$gh_err" = "true" ] && gherr_line="${C_YELLOW}⚠ couldn't reach GitHub — showing cached data (check: gh auth status)${C_RESET}"

  if [ -n "$every" ]; then   # -w: the live footer doubles as the fixed controls
    # `updated` reports the snapshot's own clock (data time), not the paint's —
    # a stale or refreshing frame must not look freshly fetched. `live` comes
    # from the watch: refreshing while a worker is out, stale when the last
    # attempt failed or hit its bound, loading/retry before the first data.
    local ftime data_age p_age m_age fresh
    ftime="$(date -r "$SNOW" +%H:%M:%S 2>/dev/null || date +%H:%M:%S)"
    data_age=$(( $(date +%s) - SNOW )); [ "$data_age" -lt 0 ] && data_age=0
    case "$live" in
      loading)    foot_line="${C_DIM}… gathering status${C_RESET}${C_DIM} · refresh ${every}s${C_RESET}" ;;
      retry)      foot_line="${C_YELLOW}⚠ gather failed — retrying${C_RESET}" ;;
      refreshing) foot_line="${C_DIM}live · refresh ${every}s${C_RESET}" ;;
      stale)      foot_line="${C_YELLOW}⚠ refresh failed${C_RESET}" ;;
      *)          foot_line="${C_DIM}live · refresh ${every}s · updated ${ftime}${C_RESET}" ;;
    esac
    # the controls are the footer's fixed half — they land before the variable
    # state/cache notes so trunc drops a note, never the help, in exactly the
    # annotated states where the help matters most (annotated bases stay short
    # so base + controls + the state note still fit at 80 cols)
    foot_line+="${C_DIM} · ${C_BOLD}↑↓/jk ←→/hl PgUp/PgDn g/G 0/\$${C_RESET}${C_DIM} · ${C_BOLD}q${C_RESET}${C_DIM} quit${C_RESET}"
    case "$live" in
      refreshing) foot_line+="${C_DIM} · ${C_CYAN}↻ refreshing${C_RESET}" ;;
      stale)      foot_line+="${C_DIM} · data $(fmt_ago "$data_age") old${C_RESET}" ;;
    esac
    # freshness notes for the shared caches: past ~2 refresh cycles old means
    # the bounded refresh couldn't replace them and prior data is being shown.
    # A cycle is the slower of the watch interval and the caches' own 30s ttl —
    # under -w N the caches legitimately age to N between gathers, so a flat
    # 60s would flag a healthy -w 300 for most of every cycle.
    fresh=60
    [[ "$every" =~ ^[0-9]+$ ]] && [ "$every" -gt 30 ] 2>/dev/null && fresh=$(( 2 * every ))
    p_age=0; m_age=0
    [ "${p_ts:-0}" -gt 0 ] 2>/dev/null && p_age=$(( $(date +%s) - p_ts ))
    [ "${m_ts:-0}" -gt 0 ] 2>/dev/null && m_age=$(( $(date +%s) - m_ts ))
    case "$live" in
      loading|retry) ;;
      *) [ "$p_age" -gt "$fresh" ] 2>/dev/null && \
           foot_line+="${C_DIM} · counts $(fmt_ago "$p_age") old${C_RESET}"
         [ "$m_age" -gt "$fresh" ] 2>/dev/null && \
           foot_line+="${C_DIM} · model $(fmt_ago "$m_age") old${C_RESET}" ;;
    esac
  fi                           # line — kept short so it stays one physical line
  if [ "$ACTIVITY_LINES" -gt 0 ]; then
    act_hdr="${C_BOLD}recent activity${C_RESET}${C_DIM}  (full log: pr-agent logs · agent transcript: pr-agent logs N)${C_RESET}"
  fi

  # records arrive in status_prs order (most recent activity first); the two passes
  # below draw open first, done dimmed — each row's TSV is re-parsed per pass
  local -a lines=()
  local l
  while IFS= read -r l; do lines+=( "$l" ); done \
    < <(jq -r '.prs[] | [(.n // 0), (.state // ""), (.title // "" | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")),
                        (.review // ""), ((.draft // false) | tostring),
                        ((.pending // 0) | tostring), ((.rounds // 0) | tostring),
                        ((.fail_count // 0) | tostring),
                        (.gave_up // ""), (.retry_gave_up // ""), (.worktree_blocked // ""),
                        (.sync_blocked // ""), (.sync_pending // ""),
                        (.skip // ""), (.agent // ""), ((.agent_started // 0) | tostring),
                        (.session_id // ""),
                        (.last_run // 0 | if . == 0 then "" else tostring end),
                        (.model // "")] | join("\u001f")' "$snap")

  # one pass in draw order (open first, done dimmed): caches each row's cells
  # and fills the H_* hint buckets so the hint sees every PR, visible or not
  local -a order=() ostate=() obase=() ort=() orc=() ost=() osc=() otit=() ornd=() omdl=() olrd=() osidd=()
  local num state title review draft pending rounds fc gu rgu wtb sb sp skip agent astarted sid lrun model
  local pass base rt rc
  if [ "${#lines[@]}" -gt 0 ]; then   # bash 3.2 set -u: "${arr[@]}" on an empty array is unbound
  for pass in open done; do
    for l in "${lines[@]}"; do
      IFS=$'\x1f' read -r num state title review draft pending rounds fc gu rgu wtb sb sp \
                      skip agent astarted sid lrun model <<<"$l"
      if [ "$pass" = open ]; then [ "$state" = OPEN ] || continue; base=''
      else [ "$state" != OPEN ] || continue; base="$C_DIM"; fi
      review_cell "$review" "$draft"; rt="$CELL_T" rc="$CELL_C"
      S_AGENT="$agent" S_STARTED="$astarted" S_WTB="$wtb" S_SB="$sb" S_SP="$sp" \
      S_SKIP="$skip" S_FC="$fc" S_RETRYUP="$rgu" S_GAVEUP="$gu" S_ROUNDS="$rounds"
      state_cell "$num" "$state" "$pending"
      order+=( "$num" ); ostate+=( "$state" ); obase+=( "$base" )
      ort+=( "$rt" ); orc+=( "$rc" ); ost+=( "$CELL_T" ); osc+=( "$CELL_C" )
      otit+=( "$(title_disp "$title")" )   # conventional-commit prefix dropped
      ornd+=( "$rounds" )
      if [ -n "$model" ]; then omdl+=( "$model" )
      elif [ -n "$sid" ]; then omdl+=( unknown )   # session mapped, no verified evidence
      else omdl+=( '—' ); fi                       # no session — the em-dash case
      olrd+=( "$(fmt_rel "$lrun")" ); osidd+=( "${sid:-—}" )   # empty session display value is —
    done
  done
  fi
  local hint_line; hint_line="$(render_hint "$running" || true)"

  if [ -n "$term_rows" ]; then
    # bounded output never leans on terminal soft-wrap — every chrome line is
    # hard-clipped to the viewport (activity events already size to cols)
    line1="$(trunc "$line1" "$cols")"; line2="$(trunc "$line2" "$cols")"
    hint_line="$(trunc "$hint_line" "$cols")"
    [ -n "$gherr_line" ] && gherr_line="$(trunc "$gherr_line" "$cols")"
    [ -n "$foot_line" ] && foot_line="$(trunc "$foot_line" "$cols")"
  fi

  # the frame is assembled from parts: ST_HEAD fixed chrome, ST_TBL the full
  # logical table (top rule block + every body line + bottom rule), ST_TAIL the
  # blank/activity/hint block; ST_FOOT carries the unterminated -w footer
  ST_MODE=table; ST_HEAD=() ST_TAIL=() ST_TBL=() ST_FOOT="$foot_line"
  ST_REC_N=() ST_REC_B=() ST_REC_C=() ST_REC_F=(); ST_MORE='' ST_MORE_F=0 ST_MORE_B=0
  ST_GUTTER=0 ST_LOGIW=0 ST_TITLE_W=0 ST_SPAN_W=0 ST_PROJECTED=0
  ST_COLS="$cols" ST_TABLE_ROWS="$TABLE_ROWS" ST_TITLE_LINES="$TITLE_LINES" ST_NRECS="${#order[@]}"
  ST_BODYLINES=0 ST_VREG=0 ST_MAXVOFF=0 ST_MAXHOFF=0
  local act_n="$ACTIVITY_LINES"

  if [ "$cols" -lt 30 ] || { [ -n "$term_rows" ] && [ "$term_rows" -lt 8 ]; }; then
    # compact safe state — a full grid can't stay bounded below ~30×8; chrome is
    # suppressed too (a wrapped hint alone would eat the budget)
    ST_MODE=compact; ST_FOOT=''
    ST_HEAD=( "$(trunc "$line1" "$cols")$C_RESET"
              "$(trunc "${C_YELLOW}terminal too small${C_RESET}${C_DIM} — need ≥30 cols × ≥8 rows${C_RESET}" "$cols")"
              "${C_DIM}${#order[@]} PR records tracked${C_RESET}" )
    return 0
  fi

  ST_HEAD=( "$line1" "$line2" )
  [ -n "$gherr_line" ] && ST_HEAD+=( "$gherr_line" )
  ST_HEAD+=( '' )

  if [ "${#lines[@]}" -eq 0 ]; then
    ST_MODE=empty   # defined no-anchor state: no records, no scroll geometry
    if [ "$loading" = "true" ]; then
      ST_HEAD+=( "$(trunc "${C_DIM}gathering status — the first snapshot is on its way…${C_RESET}" "$cols")" )
    else
      ST_HEAD+=( "$(trunc "${C_DIM}no PRs to show — no open non-draft PRs and no agent history yet${C_RESET}" "$cols")" )
    fi
  else
    # measure every cell once (headings included) — metadata columns get their true
    # content width so long agent states and model ids stay reachable off-screen
    # rather than silently truncated; lower-case tags carry per-record widths
    local meas tag wv
    local pr_w=4 rev_w=6 st_w=11 rnd_w=6 mdl_w=5 lrun_w=8 ses_w=7 title_max=5
    local -a cw_p=() cw_r=() cw_s=() cw_d=() cw_m=() cw_l=() cw_x=()
    meas="$( {
      printf 'P\tPR\nR\tREVIEW\nS\tAGENT STATE\nD\tROUNDS\nM\tMODEL\nL\tLAST RUN\nI\tSESSION\n'
      local mi
      for (( mi = 0; mi < ${#order[@]}; mi++ )); do   # cells count twice: once into the
        printf 'P\t#%s\np%s\t#%s\n' "${order[$mi]}" "$mi" "${order[$mi]}"   # column max,
        printf 'R\t%s\nr%s\t%s\n' "${ort[$mi]}" "$mi" "${ort[$mi]}"         # once per-cell
        printf 'S\t%s\ns%s\t%s\n' "${ost[$mi]}" "$mi" "${ost[$mi]}"
        printf 'D\t%s\nd%s\t%s\n' "${ornd[$mi]}" "$mi" "${ornd[$mi]}"
        printf 'M\t%s\nm%s\t%s\n' "${omdl[$mi]}" "$mi" "${omdl[$mi]}"
        printf 'L\t%s\nl%s\t%s\n' "${olrd[$mi]}" "$mi" "${olrd[$mi]}"
        printf 'I\t%s\nx%s\t%s\n' "${osidd[$mi]}" "$mi" "${osidd[$mi]}"
        printf 'T\t%s\n' "${otit[$mi]}"
      done
    } | cell_ops max )"
    while IFS=$'\t' read -r tag wv; do
      case "$tag" in
        P) pr_w=$wv ;; T) title_max=$wv ;; R) rev_w=$wv ;; S) st_w=$wv ;;
        D) rnd_w=$wv ;; M) mdl_w=$wv ;; L) lrun_w=$wv ;; I) ses_w=$wv ;;
        p*) cw_p[${tag#?}]=$wv ;; r*) cw_r[${tag#?}]=$wv ;; s*) cw_s[${tag#?}]=$wv ;;
        d*) cw_d[${tag#?}]=$wv ;; m*) cw_m[${tag#?}]=$wv ;; l*) cw_l[${tag#?}]=$wv ;;
        x*) cw_x[${tag#?}]=$wv ;;
      esac
    done <<<"$meas"

    # TITLE gets the largest useful width beside the frozen PR gutter: bounded by
    # real content and the viewport, never squeezed to fit the metadata columns —
    # those overflow into logical space (the projection clips them) instead
    local gutter=$(( pr_w + 4 ))                 # │␣PR␣│
    local usable_vp=$(( cols - gutter ))
    local title_w
    if [ "$TITLE_W" -gt 0 ]; then title_w=$TITLE_W; [ "$title_w" -lt 5 ] && title_w=5   # pin = logical width, floored at the TITLE heading
    else title_w=$title_max; [ "$title_w" -gt "$usable_vp" ] && title_w=$usable_vp; [ "$title_w" -lt 1 ] && title_w=1; fi

    COL_W=( "$pr_w" "$title_w" "$rev_w" "$st_w" "$rnd_w" "$mdl_w" )
    local -a hdr_args=( PR "$C_BOLD" 2 TITLE "$C_BOLD" 5 REVIEW "$C_BOLD" 6 "AGENT STATE" "$C_BOLD" 11 ROUNDS "$C_BOLD" 6 MODEL "$C_BOLD" 5 )
    local show_lastrun=0 show_session=0 i logi_w=0
    for i in "${COL_W[@]}"; do logi_w=$(( logi_w + i + 3 )); done; logi_w=$(( logi_w + 1 ))
    if [ $(( logi_w + lrun_w + 3 )) -le "$cols" ]; then   # optional columns only into
      show_lastrun=1; COL_W+=( "$lrun_w" ); logi_w=$(( logi_w + lrun_w + 3 ))   # genuine slack
      hdr_args+=( "LAST RUN" "$C_BOLD" 8 )
    fi
    if [ $(( logi_w + ses_w + 3 )) -le "$cols" ]; then
      show_session=1; COL_W+=( "$ses_w" ); logi_w=$(( logi_w + ses_w + 3 ))
      hdr_args+=( SESSION "$C_BOLD" 7 )
    fi
    local span_w=$(( logi_w - gutter - 3 ))   # merged TITLE..last content width (cap row)

    local shown hidden=0 hidden_open=0 cost k gherr_n=0 lnext bnext=0 drawn=0
    local title_lines="$TITLE_LINES"
    shown="${#order[@]}"
    # TABLE_ROWS counts records, not screen lines: 0 = every record renders
    # (scrolling reaches them all); a positive cap keeps the first N.
    # TITLE_LINES is a user/resolved cap — never shrunk to fit the screen.
    [ "$TABLE_ROWS" -gt 0 ] && [ "$TABLE_ROWS" -lt "$shown" ] && shown="$TABLE_ROWS"
    [ "$gh_err" = "true" ] && gherr_n=1
    lnext=$(( 2 + gherr_n + 1 + 3 + 1 ))   # first record's 1-based frame line: header(2) + gherr + blank + rules/header(3)

    local -a row=() crow=()
    ST_TBL+=( "$(draw_rule ┌ ┬ ┐)" )
    ST_TBL+=( "$(draw_row "${hdr_args[@]}")" )
    ST_TBL+=( "$(draw_rule ├ ┼ ┤)" )
    for (( i = 0; i < ${#order[@]}; i++ )); do
      num="${order[$i]}"
      if [ "$drawn" -lt "$shown" ]; then
        wrap "${otit[$i]}" "$title_w" "$title_lines"; cost=${#WRAP_LINES[@]}
        row=( "#$num" "$C_BOLD${obase[$i]}" "${cw_p[$i]}"
              "${WRAP_LINES[0]}" "${obase[$i]}" "${WRAP_W[0]}"
              "${ort[$i]}" "${orc[$i]}" "${cw_r[$i]}"
              "${ost[$i]}" "${osc[$i]}" "${cw_s[$i]}"
              "${ornd[$i]}" "${obase[$i]}" "${cw_d[$i]}"
              "${omdl[$i]}" "${obase[$i]}" "${cw_m[$i]}" )
        [ "$show_lastrun" -eq 1 ] && row+=( "${olrd[$i]}" "${obase[$i]}" "${cw_l[$i]}" )
        [ "$show_session" -eq 1 ] && row+=( "${osidd[$i]}" "$C_DIM" "${cw_x[$i]}" )
        ST_TBL+=( "$(draw_row "${row[@]}")" )
        for (( k = 1; k < cost; k++ )); do   # continuations: title text only, regular blank cells
          crow=( '' '' 0 "${WRAP_LINES[$k]}" "${obase[$i]}" "${WRAP_W[$k]}" '' '' 0 '' '' 0 '' '' 0 '' '' 0 )
          [ "$show_lastrun" -eq 1 ] && crow+=( '' '' 0 )
          [ "$show_session" -eq 1 ] && crow+=( '' '' 0 )
          ST_TBL+=( "$(draw_row "${crow[@]}")" )
        done
        ST_REC_N+=( "$num" ); ST_REC_B+=( "$bnext" ); ST_REC_C+=( "$cost" ); ST_REC_F+=( "$lnext" )
        lnext=$(( lnext + cost )); bnext=$(( bnext + cost ))
        drawn=$(( drawn + 1 ))
        continue
      fi
      [ "${ostate[$i]}" = OPEN ] && hidden_open=$(( hidden_open + 1 ))
      hidden=$(( hidden + 1 ))
    done
    if [ "$hidden" -gt 0 ]; then   # only reachable via an explicit TABLE_ROWS cap
      local more="… ${hidden} more"
      [ "$hidden_open" -gt 0 ] && more="$more ($hidden_open open)"
      ST_TBL+=( "$(draw_span "$more — TABLE_ROWS=$TABLE_ROWS" "$C_DIM" "$span_w" "$(cell_len "$more — TABLE_ROWS=$TABLE_ROWS")")" )
      ST_MORE="$hidden" ST_MORE_F="$lnext" ST_MORE_B="$bnext"
    fi
    ST_TBL+=( "$(draw_rule └ ┴ ┘)" )
    ST_BODYLINES=$(( ${#ST_TBL[@]} - 4 ))
    ST_GUTTER="$gutter" ST_LOGIW="$logi_w" ST_TITLE_W="$title_w" ST_SPAN_W="$span_w"
    [ -n "$every" ] && ST_PROJECTED=1
    ST_MAXHOFF=$(( logi_w - cols )); [ "$ST_MAXHOFF" -lt 0 ] && ST_MAXHOFF=0
  fi

  # vertical budget: the record region gets what remains once fixed chrome is
  # paid for — activity (header + events + its trailing blank) shrinks into the
  # leftovers before it could starve the body; no row budget keeps everything
  if [ -n "$term_rows" ]; then
    local fixed avail act_room
    fixed=$(( $(phys_lines "$line1" "$cols") + $(phys_lines "$line2" "$cols") + 2 + $(phys_lines "$hint_line" "$cols") ))   # +2: blank before table + blank before hint
    [ -n "$gherr_line" ] && fixed=$(( fixed + $(phys_lines "$gherr_line" "$cols") ))
    [ -n "$foot_line" ] && fixed=$(( fixed + 1 + $(phys_lines "$foot_line" "$cols") ))
    [ "$ST_MODE" = table ] && fixed=$(( fixed + 4 ))   # top rule block + bottom rule
    avail=$(( term_rows - 1 - fixed ))
    if [ "$ST_MODE" = table ]; then
      ST_VREG="$avail"; [ "$ST_VREG" -gt "$ST_BODYLINES" ] && ST_VREG="$ST_BODYLINES"; [ "$ST_VREG" -lt 1 ] && ST_VREG=1
      ST_MAXVOFF=$(( ST_BODYLINES - ST_VREG )); [ "$ST_MAXVOFF" -lt 0 ] && ST_MAXVOFF=0
      act_room=$(( avail - ST_VREG ))
    else act_room="$avail"; fi
    [ "$act_room" -lt 0 ] && act_room=0
    if [ "$ACTIVITY_LINES" -gt 0 ]; then
      act_n=$(( act_room - 2 )); [ "$act_n" -gt "$ACTIVITY_LINES" ] && act_n="$ACTIVITY_LINES"; [ "$act_n" -lt 0 ] && act_n=0
    fi
  else
    [ "$ST_MODE" = table ] && ST_VREG="$ST_BODYLINES"
  fi

  ST_TAIL+=( '' )
  if [ "$act_n" -gt 0 ]; then
    ST_TAIL+=( "$(trunc "$act_hdr" "$cols")" )
    local ev
    while IFS= read -r ev; do ST_TAIL+=( "$ev" ); done \
      < <(jq -r '.activity[]?' "$snap" | recent_events "$act_n" "$cols")
    ST_TAIL+=( '' )
  fi
  ST_TAIL+=( "$(trunc "$hint_line" "$cols")" )
}

status_view() { # cols every hoff voff -> one frame (stdout) composed from the ST_*
                # parts status_table left: fixed chrome verbatim; the table
                # projected through body window [voff, voff+ST_VREG) at cell
                # offset hoff between pinned top/bottom rules — plain mode
                # (empty every) prints the whole logical table. Both offsets
                # clamp into [0, ST_MAX*]; applied values land in ST_VOFF/ST_HOFF.
  local cols="$1" every="${2:-}" hoff="${3:-0}" voff="${4:-0}"
  ST_HOFF="${hoff:-0}"; ST_VOFF="${voff:-0}"
  [ "$ST_HOFF" -lt 0 ] 2>/dev/null && ST_HOFF=0
  [ "$ST_HOFF" -gt "$ST_MAXHOFF" ] && ST_HOFF="$ST_MAXHOFF"
  [ "$ST_VOFF" -lt 0 ] 2>/dev/null && ST_VOFF=0
  [ "$ST_VOFF" -gt "$ST_MAXVOFF" ] && ST_VOFF="$ST_MAXVOFF"
  [ "${#ST_HEAD[@]}" -gt 0 ] && printf '%s\n' "${ST_HEAD[@]}"
  if [ "$ST_MODE" = table ]; then
    if [ -n "$every" ]; then   # bounded viewport: rules stay pinned, the record
      local nb               # window slides between them, gutter frozen at hoff
      nb=$(( ${#ST_TBL[@]} - 1 ))
      { printf '%s\n' "${ST_TBL[@]:0:3}"
        printf '%s\n' "${ST_TBL[@]:$(( 3 + ST_VOFF )):$ST_VREG}"
        printf '%s\n' "${ST_TBL[$nb]}"
      } | cell_ops proj -v gutter="$ST_GUTTER" -v cols="$cols" -v off="$ST_HOFF"
    else
      printf '%s\n' "${ST_TBL[@]}"
    fi
  fi
  [ "${#ST_TAIL[@]}" -gt 0 ] && printf '%s\n' "${ST_TAIL[@]}"
  [ -n "$ST_FOOT" ] && printf '\n%s' "$ST_FOOT"
  return 0
}

status_meta() { # meta-out -> geometry + per-record anchors (jsonl) from the ST_*
                # state status_table/status_view left behind
  local out="$1" i
  { printf '%s\n' "{\"type\":\"geometry\",\"cols\":$ST_COLS,\"title_w\":$ST_TITLE_W,\"gutter\":$ST_GUTTER,\"logical_w\":$ST_LOGIW,\"hoff\":$ST_HOFF,\"voff\":$ST_VOFF,\"projected\":$ST_PROJECTED,\"span_w\":$ST_SPAN_W,\"title_lines\":$ST_TITLE_LINES,\"table_rows\":$ST_TABLE_ROWS,\"records\":$ST_NRECS,\"vreg\":$ST_VREG,\"body_lines\":$ST_BODYLINES,\"max_voff\":$ST_MAXVOFF,\"max_hoff\":$ST_MAXHOFF}"
    for (( i = 0; i < ${#ST_REC_N[@]}; i++ )); do
      printf '%s\n' "{\"n\":${ST_REC_N[$i]},\"line\":${ST_REC_F[$i]},\"bline\":${ST_REC_B[$i]},\"title_lines\":${ST_REC_C[$i]}}"
    done
    [ -n "$ST_MORE" ] && printf '%s\n' "{\"more\":$ST_MORE,\"line\":$ST_MORE_F,\"bline\":$ST_MORE_B}"
    return 0
  } >"$out" 2>/dev/null || true
}

status_layout() { # snapshot-file cols [term-rows [watch-every [meta-out [hoff [voff [live]]]]]] ->
                  # the status frame, rendered purely from the snapshot: build
                  # (status_table) then paint (status_view). watch-every non-empty
                  # bounds the viewport — pinned rules, frozen PR gutter, body
                  # window [voff, voff+vreg) at hoff — while plain status prints
                  # the whole logical table; meta-out gets the scroll anchors.
                  # live is the watch's refresh-state word for the footer.
  status_table "$1" "$2" "${3:-}" "${4:-}" "${8:-}"
  status_view "$2" "${4:-}" "${6:-0}" "${7:-0}"
  [ -z "${5:-}" ] || status_meta "$5"
  return 0
}

