#!/usr/bin/env bash
# Fixtures for need_devin — the fail-closed Devin CLI preflight in cmd_on.
# A missing/non-executable/builtin/relative-broken DEVIN_BIN must die before
# any gh call or repo-metadata state write; a resolvable binary passes through
# to the rest of cmd_on. Relative paths — including a bare name resolved
# through a relative PATH entry — are canonicalized so watcher/worktree cwd
# changes can't break them. Scratch state + stubbed gh/launchctl — no real
# GitHub, no real watcher, no real launchd (temp HOME for the plist fixture).
set -euo pipefail
cd "$(dirname "$0")/.."

export PR_AGENT_UPDATE_CHECK=0
export PR_AGENT_REPO=test/preflight
# the bots gate is orthogonal to these fixtures — opt out so preflight ordering stays isolated
export PR_AGENT_BOTS=none

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo " FAIL $1 — want '$2', got '$3'"; fail=1; fi
}

G="$(mktemp -d /tmp/pr-agent-preflight-bin.XXXXXX)"
R="$(mktemp -d /tmp/pr-agent-preflight-repo.XXXXXX)"
H="$(mktemp -d /tmp/pr-agent-preflight-home.XXXXXX)"
S="$(mktemp -d /tmp/pr-agent-preflight-state.XXXXXX)"
GH_STUB_LOG="$(mktemp /tmp/pr-agent-preflight-ghlog.XXXXXX)"
rm -f "$GH_STUB_LOG"   # only exists once gh is actually invoked
trap 'rm -rf "$G" "$R" "$R"-* "$H" "$S" "$GH_STUB_LOG"' EXIT

# stub gh — logs every invocation to $GH_STUB_LOG; pr view resolves iff N in $GH_STUB_PRS
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$GH_STUB_LOG"
case "$1/$2" in
  pr/view) case " ${GH_STUB_PRS:-} " in
             *" $3 "*) echo "{\"number\":$3}" ;;
             *) echo "GraphQL: Could not resolve to a PullRequest with the number of $3." >&2; exit 1 ;;
           esac ;;
esac
exit 0
STUB
chmod +x "$G/gh"

# stub launchctl — bootstrap/bootout are noops (the plist itself is the fixture artifact)
cat >"$G/launchctl" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$G/launchctl"

# stub nohup — safety net: a fixture that unexpectedly passes the preflight must
# never leak a real _loop watcher (the stub exits immediately instead of execing)
cat >"$G/nohup" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$G/nohup"

export PATH="$G:$PATH" GH_STUB_PRS="42" GH_STUB_LOG
D="$S/repos/test__preflight"

# scratch git repo holding an executable stub-devin (the relative-path fixture's cwd)
git -C "$R" init -q
git -C "$R" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
cat >"$R/stub-devin" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$R/stub-devin"
R="$(cd "$R" && pwd -P)"

reset_state() { # -> fresh per-fixture state root + gh log
  rm -rf "$S"; S="$(mktemp -d /tmp/pr-agent-preflight-state.XXXXXX)"
  D="$S/repos/test__preflight"
  rm -f "$GH_STUB_LOG"
}

run_on() { # devin-value args... -> rc in $rc, combined output in $out, fresh state
  reset_state
  rc=0
  out="$(env PR_AGENT_STATE_DIR="$S" DEVIN_BIN="$1" HOME="$H" ./pr-agent on "${@:2}" 2>&1)" || rc=$?
  rm -rf "$H"; H="$(mktemp -d /tmp/pr-agent-preflight-home.XXXXXX)"
}

expect_death() { # name -> assert preflight death: rc 1, devin message, zero gh calls, zero repo-metadata writes
  local n="$1"
  check "$n: rc 1" 1 "$rc"
  case "$out" in *"devin CLI not found"*) echo "  ok   $n: die message" ;;
    *) echo " FAIL $n: output — $out"; fail=1 ;; esac
  if [ -e "$GH_STUB_LOG" ]; then echo " FAIL $n: gh invoked — $(cat "$GH_STUB_LOG")"; fail=1
  else echo "  ok   $n: zero gh calls"; fi
  local f bad=''
  for f in repo repo_dir me base targets pid config map.json; do
    [ -e "$D/$f" ] && bad+="$f "
  done
  if [ -z "$bad" ]; then echo "  ok   $n: zero repo-metadata state writes"
  else echo " FAIL $n: state written — $bad"; fail=1; fi
}

expect_plist_devin() { # name want -> assert the temp-home launchd plist embeds want as an absolute DEVIN_BIN
  local n="$1" want="$2" plist embedded
  plist="$H/Library/LaunchAgents/dev.pr-agent.test__preflight.plist"
  if [ -f "$plist" ]; then echo "  ok   $n: plist written under temp HOME"
  else echo " FAIL $n: no plist at $plist — out: $out"; fail=1; fi
  embedded="$(sed -n 's#.*<key>DEVIN_BIN</key><string>\(.*\)</string>.*#\1#p' "$plist" 2>/dev/null || true)"
  check "$n: plist DEVIN_BIN canonicalized" "$want" "$embedded"
  case "$embedded" in /*) echo "  ok   $n: embedded path absolute" ;;
    *) echo " FAIL $n: embedded path not absolute — $embedded"; fail=1 ;; esac
}

echo "preflight: unresolvable DEVIN_BIN dies before any gh call or state write"

run_on /nonexistent/bin/devin;            expect_death "nonexistent path"
run_on /nonexistent/bin/devin 6
case "$out" in *"not a pull request"*) echo " FAIL ordering: validation error instead of preflight — $out"; fail=1 ;;
  *) echo "  ok   ordering: preflight fires before PR validation" ;; esac

nf="$R/not-executable"; echo '#!/usr/bin/env bash' >"$nf"   # no +x bit
run_on "$nf";                                             expect_death "non-executable file"
run_on "$R/stub-devin/";                                  expect_death "trailing slash on executable file"
run_on /tmp;                                              expect_death "directory as DEVIN_BIN"
# cd is a poor builtin fixture on macOS — /usr/bin/cd exists (POSIX builtin
# executables), so type -P legitimately resolves it. declare is bash-only:
# no executable counterpart anywhere, so a resolution proves type -P isn't
# falling for builtins the way command -v would.
run_on declare;                                           expect_death "shell builtin as bare name"
run_on die;                                               expect_death "function-named bare name"
run_on devin-definitely-missing-xyz;                      expect_death "bare name missing from PATH"

echo "preflight: resolvable devin passes through to validation"

cp "$R/stub-devin" "$G/devin"; chmod +x "$G/devin"
run_on devin 6
check "stubbed devin + non-PR: rc 1" 1 "$rc"
case "$out" in *"devin CLI not found"*) echo " FAIL preflight wrongly rejected a valid stub — $out"; fail=1 ;;
  *"not a pull request"*) echo "  ok   preflight passed — validation error surfaces" ;;
  *) echo " FAIL unexpected output — $out"; fail=1 ;; esac
if [ -e "$GH_STUB_LOG" ]; then echo "  ok   gh was reached after the preflight"
else echo " FAIL detect_repo/validation never ran"; fail=1; fi

echo "preflight: relative path canonicalized into the launchd plist"

reset_state; rm -rf "$H"; H="$(mktemp -d /tmp/pr-agent-preflight-home.XXXXXX)"
P="$(pwd -P)/pr-agent"   # absolute path to the script under test — cwd inside $R needs it
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" DEVIN_BIN=./stub-devin HOME="$H" "$P" on --launchd 2>&1)" || rc=$?
check "launchd install rc" 0 "$rc"
expect_plist_devin "relative path" "$R/stub-devin"

echo "preflight: bare name resolved through a relative PATH entry is canonicalized"

mkdir "$R/relbin"; cp "$R/stub-devin" "$R/relbin/devin"; chmod +x "$R/relbin/devin"
reset_state; rm -rf "$H"; H="$(mktemp -d /tmp/pr-agent-preflight-home.XXXXXX)"
rc=0
out="$(cd "$R" && env PATH="relbin:$G:$PATH" PR_AGENT_STATE_DIR="$S" DEVIN_BIN=devin HOME="$H" "$P" on --launchd 2>&1)" || rc=$?
check "relative-PATH launchd install rc" 0 "$rc"
expect_plist_devin "relative PATH" "$R/relbin/devin"

echo
if [ "$fail" -eq 0 ]; then echo "devin-preflight: all checks passed"; else echo "devin-preflight: FAILURES"; exit 1; fi
