# --- settings: env > saved per-repo config > default; provenance tracked -------

SETTING_NOTES=''   # "NAME:src" entries for rejected invalid numeric values — reported by config, source files untouched

SETTINGS="INTERVAL PERM_MODE SANDBOX MODEL AUTHOR_FILTER PR_AUTHOR_FILTER BOTS TRIGGER MAX_FAILS MAX_ROUNDS STOP_ON_APPROVE CONCURRENCY CI_TRIGGER CONFLICT_TRIGGER NOTIFY RETRY RETRY_MAX RETRY_RE RETRY_MSG SKIP_RE BOT_STATUS_RE SETUP_CMD MAIN_SYNC TABLE_ROWS ACTIVITY_LINES TITLE_W TITLE_LINES UPDATE_CHECK UPDATE_CHECK_EVERY STACK_STYLE STACK_MERGE"

DISPLAY_SETTINGS="TABLE_ROWS ACTIVITY_LINES TITLE_W TITLE_LINES"   # keys whose provenance persists via CFG_SRC_* markers — the only keys a marker may demote

cfg_src() { # NAME -> CFG_SRC_NAME for display keys; a CFG_SRC marker on any other key is inert
  local v='' s="CFG_SRC_$1"
  case " ${DISPLAY_SETTINGS:-} " in *" $1 "*) v="${!s:-}" ;; esac
  printf '%s' "$v"
}

resolve_str() { # NAME ENVNAME default -> RES + RES_SRC (env > saved CFG_NAME > default; first non-empty wins). A CFG_SRC_NAME=default marker demotes a saved value to default (display keys only).
  # ENVNAME is the documented PR_AGENT_* name, passed in full: six settings' env names differ
  # from PR_AGENT_<NAME> (PERM_MODE→PR_AGENT_MODE et al.) so the name must not be derived.
  local n="$1" e="$2" def="$3" c="CFG_$1" ev cv
  ev="${!e:-}"; cv="${!c:-}"
  if [ -n "$ev" ]; then RES="$ev"; RES_SRC=env
  elif [ -n "$cv" ]; then
    if [ "$(cfg_src "$n")" = default ]; then RES="$def"; RES_SRC=default
    else RES="$cv"; RES_SRC=saved; fi
  else RES="$def"; RES_SRC=default; fi
}

resolve_num() { # NAME ENVNAME default -> RES + RES_SRC like resolve_str, but the first *valid digits* layer wins; rejected values join SETTING_NOTES; CFG_SRC_NAME=default demotes like resolve_str (display keys only)
  local n="$1" e="$2" def="$3" c="CFG_$1" v src
  RES=''; RES_SRC=''
  for src in env saved; do
    if [ "$src" = env ]; then v="${!e:-}"; else v="${!c:-}"; fi
    [ -z "$v" ] && continue
    if [[ "$v" =~ ^[0-9]+$ ]]; then
      RES="$v"; RES_SRC="$src"
      [ "$src" = saved ] && [ "$(cfg_src "$n")" = default ] && { RES="$def"; RES_SRC=default; }
      break
    fi
    SETTING_NOTES+=" $n:$src"
  done
  [ -n "$RES_SRC" ] || { RES="$def"; RES_SRC=default; }
}

resolve_enum() { # NAME ENVNAME default valid... -> RES + RES_SRC like resolve_num, but the first layer whose value is in the valid list wins; rejected values join SETTING_NOTES. Not a display key — no CFG_SRC marker involvement.
  local n="$1" e="$2" def="$3" c="CFG_$1" v src a valid
  shift 3
  RES=''; RES_SRC=''
  for src in env saved; do
    if [ "$src" = env ]; then v="${!e:-}"; else v="${!c:-}"; fi
    [ -z "$v" ] && continue
    valid=''
    for a in "$@"; do [ "$v" = "$a" ] && valid=1; done
    if [ -n "$valid" ]; then
      RES="$v"; RES_SRC="$src"
      break
    fi
    SETTING_NOTES+=" $n:$src"
  done
  [ -n "$RES_SRC" ] || { RES="$def"; RES_SRC=default; }
}

setting_src() { # NAME -> provenance label env|saved|mode-default|default (default when unset, e.g. older scripts)
  eval "printf '%s' \"\${SRC_$1:-default}\""
}

apply_status_defaults() { # mode (watch|plain) -> mode defaults for keys with no env/saved provenance; marks them mode-default
  if [ "$(setting_src TITLE_LINES)" = default ]; then
    if [ "$1" = watch ]; then TITLE_LINES=0; else TITLE_LINES=3; fi
    SRC_TITLE_LINES=mode-default
  fi
}

effective_bots() { # -> BOTS as a comma list of whitespace-trimmed entries with every
                   # none sentinel removed. Consumers must not see the sentinel:
                   # retry/status matching compares without a [bot] gate, so a literal
                   # 'none' entry would silently do nothing there while looking
                   # configured. Defined here rather than in the reviewer-bot init
                   # section — load_settings runs before that section is parsed.
  local rest="$BOTS" item out=''
  while [ -n "$rest" ]; do
    case "$rest" in
      *,*) item="${rest%%,*}"; rest="${rest#*,}" ;;
      *)   item="$rest"; rest='' ;;
    esac
    item="${item#"${item%%[![:space:]]*}"}"; item="${item%"${item##*[![:space:]]}"}"
    [ -n "$item" ] || continue
    case "$item" in [Nn][Oo][Nn][Ee]) continue ;; esac
    out+="${out:+,}$item"
  done
  printf '%s' "$out"
}

load_settings() { # -> populate settings + SRC_<name> provenance; sources $STATE_DIR/config read-only
  if [ -f "$STATE_DIR/config" ]; then . "$STATE_DIR/config"; fi
  resolve_str  INTERVAL PR_AGENT_INTERVAL 120;              INTERVAL=$RES;        SRC_INTERVAL=$RES_SRC
  resolve_str  PERM_MODE PR_AGENT_MODE dangerous;           PERM_MODE=$RES;       SRC_PERM_MODE=$RES_SRC
  resolve_str  SANDBOX PR_AGENT_SANDBOX 0;                  SANDBOX=$RES;         SRC_SANDBOX=$RES_SRC
  resolve_str  MODEL PR_AGENT_MODEL '';                     MODEL=$RES;           SRC_MODEL=$RES_SRC
  resolve_str  AUTHOR_FILTER PR_AGENT_AUTHOR '';            AUTHOR_FILTER=$RES;   SRC_AUTHOR_FILTER=$RES_SRC
  resolve_str  PR_AUTHOR_FILTER PR_AGENT_PR_AUTHOR @me;     PR_AUTHOR_FILTER=$RES; SRC_PR_AUTHOR_FILTER=$RES_SRC
  resolve_str  BOTS PR_AGENT_BOTS '';                       BOTS=$RES;            SRC_BOTS=$RES_SRC
  EBOTS="$(effective_bots)"   # consumers read EBOTS, never raw BOTS — the none sentinel must not reach matching logic
  resolve_str  TRIGGER PR_AGENT_TRIGGER /agent;             TRIGGER=$RES;         SRC_TRIGGER=$RES_SRC
  resolve_str  MAX_FAILS PR_AGENT_MAX_FAILS 3;              MAX_FAILS=$RES;       SRC_MAX_FAILS=$RES_SRC
  resolve_str  MAX_ROUNDS PR_AGENT_MAX_ROUNDS 10;           MAX_ROUNDS=$RES;      SRC_MAX_ROUNDS=$RES_SRC
  resolve_str  STOP_ON_APPROVE PR_AGENT_STOP_ON_APPROVE 1;  STOP_ON_APPROVE=$RES; SRC_STOP_ON_APPROVE=$RES_SRC
  resolve_str  CONCURRENCY PR_AGENT_CONCURRENCY 2;          CONCURRENCY=$RES;     SRC_CONCURRENCY=$RES_SRC
  resolve_str  CI_TRIGGER PR_AGENT_CI 0;                    CI_TRIGGER=$RES;      SRC_CI_TRIGGER=$RES_SRC
  resolve_str  CONFLICT_TRIGGER PR_AGENT_CONFLICTS 0;       CONFLICT_TRIGGER=$RES; SRC_CONFLICT_TRIGGER=$RES_SRC
  resolve_str  NOTIFY PR_AGENT_NOTIFY 1;                    NOTIFY=$RES;          SRC_NOTIFY=$RES_SRC
  resolve_str  SKIP_RE PR_AGENT_SKIP_RE 'in-progress -->';  SKIP_RE=$RES;         SRC_SKIP_RE=$RES_SRC
  resolve_str  BOT_STATUS_RE PR_AGENT_BOT_STATUS_RE '\b(underway|already running|queued)\b'; BOT_STATUS_RE=$RES; SRC_BOT_STATUS_RE=$RES_SRC
  resolve_str  SETUP_CMD PR_AGENT_SETUP '';                 SETUP_CMD=$RES;       SRC_SETUP_CMD=$RES_SRC
  resolve_str  MAIN_SYNC PR_AGENT_MAIN_SYNC 0;              MAIN_SYNC=$RES;       SRC_MAIN_SYNC=$RES_SRC
  resolve_str  RETRY PR_AGENT_RETRY 1;                      RETRY=$RES;           SRC_RETRY=$RES_SRC
  resolve_str  RETRY_MAX PR_AGENT_RETRY_MAX 3;              RETRY_MAX=$RES;       SRC_RETRY_MAX=$RES_SRC
  resolve_str  RETRY_RE PR_AGENT_RETRY_RE '^Review failed:'; RETRY_RE=$RES;       SRC_RETRY_RE=$RES_SRC
  resolve_str  RETRY_MSG PR_AGENT_RETRY_MSG '';             RETRY_MSG=$RES;       SRC_RETRY_MSG=$RES_SRC
  [ -n "$RETRY_MSG" ] || RETRY_MSG='@{reviewer} the review run failed — please retry.'   # {reviewer} -> bot handle
  resolve_num  TABLE_ROWS PR_AGENT_TABLE_ROWS 0;            TABLE_ROWS=$RES;      SRC_TABLE_ROWS=$RES_SRC
  resolve_num  ACTIVITY_LINES PR_AGENT_ACTIVITY_LINES 6;    ACTIVITY_LINES=$RES;  SRC_ACTIVITY_LINES=$RES_SRC
  resolve_num  TITLE_W PR_AGENT_TITLE_W 0;                  TITLE_W=$RES;         SRC_TITLE_W=$RES_SRC
  resolve_num  TITLE_LINES PR_AGENT_TITLE_LINES 3;          TITLE_LINES=$RES;     SRC_TITLE_LINES=$RES_SRC
  resolve_str  UPDATE_CHECK PR_AGENT_UPDATE_CHECK 1;        UPDATE_CHECK=$RES;    SRC_UPDATE_CHECK=$RES_SRC
  resolve_num  UPDATE_CHECK_EVERY PR_AGENT_UPDATE_CHECK_EVERY 86400; UPDATE_CHECK_EVERY=$RES; SRC_UPDATE_CHECK_EVERY=$RES_SRC
  resolve_enum STACK_STYLE PR_AGENT_STACK_STYLE tip tip sequential; STACK_STYLE=$RES; SRC_STACK_STYLE=$RES_SRC
  resolve_enum STACK_MERGE PR_AGENT_STACK_MERGE off off auto; STACK_MERGE=$RES; SRC_STACK_MERGE=$RES_SRC
}

load_settings
FULL_CHECK_EVERY=10   # cycles; forces a full feedback fetch even if nothing looks changed

save_config() { # -> snapshot user-chosen settings to $STATE_DIR/config (v2): only env|saved provenance is written — resolver defaults stay unpinned so they can vary (mode-defaults, upgraded defaults); foreign lines preserved
  local tmp k re
  re='^CFG_(SRC_[A-Z0-9_]*'
  for k in $SETTINGS; do re+="|$k"; done
  re+=')='
  tmp="$(mktemp)"
  if [ -f "$STATE_DIR/config" ]; then
    { grep -vE "$re" "$STATE_DIR/config" | grep -vE '^# pr-agent config v?[0-9]* *$' || true; } >"$tmp"
  fi
  {
    echo '# pr-agent config v2'
    for k in $SETTINGS; do
      case "$(setting_src "$k")" in env|saved) printf 'CFG_%s=%q\n' "$k" "${!k}" ;; esac
    done
  } >>"$tmp"
  mv -f "$tmp" "$STATE_DIR/config"
}

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg" >>"$LOG_FILE"
  echo "$msg"
}

notify() { # subtitle message -> macOS notification (best effort)
  [ "$NOTIFY" = "1" ] && command -v osascript >/dev/null || return 0
  local sub="${1//\"/\'}" msg="${2//\"/\'}"
  osascript -e "display notification \"$msg\" with title \"pr-agent\" subtitle \"$sub\"" >/dev/null 2>&1 &
}

