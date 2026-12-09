#!/usr/bin/env bash
# Fixtures for bootstrap()/state_paths() in src/010-repo-state.sh — sourcing
# every non-dispatch module must touch nothing; only bootstrap creates state
# dirs, migrates the legacy flat layout, and sets STATE_ROOT/REPO_SLUG/STATE_DIR
# + every path global. Scratch HOME/state root/TMPDIR under env -i, non-git cwd,
# no gh (bash only).
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$REPO/tests/lib.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }

# probe ENV... -- SCRIPT -> stdout of SCRIPT run after loading every non-dispatch
# src module in a clean env from a non-git cwd; SCRIPT sees helper `show NAME...`
# printing NAME=value|<unset>
probe() {
  local -a envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  ( cd "$T/cwd" && env -i PATH=/usr/bin:/bin TMPDIR="$T/tmp" "${envs[@]}" bash -c '
      set -euo pipefail
      . "$1"
      _boot_mods=()
      for _boot_f in "$SRC_LIB_DIR"/[0-9][0-9][0-9]-*.sh; do
        _boot_base=${_boot_f##*/}; _boot_base=${_boot_base%.sh}
        _boot_mod=${_boot_base#???-}
        [ "$_boot_mod" = dispatch ] || _boot_mods+=("$_boot_mod")
      done
      [ "${#_boot_mods[@]}" -gt 0 ] || { echo "probe: no src modules found" >&2; exit 2; }
      src_load "${_boot_mods[@]}"
      unset _boot_f _boot_base _boot_mod _boot_mods
      show() { local n; for n in "$@"; do if [ -n "${!n+x}" ]; then echo "$n=${!n}"; else echo "$n=<unset>"; fi; done; }
      eval "$2"' _ "$LIB" "$1" )
}
count() { find "$1" -mindepth 1 2>/dev/null | wc -l | tr -d ' '; }
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

mkdir -p "$T/cwd" "$T/tmp"
GLOBALS='STATE_ROOT REPO_SLUG STATE_DIR PID_FILE MAP_FILE LOG_FILE PRS_CACHE PRS_EXTRA PRS_LOCK LAUNCHD_LABEL LAUNCHD_PLIST STATUS_PENDING STATUS_PENDING_TS STATUS_MODELS'

echo "== sourcing every non-dispatch module has no side effects =="

H="$T/home1"; mkdir -p "$H"
out="$(probe HOME="$H" -- "show $GLOBALS")"
check "scratch HOME untouched after src_load"   0 "$(count "$H")"
check "scratch cwd untouched after src_load"    0 "$(count "$T/cwd")"
check "scratch TMPDIR untouched after src_load" 0 "$(count "$T/tmp")"
for g in $GLOBALS; do check "$g unset after src_load" "<unset>" "$(val "$out" "$g")"; done

echo "== bootstrap: default STATE_ROOT under HOME, PR_AGENT_REPO slug =="

out="$(probe HOME="$H" PR_AGENT_REPO=own/name -- "bootstrap; show $GLOBALS")"
R="$H/.local/state/pr-agent"; S="$R/repos/own__name"
check "STATE_ROOT defaults under HOME" "$R" "$(val "$out" STATE_ROOT)"
check "REPO_SLUG from PR_AGENT_REPO"   own__name "$(val "$out" REPO_SLUG)"
check "STATE_DIR"                      "$S" "$(val "$out" STATE_DIR)"
check "PID_FILE"                       "$S/pid" "$(val "$out" PID_FILE)"
check "MAP_FILE"                       "$S/map.json" "$(val "$out" MAP_FILE)"
check "LOG_FILE"                       "$S/watch.log" "$(val "$out" LOG_FILE)"
check "PRS_CACHE"                      "$S/prs.jsonl" "$(val "$out" PRS_CACHE)"
check "PRS_EXTRA"                      "$S/prs_extra.jsonl" "$(val "$out" PRS_EXTRA)"
check "PRS_LOCK"                       "$S/prs.lock" "$(val "$out" PRS_LOCK)"
check "LAUNCHD_LABEL"                  dev.pr-agent.own__name "$(val "$out" LAUNCHD_LABEL)"
check "LAUNCHD_PLIST under HOME"       "$H/Library/LaunchAgents/dev.pr-agent.own__name.plist" "$(val "$out" LAUNCHD_PLIST)"
check "STATUS_PENDING"                 "$S/status_pending" "$(val "$out" STATUS_PENDING)"
check "STATUS_PENDING_TS"              "$S/status_pending.ts" "$(val "$out" STATUS_PENDING_TS)"
check "STATUS_MODELS"                  "$S/status_models" "$(val "$out" STATUS_MODELS)"
got="$(cd "$S" && find . -mindepth 1 | sort | tr '\n' ' ')"
check "state subdirs created"          "./feedback ./locks ./logs ./running ./seen " "$got"
check "no launchd plist written"       no "$([ -e "$H/Library" ] && echo yes || echo no)"

echo "== legacy flat layout migrates only at bootstrap =="

H="$T/home2"; R="$T/root2"; mkdir -p "$H" "$R"
echo '{}' >"$R/map.json"; echo own/legacy >"$R/repo"; echo 1 >"$R/pid"
probe HOME="$H" PR_AGENT_STATE_DIR="$R" -- ":" >/dev/null
check "legacy files untouched after src_load" "map.json pid repo " "$(ls "$R" | tr '\n' ' ')"
check "HOME untouched after src_load"         0 "$(count "$H")"
out="$(probe HOME="$H" PR_AGENT_STATE_DIR="$R" -- "bootstrap; show STATE_ROOT REPO_SLUG STATE_DIR")"
check "PR_AGENT_STATE_DIR is STATE_ROOT" "$R" "$(val "$out" STATE_ROOT)"
check "slug from migrated current"       own__legacy "$(val "$out" REPO_SLUG)"
check "STATE_DIR under PR_AGENT_STATE_DIR" "$R/repos/own__legacy" "$(val "$out" STATE_DIR)"
check "legacy map moved"                 '{}' "$(cat "$R/repos/own__legacy/map.json" 2>/dev/null || echo missing)"
check "legacy pid removed"               no "$([ -e "$R/pid" ] && echo yes || echo no)"
check "current written"                  own__legacy "$(cat "$R/current" 2>/dev/null || echo missing)"
check "HOME still untouched"             0 "$(count "$H")"

echo "== state_paths derives from a scratch STATE_DIR without touching it =="

H="$T/home3"; SD="$T/sd3"; mkdir -p "$H"
out="$(probe HOME="$H" -- "STATE_DIR='$SD' REPO_SLUG=x__y; state_paths; show STATE_ROOT MAP_FILE LAUNCHD_PLIST STATUS_MODELS")"
check "state_paths leaves STATE_ROOT unset" "<unset>" "$(val "$out" STATE_ROOT)"
check "state_paths MAP_FILE"        "$SD/map.json" "$(val "$out" MAP_FILE)"
check "state_paths LAUNCHD_PLIST"   "$H/Library/LaunchAgents/dev.pr-agent.x__y.plist" "$(val "$out" LAUNCHD_PLIST)"
check "state_paths STATUS_MODELS"   "$SD/status_models" "$(val "$out" STATUS_MODELS)"
check "state_paths creates nothing" no "$([ -e "$SD" ] && echo yes || echo no)"
check "state_paths HOME untouched"  0 "$(count "$H")"

echo "== dispatch stays refused =="

rc=0; err="$(env -i PATH=/usr/bin:/bin bash -c '. "$1"; src_load dispatch' _ "$LIB" 2>&1)" || rc=$?
check "src_load dispatch exits 2" 2 "$rc"
case "$err" in *"refusing 'dispatch'"*) ok "refusal names dispatch" ;; *) bad "refusal names dispatch" "$err" ;; esac

echo
echo "bootstrap: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
