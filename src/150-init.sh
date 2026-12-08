# --- reviewer-bot init ------------------------------------------------------------------
# First-time reviewer initialization: pr-agent ignores [bot] feedback unless the
# login is listed in BOTS, and an empty BOTS fails silently — every bot review is
# filtered while the watcher looks healthy. The functions here are the pure
# primitives behind 'pr-agent init' and the first-run 'pr-agent on' prompt:
# parsing/normalizing the user's bot list and writing exactly one config key
# without pinning unrelated settings.

normalize_bots_input() { # raw-input candidates-file -> normalized comma list on stdout;
                         # nonzero + stderr reason on invalid input. Pure — no gh, no TTY,
                         # no config access. Numeric tokens pick 1-based rows (displayed
                         # order) from the candidates file; logins validated against the
                         # GitHub grammar; 'none' (case-insensitive) is the sole-value opt-out
  local raw="$1" candf="${2:-}" LC_ALL=C
  local digit_re='^[0-9]+$'
  # base login: alnum start/end, alnum+hyphen middle, 1-39 chars; optional literal
  # [bot] suffix. In a local var — bash 3.2 mis-parses bracket literals inline in =~
  local login_re='^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?(\[[Bb][Oo][Tt]\])?$'
  raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"   # trim
  [ -n "$raw" ] || { echo "empty input — enter a bot login, a candidate number, or 'none'" >&2; return 1; }
  case "$raw" in *,) echo "empty item (trailing comma)" >&2; return 1 ;; esac   # the split below can't see a trailing empty field

  local rest="$raw" item login canon tail out='' seen=0 count=0 key keys=' ' n line
  while [ -n "$rest" ]; do   # rest strictly shrinks; continues re-test the condition
    case "$rest" in
      *,*) item="${rest%%,*}"; rest="${rest#*,}" ;;
      *)   item="$rest"; rest='' ;;
    esac
    item="${item#"${item%%[![:space:]]*}"}"; item="${item%"${item##*[![:space:]]}"}"   # trim
    [ -n "$item" ] || { echo "empty item between commas" >&2; return 1; }
    count=$((count + 1))
    if [[ "$item" =~ $digit_re ]]; then
      [ "${#item}" -le 9 ] || { echo "candidate number out of range: $item" >&2; return 1; }   # over-length digit strings stay out of arithmetic (overflow); no list is billions long
      n=$((10#$item))   # 10# forces decimal — a leading zero would otherwise make 08/09 fatal octal
      line=""
      [ -n "$candf" ] && [ -f "$candf" ] && line="$(sed -n "${n}p" "$candf" 2>/dev/null || true)"
      login="${line%%	*}"   # TSV: login is field 1
      [ -n "$login" ] || { echo "candidate number out of range: $item" >&2; return 1; }
    else
      case "$item" in
        [Nn][Oo][Nn][Ee]) seen=1; continue ;;
      esac
      [[ "$item" =~ $login_re ]] || { echo "invalid login '$item' — GitHub logins are alphanumerics and hyphens (no leading/trailing hyphen, max 39 chars), optional [bot] suffix" >&2; return 1; }
      login="$item"
    fi
    # canonicalize the suffix to lowercase [bot]; the base spelling is preserved
    canon="$login"
    if [ "${#login}" -ge 5 ]; then
      tail="${login:$((${#login} - 5))}"   # arithmetic offset — negative offsets are bash-4.2+, and LC_ALL=C makes bytes == chars for the ASCII grammar
      case "$tail" in \[[Bb][Oo][Tt]\]) canon="${login%?????}[bot]" ;; esac
    fi
    key="$(printf '%s' "$canon" | tr 'A-Z' 'a-z')"
    case "$keys" in *" $key "*) continue ;; esac   # dup (numeric/manual overlap included) — first spelling wins
    keys+="$key "
    out+="${out:+,}$canon"
  done

  if [ "$seen" -eq 1 ]; then
    [ "$count" -eq 1 ] || { echo "'none' must be the only value — it cannot be mixed with bot logins" >&2; return 1; }
    printf '%s\n' none; return 0
  fi
  [ -n "$out" ] || { echo "no bot logins given" >&2; return 1; }
  printf '%s\n' "$out"
}

normalize_model_input() { # raw-input -> canonical model id on stdout; rc 1 + stderr on invalid.
                          # Empty input is valid and canonicalizes empty — the caller's skip
                          # signal. 'inherit' is a write-time keyword, canonicalized before the
                          # id grammar so INHERIT can never become a runtime model id
  local raw="$1" model_re='^[A-Za-z0-9][A-Za-z0-9._-]*$' LC_ALL=C
  raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"
  [ -n "$raw" ] || { printf '\n'; return 0; }
  case "$raw" in
    [Ii][Nn][Hh][Ee][Rr][Ii][Tt]) printf 'inherit\n'; return 0 ;;
  esac
  [[ "$raw" =~ $model_re ]] || {
    echo "invalid model '$raw' — use ASCII letters/digits plus '.', '_' or '-', starting with a letter or digit (or 'inherit')" >&2
    return 1
  }
  printf '%s\n' "$raw"
}

save_config_value() { # NAME VALUE -> atomically replace CFG_<NAME>= in $STATE_DIR/config:
                      # anchored strip (foreign lines byte-preserved, duplicates collapse),
                      # missing config created with the v2 header, legacy headerless configs
                      # never modernized. rc 2 + stderr on misuse (bad NAME, empty VALUE —
                      # empty values are not writable; delete the key instead). An unterminated
                      # trailing foreign fragment is re-emitted after the replacement line so
                      # appending can neither concatenate with it nor newline-normalize it
  local n="$1" v="$2" cfg="$STATE_DIR/config" tmp last foreign_tail=0
  [[ "$n" =~ ^[A-Z0-9_]+$ ]] || { echo "save_config_value: bad NAME '$n'" >&2; return 2; }
  [ -n "$v" ] || { echo "save_config_value: empty VALUE for CFG_$n — empty values are not writable" >&2; return 2; }
  mkdir -p "$STATE_DIR" || return 1
  tmp="$(mktemp "$STATE_DIR/config.XXXXXX")" || return 1
  if [ -f "$cfg" ]; then
    if [ -s "$cfg" ] && [ "$(tail -c 1 "$cfg" | wc -l | tr -d ' ')" = "0" ]; then
      last="$(tail -n 1 "$cfg")" || { rm -f "$tmp"; return 1; }
      case "$last" in "CFG_$n="*) ;; *) foreign_tail=1 ;; esac
    fi
    if [ "$foreign_tail" -eq 1 ]; then
      LC_ALL=C sed -E -e "/^CFG_$n=/d" -e '$d' "$cfg" >"$tmp" &&
        printf 'CFG_%s=%q\n' "$n" "$v" >>"$tmp" &&
        tail -n 1 "$cfg" >>"$tmp" || { rm -f "$tmp"; return 1; }
    else
      LC_ALL=C sed -E "/^CFG_$n=/d" "$cfg" >"$tmp" &&
        printf 'CFG_%s=%q\n' "$n" "$v" >>"$tmp" || { rm -f "$tmp"; return 1; }
    fi
  else
    echo '# pr-agent config v2' >"$tmp" &&
      printf 'CFG_%s=%q\n' "$n" "$v" >>"$tmp" || { rm -f "$tmp"; return 1; }
  fi
  mv -f "$tmp" "$cfg" || { rm -f "$tmp"; return 1; }
}

del_config_value() { # NAME -> atomically delete every anchored CFG_<NAME>= line from
                     # $STATE_DIR/config; foreign lines are byte-preserved, no replacement is
                     # appended, duplicate/legacy entries disappear with the key. Missing key
                     # or file is a no-op success. rc 2 + stderr on misuse (bad NAME)
  local n="$1" cfg="$STATE_DIR/config" tmp
  [[ "$n" =~ ^[A-Z0-9_]+$ ]] || { echo "del_config_value: bad NAME '$n'" >&2; return 2; }
  [ -f "$cfg" ] || return 0
  grep -qE "^CFG_$n=" "$cfg" || return 0
  tmp="$(mktemp "$STATE_DIR/config.XXXXXX")" || return 1
  LC_ALL=C sed -E "/^CFG_$n=/d" "$cfg" >"$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$cfg" || { rm -f "$tmp"; return 1; }
}

INIT_TEMPS=()
init_temp_cleanup() { # EXIT trap for cmd_init/ensure_bots_init — bash 3.2 traps can't read function locals
  [ "${#INIT_TEMPS[@]}" -eq 0 ] || rm -rf "${INIT_TEMPS[@]}" 2>/dev/null
  return 0
}

prepare_model_probe_root() { # -> parent-shell-owned scratch root for model probes. prompt_model
                             # is stdout-captured, so a probe's own INIT_TEMPS append dies with
                             # the command-substitution subshell; probes therefore mktemp inside
                             # this registered root and the caller's EXIT trap reaps the tree
  [ -n "${MODEL_PROBE_ROOT:-}" ] && return 0
  local root
  root="$(mktemp -d "${TMPDIR:-/tmp}/pr-agent-model-probes.XXXXXX")"
  INIT_TEMPS+=("$root")
  MODEL_PROBE_ROOT="$root"
}

resolve_init_repo() { # -> owner/name on stdout for init: PR_AGENT_REPO validated, else the local
                      # origin remote. Never consults the 'current' fallback, never a gh call —
                      # init must not silently configure some other repo
  if [ -n "${PR_AGENT_REPO:-}" ]; then
    local o="${PR_AGENT_REPO%%/*}" r="${PR_AGENT_REPO#*/}"
    if [ "$o" = "$PR_AGENT_REPO" ] || [ -z "$o" ] || [ -z "$r" ] || [[ "$r" == */* ]] || [[ "$PR_AGENT_REPO" =~ [[:space:]] ]]; then
      die "PR_AGENT_REPO must be owner/name — got '$PR_AGENT_REPO'"
    fi
    printf '%s\n' "$PR_AGENT_REPO"; return 0
  fi
  local name; name="$(git_repo_name)"
  [ -n "$name" ] || die "not inside a git repo with a GitHub origin — cd into one, or run with PR_AGENT_REPO=owner/name"
  printf '%s\n' "$name"
}

detect_reviewer_bots() { # owner/name -> reviewer-bot candidates from recent reviews as TSV rows
                         # (login, reviews, prs, last-date, states) latest-first, max 5; rc 1 on
                         # any failure/timeout — detection is best-effort, callers degrade to
                         # manual input. One bounded GraphQL query: 'gh pr list' must NOT be used —
                         # it strips the [bot] suffix from bot logins and omits __typename, so it
                         # cannot distinguish a GitHub App bot from a user at all
  local owner="${1%%/*}" name="${1#*/}" raw rc=0 q
  # every line indented — a column-0 } inside the string would end sed /^}/ extraction ranges early
  q='query($owner:String!, $name:String!) {
    repository(owner:$owner, name:$name) {
      pullRequests(first: 50, orderBy: {field: UPDATED_AT, direction: DESC}) {
        nodes {
          number
          reviews(last: 50) {
            nodes { state submittedAt author { login __typename } }
          }
        }
      }
    }
  }
  '
  raw="$(run_bounded 8 gh api graphql \
      -F owner="$owner" -F name="$name" -f query="$q" 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$raw" ] || return 1
  jq -r '
    [ .data.repository.pullRequests.nodes[]? as $pr
      | ($pr.reviews.nodes[]?)
      | select(.author != null and .author.__typename == "Bot")
      | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "COMMENTED")
      | {login: (.author.login + "[bot]"), state, ts: .submittedAt, pr: $pr.number} ]
    | group_by(.login | ascii_downcase)
    | map({login: .[0].login,
           total: length,
           prs: ([.[].pr] | unique | length),
           last: ([.[].ts] | max),
           states: ([.[].state] | unique | join(","))})
    | sort_by(.last) | reverse | .[0:5][]
    | [.login, (.total | tostring), (.prs | tostring), (.last | split("T")[0]), .states] | @tsv
  ' <<<"$raw" 2>/dev/null || return 1
}

init_tty() { [ -t 0 ]; }   # stdin only — piped input is always noninteractive

warn_bots_entry() { # comma-list candidates-file -> stderr warnings (never blocks):
                    # suffixless manual entries can't match [bot]-suffixed reviewers (retry-ping
                    # matching is the legitimate suffixless use); manual entries get a bounded
                    # best-effort existence check — only a confirmed HTTP 404 warns, transport
                    # failures skip silently and short-circuit the remaining lookups
  local bots="$1" candf="${2:-}" item lkey rc err candkeys=' ' cl
  if [ -n "$candf" ] && [ -f "$candf" ]; then
    while IFS=$'\t' read -r cl _; do
      [ -n "$cl" ] && { lkey="$(printf '%s' "$cl" | tr 'A-Z' 'a-z')"; candkeys+="$lkey "; }
    done <"$candf"
  fi
  local rest="$bots"
  while [ -n "$rest" ]; do
    case "$rest" in
      *,*) item="${rest%%,*}"; rest="${rest#*,}" ;;
      *)   item="$rest"; rest='' ;;
    esac
    [ "$item" = "none" ] && continue
    case "$item" in
      *\[bot\]) ;;
      *) echo "warning: '$item' has no [bot] suffix — bot reviewers report as <login>[bot], so this entry cannot match bot review feedback" >&2 ;;
    esac
    lkey="$(printf '%s' "$item" | tr 'A-Z' 'a-z')"
    case "$candkeys" in *" $lkey "*) continue ;; esac   # observed in real reviews — no lookup needed
    rc=0; err="$(run_bounded 3 gh api "users/$item" 2>&1 >/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then continue; fi
    case "$err" in
      *"HTTP 404"*) echo "warning: '$item' — no GitHub user named '$item' (typo?)" >&2 ;;
      *) break ;;   # auth/rate-limit/5xx/timeout: unverifiable, not evidence — and no point piling timeouts onto the remaining entries
    esac
  done
  return 0
}

probe_model_candidate() { # candidate -> probe-only validity classification:
                          # 1 when devin definitively prints an Unknown-model signature, 2 when
                          # the probe cannot answer (binary unresolvable or bounded out), 0 when
                          # it exits without that signature — including print-mode's expected
                          # empty-prompt panic. This deliberately relies on the CLI's
                          # pre-inference rejection being visible before that panic; it is
                          # version-sensitive evidence, so inability to reach a verdict is
                          # fail-open (accepted with a caller note), never a hard dependency.
                          # Validation never consults the printed catalog. The child runs in
                          # a fresh scratch cwd so a real devin cannot write sessions/state
                          # beside the user's repo; the dir joins INIT_TEMPS
  local cand="$1" probe_bin resolved canon dir rc=0 probe_root
  [ -n "$cand" ] || return 2
  case "$DEVIN_BIN" in
    */*) [ -f "$DEVIN_BIN" ] && [ -x "$DEVIN_BIN" ] || return 2
         probe_bin="$DEVIN_BIN"
         case "$probe_bin" in
           /*) ;;
           *) canon="$(canonicalize_devin "$probe_bin" 2>/dev/null || true)"
              [ -n "$canon" ] || return 2
              probe_bin="$canon" ;;
         esac ;;
    *)   resolved="$(type -P "$DEVIN_BIN" 2>/dev/null || true)"
         { [ -n "$resolved" ] && [ -f "$resolved" ] && [ -x "$resolved" ]; } || return 2
         probe_bin="$resolved"
         case "$probe_bin" in
           /*) ;;
           *) canon="$(canonicalize_devin "$probe_bin" 2>/dev/null || true)"
              [ -n "$canon" ] || return 2
              probe_bin="$canon" ;;
         esac ;;
  esac
  probe_root="${MODEL_PROBE_ROOT:-${TMPDIR:-/tmp}}"
  dir="$(mktemp -d "$probe_root/pr-agent-model-probe.XXXXXX")" || return 2
  INIT_TEMPS+=("$dir")
  ( cd "$dir" && run_bounded 5 "$probe_bin" --model "$cand" -p "" ) \
    >"$dir/probe.out" 2>"$dir/probe.err" || rc=$?
  if grep -q 'Unknown model' "$dir/probe.err" 2>/dev/null; then return 1; fi
  [ "$rc" -eq 124 ] && return 2
  return 0
}

prompt_reviewer_bots() { # candidates-file -> normalized bot list on stdout; all chatter on stderr.
                         # rc 1 on abort: empty input, q/quit, Ctrl-C, EOF. Invalid input re-prompts
  local candf="$1" ncand=0 input norm trimmed i login total prs lastdate states
  [ -f "$candf" ] && ncand="$(wc -l <"$candf" | tr -d ' ')"
  {
    echo "pr-agent reacts to [bot] reviewers only when they are configured."
    if [ "$ncand" -gt 0 ]; then
      echo ""
      echo "Reviewer bots seen in recent reviews:"
      i=0
      while IFS=$'\t' read -r login total prs lastdate states; do
        i=$((i + 1))
        printf '  %d) %-28s %s reviews across %s PRs — last %s (%s)\n' "$i" "$login" "$total" "$prs" "$lastdate" "$states"
      done <"$candf"
      echo ""
      echo "Enter numbers and/or [bot] logins, comma-separated — or 'none' to disable bot feedback."
    else
      echo "No reviewer bots detected in recent reviews (or detection unavailable)."
      echo "Enter [bot] logins, comma-separated — or 'none' to disable bot feedback."
    fi
  } >&2
  while :; do
    input=''
    if ! IFS= read -r -p "reviewer bots> " input; then echo "aborted — nothing saved" >&2; return 1; fi   # EOF
    trimmed="${input#"${input%%[![:space:]]*}"}"; trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    case "$trimmed" in
      [Qq]|[Qq][Uu][Ii][Tt]) echo "aborted — nothing saved" >&2; return 1 ;;
    esac
    [ -n "$trimmed" ] || { echo "aborted — nothing saved" >&2; return 1; }
    if norm="$(normalize_bots_input "$input" "$candf")"; then
      printf '%s' "$norm"; return 0
    fi
    echo "try again — or q to abort" >&2
  done
}

prompt_model() { # -> normalized model id or 'inherit' on stdout; all chatter on stderr.
                 # rc 1 means skip (empty input, q/quit, EOF). Invalid grammar and
                 # definitively-unknown probe results re-prompt; unverifiable probes are
                 # accepted with a note because validation is best-effort, never a hard
                 # network dependency. Ctrl-C is fatal through the caller's INT trap —
                 # because callers collect before writing, it leaves zero partial config
  local input norm trimmed cli_default prov prc=0
  devin_default_model
  cli_default="${DEVIN_CFG_MODEL:-unknown}"
  {
    echo "Agent sessions can be pinned to a Devin model for this repo."
    if [ -n "$MODEL" ]; then
      case "$SRC_MODEL" in
        env)   prov=environment ;;
        saved) prov='saved repo config' ;;
        *)     prov="$SRC_MODEL" ;;
      esac
      echo "Current model pin: $MODEL ($prov)"
    else
      echo "Current model pin: none — sessions inherit the Devin CLI default."
    fi
    echo "Devin CLI default: $cli_default"
    echo "That default can drift with interactive model switching unless this repo pins a model."
    echo "Enter a model id, 'inherit' to remove the pin, or empty to skip."
  } >&2
  while :; do
    input=''
    if ! IFS= read -r -p "model> " input; then echo "skipped — no model change" >&2; return 1; fi   # EOF
    trimmed="${input#"${input%%[![:space:]]*}"}"; trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    case "$trimmed" in
      [Qq]|[Qq][Uu][Ii][Tt]) echo "skipped — no model change" >&2; return 1 ;;
    esac
    [ -n "$trimmed" ] || { echo "skipped — no model change" >&2; return 1; }
    if ! norm="$(normalize_model_input "$input")"; then
      echo "try again — or empty to skip" >&2
      continue
    fi
    [ "$norm" = "inherit" ] && { printf '%s' "$norm"; return 0; }
    prc=0; probe_model_candidate "$norm" || prc=$?
    case "$prc" in
      0) printf '%s' "$norm"; return 0 ;;
      1) echo "devin does not know model '$norm' — try again, or empty to skip" >&2 ;;
      *) echo "note: couldn't verify '$norm' with devin — saving it anyway" >&2
         printf '%s' "$norm"; return 0 ;;
    esac
  done
}

select_reviewer_bots() { # owner/name candidates-file -> validated normalized bot list on stdout; rc 1 on abort.
                         # repo resolution is the caller's job (cmd_on passes detect_repo's
                         # resolution, cmd_init its own) so detection targets the same repo
                         # the config lands in. The caller owns candidates-file cleanup —
                         # this helper is stdout-captured, so registering it here would die
                         # with the command-substitution subshell
  local rr="$1" candf="$2" norm
  detect_reviewer_bots "$rr" >"$candf" 2>/dev/null || : >"$candf"
  if ! norm="$(prompt_reviewer_bots "$candf")"; then return 1; fi
  warn_bots_entry "$norm" "$candf"
  printf '%s\n' "$norm"
}

bots_init_needed() { # -> rc 0 when neither bot config nor an author allowlist exists: a watcher
                     # started now would silently ignore all [bot] feedback. AUTHOR_FILTER
                     # bypasses regardless of provenance — it is already an explicit selection
  [ "$SRC_BOTS" = "default" ] && [ -z "$AUTHOR_FILTER" ]
}

ensure_bots_init() { # owner/name -> guarantee bot configuration before a watcher starts:
                     # interactive runs prompt once per repo (an abort stops the launch —
                     # no targets/config write may follow); noninteractive runs fail closed
                     # with remediation. The optional model prompt is collected before the
                     # bots write, then writes land bots-first. After either write the
                     # in-process MODEL/SRC_MODEL values are synced so cmd_on's save_config
                     # preserves just-written keys instead of stripping them, and cannot
                     # resurrect a just-deleted model pin
  bots_init_needed || return 0
  local rr="$1" norm candf model_out='' model_norm='' model_action=skip
  trap init_temp_cleanup EXIT   # caller-owned candidates-file cleanup — same guarantees as cmd_init
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if ! init_tty; then
    die "no reviewer bots configured — bot feedback would be silently ignored.
  fix: run 'pr-agent init' in this repo, or re-run with PR_AGENT_BOTS='name[bot]'
       (or PR_AGENT_BOTS=none to opt out), or set PR_AGENT_AUTHOR"
  fi
  candf="$(mktemp "${TMPDIR:-/tmp}/pr-agent-init-cands.XXXXXX")"
  INIT_TEMPS+=("$candf")
  if ! norm="$(select_reviewer_bots "$rr" "$candf")"; then
    rm -f "$candf"
    echo "no reviewer bots configured — not starting the watcher" >&2
    return 1
  fi
  rm -f "$candf"

  # An exported PR_AGENT_MODEL is already the answer: cmd_on's save_config will pin it.
  # Otherwise ask the optional question. Empty/q/EOF skips without blocking the launch;
  # Ctrl-C is fatal here, before either config write, by the trap above.
  [ "$SRC_MODEL" = "env" ] || prepare_model_probe_root
  if [ "$SRC_MODEL" != "env" ] && model_out="$(prompt_model)"; then
    model_norm="$model_out"
    if [ "$model_norm" = "inherit" ]; then model_action=delete
    elif [ -n "$model_norm" ]; then model_action=save; fi
  fi

  save_config_value BOTS "$norm" || return 1
  BOTS="$norm"; SRC_BOTS=saved; EBOTS="$(effective_bots)"
  echo "reviewer bots: $norm" >&2
  case "$model_action" in
    save)
      save_config_value MODEL "$model_norm" || return 1
      MODEL="$model_norm"; SRC_MODEL=saved
      echo "model pin: $MODEL" >&2 ;;
    delete)
      del_config_value MODEL || return 1
      MODEL=''; SRC_MODEL=default
      echo "model pin removed — sessions inherit the Devin CLI default" >&2 ;;
  esac
}

cmd_init() { # [--model MODEL|inherit] [bot-logins|none…] -> targeted config writes only.
             # Positional bot arguments join with commas. A model flag/env input is a
             # scriptable noninteractive path (it never prompts); with no positional bots,
             # no model input, and a tty, detection + both prompts run interactively.
             # Interactive outcomes collect first, then bots write, then model write/delete —
             # Ctrl-C at either prompt therefore leaves zero config writes
  trap init_temp_cleanup EXIT
  trap 'exit 130' INT   # bash does not run EXIT traps on fatal-signal deaths —
  trap 'exit 143' TERM  # converting to a normal exit keeps the temp cleanup guaranteed
  local rr norm joined candf positional_count=0 interactive=0 wrote=0
  local model_flag='' model_flag_set=0 model_input='' model_source=''
  local model_norm='' model_action=skip model_out='' prc=0 usage
  usage="usage: pr-agent init [--model MODEL|inherit] [bot-logins|none…]"
  rr="$(resolve_init_repo)"
  if [ "$SRC_BOTS" = "env" ]; then
    echo "warning: PR_AGENT_BOTS is set in the environment ('$BOTS') — it overrides the saved value while set" >&2
  elif [ "$SRC_BOTS" = "saved" ]; then
    echo "current reviewer bots: $BOTS — replacing" >&2
  fi
  if [ "$SRC_MODEL" = "env" ] && [ -n "${CFG_MODEL:-}" ] && [ "$CFG_MODEL" != "$MODEL" ]; then
    echo "warning: PR_AGENT_MODEL is set in the environment ('$MODEL') — it overrides the saved value while set" >&2
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --model)
        [ $# -ge 2 ] || die "$usage"
        model_flag="$2"; model_flag_set=1; shift 2 ;;
      --model=*)
        model_flag="${1#--model=}"; model_flag_set=1; shift ;;
      --*)
        die "unknown init option '$1' — $usage" ;;
      *)
        if [ "$positional_count" -eq 0 ]; then joined="$1"; else joined+=",$1"; fi
        positional_count=$((positional_count + 1)); shift ;;
    esac
  done

  # Positional bots normalize before any model probe/write. warn_bots_entry's
  # best-effort network lookups stay after every input has validated.
  if [ "$positional_count" -gt 0 ]; then
    if ! norm="$(normalize_bots_input "$joined" /dev/null)"; then return 1; fi
  fi

  if [ "$model_flag_set" -eq 1 ]; then
    model_input="$model_flag"; model_source=flag
  elif [ -n "${PR_AGENT_MODEL:-}" ]; then
    model_input="$PR_AGENT_MODEL"; model_source=env
  fi
  if [ -n "$model_source" ]; then
    if ! model_norm="$(normalize_model_input "$model_input")"; then return 1; fi
    if [ -z "$model_norm" ]; then
      model_action=skip
      echo "empty model input — skipping model change" >&2
    elif [ "$model_norm" = "inherit" ]; then
      model_action=delete
    else
      prepare_model_probe_root
      prc=0; probe_model_candidate "$model_norm" || prc=$?
      case "$prc" in
        0) model_action=save ;;
        1) echo "devin reported Unknown model for '$model_norm' — not saving" >&2; return 1 ;;
        *) echo "note: couldn't verify '$model_norm' with devin — saving it anyway" >&2
           model_action=save ;;
      esac
    fi
  fi

  if [ "$positional_count" -gt 0 ]; then
    warn_bots_entry "$norm" ""
  elif [ -z "$model_source" ]; then
    init_tty || die "no bot logins given and stdin is not a terminal — pass them explicitly: pr-agent init 'averrooes[bot]' (or 'pr-agent init none')"
    interactive=1
  fi

  if [ "$interactive" -eq 1 ]; then
    candf="$(mktemp "${TMPDIR:-/tmp}/pr-agent-init-cands.XXXXXX")"
    INIT_TEMPS+=("$candf")
    if ! norm="$(select_reviewer_bots "$rr" "$candf")"; then rm -f "$candf"; return 1; fi
    rm -f "$candf"
    prepare_model_probe_root
    if model_out="$(prompt_model)"; then
      model_norm="$model_out"
      if [ "$model_norm" = "inherit" ]; then model_action=delete; else model_action=save; fi
    fi
  fi

  # Every prompt/probe has completed. Only now may either targeted write land.
  if [ "$positional_count" -gt 0 ] || [ "$interactive" -eq 1 ]; then
    save_config_value BOTS "$norm" || return 1
    wrote=1
    case "$norm" in
      none) echo "bot feedback disabled for $rr (explicit 'none' saved to repo config)" ;;
      *)    echo "reviewer bots for $rr: $norm — saved to repo config" ;;
    esac
  fi
  case "$model_action" in
    save)
      save_config_value MODEL "$model_norm" || return 1
      wrote=1
      echo "model pin for $rr: $model_norm — saved to repo config"
      if [ -n "${PR_AGENT_MODEL:-}" ] && [ "$PR_AGENT_MODEL" != "$model_norm" ]; then
        echo "warning: PR_AGENT_MODEL='$PR_AGENT_MODEL' remains in the environment and overrides repo config while set — unset it" >&2
      fi ;;
    delete)
      del_config_value MODEL || return 1
      wrote=1
      echo "model pin removed for $rr — sessions inherit the Devin CLI default"
      if [ -n "${PR_AGENT_MODEL:-}" ]; then
        echo "warning: PR_AGENT_MODEL='$PR_AGENT_MODEL' remains in the environment and overrides repo config while set — unset it" >&2
      fi ;;
  esac
  if [ "$wrote" -eq 1 ] && { is_running || [ -f "$LAUNCHD_PLIST" ]; }; then
    echo "warning: a watcher is active — restart it (pr-agent off, then pr-agent on) for the new values/model pin to take effect" >&2
  fi
}

