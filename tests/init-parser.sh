#!/usr/bin/env bash
# Fixtures for normalize_bots_input() in ./pr-agent — the reviewer-bot input
# parser/normalizer. Extracted-function style like tests/title_wrap.sh:
# no GitHub, no terminal, no config — pure parsing.
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

sed -n '/^normalize_bots_input()/,/^}/p' "$REPO/pr-agent" >"$T/funcs.sh"
[ -s "$T/funcs.sh" ] || { echo "FAIL extraction — normalize_bots_input not found"; exit 1; }

# candidates file — TSV rows in displayed order; only field 1 is consumed
CAND="$T/candidates"
printf 'averrooes[bot]\t14\t9\t2026-01-01\t19\nother-review[bot]\t3\t2\t2025-01-01\t4\nthird[bot]\t1\t1\t2024-01-01\t2\n' >"$CAND"

# run.sh RAW CANDF -> rc/stdout/stderr captured by the harness
cat >"$T/run.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
. "$T/funcs.sh"
normalize_bots_input "\$1" "\$2"
EOF
chmod +x "$T/run.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }

try_ok() { # name want-output -- raw-input
  local name="$1" want="$2" raw="$3" rc=0 out
  out="$("$T/run.sh" "$raw" "$CAND" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then bad "$name" "rc $rc, want 0 (out: $out)"
  elif [ "$out" != "$want" ]; then bad "$name" "got '$out' want '$want'"
  else ok "$name"; fi
}

try_err() { # name stderr-glob -- raw-input [candf-override]
  local name="$1" glob="$2" raw="$3" cand="${4:-$CAND}" rc=0 out err
  err="$("$T/run.sh" "$raw" "$cand" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then bad "$name" "rc 0, want nonzero"
  elif [ -z "$err" ]; then bad "$name" "no stderr reason"
  else case "$err" in $glob) ok "$name" ;; *) bad "$name" "stderr '$err' !~ $glob" ;; esac fi
}

echo "== basic logins =="
try_ok "single login"                "averrooes[bot]"                          "averrooes[bot]"
try_ok "comma-separated logins"      "averrooes[bot],other-review[bot]"        "averrooes[bot],other-review[bot]"
try_ok "whitespace trimming"         "averrooes[bot],other-review[bot]"        "  averrooes[bot] ,  other-review[bot]  "
try_ok "suffixless pass-through"     "plainuser"                               "plainuser"
try_ok "single char login"           "a"                                       "a"
try_ok "digit-containing login"      "a1"                                      "a1"
try_ok "hyphenated login"            "my-review-bot"                           "my-review-bot"
try_ok "39 chars exactly"            "$(printf 'a%038d' 0)"                    "$(printf 'a%038d' 0)"
try_ok "mixed case base preserved"   "Averroes[bot]"                           "Averroes[bot]"

echo "== canonicalization =="
try_ok "NONE canonicalizes"          "none"                                    "NONE"
try_ok "None canonicalizes"          "none"                                    "None"
try_ok "uppercase suffix canonicalizes" "Foo[bot]"                             "Foo[BOT]"
try_ok "mixed suffix canonicalizes"  "Foo[bot]"                                "Foo[Bot]"

echo "== numeric candidate selection =="
try_ok "single number selects row 1"        "averrooes[bot]"                          "1"
try_ok "row 2"                              "other-review[bot]"                       "2"
try_ok "multiple numbers, order preserved"  "averrooes[bot],other-review[bot]"        "1,2"
try_ok "reverse order preserved"            "other-review[bot],averrooes[bot]"        "2,1"
try_ok "leading-zero number is decimal"     "other-review[bot]"                       "02"
try_ok "mixed numeric + manual"             "averrooes[bot],manual[bot]"              "1,manual[bot]"
try_ok "numeric/manual overlap dedupes"     "averrooes[bot]"                          "1,averrooes[bot]"
try_ok "same number twice dedupes"          "averrooes[bot]"                          "1,1"

echo "== dedupe =="
try_ok "case-insensitive dup, first spelling wins" "Averrooes[bot]"                   "Averrooes[bot],averrooes[bot]"
try_ok "dup across positions"                       "a[bot],b[bot]"                   "a[bot],b[bot],A[bot]"
try_ok "suffixless and suffixed are distinct"       "averrooes,averrooes[bot]"        "averrooes,averrooes[bot]"

echo "== none sentinel =="
try_ok "none alone"                  "none"                                    "none"
try_err "none mixed with login rejected"   "*must be the only value*"  "none,foo[bot]"
try_err "login then none rejected"         "*must be the only value*"  "foo[bot],none"
try_err "none with numeric rejected"       "*must be the only value*"  "none,1"
try_err "none twice rejected"              "*must be the only value*"  "none,none"

echo "== rejections =="
try_err "empty input"                "*empty input*"          ""
try_err "whitespace-only input"      "*empty input*"          "   "
try_err "leading hyphen"             "*invalid login*"        "-foo[bot]"
try_err "trailing hyphen"            "*invalid login*"        "foo-[bot]"
try_err "internal space"             "*invalid login*"        "foo bar[bot]"
try_err "shell metachar"             "*invalid login*"        'foo$(rm)[bot]'
try_err "over-length 40 chars"       "*invalid login*"        "$(printf 'a%039d' 0)"
try_err "leading comma"              "*empty item*"           ",foo[bot]"
try_err "trailing comma"             "*empty item*"           "foo[bot],"
try_err "consecutive commas"         "*empty item*"           "foo[bot],,bar[bot]"
try_err "whitespace-only item"       "*empty item*"           "foo[bot], ,bar[bot]"
try_err "out-of-range number"        "*out of range*"         "9"
try_err "zero is out of range"       "*out of range*"         "0"
try_err "huge number no overflow"    "*out of range*"         "99999999999999999999"
try_err "octal-fatal digits decimal" "*out of range*"         "08"
try_err "number, no candidates file" "*out of range*"         "1" "$T/no-such-file"
try_err "bare [bot] rejected"        "*invalid login*"        "[bot]"

echo
echo "init-parser: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
