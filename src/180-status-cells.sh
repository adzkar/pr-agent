# --- status rendering -----------------------------------------------------------------

fmt_ago() { # seconds -> 45s / 3m12s / 1h05m
  local s=$1
  if [ "$s" -lt 60 ]; then echo "${s}s"; elif [ "$s" -lt 3600 ]; then echo "$((s/60))m$((s%60))s"; else echo "$((s/3600))h$(((s%3600)/60))m"; fi
}

# STATUS_PENDING / STATUS_PENDING_TS / STATUS_MODELS are set by state_paths (010) during bootstrap.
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

