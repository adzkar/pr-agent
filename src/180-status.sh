# --- status rendering -----------------------------------------------------------------

fmt_ago() { # seconds -> 45s / 3m12s / 1h05m
  local s=$1
  if [ "$s" -lt 60 ]; then echo "${s}s"; elif [ "$s" -lt 3600 ]; then echo "$((s/60))m$((s%60))s"; else echo "$((s/3600))h$(((s%3600)/60))m"; fi
}

STATUS_PENDING="$STATE_DIR/status_pending"
STATUS_PENDING_TS="$STATE_DIR/status_pending.ts"   # epoch of the last fully-recounted rebuild
STATUS_MODELS="$STATE_DIR/status_models"
SESSIONS_DB_OK=''   # sessions-index probe verdict, cached per process: '' unprobed, 0 usable, 1 not
COL_W=() COLS='' NEXT_POLL='' CELL_T='' CELL_C=''
WRAP_LINES=() WRAP_FULL=0 WRAP_W=()
SNOW=''   # snapshot epoch — status_layout freezes the relative-time helpers to it; empty = live clock
H_PENDING='' H_FAILED='' H_GAVEUP='' H_DIED='' H_WORKING='' H_PAUSED='' H_LIMIT='' H_BOTFAIL='' H_SYNCFAIL='' H_BLOCKED=''
# status_table build parts / scroll geometry (see its contract comment)
ST_MODE=table ST_GUTTER=0 ST_LOGIW=0 ST_TITLE_W=0 ST_SPAN_W=0 ST_PROJECTED=0
ST_COLS=0 ST_TABLE_ROWS=0 ST_TITLE_LINES=0 ST_NRECS=0
ST_BODYLINES=0 ST_VREG=0 ST_MAXVOFF=0 ST_MAXHOFF=0 ST_VOFF=0 ST_HOFF=0
ST_MORE='' ST_MORE_F=0 ST_MORE_B=0 ST_FOOT=''
ST_HEAD=() ST_TAIL=() ST_TBL=() ST_REC_N=() ST_REC_B=() ST_REC_C=() ST_REC_F=()
# -w keyboard viewport state — EXIT-trap cleanup reads these, so globals only
STTY_SAVE='' WATCH_TTY=0 WATCH_RESIZE=0 WATCH_SNAP='' WATCH_TMPD='' WATCH_WORKER=''
KEY=none KEYBUF='' KEY_EOF_S='' KEY_EOF_N=0 ANCHOR_N='' ANCHOR_D=0 ANCHOR_C=0

setup_colors() { # enable ANSI styling only when stdout is a terminal and NO_COLOR is unset
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m' C_BOLD=$'\033[1m' C_DIM=$'\033[2m' C_RED=$'\033[31m'
    C_GREEN=$'\033[32m' C_YELLOW=$'\033[33m' C_BLUE=$'\033[34m' C_CYAN=$'\033[36m'
  else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
  fi
}

# stty size reads the live winsize (TIOCGWINSZ); tput honors $COLUMNS/$LINES
# first, which stale exported values poison on resized or mismatched terminals
term_cols() { local s; s="$(stty size 2>/dev/null)" && { echo "${s##* }"; return; }
              tput cols 2>/dev/null || echo 100; }
term_lines() { local s; s="$(stty size 2>/dev/null)" && { echo "${s%% *}"; return; }
               tput lines 2>/dev/null || echo 24; }

cell_ops() { # mode [-v k=v]… — one LC_ALL=C awk engine for display-cell ops on stdin lines.
             # Bytes are decoded as UTF-8 → codepoints, classified wcwidth-style
             # (combining/control 0, East-Asian wide/fullwidth + emoji 2, else 1);
             # ANSI escapes (\033[…letter) pass through uncounted. No runtime deps
             # beyond awk — bash ${#var} is char count, not display width.
             # modes: len → per-line cell width · max → per-tag max width of "tag\ttext"
             #   lines · ws → per-line space-separated per-char widths · cut → text
             #   clipped to w cells (a straddling wide char emits as a space) ·
             #   trunc → whole line if ≤w cells else w-1 cells + '…' · proj → frozen
             #   [0,gutter) prefix + horizontal window [gutter+off, gutter+off+cols-
             #   gutter): content emits into cols-1 and a clipped line's own last
             #   glyph (its border char) is pinned at the last cell, C_RESET-
             #   terminated · clip → emit lines while cumulative
             #   soft-wrap phys ≤ rows-1, then a \x02<remaining> sentinel line
  local mode="$1"; shift
  LC_ALL=C awk -v mode="$mode" -v w=0 -v gutter=0 -v cols=0 -v off=0 -v rows=0 -v needle='' "$@" '
    BEGIN { for (i = 1; i < 256; i++) B[sprintf("%c", i)] = i }
    function wof(cp) {   # codepoint -> display cells (0 combining/control, 2 wide, else 1)
      if (cp < 32 || cp == 127) return 0
      # NOTE: decimal only — BSD awk does not parse 0xNNN literals
      if ((cp >= 768   && cp <= 879)   || (cp >= 1155  && cp <= 1161)  ||
          (cp >= 1425  && cp <= 1469)  || cp == 1471 || (cp >= 1473 && cp <= 1477) ||
          cp == 1479 || (cp >= 1552  && cp <= 1562)  || (cp >= 1611 && cp <= 1631) ||
          cp == 1648 || (cp >= 1750  && cp <= 1788)  || (cp >= 1759 && cp <= 1768) ||
          (cp >= 1770  && cp <= 1773)  || (cp >= 6832  && cp <= 6911)  ||
          (cp >= 7616  && cp <= 7679)  || (cp >= 8400  && cp <= 8432)  ||
          cp == 8203 || cp == 8205 || (cp >= 65024 && cp <= 65039) ||
          (cp >= 65056 && cp <= 65071) || (cp >= 917760 && cp <= 917999)) return 0
      if ((cp >= 4352   && cp <= 4447)   || cp == 9001 || cp == 9002 ||
          (cp >= 11904  && cp <= 12350)  || (cp >= 12353  && cp <= 13311)  ||
          (cp >= 13312  && cp <= 19903)  || (cp >= 19968  && cp <= 40959)  ||
          (cp >= 40960  && cp <= 42191)  || (cp >= 43360  && cp <= 43391)  ||
          (cp >= 44032  && cp <= 55203)  || (cp >= 63744  && cp <= 64255)  ||
          (cp >= 65040  && cp <= 65049)  || (cp >= 65072  && cp <= 65131)  ||
          (cp >= 65280  && cp <= 65376)  || (cp >= 65504  && cp <= 65510)  ||
          (cp >= 94176  && cp <= 94180)  || (cp >= 94208  && cp <= 101119) ||
          (cp >= 110592 && cp <= 110930) || (cp >= 110960 && cp <= 111355) ||
          (cp >= 127488 && cp <= 127743) || (cp >= 127744 && cp <= 129791) ||
          (cp >= 131072 && cp <= 173791) || (cp >= 173824 && cp <= 191471) ||
          (cp >= 194560 && cp <= 195103) || (cp >= 196608 && cp <= 201551)) return 2
      return 1
    }
    function esc(s, i, j) {   # index after an ANSI sequence starting at byte i (\033[..letter)
      j = i + 1; n = length(s)
      if (substr(s, j, 1) == "[") { j++; while (j <= n && substr(s, j, 1) !~ /[A-Za-z]/) j++ }
      return j + 1
    }
    function dec(s, i, b) {   # byte offset -> globals CP (codepoint) + NB (byte length)
      b = B[substr(s, i, 1)]
      if (b < 128)      { CP = b; NB = 1 }
      else if (b < 224) { CP = (b - 192) * 64 + B[substr(s, i + 1, 1)] - 128; NB = 2 }
      else if (b < 240) { CP = (b - 224) * 4096 + (B[substr(s, i + 1, 1)] - 128) * 64 + B[substr(s, i + 2, 1)] - 128; NB = 3 }
      else              { CP = (b - 240) * 262144 + (B[substr(s, i + 1, 1)] - 128) * 4096 + (B[substr(s, i + 2, 1)] - 128) * 64 + B[substr(s, i + 3, 1)] - 128; NB = 4 }
    }
    {
      if (mode == "max") {                       # "tag<TAB>text" -> per-tag max cell width
        t = index($0, "\t"); tag = substr($0, 1, t - 1); txt = substr($0, t + 1)
        total = 0; n = length(txt); i = 1
        while (i <= n) {
          if (B[substr(txt, i, 1)] == 27) { i = esc(txt, i); continue }
          dec(txt, i); total += wof(CP); i += NB
        }
        if (!(tag in mx) || total > mx[tag]) mx[tag] = total
        next
      }
      if (mode == "trunc") {                     # whole line fits -> verbatim; else cut + …
        total = 0; n = length($0); i = 1
        while (i <= n) {
          if (B[substr($0, i, 1)] == 27) { i = esc($0, i); continue }
          dec($0, i); total += wof(CP); i += NB
        }
        if (total <= w) { print $0; next }
        w = w - 1                                # fall into cut at w-1, then add …
      }
      n = length($0); i = 1; total = 0; out = ""; wlist = ""; emitted = 0; p = 0; projfull = 0; tailg = ""
      while (i <= n) {
        b = B[substr($0, i, 1)]
        if (b == 27) { j = esc($0, i); if (mode != "len" && mode != "clip" && mode != "ws") out = out substr($0, i, j - i); i = j; continue }
        dec($0, i); cw = wof(CP); ch = substr($0, i, NB); i += NB
        if (mode == "len" || mode == "clip") { total += cw; continue }
        if (mode == "ws") { wlist = wlist (wlist == "" ? "" : " ") cw; continue }
        if (mode == "cut" || mode == "trunc") {
          if (cw > w - total) { if (total < w) out = out " "; break }   # straddling wide char -> pad the leftover cell only
          out = out ch; total += cw
          if (total >= w) break
          continue
        }
        # proj: frozen prefix [0,gutter) always emits; window cells [gutter+off,…).
        # Content emits into cols-1 — when the window cuts the line off, the last
        # cell carries its own trailing border glyph (│/┐/┤/┘) so the
        # projected box keeps its physical right edge
        if (mode == "proj") {
          if (p < gutter || p >= gutter + off) {
            if (!projfull && emitted + cw <= cols - 1) { out = out ch; emitted += cw }
            else if (!projfull) { if (emitted < cols - 1) { out = out " "; emitted += 1 } projfull = 1 }
          }
          if (cw > 0) tailg = ch      # last display glyph — the physical border char
        }
        if (mode == "pos" && ch == needle) plist = plist (plist == "" ? "" : " ") p
        p += cw
      }
      if (mode == "len") print total
      else if (mode == "ws") print wlist
      else if (mode == "pos") print plist
      else if (mode == "cut") print out
      else if (mode == "trunc") print out "…"
      else if (mode == "clip") { cum += (total > 0 ? int((total + cols - 1) / cols) : 1)
                                 if (!full && cum <= rows - 1) { print $0; kept = cum }
                                 else full = 1 }
      else if (mode == "proj") { if (projfull && tailg != "") out = out tailg
                                 print out sprintf("%c", 27) "[0m" }
    }
    END { if (mode == "max") for (t in mx) print t "\t" mx[t]
          if (mode == "len" && NR == 0) print 0
          if (mode == "clip" && full) printf "%c%d\n", 2, cum - kept }
  '
}

cell_len() { # text -> display cells (ANSI-transparent; wcwidth-style, not ${#var})
  printf '%s' "$1" | cell_ops len
}

trunc() { # text width -> text cut to width cells, ending in … when cut
  printf '%s' "$1" | cell_ops trunc -v w="$2"
}

padw() { # text colw curw -> content + spaces to colw cells (curw ≤ colw; clamps at 0)
  local n=$(( $2 - $3 )); [ "$n" -lt 0 ] && n=0
  printf '%s%*s' "$1" "$n" ''
}

pad() { # text width -> text truncated/right-padded to exactly width cells
  local s; s="$(trunc "$1" "$2")"
  printf '%s%*s' "$s" "$(( $2 - $(cell_len "$s") ))" ''
}

rep() { # char count -> char repeated count times
  local out='' i
  for (( i = 0; i < $2; i++ )); do out+="$1"; done
  printf '%s' "$out"
}

vis_len() { # text -> display cells (ANSI-transparent); counts like pad/wrap do
  printf '%s' "$1" | cell_ops len
}

phys_lines() { # text width -> physical lines the text occupies on the terminal (soft wrap; min 1)
  local n w="$2"
  [ "$w" -gt 0 ] 2>/dev/null || w=1
  n="$(vis_len "$1")"
  printf '%s' "$(( n > 0 ? (n + w - 1) / w : 1 ))"
}

wrap() { # text width max -> WRAP_LINES: greedy word wrap at one logical width (cells);
         # a word wider than the line hard-splits cell-wise (a straddling wide char
         # moves to the next line); over max folds the rest into a …-ended last line
         # (max 0 = no cap). WRAP_FULL = uncapped line count, WRAP_W = per-line cell
         # widths. width floors at 1 — ≤0 would loop forever
  local s w max line='' linew=0 word wordw i base ci=0 take tw rest; local -a out=() outw=() wcs=()
  local LC_ALL=en_US.UTF-8   # ${#}/${var:i:j} must count codepoints — wcs[] is indexed by them
  s="$(printf '%s' "$1" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  w="$2"; max="${3:-0}"; [ "$w" -gt 0 ] || w=1
  if [ -n "$s" ]; then
    local wlist; wlist="$(printf '%s' "$s" | cell_ops ws)"
    wcs=( $wlist )   # digits only — word-split is the intended parse
  fi
  while [ -n "$s" ]; do
    word="${s%% *}"
    wordw=0; for (( i = 0; i < ${#word}; i++ )); do wordw=$(( wordw + ${wcs[ci+i]:-0} )); done
    base=$ci; ci=$(( ci + ${#word} + 1 ))   # +1: the separator char consumed below
    if [ "$word" = "$s" ]; then s=''; else s="${s#* }"; fi
    while [ "$wordw" -gt "$w" ]; do   # too wide: flush pending line, then chunk cell-wise
      if [ -n "$line" ]; then out+=( "$line" ); outw+=( "$linew" ); line=''; linew=0; fi
      take=0; tw=0
      while [ $(( base + take )) -lt $(( ci - 1 )) ] && [ $(( tw + ${wcs[base+take]:-0} )) -le "$w" ]; do
        tw=$(( tw + wcs[base+take] )); take=$(( take + 1 ))
      done
      [ "$take" -eq 0 ] && { take=1; tw=${wcs[base]:-1}; }   # always progress — a 2-cell
      out+=( "${word:0:$take}" ); outw+=( "$tw" )            # char at w=1 overflows but can't loop
      word="${word:$take}"; base=$(( base + take ))
      wordw=0; for (( i = 0; i < ${#word}; i++ )); do wordw=$(( wordw + ${wcs[base+i]:-0} )); done
    done
    if [ -z "$line" ]; then line="$word"; linew=$wordw
    elif [ $(( linew + 1 + wordw )) -le "$w" ]; then line+=" $word"; linew=$(( linew + 1 + wordw ))
    else out+=( "$line" ); outw+=( "$linew" ); line="$word"; linew=$wordw; fi
  done
  [ -n "$line" ] && { out+=( "$line" ); outw+=( "$linew" ); }
  [ "${#out[@]}" -eq 0 ] && { out+=( '' ); outw+=( 0 ); }
  WRAP_FULL=${#out[@]}
  if [ "$max" -gt 0 ] && [ "${#out[@]}" -gt "$max" ]; then
    rest="${out[$(( max - 1 ))]}"
    for (( i = max; i < ${#out[@]}; i++ )); do rest+=" ${out[$i]}"; done
    rest="$(trunc "$rest" "$w")"; [ "$(cell_len "$rest")" -lt "$w" ] && rest+="…"
    out=( "${out[@]:0:$(( max - 1 ))}" "$rest" )
    outw=( "${outw[@]:0:$(( max - 1 ))}" "$(cell_len "$rest")" )
  fi
  WRAP_LINES=( "${out[@]}" )
  WRAP_W=( "${outw[@]}" )
}

title_disp() { # raw title -> display title (conventional-commit prefix stripped, ? when empty)
  printf '%s' "${1:-?}" | sed -E 's/^[a-z]+(\([^)]*\))?!?: //'
}

fmt_rel() { # epoch -> "just now" / "4m ago" / "3h ago" / "2d ago" (empty -> —); relative to $SNOW when set
  [ -z "$1" ] && { echo "—"; return; }
  local s=$(( ${SNOW:-$(date +%s)} - $1 ))
  if [ "$s" -lt 60 ]; then echo "just now"
  elif [ "$s" -lt 3600 ]; then echo "$((s/60))m ago"
  elif [ "$s" -lt 86400 ]; then echo "$((s/3600))h ago"
  else echo "$((s/86400))d ago"; fi
}

fmt_dur() { # seconds -> "2m" for whole minutes, else fmt_ago style
  if [ "$1" -ge 60 ] && [ $(( $1 % 60 )) -eq 0 ]; then echo "$(( $1 / 60 ))m"; else fmt_ago "$1"; fi
}

hash_list() { echo "$1" | sed -E 's/([0-9]+)/#\1/g; s/^ +//; s/ +$//; s/ +/, /g'; }
first_of() { echo $1 | cut -d' ' -f1; }

# Cells are `␣content␣│` — one space reserved on both sides; a column of width w
# occupies w+3 cells in rules/rows and the width formula is Σ COL_W + 3n + 1.

draw_rule() { # left mid right -> horizontal border sized to COL_W
  local out="$1" i n=${#COL_W[@]}
  for (( i = 0; i < n; i++ )); do
    out+="$(rep ─ $(( COL_W[i] + 2 )))"
    if [ "$i" -lt $(( n - 1 )) ]; then out+="$2"; else out+="$3"; fi
  done
  printf '%s%s%s\n' "$C_DIM" "$out" "$C_RESET"
}

draw_row() { # text1 style1 curw1 text2 style2 curw2 ... -> bordered row; curw is the
             # text's measured cell width (caller guarantees it fits COL_W[i])
  local out="${C_DIM}│${C_RESET}" i=0
  while [ $# -gt 0 ]; do
    out+=" $2$(padw "$1" "${COL_W[i]}" "$3")$C_RESET ${C_DIM}│${C_RESET}"
    shift 3; i=$(( i + 1 ))
  done
  printf '%s\n' "$out"
}

draw_span() { # text style span curw -> one row: blank PR cell + a single cell spanning
              # TITLE..last at span cells (the "… N more" cap row)
  printf '%s\n' "${C_DIM}│${C_RESET} $(padw '' "${COL_W[0]}" 0) ${C_DIM}│${C_RESET} $2$(padw "$1" "$3" "$4")$C_RESET ${C_DIM}│${C_RESET}"
}

status_prs() { # -> PR numbers shown in status, most recent activity first: watch targets ∪ agent history
  local want map f; local -a files=()
  want="$( { targets | tr ' ' '\n'; jq -r '.prs | keys[]' "$MAP_FILE" 2>/dev/null || true; } \
           | { grep -E '^[0-9]+$' || true; } | sort -un )"
  [ -n "$want" ] || return 0
  for f in "$PRS_EXTRA" "$PRS_CACHE"; do [ -f "$f" ] && files+=( "$f" ); done
  map="$(map_prs_json)"
  { [ "${#files[@]}" -gt 0 ] && cat "${files[@]}" || true; } | jq -rs \
    --arg want "$want" --argjson map "$map" '
    (map({key: (.number | tostring), value: .updated}) | from_entries) as $upd
    | $map as $m
    | [ $want | split("\n")[] | select(length > 0) | tonumber ]
    | map(. as $n | ($n | tostring) as $k
        | { n: $n,
            t: ([ $upd[$k], $m[$k].last_seen_ts,
                  ($m[$k].last_run_at | tonumber? | todate?) ]
                | map(select(. != null)) | max // "") })
    | sort_by(.t) | reverse | .[].n'
}

prs_cache_cat() { # file-out -> the PR caches concatenated into file-out (list first, extras
                  # second — the priority order pr_info reads them in) for one batched jq
                  # pass; both files may be absent, empty output is valid input for it
  { [ -f "$PRS_CACHE" ] && cat "$PRS_CACHE" || true
    [ -f "$PRS_EXTRA" ] && cat "$PRS_EXTRA" || true; } >"$1"
}

status_prs_states() { # ordered-prs -> "pr state" lines in that order, one jq pass — the
                      # batched replacement for per-PR pr_info state lookups (empty state
                      # when the cache has no object, exactly as a pr_info miss reads)
  local cf; cf="$(mktemp)"
  prs_cache_cat "$cf"
  jq -r -n --arg order "$1" --slurpfile cache "$cf" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | ($cache | reverse | map({key: (.number | tostring), value: .}) | from_entries) as $cby
    | $nums[] | . as $n | ($cby[($n | tostring)] // {}) as $c
    | "\($n) \($c.state // "")"' 2>/dev/null || true
  rm -f "$cf"
}

worker_tree() { # pid -> live descendants of pid, deepest first (pgrep -P walk).
                # Collect while the worker still parents them — once it dies the
                # children reparent to launchd and become invisible to -P.
  local c
  for c in $(pgrep -P "$1" 2>/dev/null || true); do
    worker_tree "$c"; echo "$c"
  done
  return 0
}

worker_kill() { # pid -> cancel a dashboard-owned worker subtree and reap the
                # worker: collect descendants first (the worker still anchors
                # them), TERM the lot, resweep for anything forked mid-kill,
                # then wait. Only pids collected while parented to the worker
                # are touched — never watcher/agent processes.
  local p="$1" kids i
  for i in 1 2; do
    kids="$(worker_tree "$p")"
    [ -n "$kids" ] && kill -TERM $kids 2>/dev/null || true
    kill -TERM "$p" 2>/dev/null || true
  done
  kids="$(worker_tree "$p")"
  [ -n "$kids" ] && kill -KILL $kids 2>/dev/null || true
  wait "$p" 2>/dev/null || true
  return 0
}

run_bounded() { # secs cmd... -> run cmd as a background child bounded at secs;
                # rc = the command's rc, 124 when the deadline TERM'd its
                # subtree. BSD-safe — sleep+kill+wait, no GNU timeout needed.
                # The killer's fds are detached: it must never inherit a
                # command-substitution capture pipe — a held-open pipe blocks
                # the caller's read, and its orphaned sleep would leak it for
                # the full bound.
  local secs="$1" pid rc=0 killer; shift
  "$@" & pid=$!
  ( sleep "$secs"; worker_kill "$pid" ) </dev/null >&- 2>&- &
  killer=$!
  wait "$pid" 2>/dev/null || rc=$?    # || — a TERM'd bound-out command returns
  worker_kill "$killer"   # reaps the sleeper too — a bare kill orphans it mid-sleep
                          # >128 and set -e must not abort the caller on it
  [ "$rc" -gt 128 ] && return 124
  return "$rc"
}

snapshot_valid() { # file -> 0 when the snapshot is complete enough to paint —
                   # the gate every stage transition uses so a partial snapshot
                   # is never published or laid out.
  jq -e '(.v == 1) and (.now | type == "number") and (.repo | type == "string")
         and (.watcher | type == "object") and (.cfg | type == "object")
         and (.prs | type == "array") and (.activity | type == "array")' \
    "$1" >/dev/null 2>&1
}

status_pending_count() { # pr -> unprocessed-feedback count as status reports it — never creates or
                         # rewrites seen/<pr> (the watcher owns those): when the marker is absent
                         # the legacy last_seen_ts cutoff is applied in memory, exactly the keys
                         # seed_seen would have written
  local pr="$1" all seen cutoff n=0
  all="$(mktemp)"
  if fetch_feedback "$pr" >"$all" 2>/dev/null; then
    seen="$STATE_DIR/seen/$pr"
    if [ ! -f "$seen" ]; then
      seen="$(mktemp)"
      cutoff="$(map_get "$pr" last_seen_ts 2>/dev/null || true)"
      if [ -n "$cutoff" ]; then jq -r --arg c "$cutoff" 'select(.ts <= $c) | .key' "$all" >"$seen"; fi
    fi
    n="$(filter_feedback "$pr" "$all" "$seen" | wc -l | tr -d ' ')"
    if [ "$seen" != "$STATE_DIR/seen/$pr" ]; then rm -f "$seen"; fi
  fi
  rm -f "$all"
  echo "${n:-0}"
}

refresh_status_pending() { # ttl -> recount unprocessed feedback per open PR unless younger than ttl.
                           # Each PR's three-endpoint fetch runs under run_bounded: a PR
                           # that can't finish inside PR_AGENT_PENDING_TIMEOUT seconds
                           # keeps its prior count line, so one stalled endpoint can't
                           # hold the whole phase hostage; the file still publishes
                           # atomically (tmp+mv) — a killed phase keeps the old counts.
                           # status_pending.ts stamps only a fully-recounted rebuild:
                           # a bound-out republishes a carried count behind a fresh
                           # mtime, so mtime can't measure data freshness — the stamp
                           # stays behind and the footer's age note can still fire.
  if [ -f "$STATUS_PENDING" ] && [ $(( $(date +%s) - $(stat -f %m "$STATUS_PENDING") )) -lt "$1" ]; then return 0; fi
  local tmp pr n bound full=1 state; tmp="$(mktemp)"
  bound="${PR_AGENT_PENDING_TIMEOUT:-15}"
  [[ "$bound" =~ ^[0-9]+$ ]] || bound=15; bound=$((10#$bound)); [ "$bound" -lt 1 ] && bound=15
  # state lookup once per refresh, not twice per PR — a merged/closed skip must
  # not cost two jq re-parses of the cache each (the list order is unchanged:
  # the pairs arrive in status_prs order and the published file keeps it)
  while read -r -u3 pr state; do
    [ -n "$pr" ] || continue
    if [ "$state" = "CLOSED" ] || [ "$state" = "MERGED" ]; then continue; fi
    if ! n="$(run_bounded "$bound" status_pending_count "$pr")"; then
      n="$(awk -v n="$pr" '$1 == n { print $2; exit }' "$STATUS_PENDING" 2>/dev/null)"   # prior count stands
      full=0
    fi
    echo "$pr ${n:-0}" >>"$tmp"
  done 3<<<"$(status_prs_states "${STATUS_PR_ORDER:-$(status_prs)}")"
  mv "$tmp" "$STATUS_PENDING"
  if [ "$full" -eq 1 ]; then date +%s >"$STATUS_PENDING_TS" 2>/dev/null || true; fi
}

devin_config_path() { # -> the Devin CLI config path read for model resolution
  echo "${PR_AGENT_DEVIN_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/devin/config.json}"
}

jsonc_strip_comments() { # file -> JSONC on stdout with comments as whitespace, strings preserved
                         # Devin CLI configs are JSONC. The scan is string-aware so
                         # comment-looking text inside values ("https://…", escaped
                         # quotes, literal /*…*/) survives; bare awk keeps this BSD-only.
                         # stdin (not an argv operand) keeps even a `-…` relative path safe.
  awk '
    { text = text $0 "\n" }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        ch = substr(text, i, 1)
        nxt = substr(text, i + 1, 1)
        if (in_block) {
          if (ch == "*") {
            j = i + 1
            look = substr(text, j, 1)
            while (look == " " || look == "\t" || look == "\n" || look == "\r") {
              j++
              look = substr(text, j, 1)
            }
            if (look == "/") { in_block = 0; i = j }
          }
          continue
        }
        if (in_string) {
          printf "%s", ch
          if (escaped) escaped = 0
          else if (ch == "\\") escaped = 1
          else if (ch == "\"") in_string = 0
          continue
        }
        if (ch == "\"") { in_string = 1; printf "%s", ch; continue }
        if (ch == "/" && nxt == "/") {
          while (i <= n && substr(text, i, 1) != "\n") i++
          i--
          continue
        }
        if (ch == "/" && nxt == "*") { printf " "; in_block = 1; i++; continue }
        printf "%s", ch
      }
    }
  ' <"$1"
}

jsonc_strip_trailing_commas() { # stdin -> JSONC on stdout with trailing object/array commas removed
                                # Devin's JSONC reader accepts trailing commas, which jq
                                # rejects. Comments are already whitespace when this runs;
                                # the scan remains string-aware so commas/braces inside
                                # values are preserved byte-for-byte.
  awk '
    { text = text $0 "\n" }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        ch = substr(text, i, 1)
        if (in_string) {
          printf "%s", ch
          if (escaped) escaped = 0
          else if (ch == "\\") escaped = 1
          else if (ch == "\"") in_string = 0
          continue
        }
        if (ch == "\"") { in_string = 1; printf "%s", ch; continue }
        if (ch == ",") {
          j = i + 1
          while (j <= n) {
            look = substr(text, j, 1)
            if (look != " " && look != "\t" && look != "\n" && look != "\r") break
            j++
          }
          look = substr(text, j, 1)
          if (look == "}" || look == "]") continue
        }
        printf "%s", ch
      }
    }
  '
}

devin_default_model() { # -> DEVIN_CFG_MODEL: the Devin CLI's configured default
                        # model ('' = unreadable), read offline and memoized in the
                        # caller's process. status_models_collect hoists one read
                        # out of the per-row loop and refresh_status_models supplies
                        # the outer bound/cache, so a malformed or missing config
                        # degrades to sessions-index evidence.
  local cfg="$(devin_config_path)"
  if [ -z "${DEVIN_CFG_PROBED:-}" ]; then
    DEVIN_CFG_PROBED=1
    DEVIN_CFG_MODEL=''
    if [ -f "$cfg" ]; then
      DEVIN_CFG_MODEL="$(jsonc_strip_comments "$cfg" 2>/dev/null \
        | jsonc_strip_trailing_commas 2>/dev/null \
        | jq -r '.agent.model // empty | strings' 2>/dev/null \
        | head -1 | tr -d '[:cntrl:]' || true)"
    fi
  fi
  return 0
}

sessions_db_path() { # -> the Devin CLI sessions index the MODEL column reads
  echo "${PR_AGENT_SESSIONS_DB:-${XDG_DATA_HOME:-$HOME/.local/share}/devin/cli/sessions.db}"
}

sessions_db_ok() { # -> 0 when the sessions index is usable: sqlite3 present, the
                   # file opens read-only, and sessions.model exists (the column
                   # ships in the CLI's initial schema — the SELECT is the schema
                   # check). Probed once per process; the verdict can't change
                   # mid-collect.
  case "$SESSIONS_DB_OK" in 0) return 0;; 1) return 1;; esac
  SESSIONS_DB_OK=1
  [ -f "$(sessions_db_path)" ] || return 1
  command -v sqlite3 >/dev/null 2>&1 || return 1
  sqlite3 -readonly "$(sessions_db_path)" 'SELECT model FROM sessions LIMIT 0' \
    >/dev/null 2>&1 && SESSIONS_DB_OK=0
  [ "$SESSIONS_DB_OK" = 0 ]
}

status_model_lookup() { # pr session_id [pre-read devin default] -> observed model label ('' = unknown).
                        # A non-empty MODEL pin is authoritative and short-circuits
                        # every evidence probe. Otherwise PR_AGENT_MODEL_LOOKUP names
                        # an external probe command (test seam), then the Devin CLI's
                        # live configured default answers for print-mode sessions.
                        # The sessions index is fallback evidence when that config is
                        # unreadable: sessions.model is creation-time state, matched on
                        # the exact mapped session id AND its worktree (repo dir when
                        # none is recorded) so a foreign session can't cross-associate.
                        # refresh_status_models bounds the whole phase, so a hung or
                        # failed source keeps prior evidence and can't stall records.
  local pin
  if [ -n "$MODEL" ]; then
    pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
    [ -n "$pin" ] && { printf '%s\n' "$pin"; return 0; }
  fi
  local probe="${PR_AGENT_MODEL_LOOKUP:-}"
  if [ -n "$probe" ]; then "$probe" "$1" "${2:-}" 2>/dev/null || true; return 0; fi
  local mdl ctx ctx_real
  if [ "$#" -ge 3 ]; then mdl="$3"; else devin_default_model; mdl="$DEVIN_CFG_MODEL"; fi
  if [ -z "$mdl" ] && [ -n "${2:-}" ] && sessions_db_ok; then
    if [ "$#" -ge 4 ]; then ctx="$4"; else ctx="$(map_get "$1" worktree)"; fi
    [ -n "$ctx" ] || ctx="$(repo_dir)"
    ctx_real="$(cd "$ctx" 2>/dev/null && pwd -P || true)"; ctx_real="${ctx_real:-$ctx}"
    mdl="$(sqlite3 -readonly "$(sessions_db_path)" \
      "SELECT model FROM sessions WHERE id='${2//\'/''}' AND working_directory IN ('${ctx//\'/''}','${ctx_real//\'/''}') LIMIT 1" \
      2>/dev/null | head -1 | tr -d '[:cntrl:]' || true)"
  fi
  # source miss → map evidence (passed as $5 when the caller already holds it)
  if [ "$#" -ge 5 ]; then [ -n "$mdl" ] || mdl="$5"
  else [ -n "$mdl" ] || mdl="$(map_get "$1" model)"; fi
  printf '%s\n' "$mdl"
}

status_models_collect() { # -> "pr model" lines for every record carrying a session_id.
                          # A non-empty sanitized MODEL short-circuits lookup before the
                          # probe/db evidence; pinned rows still publish through this same bounded cache shape.
                          # The per-PR map fields come from one jq pass — not a map_get re-parse per key.
  local num sid mdl pin='' cli_default='' wt mm mprs
  [ -n "$MODEL" ] && pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  if [ -z "$pin" ] && [ -z "${PR_AGENT_MODEL_LOOKUP:-}" ]; then
    devin_default_model; cli_default="$DEVIN_CFG_MODEL"   # one config read per collect, not per row
  fi
  mprs="$(map_prs_json)"
  while IFS=$'\x1f' read -r -u3 num sid wt mm; do
    [ -n "$num" ] || continue
    [ -n "$sid" ] || continue
    mdl="$(status_model_lookup "$num" "$sid" "$cli_default" "$wt" "$mm")"
    [ -n "$mdl" ] && echo "$num $mdl"
  done 3<<<"$(jq -r -n --arg order "${STATUS_PR_ORDER:-$(status_prs)}" --argjson mprs "$mprs" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | $mprs as $m
    | $nums[] | . as $n | ($m[($n | tostring)] // {}) as $r
    | "\($n)\u001f\($r.session_id // "")\u001f\($r.worktree // "")\u001f\($r.model // "")"' 2>/dev/null || true)"
  return 0    # an empty list is success — the last loop's [ -n ] isn't the result
}

refresh_status_models() { # ttl -> refresh the session-model cache unless younger than
                          # ttl (status_models: "pr model" lines, published tmp+mv like
                          # the other shared caches). The whole phase is bounded at
                          # PR_AGENT_MODEL_TIMEOUT seconds — a bound-out or failed
                          # phase keeps the prior file, so a slow model source can
                          # never hold back otherwise usable PR data.
  if [ -f "$STATUS_MODELS" ] && [ $(( $(date +%s) - $(stat -f %m "$STATUS_MODELS") )) -lt "$1" ]; then return 0; fi
  local tmp bound; tmp="$(mktemp)"
  bound="${PR_AGENT_MODEL_TIMEOUT:-10}"
  [[ "$bound" =~ ^[0-9]+$ ]] || bound=10; bound=$((10#$bound)); [ "$bound" -lt 1 ] && bound=10
  if run_bounded "$bound" status_models_collect >"$tmp"; then mv "$tmp" "$STATUS_MODELS"
  else rm -f "$tmp"; fi
}

refresh_blocked_flags() { # -> still_blocked re-probe per flagged PR so a freed branch un-stales the display when the watcher is off; rc 2 (indeterminate) keeps the flag
  local pr rc
  for pr in $(jq -r '.prs | to_entries[] | select(.value.worktree_blocked == "1") | .key' "$MAP_FILE" 2>/dev/null || true); do
    rc=0; still_blocked "$pr" || rc=$?
    if [ "$rc" -eq 1 ]; then map_del "$pr" worktree_blocked; map_del "$pr" blocked_logged; map_del "$pr" sig; fi
  done
}

status_records() { # ordered-prs model-pin -> the gather's record rows as jsonl, one jq assembly
                   # pass replacing ~22 subprocess spawns per record (a map.json re-parse per
                   # key, pr_info per lookup, skip_reason per row). jq joins every data source
                   # — cache objects, map fields, pending counts, model lines; bash feeds only
                   # what data can't: kill -0 liveness, lock dirs, and local-time log epochs.
  local order="$1" pin="$2"
  local n marker apid started agent astarted agents='' logruns='' missing collapsed ts ep mprs
  mprs="$(map_prs_json)"
  # liveness per PR — pure builtins except run_lock_live, which only spawns when a
  # lock dir actually exists (none in the common case)
  for n in $order; do
    agent='' astarted=0
    marker="$STATE_DIR/running/$n"
    if [ -f "$marker" ]; then
      read -r apid started _ <"$marker" || apid=''
      if kill -0 "$apid" 2>/dev/null; then agent=working; astarted="${started:-0}"
      else agent=interrupted; fi
    elif run_lock_live "$n"; then agent=reading; fi
    agents+="$n"$'\x1f'"$agent"$'\x1f'"$astarted"$'\n'
  done
  # log-epoch fallback candidates: ordered PRs whose map entry lacks last_run_at.
  # One grep pass collapsed to the last run-finish line per candidate, then one
  # date conversion each — zero spawns when every record carries the map value.
  missing="$(jq -r -n --arg order "$order" --argjson mprs "$mprs" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | $mprs as $m
    | [ $nums[] | . as $n | select((($m[($n | tostring)] // {}).last_run_at // "") == "") ] | join(" ")' \
    2>/dev/null || true)"
  if [ -n "$missing" ]; then
    collapsed="$(grep -E '^\[[0-9: -]+\] PR #[0-9]+: (round .*done|round .*finished|agent run failed)' "$LOG_FILE" 2>/dev/null \
      | awk -v want="$missing" 'BEGIN { nw = split(want, w, " "); for (i = 1; i <= nw; i++) keep[w[i]] = 1 }
          { if (match($0, /PR #[0-9]+/)) { p = substr($0, RSTART + 4, RLENGTH - 4)
              if (p in keep) ts[p] = substr($0, 2, 19) } }
          END { for (p in ts) print p "\t" ts[p] }' 2>/dev/null || true)"
    while IFS=$'\t' read -r -u3 n ts; do
      [ -n "$n" ] || continue
      ep="$(date -j -f '%Y-%m-%d %H:%M:%S' "$ts" +%s 2>/dev/null || true)"
      [ -n "$ep" ] && logruns+="$n"$'\x1f'"$ep"$'\n'
    done 3<<<"$collapsed"
  fi
  local cf pendf=/dev/null mdlf=/dev/null rc=0
  cf="$(mktemp)"; prs_cache_cat "$cf"
  [ -f "$STATUS_PENDING" ] && pendf="$STATUS_PENDING"
  [ -f "$STATUS_MODELS" ] && mdlf="$STATUS_MODELS"
  jq -c -n \
    --arg order "$order" --arg agents "$agents" --arg logruns "$logruns" \
    --arg pin "$pin" --arg maxr "$MAX_ROUNDS" --arg soa "$STOP_ON_APPROVE" \
    --argjson mprs "$mprs" --slurpfile cache "$cf" \
    --rawfile pend "$pendf" --rawfile mdls "$mdlf" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | ($cache | reverse | map({key: (.number | tostring), value: .}) | from_entries) as $cby
    | $mprs as $m
    | ($pend | split("\n") | map(select(length > 0)) | map(split(" ") | {key: .[0], value: (.[1] // "0")}) | from_entries) as $pby
    | ($mdls | split("\n") | map(select(length > 0)) | reverse
        | map(. as $l | ($l | index(" ")) as $sp | select($sp != null)
            | {key: $l[0:$sp], value: $l[$sp+1:]}) | from_entries) as $mby
    | ($agents | split("\n") | map(select(length > 0) | split("\u001f"))
        | map({key: .[0], value: {a: .[1], s: .[2]}}) | from_entries) as $ag
    | ($logruns | split("\n") | map(select(length > 0) | split("\u001f"))
        | map({key: .[0], value: .[1]}) | from_entries) as $lr
    | ($maxr | tonumber? // 0) as $maxrn
    | [ $nums[] | . as $n | ($n | tostring) as $k
        | ($cby[$k] // {}) as $info
        | ($m[$k] // {}) as $r
        | ($info.state // "") as $state
        | ($info.review // "") as $review
        | (($r.rounds // "0") | tonumber? // 0) as $rounds
        | (if ($state != "") and ($state != "OPEN") then ($state | ascii_downcase)
           elif ($r.paused // "") == "1" then "paused"
           elif ($maxrn > 0) and ($rounds >= $maxrn) then "round limit"
           elif ($soa == "1") and ($review == "APPROVED") then "approved"
           else "" end) as $skip
        | {n: $n,
           state: (if $state == "" then "OPEN" else $state end),
           title: ($info.title // ""),
           review: $review,
           draft: ($info.draft // false),
           updated: ($info.updated // ""),
           pending: (($pby[$k] // "0") | tonumber? // 0),
           rounds: $rounds,
           fail_count: (($r.fail_count // "0") | tonumber? // 0),
           gave_up: ($r.gave_up // ""),
           retry_gave_up: ($r.retry_gave_up // ""),
           worktree_blocked: ($r.worktree_blocked // ""),
           sync_blocked: ($r.sync_blocked // ""),
           sync_pending: ($r.sync_pending // ""),
           skip: $skip,
           agent: ($ag[$k].a // ""),
           agent_started: (($ag[$k].s // "0") | tonumber? // 0),
           session_id: ($r.session_id // ""),
           last_run: ((if ($r.last_run_at // "") != "" then $r.last_run_at else ($lr[$k] // "") end) | tonumber? // 0),
           model: (if $pin != "" then (if ($r.session_id // "") != "" then $pin else "" end)
                   elif ($mby[$k] // "") != "" then $mby[$k]
                   else ($r.model // "") end)}
      ] | .[]' || rc=$?   # || so the temp file is reaped before the failure propagates
  rm -f "$cf"
  return "$rc"
}

# gather -> snapshot -> layout/paint:
#   status_gather ttl — the ONLY side-effecting stage; prints a versioned JSON snapshot on
#     stdout so results cross subshell/worker boundaries explicitly instead of relying on
#     command-substitution globals surviving in the parent. Side effects, all enumerated:
#       refresh_prs / backfill_prs → prs.jsonl, prs_extra.jsonl (locked merge), gh_error
#       refresh_status_pending     → status_pending + status_pending.ts (counts via
#                                    status_pending_count — no seen-marker writes;
#                                    those belong to the watcher)
#       refresh_status_models      → status_models (bounded phase; prior file kept on
#                                    bound-out — model lookups can never stall records)
#       refresh_blocked_flags      → lock-protected worktree_blocked map_dels
#       map_init                   → creates map.json when absent
#     Everything else is a read: map.json, targets, seen/, running/, locks/, watch.log,
#     pid/cycle files. Layout and painting perform none of these.
#   status_layout snap cols [rows [every [meta-out [hoff [voff]]]]] — pure: renders the
#     ANSI frame from the snapshot alone — status_table builds the logical grid into
#     ST_* parts, status_view paints one frame at hoff/voff (empty every = the whole
#     table), status_meta writes the anchor jsonl — no gh/Devin calls, no worktree
#     probes, no config/map/seen writes, so repaints and resizes may repeat it freely.
#   render_status — thin orchestrator: gather to a temp file, then lay it out.

status_gather() { # ttl -> status snapshot (JSON v1) on stdout — see the inventory above
  map_init
  refresh_prs "$1" || true
  STATUS_PR_ORDER="$(status_prs)"   # computed once per gather: the ordering inputs
                                    # (targets, refreshed caches, map timestamps) are
                                    # stable afterwards — the three consumer phases
                                    # otherwise recompute it with 2-3 jq passes each
  refresh_status_pending "$1"
  refresh_status_models "$1"
  refresh_blocked_flags

  local now running=0 pid='' launchd=0 cyc=0 last_cycle=0 t watch_lbl reacts extras='' model_pin=''
  local gh_err=0 upd recs act
  now="$(date +%s)"
  if is_running; then running=1; pid="$(cat "$PID_FILE" 2>/dev/null)"; fi
  [ -f "$LAUNCHD_PLIST" ] && launchd=1
  [ -f "$STATE_DIR/cycle_active" ] && cyc=1
  [ -f "$STATE_DIR/last_cycle" ] && last_cycle="$(cat "$STATE_DIR/last_cycle")"
  t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then watch_lbl="$(scope_label)"; else watch_lbl="$(hash_list "$t")"; fi
  if [ -n "$AUTHOR_FILTER" ]; then reacts="$AUTHOR_FILTER"; else reacts="humans"; [ -n "$EBOTS" ] && reacts+=" + $EBOTS"; fi
  [ "$SANDBOX" = "1" ] && extras+=" · sandbox"
  [ "$CI_TRIGGER" = "1" ] && extras+=" · CI"
  [ "$CONFLICT_TRIGGER" = "1" ] && extras+=" · conflicts"
  [ "$MAIN_SYNC" = "1" ] && extras+=" · main-sync"
  [ -n "$MODEL" ] && model_pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  [ -n "$model_pin" ] && extras+=" · model $model_pin"
  [ -f "$STATE_DIR/gh_error" ] && gh_err=1
  upd="$(pending_update_version || true)"

  recs="$(mktemp)"; act="$(mktemp)"
  local pts=0 mts=0
  if [ -f "$STATUS_PENDING" ]; then
    pts="$(cat "$STATUS_PENDING_TS" 2>/dev/null || true)"   # last full recount —
    [[ "$pts" =~ ^[0-9]+$ ]] || pts="$(stat -f %m "$STATUS_PENDING" 2>/dev/null || echo 0)"   # mtime: pre-stamp cache
  fi
  [ -f "$STATUS_MODELS" ] && mts="$(stat -f %m "$STATUS_MODELS" 2>/dev/null || echo 0)"
  status_records "$STATUS_PR_ORDER" "$model_pin" >"$recs"
  recent_event_groups >"$act"
  jq -n --argjson now "$now" --arg repo "$(repo)" --arg update "$upd" \
    --arg running "$running" --arg pid "$pid" --arg launchd "$launchd" \
    --arg cycle_active "$cyc" --arg last_cycle "$last_cycle" --arg gh_err "$gh_err" \
    --arg watch "$watch_lbl" --arg interval "$INTERVAL" --arg perm_mode "$PERM_MODE" \
    --arg extras "$extras" --arg concurrency "$CONCURRENCY" \
    --arg max_rounds "$MAX_ROUNDS" --arg max_fails "$MAX_FAILS" --arg retry_max "$RETRY_MAX" \
    --arg reacts "$reacts" --arg table_rows "$TABLE_ROWS" --arg activity_lines "$ACTIVITY_LINES" \
    --arg title_w "$TITLE_W" --arg title_lines "$TITLE_LINES" \
    --argjson pending_ts "${pts:-0}" --argjson models_ts "${mts:-0}" \
    --slurpfile prs "$recs" --rawfile activity "$act" \
    '{v: 1, now: $now, repo: $repo, update: $update, gh_error: ($gh_err == "1"),
      pending_ts: $pending_ts, models_ts: $models_ts,
      watcher: {running: ($running == "1"), pid: $pid, launchd: ($launchd == "1"),
                cycle_active: ($cycle_active == "1"),
                last_cycle: ($last_cycle | tonumber? // 0), interval: ($interval | tonumber? // 120)},
      watch: $watch,
      cfg: {perm_mode: $perm_mode, extras: $extras, concurrency: ($concurrency | tonumber? // 2),
            max_rounds: ($max_rounds | tonumber? // 10), max_fails: ($max_fails | tonumber? // 3),
            retry_max: ($retry_max | tonumber? // 3), reacts: $reacts,
            table_rows: ($table_rows | tonumber? // 0), activity_lines: ($activity_lines | tonumber? // 6),
            title_w: ($title_w | tonumber? // 0), title_lines: ($title_lines | tonumber? // 3)},
      prs: $prs,
      activity: ($activity | split("\n") | map(select(length > 0)))}'
  rm -f "$recs" "$act"
}

status_skeleton() { # -> the "loading" snapshot: live watcher/cfg reads, empty
                    # prs/activity, loading:true. status -w paints it through the
                    # normal layout path so the first frame is immediate instead
                    # of waiting on the gather worker. Read-only like the layout
                    # side — the field set mirrors status_gather's jq emission.
  local now running=0 pid='' launchd=0 cyc=0 last_cycle=0 t watch_lbl reacts extras='' model_pin=''
  local gh_err=0 upd
  now="$(date +%s)"
  if is_running; then running=1; pid="$(cat "$PID_FILE" 2>/dev/null)"; fi
  [ -f "$LAUNCHD_PLIST" ] && launchd=1
  [ -f "$STATE_DIR/cycle_active" ] && cyc=1
  [ -f "$STATE_DIR/last_cycle" ] && last_cycle="$(cat "$STATE_DIR/last_cycle")"
  t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then watch_lbl="$(scope_label)"; else watch_lbl="$(hash_list "$t")"; fi
  if [ -n "$AUTHOR_FILTER" ]; then reacts="$AUTHOR_FILTER"; else reacts="humans"; [ -n "$EBOTS" ] && reacts+=" + $EBOTS"; fi
  [ "$SANDBOX" = "1" ] && extras+=" · sandbox"
  [ "$CI_TRIGGER" = "1" ] && extras+=" · CI"
  [ "$CONFLICT_TRIGGER" = "1" ] && extras+=" · conflicts"
  [ "$MAIN_SYNC" = "1" ] && extras+=" · main-sync"
  [ -n "$MODEL" ] && model_pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  [ -n "$model_pin" ] && extras+=" · model $model_pin"
  [ -f "$STATE_DIR/gh_error" ] && gh_err=1
  upd="$(pending_update_version || true)"
  jq -n --argjson now "$now" --arg repo "$(repo)" --arg update "$upd" \
    --arg running "$running" --arg pid "$pid" --arg launchd "$launchd" \
    --arg cycle_active "$cyc" --arg last_cycle "$last_cycle" --arg gh_err "$gh_err" \
    --arg watch "$watch_lbl" --arg interval "$INTERVAL" --arg perm_mode "$PERM_MODE" \
    --arg extras "$extras" --arg concurrency "$CONCURRENCY" \
    --arg max_rounds "$MAX_ROUNDS" --arg max_fails "$MAX_FAILS" --arg retry_max "$RETRY_MAX" \
    --arg reacts "$reacts" --arg table_rows "$TABLE_ROWS" --arg activity_lines "$ACTIVITY_LINES" \
    --arg title_w "$TITLE_W" --arg title_lines "$TITLE_LINES" \
    '{v: 1, now: $now, repo: $repo, update: $update, gh_error: ($gh_err == "1"),
      loading: true, pending_ts: 0, models_ts: 0,
      watcher: {running: ($running == "1"), pid: $pid, launchd: ($launchd == "1"),
                cycle_active: ($cycle_active == "1"),
                last_cycle: ($last_cycle | tonumber? // 0), interval: ($interval | tonumber? // 120)},
      watch: $watch,
      cfg: {perm_mode: $perm_mode, extras: $extras, concurrency: ($concurrency | tonumber? // 2),
            max_rounds: ($max_rounds | tonumber? // 10), max_fails: ($max_fails | tonumber? // 3),
            retry_max: ($retry_max | tonumber? // 3), reacts: $reacts,
            table_rows: ($table_rows | tonumber? // 0), activity_lines: ($activity_lines | tonumber? // 6),
            title_w: ($title_w | tonumber? // 0), title_lines: ($title_lines | tonumber? // 3)},
      prs: [], activity: []}'
}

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

