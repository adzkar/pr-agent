# tests/lib.sh — shared helpers for function-level harnesses. Source it, then
# src_load the modules under test:
#
#   . "$REPO/tests/lib.sh"
#   STATE_DIR="$scratch"      # inputs first: modules derive globals from them
#   src_load settings status  # sources src/020-settings.sh + src/180-status.sh
#   gh() { …; }               # stubs/overrides last: sourcing redefines them
#
# Sourced modules don't inherit the harness's shell options (or anything else
# from a parent process): a fixture that relies on errexit/nounset opts in with
# `set -euo pipefail` in the shell that calls src_load.

SRC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../src" && pwd)"

src_load() { # module... -> source src/NNN-<module>.sh files in the caller's shell; die on a missing/ambiguous/refused module
  # Refused: header (000), repo-state (010) and dispatch (190) run bootstrap
  # or command dispatch at source time — mkdir under $STATE_ROOT,
  # migrate_legacy_state, resolve_repo_slug, load_settings, the `case`
  # dispatch. Harnesses that need those run ./pr-agent end to end instead.
  # Unset-only defaults keep source-time expansions (LAUNCHD_PLIST="$HOME/…",
  # LAUNCHD_LABEL="…$REPO_SLUG") safe under set -u / env -i. The STATE_DIR
  # default fails closed for 180-status, whose STATUS_* paths derive from it
  # at source time: setting a scratch STATE_DIR *after* src_load would leave
  # them pointing at /nonexistent and the harness testing nothing.
  : "${STATE_DIR:=/nonexistent}" "${REPO_SLUG:=_test}" "${HOME:=/nonexistent}"
  local _sl_m _sl_f _sl_n
  local -a _sl_hits
  for _sl_m in "$@"; do
    case "$_sl_m" in
      header|repo-state|dispatch)
        echo "src_load: refusing '$_sl_m' — it runs bootstrap/dispatch side effects at source time; test it via ./pr-agent" >&2
        exit 2 ;;
    esac
    _sl_hits=()
    for _sl_f in "$SRC_LIB_DIR"/[0-9][0-9][0-9]-"$_sl_m".sh; do
      [ -f "$_sl_f" ] && _sl_hits+=("$_sl_f")
    done
    _sl_n=${#_sl_hits[@]}
    [ "$_sl_n" -eq 1 ] || { echo "src_load: '$_sl_m' matches $_sl_n src/NNN-$_sl_m.sh files (want exactly 1)" >&2; exit 2; }
    if [ "$_sl_m" = status ] && [ "$STATE_DIR" = /nonexistent ]; then
      echo "src_load: refusing 'status' while STATE_DIR is unset — set the scratch STATE_DIR before src_load" >&2
      exit 2
    fi
    # shellcheck disable=SC1090
    . "${_sl_hits[0]}"
  done
}
