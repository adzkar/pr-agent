#!/usr/bin/env bash
# Fixtures for the cmd_on reviewer-bot integration — scratch state, stubbed
# gh/devin/nohup/launchctl, temp HOME, noninteractive stdin. Covers the
# fail-closed matrix, AUTHOR_FILTER/env/saved/none bypasses, empty-CFG_BOTS
# fallthrough, validation-before-prompt ordering, and the env migration pins
# (including PR_AGENT_MODEL through save_config). Interactive on-prompting
# and the model-step in-process sync live in tests/init_pty.py.
set -euo pipefail
cd "$(dirname "$0")/.."

export PR_AGENT_UPDATE_CHECK=0
unset PR_AGENT_REPO PR_AGENT_BOTS PR_AGENT_MODEL PR_AGENT_AUTHOR DEVIN_BIN DEVIN_MODEL PR_AGENT_DEVIN_CONFIG

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo " FAIL $1 — want '$2', got '$3'"; fail=1; fi
}

G="$(mktemp -d /tmp/pr-agent-on-bin.XXXXXX)"
R="$(mktemp -d /tmp/pr-agent-on-repo.XXXXXX)"
H="$(mktemp -d /tmp/pr-agent-on-home.XXXXXX)"
S="$(mktemp -d /tmp/pr-agent-on-state.XXXXXX)"
trap 'rm -rf "$G" "$R" "$H" "$S"' EXIT

# stub gh — pr view validates only $GH_STUB_PRS members; everything else empty success
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
case "$1/$2" in
  pr/view) case " ${GH_STUB_PRS:-} " in
             *" $3 "*) echo "{\"number\":$3,\"state\":\"OPEN\",\"title\":\"t\",\"updated\":\"u\"}" ;;
             *) echo "GraphQL: Could not resolve to a PullRequest with the number of $3." >&2; exit 1 ;;
           esac ;;
  api/graphql) echo '{"data":{"repository":{"pullRequests":{"nodes":[]}}}}' ;;
esac
exit 0
STUB
chmod +x "$G/gh"
for b in devin launchctl nohup; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$G/$b"; chmod +x "$G/$b"
done
export PATH="$G:$PATH"

git -C "$R" init -q
git -C "$R" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
git -C "$R" remote add origin "git@github.com:test/oncmd.git"
R="$(cd "$R" && pwd -P)"
P="$(pwd -P)/pr-agent"

reset_state() {
  rm -rf "$S"; S="$(mktemp -d /tmp/pr-agent-on-state.XXXXXX)"
  D="$S/repos/test__oncmd"
}

run_on() { # extra-env... -- on-args... -> rc/out with fresh state, noninteractive stdin
  reset_state
  rc=0
  out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$@" "$P" on </dev/null 2>&1)" || rc=$?
}

echo "on: noninteractive without bot config fails closed"

run_on
check "bare on dies" 1 "$rc"
case "$out" in *"pr-agent init"*) echo "  ok   remediation names pr-agent init" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
case "$out" in *"PR_AGENT_BOTS=none"*) echo "  ok   remediation names the none opt-out" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
check "no targets written" "" "$(cat "$D/targets" 2>/dev/null)"
check "no watcher pid" "" "$(cat "$D/pid" 2>/dev/null)"
if [ -e "$D/config" ]; then echo " FAIL config written"; fail=1; else echo "  ok   no config written"; fi

echo "on: bypasses"

run_on PR_AGENT_AUTHOR=alice
check "AUTHOR_FILTER bypass rc" 0 "$rc"
check "AUTHOR_FILTER bypass targets" "all" "$(cat "$D/targets" 2>/dev/null)"

run_on "PR_AGENT_BOTS=envbot[bot]"
check "env bots bypass rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "env bots pinned by save_config" 'envbot[bot]' "$rt"

run_on PR_AGENT_BOTS=none
check "env none bypass rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "migration: env none pins CFG_BOTS=none" "none" "$rt"

run_on PR_AGENT_BOTS=none PR_AGENT_MODEL=swe
check "env model bypass rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "env model pins through save_config" 'swe' "$rt"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=saved\\[bot\\]\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" on </dev/null 2>&1)" || rc=$?
check "saved bots bypass rc" 0 "$rc"
check "saved bots targets" "all" "$(cat "$D/targets" 2>/dev/null)"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "saved bots value survives" 'saved[bot]' "$rt"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=none\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" on </dev/null 2>&1)" || rc=$?
check "saved none bypass rc" 0 "$rc"

echo "on: empty CFG_BOTS is uninitialized"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" on </dev/null 2>&1)" || rc=$?
check "empty CFG_BOTS fails closed" 1 "$rc"
case "$out" in *"pr-agent init"*) echo "  ok   empty value still gets remediation" ;; *) echo " FAIL output: $out"; fail=1 ;; esac

echo "on: validation precedes the bots check"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" GH_STUB_PRS=42 "$P" on 6 </dev/null 2>&1)" || rc=$?
check "invalid PR dies" 1 "$rc"
case "$out" in *"not a pull request"*) echo "  ok   validation error, not bots error" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
case "$out" in *"reviewer bots"*) echo " FAIL bots error preceded validation: $out"; fail=1 ;; *) echo "  ok   no bots error for invalid input" ;; esac
check "no targets after invalid input" "" "$(cat "$D/targets" 2>/dev/null)"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" GH_STUB_PRS=42 "$P" on 42 </dev/null 2>&1)" || rc=$?
check "valid PR without bots still fails closed" 1 "$rc"
case "$out" in *"reviewer bots"*) echo "  ok   validation passed, then bots check fired" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
check "no targets after bots failure" "" "$(cat "$D/targets" 2>/dev/null)"

echo "on: devin preflight precedes the bots check"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" DEVIN_BIN=definitely-not-a-real-binary "$P" on </dev/null 2>&1)" || rc=$?
check "broken devin dies" 1 "$rc"
case "$out" in *"devin CLI not found"*) echo "  ok   devin error first" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
case "$out" in *"reviewer bots"*) echo " FAIL bots error preceded devin preflight: $out"; fail=1 ;; *) echo "  ok   no bots error when devin is broken" ;; esac

echo "on: successful launch still works end to end"

run_on PR_AGENT_BOTS=none
check "launch rc" 0 "$rc"
case "$out" in *watching*) echo "  ok   watching message printed" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
check "targets written after ensure" "all" "$(cat "$D/targets" 2>/dev/null)"
[ -s "$D/pid" ] && echo "  ok   watcher pid written" || { echo " FAIL no pid"; fail=1; }

echo
if [ "$fail" -eq 0 ]; then echo "init-on: all checks passed"; else echo "init-on: FAILURES"; exit 1; fi
