#!/usr/bin/env bash
# Fixtures for save_config_value() in ./pr-agent — the targeted single-key
# config writer. Extracted-function style: scratch STATE_DIR per fixture,
# no GitHub, no watcher. The core guarantees: exact one-key replacement,
# foreign content byte-preserved, no unrelated pinning, atomic temp+mv.
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# funcs.sh -> the module under test, sourced from src/ (tests/lib.sh src_load);
# run.sh sets STATE_DIR before sourcing it
printf '. %q\nsrc_load init\n' "$REPO/tests/lib.sh" >"$T/funcs.sh"

# run.sh STATE_DIR NAME VALUE -> rc; writes/rewrites STATE_DIR/config
cat >"$T/run.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="\$1"
. "$T/funcs.sh"
save_config_value "\$2" "\$3"
EOF
chmod +x "$T/run.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }

newstate() { mktemp -d "$T/state.XXXXXX"; }

echo "== creation =="

S="$(newstate)"
"$T/run.sh" "$S" BOTS 'averrooes[bot]' || { bad "missing config write rc" "nonzero"; }
if [ -f "$S/config" ]; then ok "missing config created"; else bad "missing config created" "no file"; fi
if [ "$(cat "$S/config")" = "$(printf '# pr-agent config v2\nCFG_BOTS=averrooes\\[bot\\]')" ]; then ok "new config is v2 header + quoted key"
else bad "new config content" "$(cat "$S/config")"; fi

echo "== replacement and preservation =="

S="$(newstate)"
cat >"$S/config" <<'CFG'
# pr-agent config v2
CFG_INTERVAL=300
# tune CFG_BOTS here — a foreign comment merely mentioning the key
CFG_BOTS=old[bot]
CFG_FUTURE=sparkles
CFG
cp "$S/config" "$T/original"
"$T/run.sh" "$S" BOTS 'new[bot],other[bot]'
grepcount="$(grep -c '^CFG_BOTS=' "$S/config" || true)"
[ "$grepcount" = "1" ] && ok "existing CFG_BOTS replaced exactly once" || bad "replaced exactly once" "count $grepcount"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$S/config")"
[ "$rt" = 'new[bot],other[bot]' ] && ok "new value present and round-trips" || bad "new value" "got '$rt'"
grep -q '^# tune CFG_BOTS here' "$S/config" && ok "foreign comment mentioning CFG_BOTS survives" || bad "foreign comment" "stripped"
grep -q '^CFG_FUTURE=sparkles$' "$S/config" && ok "unknown CFG_* key preserved" || bad "unknown key" "stripped"
grep -q '^CFG_INTERVAL=300$' "$S/config" && ok "unrelated managed key preserved" || bad "managed key" "stripped"
grep -q '^# pr-agent config v2$' "$S/config" && ok "existing v2 header preserved" || bad "header" "stripped"

echo "== unterminated final-line byte preservation =="

S="$(newstate)"
printf '# pr-agent config v2\nCFG_BOTS=old\\[bot\\]\nCFG_INTERVAL=300\n# trailing foreign' >"$S/config"
"$T/run.sh" "$S" BOTS 'new[bot]'
{
  printf '# pr-agent config v2\nCFG_INTERVAL=300\n'
  printf 'CFG_BOTS=new\\[bot\\]\n'
  printf '# trailing foreign'
} >"$T/expected-rewrite-unterminated"
cmp -s "$S/config" "$T/expected-rewrite-unterminated" && ok "rewrite preserves unterminated foreign bytes" \
  || bad "rewrite unterminated foreign bytes" "$(od -An -t x1 "$S/config")"

S="$(newstate)"
printf 'CFG_INTERVAL=300\nCFG_BOTS=old\\[bot\\]' >"$S/config"
"$T/run.sh" "$S" BOTS 'final[bot]'
printf 'CFG_INTERVAL=300\nCFG_BOTS=final\\[bot\\]\n' >"$T/expected-key-tail"
cmp -s "$S/config" "$T/expected-key-tail" && ok "unterminated matching tail is replaced" \
  || bad "unterminated matching tail" "$(od -An -t x1 "$S/config")"

echo "== non-UTF-8 foreign bytes under a UTF-8 locale =="

S="$(newstate)"
printf '# pr-agent config v2\n# caf\351 foreign\nCFG_BOTS=old\\[bot\\]\nCFG_INTERVAL=300\n' >"$S/config"
LC_ALL=en_US.UTF-8 "$T/run.sh" "$S" BOTS 'new[bot]'
{
  printf '# pr-agent config v2\n# caf\351 foreign\nCFG_INTERVAL=300\n'
  printf 'CFG_BOTS=new\\[bot\\]\n'
} >"$T/expected-rewrite-nonutf8"
cmp -s "$S/config" "$T/expected-rewrite-nonutf8" && ok "rewrite preserves non-UTF-8 foreign bytes" \
  || bad "rewrite non-UTF-8 foreign bytes" "$(od -An -t x1 "$S/config")"

S="$(newstate)"
printf '# pr-agent config v2\nCFG_BOTS=old\\[bot\\]\nCFG_INTERVAL=300\n# caf\351 foreign' >"$S/config"
LC_ALL=en_US.UTF-8 "$T/run.sh" "$S" BOTS 'new[bot]'
{
  printf '# pr-agent config v2\nCFG_INTERVAL=300\n'
  printf 'CFG_BOTS=new\\[bot\\]\n'
  printf '# caf\351 foreign'
} >"$T/expected-rewrite-nonutf8-tail"
cmp -s "$S/config" "$T/expected-rewrite-nonutf8-tail" && ok "rewrite preserves non-UTF-8 foreign tail bytes" \
  || bad "rewrite non-UTF-8 foreign tail bytes" "$(od -An -t x1 "$S/config")"

echo "== duplicate collapse =="

S="$(newstate)"
printf 'CFG_BOTS=one[bot]\nCFG_INTERVAL=120\nCFG_BOTS=two[bot]\n' >"$S/config"
"$T/run.sh" "$S" BOTS 'final[bot]'
grepcount="$(grep -c '^CFG_BOTS=' "$S/config" || true)"
[ "$grepcount" = "1" ] && ok "duplicate CFG_BOTS lines collapse to one" || bad "duplicate collapse" "count $grepcount"
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$S/config")"
[ "$rt" = 'final[bot]' ] && ok "collapsed value is the new one" || bad "collapsed value" "got '$rt'"
grep -q '^CFG_INTERVAL=120$' "$S/config" && ok "neighbor key survives the collapse" || bad "neighbor key" "stripped"

echo "== legacy headerless preservation =="

S="$(newstate)"
printf 'CFG_INTERVAL=600\n# a pre-v2 note\n' >"$S/config"
"$T/run.sh" "$S" BOTS 'averrooes[bot]'
if grep -q '^# pr-agent config' "$S/config"; then bad "headerless config unmodernized" "header added"
else ok "headerless legacy config not modernized"; fi
grep -q '^# a pre-v2 note$' "$S/config" && ok "legacy comments preserved" || bad "legacy comment" "stripped"

echo "== sourcing round-trip =="

S="$(newstate)"
"$T/run.sh" "$S" BOTS 'averrooes[bot],Other-Review[bot]'
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$S/config")"
[ "$rt" = 'averrooes[bot],Other-Review[bot]' ] && ok "bracketed logins round-trip through sourcing" || bad "round-trip" "got '$rt'"

S="$(newstate)"
"$T/run.sh" "$S" BOTS 'none'
rt="$(bash -c '. "$1" 2>/dev/null; printf "%s" "$CFG_BOTS"' _ "$S/config")"
[ "$rt" = 'none' ] && ok "none sentinel round-trips" || bad "none round-trip" "got '$rt'"
grep -q '^CFG_BOTS=none$' "$S/config" && ok "none stored unquoted-plain" || bad "none stored" "$(cat "$S/config")"

echo "== misuse rejection =="

S="$(newstate)"
printf 'CFG_BOTS=keep[bot]\n' >"$S/config"
before="$(cat "$S/config")"
rc=0; err="$("$T/run.sh" "$S" BOTS '' 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && ok "empty VALUE rejected rc 2" || bad "empty VALUE rc" "$rc"
want_err='save_config_value: empty VALUE for CFG_BOTS — empty values are not writable'
[ "$err" = "$want_err" ] && ok "empty VALUE generalized misuse message" || bad "empty VALUE misuse message" "want '$want_err' got '$err'"
[ "$(cat "$S/config")" = "$before" ] && ok "config untouched after misuse" || bad "misuse preservation" "rewritten"

rc=0; "$T/run.sh" "$S" 'BAD-NAME' 'x[bot]' 2>/dev/null || rc=$?
[ "$rc" -eq 2 ] && ok "bad NAME rejected rc 2" || bad "bad NAME rc" "$rc"

echo "== no unrelated pinning =="

S="$(newstate)"
env PR_AGENT_INTERVAL=999 PR_AGENT_TABLE_ROWS=7 PR_AGENT_MODE=fast "$T/run.sh" "$S" BOTS 'averrooes[bot]'
for k in INTERVAL TABLE_ROWS PERM_MODE; do
  if grep -q "^CFG_$k=" "$S/config"; then bad "no pinning of $k" "present"; else ok "unrelated PR_AGENT_* env not pinned ($k)"; fi
done

echo "== atomicity: temp file never left behind =="

S="$(newstate)"
"$T/run.sh" "$S" BOTS 'averrooes[bot]'
leftovers="$(ls "$S" | grep -c '^config\.' || true)"
[ "$leftovers" = "0" ] && ok "no mktemp staging file left" || bad "staging leftovers" "$leftovers"

echo
echo "init-config: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
