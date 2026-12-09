# tests/lib.sh — shared helpers for function-level harnesses. Source it, then
# src_load the modules under test:
#
#   . "$REPO/tests/lib.sh"
#   STATE_DIR="$scratch"      # inputs first
#   src_load settings status-cells  # sources src/020-settings.sh + src/180-status-cells.sh
#   gh() { …; }               # stubs/overrides last: sourcing redefines them
#
# Sourcing has no side effects: path globals (MAP_FILE, LAUNCHD_PLIST, STATUS_*…)
# stay unset until bootstrap runs. A harness with a scratch STATE_DIR that needs
# them src_loads repo-state and calls state_paths; bootstrap itself re-resolves
# STATE_ROOT/REPO_SLUG/STATE_DIR from the env and cwd and creates the state dirs.
#
# Sourced modules don't inherit the harness's shell options (or anything else
# from a parent process): a fixture that relies on errexit/nounset opts in with
# `set -euo pipefail` in the shell that calls src_load.

SRC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../src" && pwd)"

src_load() { # module... -> source src/NNN-<module>.sh files in the caller's shell; die on a missing/ambiguous/refused module
  local _sl_m _sl_f _sl_n
  local -a _sl_hits
  for _sl_m in "$@"; do
    if [ "$_sl_m" = dispatch ]; then
      echo "src_load: refusing 'dispatch' — it runs bootstrap + command dispatch at source time; test it via ./pr-agent" >&2
      exit 2
    fi
    _sl_hits=()
    for _sl_f in "$SRC_LIB_DIR"/[0-9][0-9][0-9]-"$_sl_m".sh; do
      [ -f "$_sl_f" ] && _sl_hits+=("$_sl_f")
    done
    _sl_n=${#_sl_hits[@]}
    [ "$_sl_n" -eq 1 ] || { echo "src_load: '$_sl_m' matches $_sl_n src/NNN-$_sl_m.sh files (want exactly 1)" >&2; exit 2; }
    # shellcheck disable=SC1090
    . "${_sl_hits[0]}"
  done
}
