#!/usr/bin/env bash
# Fixtures for 'pr-agent init' end-to-end — scratch state, stubbed gh/devin/
# launchctl/nohup, temp HOME. Covers the noninteractive behavior matrix:
# positional arguments, the none sentinel, scriptable --model/env model pins,
# empty-model skip notices, inherit deletion, invalid-input zero-write ordering,
# unverifiable-probe fail-open acceptance, replacement, env-override and watcher warnings,
# suffixless/404-only warn-only checks, repo resolution, and config-only writes.
# Interactive/PTY behavior lives in tests/init-pty.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

export PR_AGENT_UPDATE_CHECK=0
unset PR_AGENT_REPO PR_AGENT_BOTS PR_AGENT_MODEL PR_AGENT_AUTHOR DEVIN_BIN DEVIN_MODEL PR_AGENT_DEVIN_CONFIG

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo " FAIL $1 — want '$2', got '$3'"; fail=1; fi
}

G="$(mktemp -d /tmp/pr-agent-init-bin.XXXXXX)"
R="$(mktemp -d /tmp/pr-agent-init-repo.XXXXXX)"
H="$(mktemp -d /tmp/pr-agent-init-home.XXXXXX)"
S="$(mktemp -d /tmp/pr-agent-init-state.XXXXXX)"
X="$(mktemp -d /tmp/pr-agent-init-notrepo.XXXXXX)"   # cwd that is not a git repo
GH_STUB_LOG="$(mktemp /tmp/pr-agent-init-ghlog.XXXXXX)"
rm -f "$GH_STUB_LOG"
trap 'rm -rf "$G" "$R" "$H" "$S" "$X" "$GH_STUB_LOG"' EXIT

# stub gh — logs invocations; api users/<login> 404s for logins in $GH_STUB_MISSING,
# fails transport-style for logins in $GH_STUB_500USERS, else succeeds; api graphql
# emits an empty-no-bots payload (detection fixtures live in init-detect/init-pty)
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$GH_STUB_LOG"
case "$1" in
  api)
    case "$2" in
      users/*) u="${2#users/}"
        case " ${GH_STUB_MISSING:-} " in *" $u "*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac
        case " ${GH_STUB_500USERS:-} " in *" $u "*) echo "gh: HTTP 500 Internal Server Error" >&2; exit 1 ;; esac
        echo '{"login":"'"$u"'"}' ;;
      graphql) echo '{"data":{"repository":{"pullRequests":{"nodes":[]}}}}' ;;
      *) echo '{}' ;;
    esac ;;
esac
exit 0
STUB
chmod +x "$G/gh"

for b in launchctl nohup; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$G/$b"; chmod +x "$G/$b"
done
# devin probe stub: panic-style 101 without a signature means "accepted";
# DEVIN_STUB_UNKNOWN/HANG are space-separated model ids for the decision matrix
cat >"$G/devin" <<'STUB'
#!/usr/bin/env bash
model=''
while [ $# -gt 0 ]; do
  if [ "$1" = "--model" ]; then model="${2:-}"; shift 2; continue; fi
  shift
done
case " ${DEVIN_STUB_UNKNOWN:-} " in
  *" $model "*) echo "Error: Unknown model: '$model'" >&2; exit 1 ;;
esac
case " ${DEVIN_STUB_HANG:-} " in
  *" $model "*) exec sleep 30 ;;
esac
exit 101
STUB
chmod +x "$G/devin"
export PATH="$G:$PATH" GH_STUB_LOG

git -C "$R" init -q
git -C "$R" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
git -C "$R" remote add origin "git@github.com:test/initcmd.git"
R="$(cd "$R" && pwd -P)"
P="$(pwd -P)/pr-agent"

reset_state() {
  rm -rf "$S"; S="$(mktemp -d /tmp/pr-agent-init-state.XXXXXX)"
  D="$S/repos/test__initcmd"
  rm -f "$GH_STUB_LOG"
}

run_init_in_state() { # args... -> rc/out/err with current state, noninteractive stdin, from inside the scratch repo
  rc=0
  out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init "$@" </dev/null 2>&1)" || rc=$?
}

run_init() { # args... -> rc/out/err with fresh state, noninteractive stdin, from inside the scratch repo
  reset_state
  run_init_in_state "$@"
}

run_init_env_in_state() { # env-assignments/command args... -> same with current state, for PR_AGENT_MODEL matrix entries
  rc=0
  out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$@" </dev/null 2>&1)" || rc=$?
}

run_init_env() { # env-assignments/command args... -> same with fresh state
  reset_state
  run_init_env_in_state "$@"
}

seed_config_unterminated() { # -> current repo config with managed keys plus an unterminated foreign tail; byte copy in $H/before-config
  mkdir -p "$D"
  printf '# pr-agent config v2\nCFG_BOTS=none\nCFG_MODEL=old-pin\n# trailing foreign' >"$D/config"
  cp "$D/config" "$H/before-config"
}

echo "init: positional arguments save CFG_BOTS, nothing else"

run_init 'averrooes[bot]'
check "single positional rc" 0 "$rc"
if [ -f "$D/config" ]; then echo "  ok   config written"; else echo " FAIL no config — $out"; fail=1; fi
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "CFG_BOTS round-trips" 'averrooes[bot]' "$rt"
bad=''
for f in targets pid map.json repo repo_dir me base; do [ -e "$D/$f" ] && bad+="$f "; done
check "only config written" "" "$bad"

run_init none
check "none positional rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "none saved" "none" "$rt"
case "$out" in *"disabled"*) echo "  ok   none confirmation mentions disabled" ;; *) echo " FAIL output: $out"; fail=1 ;; esac

run_init 'averrooes[bot]' 'other-review[bot]'
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "positional args comma-join" 'averrooes[bot],other-review[bot]' "$rt"

run_init 'not a login!!'
check "invalid login dies" 1 "$rc"
if [ -e "$D/config" ]; then echo " FAIL config written for invalid input"; fail=1
else echo "  ok   invalid input writes nothing"; fi

echo "init: scriptable model pin paths"

run_init --model swe-2-1-max
check "model flag rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "model flag saves CFG_MODEL" 'swe-2-1-max' "$rt"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "model-only init writes no bots key" '' "$rt"
bad=''
for f in targets pid map.json repo repo_dir me base; do [ -e "$D/$f" ] && bad+="$f "; done
check "model-only init writes config only" "" "$bad"

run_init --model=swe
check "equals flag rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "equals flag saves short id verbatim" 'swe' "$rt"

run_init --model=
check "empty equals flag rc" 0 "$rc"
case "$out" in *"skipping model change"*) echo "  ok   empty equals flag reports the skip" ;; *) echo " FAIL silent empty equals flag: $out"; fail=1 ;; esac
if [ -e "$D/config" ]; then echo " FAIL config written for empty equals flag"; fail=1
else echo "  ok   empty equals flag writes nothing"; fi

run_init --model ''
check "empty separate flag rc" 0 "$rc"
case "$out" in *"skipping model change"*) echo "  ok   empty separate flag reports the skip" ;; *) echo " FAIL silent empty separate flag: $out"; fail=1 ;; esac
if [ -e "$D/config" ]; then echo " FAIL config written for empty separate flag"; fail=1
else echo "  ok   empty separate flag writes nothing"; fi

run_init_env 'PR_AGENT_MODEL= ' "$P" init
check "whitespace env model rc" 0 "$rc"
case "$out" in *"skipping model change"*) echo "  ok   whitespace env model reports the skip" ;; *) echo " FAIL silent whitespace env model: $out"; fail=1 ;; esac
if [ -e "$D/config" ]; then echo " FAIL config written for whitespace env model"; fail=1
else echo "  ok   whitespace env model writes nothing"; fi

run_init 'averrooes[bot]' --model combined-pin
check "combined bots and model rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s|%s" "$CFG_BOTS" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "combined bots and model both save" 'averrooes[bot]|combined-pin' "$rt"

run_init_env PR_AGENT_MODEL=opus "$P" init
check "env model fallback rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "env model fallback saves" 'opus' "$rt"

run_init_env PR_AGENT_MODEL=env-model "$P" init --model flag-model
check "flag beats env rc" 0 "$rc"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "flag beats env" 'flag-model' "$rt"
case "$out" in *"overrides repo config while set"*) echo "  ok   differing env model post-write warning" ;; *) echo " FAIL no differing env post-write warning: $out"; fail=1 ;; esac

run_init_env DEVIN_BIN=definitely-not-a-real-devin-binary "$P" init --model swe
check "unverifiable probe still saves rc" 0 "$rc"
case "$out" in *"couldn't verify"*|*"could not verify"*) echo "  ok   unverifiable probe note" ;; *) echo " FAIL no unverifiable note: $out"; fail=1 ;; esac
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "unverifiable probe accepted" 'swe' "$rt"

run_init 'averrooes[bot]' --model 'bad model!!'
check "invalid model with valid bots dies" 1 "$rc"
if [ -e "$D/config" ]; then echo " FAIL partial config written for invalid model"; fail=1
else echo "  ok   invalid combined input writes zero keys"; fi

reset_state
seed_config_unterminated
run_init_in_state 'averrooes[bot]' --model 'bad model!!'
check "invalid combined input with pre-existing config dies" 1 "$rc"
if cmp -s "$D/config" "$H/before-config"; then echo "  ok   invalid combined input leaves pre-existing config byte-identical"
else echo " FAIL invalid combined input rewrote pre-existing config"; fail=1; fi

run_init_env DEVIN_STUB_UNKNOWN=bogus "$P" init --model bogus
check "devin-unknown model dies" 1 "$rc"
case "$out" in *"Unknown model"*|*"unknown"*) echo "  ok   probe rejection explains the model" ;; *) echo " FAIL no rejection message: $out"; fail=1 ;; esac
if [ -e "$D/config" ]; then echo " FAIL config written for devin-unknown model"; fail=1
else echo "  ok   devin-unknown writes nothing"; fi

reset_state
seed_config_unterminated
run_init_env_in_state DEVIN_STUB_UNKNOWN=bogus "$P" init 'averrooes[bot]' --model bogus
check "devin-unknown combined input with pre-existing config dies" 1 "$rc"
if cmp -s "$D/config" "$H/before-config"; then echo "  ok   devin-unknown leaves pre-existing config byte-identical"
else echo " FAIL devin-unknown rewrote pre-existing config"; fail=1; fi

echo "init: inherit deletes the pin and warns about the runtime keyword"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=none\nCFG_MODEL=old-pin\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init --model inherit </dev/null 2>&1)" || rc=$?
check "inherit flag rc" 0 "$rc"
check "inherit strips CFG_MODEL" "0" "$(grep -c '^CFG_MODEL=' "$D/config" 2>/dev/null || true)"
check "inherit preserves CFG_BOTS" "1" "$(grep -c '^CFG_BOTS=none$' "$D/config" 2>/dev/null || true)"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_MODEL=old-pin\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" PR_AGENT_MODEL=inherit "$P" init </dev/null 2>&1)" || rc=$?
check "ambient inherit deletion rc" 0 "$rc"
check "ambient inherit strips CFG_MODEL" "0" "$(grep -c '^CFG_MODEL=' "$D/config" 2>/dev/null || true)"
case "$out" in *"unset"*) echo "  ok   ambient inherit warns to unset" ;; *) echo " FAIL no ambient-inherit warning: $out"; fail=1 ;; esac

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_MODEL=old-pin\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" PR_AGENT_MODEL=env-model "$P" init --model inherit </dev/null 2>&1)" || rc=$?
check "flag inherit with ambient env rc" 0 "$rc"
check "flag inherit strips CFG_MODEL" "0" "$(grep -c '^CFG_MODEL=' "$D/config" 2>/dev/null || true)"
case "$out" in *"overrides repo config while set"*) echo "  ok   flag inherit ambient-env warning" ;; *) echo " FAIL no flag-inherit ambient-env warning: $out"; fail=1 ;; esac

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_MODEL=old-pin\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" PR_AGENT_MODEL=new-pin "$P" init </dev/null 2>&1)" || rc=$?
check "differing env model still saves rc" 0 "$rc"
case "$out" in *"overrides the saved value"*) echo "  ok   env model override warning" ;; *) echo " FAIL no env model warning: $out"; fail=1 ;; esac
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_MODEL"' _ "$D/config" 2>/dev/null)"
check "env model write lands" 'new-pin' "$rt"

echo "init: noninteractive without args dies with instructions"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init </dev/null 2>&1)" || rc=$?
check "piped stdin rc" 1 "$rc"
case "$out" in *"pass them explicitly"*) echo "  ok   instructions printed" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
if [ -e "$D/config" ]; then echo " FAIL config written"; fail=1; else echo "  ok   nothing written"; fi

echo "init: replacement, env override, watcher warning"

reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=old\\[bot\\]\n' >"$D/config"
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init 'new[bot]' 2>&1)" || rc=$?
case "$out" in *"current reviewer bots"*) echo "  ok   replacing shows the current value" ;; *) echo " FAIL no current notice: $out"; fail=1 ;; esac
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "replaced value" 'new[bot]' "$rt"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" PR_AGENT_BOTS='envbot[bot]' "$P" init 'saved[bot]' 2>&1)" || rc=$?
check "env override still saves rc" 0 "$rc"
case "$out" in *"overrides the saved value"*) echo "  ok   env override warning" ;; *) echo " FAIL no env warning: $out"; fail=1 ;; esac
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "saved value is the positional one" 'saved[bot]' "$rt"

reset_state
mkdir -p "$H/Library/LaunchAgents"
touch "$H/Library/LaunchAgents/dev.pr-agent.test__initcmd.plist"
run_init 'averrooes[bot]'
case "$out" in *"watcher is active"*) echo "  ok   launchd-plist watcher warning" ;; *) echo " FAIL no watcher warning: $out"; fail=1 ;; esac
rm -rf "$H/Library/LaunchAgents"

echo "init: warn-only checks"

run_init plainuser
check "suffixless still saves rc" 0 "$rc"
case "$out" in *"has no [bot] suffix"*) echo "  ok   suffixless warning" ;; *) echo " FAIL no suffixless warning: $out"; fail=1 ;; esac

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" GH_STUB_MISSING='ghost[bot]' "$P" init 'ghost[bot]' 2>&1)" || rc=$?
check "404 entry still saves rc" 0 "$rc"
case "$out" in *"no GitHub user named"*) echo "  ok   404 warning names the user" ;; *) echo " FAIL no 404 warning: $out"; fail=1 ;; esac
case "$(cat "$GH_STUB_LOG" 2>/dev/null)" in *"api users/ghost[bot]"*) echo "  ok   existence check keeps the [bot] suffix" ;; *) echo " FAIL lookup did not use the full bot login: $(cat "$GH_STUB_LOG" 2>/dev/null)"; fail=1 ;; esac
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$D/config" 2>/dev/null)"
check "404 entry saved anyway" 'ghost[bot]' "$rt"

reset_state
rc=0
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" GH_STUB_500USERS='flaky[bot]' "$P" init 'flaky[bot]' 2>&1)" || rc=$?
check "transport failure still saves rc" 0 "$rc"
case "$out" in *"no GitHub user"*) echo " FAIL transport error treated as 404: $out"; fail=1 ;;
  *) echo "  ok   transport/5xx failure is silent" ;; esac

echo "init: repo resolution"

reset_state
rc=0
out="$(cd "$X" && env -u PR_AGENT_REPO PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init 'averrooes[bot]' 2>&1)" || rc=$?
check "outside a repo dies" 1 "$rc"
case "$out" in *"not inside a git repo"*) echo "  ok   resolution error is actionable" ;; *) echo " FAIL output: $out"; fail=1 ;; esac
# nothing may be written under a wrongly-resolved repo — the state root must have no repos/* config
if ls "$S"/repos/*/config >/dev/null 2>&1; then echo " FAIL config written outside a repo"; fail=1
else echo "  ok   nothing written outside a repo"; fi

for badfmt in "noslash" "a/b/c" "/b" "a/" "a b/c"; do
  reset_state
  rc=0
  out="$(cd "$X" && env PR_AGENT_REPO="$badfmt" PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" init 'averrooes[bot]' 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ] && ! ls "$S"/repos/*/config >/dev/null 2>&1; then echo "  ok   invalid PR_AGENT_REPO '$badfmt' rejected"
  else echo " FAIL PR_AGENT_REPO '$badfmt' — rc $rc"; fail=1; fi
done

echo "init: fresh repo writes config only"

run_init 'averrooes[bot]'
check "fresh init rc" 0 "$rc"
got="$(ls "$D" 2>/dev/null | grep -v '^logs$' | grep -v '^locks$' | grep -v '^running$' | grep -v '^seen$' | grep -v '^feedback$' | tr '\n' ' ')"
check "fresh repo: config is the only file" "config " "$got"

echo "init: none sentinel — effective_bots normalization"

# the sentinel must not reach consumers: effective_bots maps it (any case) to empty
TT="$(mktemp -d /tmp/pr-agent-init-eb.XXXXXX)"
sed -n '/^effective_bots()/,/^}/p' "$P" >"$TT/eb.sh"
for val in none NONE None ' none ' 'NONE  '; do
  got="$(bash -c 'BOTS="$1"; . "$2"; effective_bots' _ "$val" "$TT/eb.sh")"
  check "effective_bots '$val' → empty" "" "$got"
done
got="$(bash -c 'BOTS="a[bot]"; . "$1"; effective_bots' _ "$TT/eb.sh")"
check "effective_bots real list passes through" "a[bot]" "$got"
got="$(bash -c 'BOTS="$1"; . "$2"; effective_bots' _ 'a[bot],none' "$TT/eb.sh")"
check "effective_bots drops a trailing mixed sentinel" "a[bot]" "$got"
got="$(bash -c 'BOTS="$1"; . "$2"; effective_bots' _ 'none,a[bot]' "$TT/eb.sh")"
check "effective_bots drops a leading mixed sentinel" "a[bot]" "$got"
got="$(bash -c 'BOTS="$1"; . "$2"; effective_bots' _ ' a[bot] , NONE , other[bot] ' "$TT/eb.sh")"
check "effective_bots trims entries and drops sentinels" "a[bot],other[bot]" "$got"
rm -rf "$TT"

# end-to-end: a saved none shows explicitly in config but never in the status "reacts to" line
reset_state
mkdir -p "$D"
printf '# pr-agent config v2\nCFG_BOTS=none\n' >"$D/config"
# status needs the recorded repo state a watcher would have written — seed it
echo 'test/initcmd' >"$D/repo"
echo 'alice' >"$D/me"
echo 'all' >"$D/targets"
echo 'main' >"$D/base"
echo "$R" >"$D/repo_dir"
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" config 2>/dev/null)"
case "$out" in *none*) echo "  ok   config shows the none sentinel explicitly" ;; *) echo " FAIL config output: $out"; fail=1 ;; esac
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" status 2>/dev/null || true)"
case "$out" in
  *"+ none"*) echo " FAIL status reacts-to line leaks the sentinel: $(echo "$out" | grep -i reacts)"; fail=1 ;;
  *"reacts to humans"*) echo "  ok   status reacts-to humans only — sentinel normalized away" ;;
  *) echo " FAIL unexpected status line: $(echo "$out" | grep -i reacts)"; fail=1 ;;
esac
# positive control: a real bot list does appear in the reacts-to line
printf '# pr-agent config v2\nCFG_BOTS=averrooes\\[bot\\]\n' >"$D/config"
out="$(cd "$R" && env PR_AGENT_STATE_DIR="$S" HOME="$H" "$P" status 2>/dev/null || true)"
case "$out" in
  *"reacts to humans + averrooes[bot]"*) echo "  ok   real bot list shows in reacts-to line" ;;
  *) echo " FAIL positive control missing bots: $(echo "$out" | grep -i reacts)"; fail=1 ;;
esac

echo
if [ "$fail" -eq 0 ]; then echo "init-command: all checks passed"; else echo "init-command: FAILURES"; exit 1; fi
