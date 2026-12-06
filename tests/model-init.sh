#!/usr/bin/env bash
# Fixtures for the model-pin init primitives in ./pr-agent:
# normalize_model_input (pure parser), del_config_value (targeted atomic
# deletion), and probe_model_candidate (bounded best-effort devin probe).
# Extracted-function style: scratch state/TMPDIR, stubbed devin, no GitHub.
set -euo pipefail
cd "$(dirname "$0")/.."

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

{
  sed -n '/^normalize_model_input()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^del_config_value()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^probe_model_candidate()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^canonicalize_devin()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^INIT_TEMPS=()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^worker_tree()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^worker_kill()/,/^}/p' "$REPO/pr-agent"
  sed -n '/^run_bounded()/,/^}/p' "$REPO/pr-agent"
} >"$T/funcs.sh"
for fn in normalize_model_input del_config_value probe_model_candidate run_bounded; do
  grep -q "^$fn()" "$T/funcs.sh" || { echo "FAIL extraction — $fn not found"; exit 1; }
done

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }
check() { # name want got -> report
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$2' got '$3'"; fi
}

# run-normalize RAW -> parser rc/stdout/stderr for the harness
cat >"$T/run-normalize" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$T/funcs.sh"
normalize_model_input "\$1"
EOF
chmod +x "$T/run-normalize"

try_norm_ok() { # name want raw
  local name="$1" want="$2" raw="$3" rc=0 out
  out="$("$T/run-normalize" "$raw" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then bad "$name" "rc $rc, want 0"
  elif [ "$out" != "$want" ]; then bad "$name" "got '$out' want '$want'"
  else ok "$name"; fi
}

try_norm_err() { # name raw
  local name="$1" raw="$2" rc=0 err
  err="$("$T/run-normalize" "$raw" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then bad "$name" "rc 0, want nonzero"
  elif [ -z "$err" ]; then bad "$name" "no stderr reason"
  else ok "$name"; fi
}

echo "model-init: normalize_model_input"

try_norm_ok "short alias verbatim"              "swe"                         "swe"
try_norm_ok "dotted id verbatim"                "swe-2.1"                     "swe-2.1"
try_norm_ok "dashed variant verbatim"           "swe-2-1-max"                 "swe-2-1-max"
try_norm_ok "reasoning suffix verbatim"         "gemini-4-neon-high"          "gemini-4-neon-high"
try_norm_ok "provider-style id verbatim"        "claude-opus-5-5-medium"      "claude-opus-5-5-medium"
try_norm_ok "underscores and digits"            "Model_2.5-x"                 "Model_2.5-x"
try_norm_ok "whitespace trimmed"                "swe-2.1"                     "  swe-2.1  "
try_norm_ok "empty input is the skip signal"    ""                            ""
try_norm_ok "whitespace-only input is skip"     ""                            "   "
try_norm_ok "inherit canonical lowercase"       "inherit"                     "inherit"
try_norm_ok "INHERIT canonicalizes keyword"     "inherit"                     "INHERIT"
try_norm_ok "Inherit canonicalizes keyword"     "inherit"                     "  Inherit  "

try_norm_err "internal space rejected"          "swe 2.1"
try_norm_err "comma rejected"                   "swe,opus"
try_norm_err "shell substitution rejected"      '$(bad)'
try_norm_err "semicolon rejected"               'swe;rm'
try_norm_err "slash rejected"                   'openai/swe'
try_norm_err "non-ASCII rejected"               'swe-ü'
try_norm_err "leading hyphen rejected"          '-swe'
try_norm_err "leading dot rejected"             '.swe'

# run-del STATE_DIR NAME -> targeted deletion primitive
cat >"$T/run-del" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="\$1"
. "$T/funcs.sh"
del_config_value "\$2"
EOF
chmod +x "$T/run-del"

newstate() { mktemp -d "$T/state.XXXXXX"; }

echo "model-init: del_config_value"

S="$(newstate)"
cat >"$S/config" <<'CFG'
# pr-agent config v2
CFG_INTERVAL=300
# keep this CFG_MODEL mention in a foreign comment
CFG_MODEL=old-pin
CFG_BOTS=none
CFG_MODEL=duplicate-pin
CFG
"$T/run-del" "$S" MODEL
[ "$(grep -c '^CFG_MODEL=' "$S/config" || true)" = "0" ] && ok "model lines stripped" \
  || bad "model lines stripped" "$(cat "$S/config")"
grep -q '^CFG_INTERVAL=300$' "$S/config" && ok "neighbor key preserved" || bad "neighbor key" "stripped"
grep -q '^CFG_BOTS=none$' "$S/config" && ok "foreign managed key preserved" || bad "foreign managed key" "stripped"
grep -q '^# keep this CFG_MODEL mention' "$S/config" && ok "foreign key mention preserved" || bad "foreign mention" "stripped"
grep -q '^# pr-agent config v2$' "$S/config" && ok "config header preserved" || bad "config header" "stripped"
[ "$(ls "$S" | grep -c '^config\.' || true)" = "0" ] && ok "no deletion staging leftovers" \
  || bad "staging leftovers" "$(ls "$S")"

S="$(newstate)"
printf '# pr-agent config v2\nCFG_MODEL=old-pin\nCFG_INTERVAL=300\n# trailing foreign' >"$S/config"
"$T/run-del" "$S" MODEL
printf '# pr-agent config v2\nCFG_INTERVAL=300\n# trailing foreign' >"$T/expected-del-unterminated"
cmp -s "$S/config" "$T/expected-del-unterminated" && ok "deletion preserves unterminated foreign bytes" \
  || bad "deletion unterminated foreign bytes" "$(od -An -t x1 "$S/config")"

S="$(newstate)"
printf '# pr-agent config v2\n# caf\351 foreign\nCFG_MODEL=old-pin\nCFG_INTERVAL=300\n' >"$S/config"
LC_ALL=en_US.UTF-8 "$T/run-del" "$S" MODEL
printf '# pr-agent config v2\n# caf\351 foreign\nCFG_INTERVAL=300\n' >"$T/expected-del-nonutf8"
cmp -s "$S/config" "$T/expected-del-nonutf8" && ok "deletion preserves non-UTF-8 foreign bytes" \
  || bad "deletion non-UTF-8 foreign bytes" "$(od -An -t x1 "$S/config")"

S="$(newstate)"
printf 'CFG_INTERVAL=600\n# legacy note\n' >"$S/config"
cp "$S/config" "$T/before-absent"
"$T/run-del" "$S" MODEL
cmp -s "$S/config" "$T/before-absent" && ok "absent key leaves bytes identical" \
  || bad "absent key byte identity" "rewritten"
grep -q '^# pr-agent config' "$S/config" && bad "legacy config unmodernized" "header added" \
  || ok "legacy config unmodernized"

S="$(newstate)"
"$T/run-del" "$S" MODEL
[ ! -e "$S/config" ] && ok "absent file stays absent" || bad "absent file" "created"

S="$(newstate)"
printf 'CFG_MODEL=keep\n' >"$S/config"
cp "$S/config" "$T/before-misuse"
rc=0; err="$("$T/run-del" "$S" 'BAD-NAME' 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && ok "bad NAME rejected rc 2" || bad "bad NAME rc" "$rc"
[ -n "$err" ] && ok "bad NAME stderr reason" || bad "bad NAME stderr" "silent"
cmp -s "$S/config" "$T/before-misuse" && ok "misuse leaves config untouched" \
  || bad "misuse preservation" "rewritten"

# Probe stubs. Each records cwd + argv so the scratch-cwd and empty-prompt
# contracts are pinned even though the probe result is only a return code.
write_devin_stub() { # path exit-kind
  cat >"$1" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$PWD" >>"${PROBE_CWD_LOG:-/dev/null}"
printf '%s\n' "$#" >>"${PROBE_ARGV_LOG:-/dev/null}"
for a in "$@"; do printf '<%s>\n' "$a" >>"${PROBE_ARGV_LOG:-/dev/null}"; done
case "${PROBE_STUB_KIND:-}" in
  unknown) echo "Error: Unknown model: 'candidate'" >&2; exit 101 ;;
  hang)    exec sleep 30 ;;
  panic)   exit 101 ;;
  *)       exit 0 ;;
esac
STUB
  chmod +x "$1"
}
write_devin_stub "$T/devin"

cat >"$T/run-probe" <<EOF
#!/usr/bin/env bash
set -euo pipefail
DEVIN_BIN="\$1"
. "$T/funcs.sh"
trap init_temp_cleanup EXIT
rc=0
probe_model_candidate "\$2" || rc=\$?
printf '%s\n' "\$rc"
EOF
chmod +x "$T/run-probe"
mkdir -p "$T/tmp"

run_probe() { # kind bin candidate -> rc printed by the probe runner
  PROBE_STUB_KIND="$1" PROBE_CWD_LOG="$T/probe-cwd" PROBE_ARGV_LOG="$T/probe-argv" \
    TMPDIR="$T/tmp" "$T/run-probe" "$2" "$3"
}

echo "model-init: probe_model_candidate decision table"

rm -f "$T/probe-cwd" "$T/probe-argv"
rc="$(run_probe panic "$T/devin" 'swe-2.1')"
[ "$rc" = "0" ] && ok "panic without signature is accepted" \
  || bad "panic without signature" "rc $rc"
check "probe argv exact" "$(printf '4\n<--model>\n<swe-2.1>\n<-p>\n<>')" "$(cat "$T/probe-argv")"
probe_cwd="$(tail -1 "$T/probe-cwd" 2>/dev/null)"
[ -n "$probe_cwd" ] && [ "$probe_cwd" != "$(pwd -P)" ] && ok "probe runs outside the repo cwd" \
  || bad "probe scratch cwd" "got '$probe_cwd'"
[ -z "$(ls -A "$T/tmp" 2>/dev/null)" ] && ok "probe temp dir reaped" \
  || bad "probe temp dir reaped" "$(ls -A "$T/tmp" 2>/dev/null)"

rm -f "$T/probe-cwd" "$T/probe-argv"
rc="$(run_probe unknown "$T/devin" bogus)"
[ "$rc" = "1" ] && ok "Unknown model signature is invalid even with panic rc" \
  || bad "Unknown model classification" "rc $rc"

rc="$(run_probe missing definitely-not-a-real-devin-binary swe)"
[ "$rc" = "2" ] && ok "missing devin is unverifiable, never accepted" \
  || bad "missing devin classification" "rc $rc"

SECONDS=0
rc="$(run_probe hang "$T/devin" slow-model)"
el=$SECONDS
[ "$rc" = "2" ] && ok "hung probe is unverifiable" || bad "hung probe classification" "rc $rc"
[ "$el" -lt 25 ] && ok "hung probe bounded well before its 30s sleep" \
  || bad "hung probe bound" "${el}s"

rm -f "$T/probe-cwd" "$T/probe-argv"
rc="$(run_probe success "$T/devin" not-in-the-printed-catalog)"
[ "$rc" = "0" ] && ok "catalog membership is not validation" \
  || bad "catalog nonmember acceptance" "rc $rc"

echo
echo "model-init: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
