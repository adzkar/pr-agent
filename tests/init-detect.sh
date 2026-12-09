#!/usr/bin/env bash
# Fixtures for detect_reviewer_bots() in ./pr-agent — the bounded GraphQL
# reviewer-bot detection. Sourced src/ modules + stubbed gh — no real GitHub.
# Covers: __typename-based bot identification with [bot] synthesis, user/null
# exclusion, state filtering, grouping/sorting/top-5 cap, failure survival,
# and the run_bounded timeout.
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# funcs.sh -> detect_reviewer_bots (150-init.sh) + run_bounded/worker_*
# (182-status-gather.sh), sourced from src/ (tests/lib.sh src_load); a scratch
# STATE_DIR keeps any stray state read off real state (nothing here writes it)
export STATE_DIR="$T/state"
printf '. %q\nsrc_load init status-cells status-gather\n' "$REPO/tests/lib.sh" >"$T/funcs.sh"

# stub gh — emits $GH_STUB_PAYLOAD for api graphql; 'fail' mode exits nonzero, 'hang' mode sleeps past the bound
G="$T/bin"; mkdir -p "$G"
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
case "${GH_STUB_MODE:-ok}" in
  fail) echo "gh: boom" >&2; exit 1 ;;
  hang) sleep 30; exit 0 ;;
esac
cat "$GH_STUB_PAYLOAD"
STUB
chmod +x "$G/gh"

cat >"$T/run.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export PATH="$G:\$PATH"
. "$T/funcs.sh"
detect_reviewer_bots test/repo
EOF
chmod +x "$T/run.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }

try_out() { # name want -- payload-file
  local name="$1" want="$2" rc=0 out
  out="$(GH_STUB_PAYLOAD="$3" "$T/run.sh" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then bad "$name" "rc $rc want 0"
  elif [ "$out" != "$want" ]; then bad "$name" "got '$out' want '$want'"
  else ok "$name"; fi
}

try_fail() { # name mode -- payload-file (optional)
  local name="$1" mode="$2" rc=0 out
  out="$(GH_STUB_MODE="$mode" GH_STUB_PAYLOAD="${3:-/dev/null}" "$T/run.sh" 2>/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then bad "$name" "rc 0 want nonzero (out: $out)"
  elif [ -n "$out" ]; then bad "$name" "output on failure: '$out'"
  else ok "$name"; fi
}

# basic payload — bot/user/null/state filtering in one PR
cat >"$T/basic.json" <<'JSON'
{"data":{"repository":{"pullRequests":{"nodes":[
  {"number":1,"reviews":{"nodes":[
    {"state":"APPROVED","submittedAt":"2026-01-05T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}},
    {"state":"COMMENTED","submittedAt":"2026-01-06T10:00:00Z","author":{"login":"humanuser","__typename":"User"}},
    {"state":"APPROVED","submittedAt":"2026-01-07T10:00:00Z","author":null},
    {"state":"DISMISSED","submittedAt":"2026-01-08T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}},
    {"state":"PENDING","submittedAt":"2026-01-09T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}},
    {"state":"CHANGES_REQUESTED","submittedAt":"2026-01-02T10:00:00Z","author":{"login":"other-review","__typename":"Bot"}}
  ]}},
  {"number":2,"reviews":{"nodes":[
    {"state":"COMMENTED","submittedAt":"2026-01-04T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}}
  ]}}
]}}}}
JSON

echo "== identification and filtering =="
try_out "bot synthesized, user/null/dismissed/pending excluded" \
  "$(printf 'averrooes[bot]\t2\t2\t2026-01-05\tAPPROVED,COMMENTED\nother-review[bot]\t1\t1\t2026-01-02\tCHANGES_REQUESTED')" \
  "$T/basic.json"

echo "== grouping, ordering, cap =="

# ordering payload — B has the newest single review but fewer total; ordering is by latest activity
cat >"$T/ordering.json" <<'JSON'
{"data":{"repository":{"pullRequests":{"nodes":[
  {"number":1,"reviews":{"nodes":[
    {"state":"APPROVED","submittedAt":"2026-01-01T10:00:00Z","author":{"login":"alpha","__typename":"Bot"}},
    {"state":"APPROVED","submittedAt":"2026-01-02T10:00:00Z","author":{"login":"alpha","__typename":"Bot"}},
    {"state":"APPROVED","submittedAt":"2026-01-03T10:00:00Z","author":{"login":"beta","__typename":"Bot"}}
  ]}}
]}}}}
JSON
try_out "latest-activity ordering" \
  "$(printf 'beta[bot]\t1\t1\t2026-01-03\tAPPROVED\nalpha[bot]\t2\t1\t2026-01-02\tAPPROVED')" \
  "$T/ordering.json"

# case-insensitive grouping — same bot, different login casing across reviews
cat >"$T/casing.json" <<'JSON'
{"data":{"repository":{"pullRequests":{"nodes":[
  {"number":1,"reviews":{"nodes":[
    {"state":"APPROVED","submittedAt":"2026-01-01T10:00:00Z","author":{"login":"Averrooes","__typename":"Bot"}}
  ]}},
  {"number":2,"reviews":{"nodes":[
    {"state":"COMMENTED","submittedAt":"2026-01-02T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}}
  ]}}
]}}}}
JSON
try_out "case-insensitive grouping, one row" \
  "$(printf 'Averrooes[bot]\t2\t2\t2026-01-02\tAPPROVED,COMMENTED')" \
  "$T/casing.json"

# cap — seven distinct bots, only the five most recent survive
python3 - "$T/cap.json" <<'PY'
import json, sys
nodes = []
for i in range(7):
    nodes.append({"number": i+1, "reviews": {"nodes": [
        {"state": "APPROVED", "submittedAt": "2026-01-0%dT10:00:00Z" % (i+1),
         "author": {"login": "bot%d" % (i+1), "__typename": "Bot"}}]}})
json.dump({"data": {"repository": {"pullRequests": {"nodes": nodes}}}}, open(sys.argv[1], "w"))
PY
rc=0; out="$(GH_STUB_PAYLOAD="$T/cap.json" "$T/run.sh" 2>/dev/null)" || rc=$?
lines="$(printf '%s\n' "$out" | grep -c 'bot' || true)"
if [ "$rc" -eq 0 ] && [ "$lines" = "5" ] && printf '%s' "$out" | grep -q '^bot7' && ! printf '%s' "$out" | grep -q '^bot1'; then
  ok "top-5 cap keeps the five most recent"
else bad "top-5 cap" "rc $rc lines $lines out: $out"; fi

echo "== empty and malformed results =="
cat >"$T/empty.json" <<'JSON'
{"data":{"repository":{"pullRequests":{"nodes":[]}}}}
JSON
rc=0; out="$(GH_STUB_PAYLOAD="$T/empty.json" "$T/run.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then ok "no PRs → rc 0 empty output"
else bad "no PRs" "rc $rc out '$out'"; fi

cat >"$T/nullrepo.json" <<'JSON'
{"data":{"repository":null},"errors":[{"message":"Could not resolve to a Repository"}]}
JSON
rc=0; out="$(GH_STUB_PAYLOAD="$T/nullrepo.json" "$T/run.sh" 2>/dev/null)" || rc=$?
if [ -z "$out" ]; then ok "inaccessible repo degrades without output"
else bad "inaccessible repo" "rc $rc out '$out'"; fi

echo "== failure survival =="
try_fail "gh failure → rc nonzero, empty" fail "$T/basic.json"
echo "  (timeout fixture: bound is 8s — this check takes that long)"
try_fail "hung gh bounded out" hang "$T/basic.json"

echo
echo "init-detect: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
