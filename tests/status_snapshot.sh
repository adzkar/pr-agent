#!/usr/bin/env bash
# Fixtures for the status gather -> snapshot -> layout split. Drives the internal
# `_gather`/`_layout` dispatch entries against a scratch state dir + stubbed gh,
# and asserts: snapshot contents (ordering, state inputs, pending counts), no
# seen-marker writes, atomic cache publishing, pure/repeatable layout, and
# incomplete-snapshot rejection. No real GitHub, no watcher.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo "  FAIL $1 — want '$2' got '$3'"; fail=1; fi
}
check_in() { # name needle haystack -> substring present
  case "$2" in *"$3"*) echo "  ok   $1" ;; *) echo "  FAIL $1 — '$3' not in: $2"; fail=1 ;; esac
}
check_not_in() { # name needle haystack -> substring absent
  case "$2" in *"$3"*) echo "  FAIL $1 — '$3' found in: $2"; fail=1 ;; *) echo "  ok   $1" ;; esac
}

PR_AGENT_STATE_DIR="$(mktemp -d /tmp/pr-agent-snap-state.XXXXXX)"; export PR_AGENT_STATE_DIR
export PR_AGENT_REPO=test/snap PR_AGENT_UPDATE_CHECK=0
unset PR_AGENT_MODEL          # no ambient pin leaks into model evidence
unset PR_AGENT_DEVIN_CONFIG   # nor an ambient Devin config override
unset XDG_CONFIG_HOME         # nor an ambient XDG config relocation
R="$(mktemp -d /tmp/pr-agent-snap-repo.XXXXXX)"
G="$(mktemp -d /tmp/pr-agent-snap-gh.XXXXXX)"
H="$(mktemp -d /tmp/pr-agent-snap-home.XXXXXX)"
export HOME="$H"   # hermetic: no developer Devin config leaks into model evidence
trap 'rm -rf "$PR_AGENT_STATE_DIR" "$R" "$G" "$H"' EXIT

# stub gh — `pr list` prints $GH_STUB_LIST (post-PR_JQ objects); `api` answers the
# three fetch_feedback endpoints from GH_REV_<n>/GH_COM_<n>/GH_ISS_<n> and logs each
# call's URL to $GH_LOG so tests can see which PRs were fetched.
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  api) url="$3"; [ -n "${GH_LOG:-}" ] && echo "$url" >>"$GH_LOG"
       case "$url" in *"$GH_SLOW_URL") sleep "${GH_SLOW_SECS:-0}" ;; esac
       case "$url" in
         */pulls/*/reviews)   v="GH_REV_${url##*/pulls/}";  v="${v%%/*}" ;;
         */pulls/*/comments)  v="GH_COM_${url##*/pulls/}";  v="${v%%/*}" ;;
         */issues/*/comments) v="GH_ISS_${url##*/issues/}"; v="${v%%/*}" ;;
       esac
       printf '%s\n' "${!v:-}" ;;
  pr) case "$2" in
        list) [ -n "${GH_SLOW_LIST_SECS:-}" ] && sleep "$GH_SLOW_LIST_SECS"
              printf '%s\n' "${GH_STUB_LIST:-}" ;;
        view) echo "GraphQL: Could not resolve to a PullRequest." >&2; exit 1 ;;
      esac ;;
esac
exit 0
STUB
chmod +x "$G/gh"

# model-probe stubs for the PR_AGENT_MODEL_LOOKUP seam: one answers instantly,
# one hangs past any bound so refresh_status_models must reuse prior evidence
cat >"$G/model-probe" <<'STUB'
#!/usr/bin/env bash
printf 'probe-model\n'
STUB
cat >"$G/model-probe-hang" <<'STUB'
#!/usr/bin/env bash
exec sleep 60
STUB
cat >"$G/model-probe-eatstdin" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
printf 'probe-model\n'
STUB
chmod +x "$G/model-probe" "$G/model-probe-hang" "$G/model-probe-eatstdin"
export PATH="$G:$PATH"
export PR_AGENT_SESSIONS_DB="$G/no-sessions.db"   # keep the real sessions index out of the fixtures

D="$PR_AGENT_STATE_DIR/repos/test__snap"
mkdir -p "$D"
echo "test/snap" >"$D/repo"
echo "alice"    >"$D/me"
echo "all"      >"$D/targets"

# scratch repo so still_blocked has something real to probe: PR 4's branch is held
git -C "$R" init -q
git -C "$R" remote add origin "$R"
git -C "$R" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
git -C "$R" checkout -qb base
git -C "$R" checkout -qb pr-branch          # held in the main checkout -> PR 4 stays blocked
R="$(cd "$R" && pwd -P)"
echo "$R" >"$D/repo_dir"

cat >"$D/map.json" <<'EOF'
{"prs":{"1":{"rounds":"2","last_seen_ts":"2026-01-02T00:00:00Z"},
        "2":{"paused":"1","last_seen_ts":"2026-01-02T00:00:00Z","session_id":"sess-2"},
        "3":{"gave_up":"1","rounds":"4"},
        "4":{"worktree_blocked":"1","branch":"pr-branch","rounds":"1"}}}
EOF
mkdir -p "$D/seen" "$D/running"
echo 'i:10:x' >"$D/seen/1"     # watcher-owned: item i:10 already handled
echo 'i:30:z' >"$D/seen/3"
: >"$D/running/1"             # crash-torn empty marker: gather must degrade it to interrupted

# PR list cache objects (post-PR_JQ shape): #2 newest activity, #3 merged+aged, #4 draft
export GH_STUB_LIST='{"number":1,"title":"feat: add the caching layer","state":"OPEN","draft":false,"review":"CHANGES_REQUESTED","updated":"2026-01-05T00:00:00Z","branch":"b1","head":"h1","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"author":"alice"}
{"number":2,"title":"fix: repair the broken thing","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-06T00:00:00Z","branch":"b2","head":"h2","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"author":"alice"}
{"number":3,"title":"chore: tidy up","state":"MERGED","draft":false,"review":"APPROVED","updated":"2026-01-03T00:00:00Z","branch":"b3","head":"h3","base":"main","mergeable":"UNKNOWN","ci":"pass","ci_failed":[],"author":"alice"}
{"number":4,"title":"feat: blocked work","state":"OPEN","draft":true,"review":"","updated":"2026-01-04T00:00:00Z","branch":"pr-branch","head":"h4","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"author":"bob"}'

# feedback per PR: #1 has one seen + one new item; #2 gets the legacy-cutoff pair;
# #4 has none; #3 is merged so nothing is fetched for it at all
export GH_ISS_1='{"key":"i:10:x","ts":"2026-01-01T00:00:00Z","kind":"comment","author":"bob","body":"old","url":"u1"}
{"key":"i:11:y","ts":"2026-01-05T00:00:00Z","kind":"comment","author":"bob","body":"new","url":"u2"}'
export GH_ISS_2='{"key":"i:20:a","ts":"2026-01-01T00:00:00Z","kind":"comment","author":"bob","body":"before cutoff","url":"u3"}
{"key":"i:21:b","ts":"2026-01-03T00:00:00Z","kind":"comment","author":"bob","body":"after cutoff","url":"u4"}'

GH_LOG="$(mktemp)"; export GH_LOG
map_sum="$(md5 -q "$D/map.json")"
seen1_sum="$(md5 -q "$D/seen/1")"

echo "status_snapshot: gather emits a complete, correctly-shaped snapshot"

EMPTY_SNAP="$(mktemp)"
empty_rc=0; ./pr-agent _gather 0 >"$EMPTY_SNAP" || empty_rc=$?
check "gather survives empty marker"   "0" "$empty_rc"
check "empty marker is interrupted"    "interrupted" "$(jq -r '.prs[] | select(.n==1) | .agent // empty' "$EMPTY_SNAP" 2>/dev/null || true)"
rm -f "$D/running/1"
: >"$GH_LOG"   # count only the canonical snapshot gather below

SNAP="$(mktemp)"
./pr-agent _gather 0 >"$SNAP"
check "snapshot parses as JSON"        "1" "$(jq -e 'type == "object"' "$SNAP" >/dev/null && echo 1 || echo 0)"
check "version tag"                    "1" "$(jq -r '.v' "$SNAP")"
check "prs order: recent activity"     "2 1 4 3" "$(jq -r '[.prs[].n] | join(" ")' "$SNAP")"
check "#1 pending: new item only"      "1" "$(jq -r '.prs[] | select(.n==1) | .pending' "$SNAP")"
check "#1 rounds preserved"            "2" "$(jq -r '.prs[] | select(.n==1) | .rounds' "$SNAP")"
check "#1 review value"                "CHANGES_REQUESTED" "$(jq -r '.prs[] | select(.n==1) | .review' "$SNAP")"
check "#1 state"                       "OPEN" "$(jq -r '.prs[] | select(.n==1) | .state' "$SNAP")"
check "#1 title raw"                   "feat: add the caching layer" "$(jq -r '.prs[] | select(.n==1) | .title' "$SNAP")"
check "#2 legacy cutoff -> 1 pending"  "1" "$(jq -r '.prs[] | select(.n==2) | .pending' "$SNAP")"
check "#2 skip reason"                 "paused" "$(jq -r '.prs[] | select(.n==2) | .skip' "$SNAP")"
check "#3 state"                       "MERGED" "$(jq -r '.prs[] | select(.n==3) | .state' "$SNAP")"
check "#3 merged -> no pending fetch"  "0" "$(jq -r '.prs[] | select(.n==3) | .pending' "$SNAP")"
check "#3 gave_up flag"                "1" "$(jq -r '.prs[] | select(.n==3) | .gave_up' "$SNAP")"
check "#4 draft flag"                  "true" "$(jq -r '.prs[] | select(.n==4) | .draft' "$SNAP")"
check "#4 worktree_blocked kept"       "1" "$(jq -r '.prs[] | select(.n==4) | .worktree_blocked' "$SNAP")"
check "watch label"                    "open PRs by @me" "$(jq -r '.watch' "$SNAP")"
check "watcher not running"            "false" "$(jq -r '.watcher.running' "$SNAP")"
check "gh_error clear"                 "false" "$(jq -r '.gh_error' "$SNAP")"
check "cfg.table_rows"                 "0" "$(jq -r '.cfg.table_rows' "$SNAP")"
check "cfg.title_lines"                "3" "$(jq -r '.cfg.title_lines' "$SNAP")"
check "model evidence slot"            "" "$(jq -r '.prs[] | select(.n==1) | .model' "$SNAP")"
check "unpinned extras lack model"     "false" "$(jq -r '.cfg.extras | contains("model")' "$SNAP")"
check "pending_ts numeric"             "true" "$(jq -r '.pending_ts | type == "number" and . >= 0' "$SNAP")"
check "models_ts numeric"              "true" "$(jq -r '.models_ts | type == "number" and . >= 0' "$SNAP")"

# loading snapshots are internal to status_watch; exercise the exact writer with
# its live reads stubbed so both pin states are covered without a PTY dependency
LIB="$PWD/tests/lib.sh"
run_skeleton() { # model [sandbox ci conflicts main-sync] -> loading snapshot JSON
  # inputs (STATE_DIR, settings) before src_load; path overrides + stubs after —
  # sourcing the status modules redefines its functions and resets module globals
  ( MODEL="$1" STATE_DIR="$D"
    AUTHOR_FILTER='' EBOTS='' SANDBOX="${2:-0}" CI_TRIGGER="${3:-0}" CONFLICT_TRIGGER="${4:-0}" MAIN_SYNC="${5:-0}"
    INTERVAL=120 PERM_MODE=dangerous CONCURRENCY=2 MAX_ROUNDS=10 MAX_FAILS=3 RETRY_MAX=3
    TABLE_ROWS=0 ACTIVITY_LINES=6 TITLE_W=0 TITLE_LINES=3
    . "$LIB"
    src_load status-cells status-gather status-layout status-watch
    PID_FILE="$D/pid" LAUNCHD_PLIST="$D/no-plist"
    is_running() { return 1; }
    scope_label() { printf '%s\n' 'open PRs by @me'; }
    hash_list() { printf '%s\n' "$1"; }
    pending_update_version() { :; }
    repo() { printf '%s\n' test/snap; }
    status_skeleton )
}
SKEL_PIN="$(run_skeleton swe)"
SKEL_ORDER="$(run_skeleton swe 1 1 1 1)"
SKEL_UNPINNED="$(run_skeleton '')"
check "pinned loading-snapshot extras" " · model swe" "$(printf '%s\n' "$SKEL_PIN" | jq -r '.cfg.extras')"
check "loading extras multi-flag order" " · sandbox · CI · conflicts · main-sync · model swe" "$(printf '%s\n' "$SKEL_ORDER" | jq -r '.cfg.extras')"
check "loading snapshot marker"        "true" "$(printf '%s\n' "$SKEL_PIN" | jq -r '.loading')"
check "unpinned loading extras empty"  "" "$(printf '%s\n' "$SKEL_UNPINNED" | jq -r '.cfg.extras')"

echo "status_snapshot: gather side effects stay inside the allowed inventory"

check "no seen file created for #2"    "0" "$(ls "$D/seen" | grep -c '^2$' || true)"
check "seen/1 unchanged"               "$seen1_sum" "$(md5 -q "$D/seen/1")"
check "map.json untouched"             "$map_sum" "$(md5 -q "$D/map.json")"
check "status_pending written"         "2 1 1 1 4 0" "$(awk '{print $1, $2}' "$D/status_pending" | tr '\n' ' ' | sed 's/ $//')"
check "pending stamp written"          "1" "$([ -f "$D/status_pending.ts" ] && echo 1 || echo 0)"
check "pending_ts is the stamp"        "$(cat "$D/status_pending.ts")" "$(jq -r '.pending_ts' "$SNAP")"
check "merged PR fetched no feedback"  "0" "$(grep -c 'pulls/3/\|issues/3/' "$GH_LOG" || true)"
check "feedback fetched: 3x3 open PRs" "9" "$(wc -l <"$GH_LOG" | tr -d ' ')"

# pinned full-snapshot coverage comes after the one-gather side-effect counts:
# this second gather necessarily refreshes the same caches again
SNAP_PIN="$(mktemp)"
PR_AGENT_MODEL=swe PR_AGENT_SANDBOX=1 PR_AGENT_CI=1 PR_AGENT_CONFLICTS=1 PR_AGENT_MAIN_SYNC=1 ./pr-agent _gather 0 >"$SNAP_PIN"
check "pinned full-snapshot extras"    "true" "$(jq -r '.cfg.extras | contains("· model swe")' "$SNAP_PIN")"
check "full extras multi-flag order"   " · sandbox · CI · conflicts · main-sync · model swe" "$(jq -r '.cfg.extras' "$SNAP_PIN")"
check "pinned full-snapshot model"     "swe" "$(jq -r '.prs[] | select(.n==2) | .model' "$SNAP_PIN")"

echo "status_snapshot: lock liveness gates the reading marker"

mkdir -p "$D/locks/1" "$D/locks/2"
echo 999999 >"$D/locks/1/owner"
sleep 30 & live_lock_pid=$!
echo "$live_lock_pid" >"$D/locks/2/owner"
SNAP_LOCKS="$(mktemp)"
./pr-agent _gather 0 >"$SNAP_LOCKS"
kill "$live_lock_pid" 2>/dev/null || true
wait "$live_lock_pid" 2>/dev/null || true
check "dead-owner lock not reading"    "" "$(jq -r '.prs[] | select(.n==1) | .agent' "$SNAP_LOCKS")"
check "live-owner lock reads"          "reading" "$(jq -r '.prs[] | select(.n==2) | .agent' "$SNAP_LOCKS")"
rm -f "$D/locks/1/owner" "$D/locks/2/owner"
rmdir "$D/locks/1" "$D/locks/2" 2>/dev/null || true

echo "status_snapshot: layout is pure and repeatable"

check "layout rc"                      "0" "$(./pr-agent _layout "$SNAP" 100 >/dev/null 2>&1; echo $?)"
FRAME="$(./pr-agent _layout "$SNAP" 100)"
check_in "header repo"        "$FRAME" "test/snap"
check_in "watch scope"        "$FRAME" "open PRs by @me"
check_in "#2 cell paused"     "$FRAME" "⏸ paused"
check_in "#1 cell pending"    "$FRAME" "● 1 new item"
check_in "#1 review cell"     "$FRAME" "✗ changes req."
check_in "#3 cell merged"     "$FRAME" "merged — done"
check_in "#2 model unknown"   "$FRAME" "unknown"   # session mapped, index absent
check_in "#4 cell blocked"    "$FRAME" "⚠ worktree blocked"
check_in "#4 review draft"    "$FRAME" "draft"
check_in "hint sees pending PRs"    "$FRAME" "watcher is off — new feedback on #1 won't be handled"
check "draw order 2<1<4<3"    "1" "$(printf '%s\n' "$FRAME" | grep -n '#[0-9]' | grep -oE '#[0-9]+' | tr '\n' ' ' | grep -c '#2 #1 #4 #3' || true)"

FRAME2="$(./pr-agent _layout "$SNAP" 100)"
check "repeat paint identical"         "1" "$([ "$FRAME" = "$FRAME2" ] && echo 1 || echo 0)"
FRAME3="$(./pr-agent _layout "$SNAP" 60)"
check "resize paint runs clean"        "0" "$(./pr-agent _layout "$SNAP" 60 >/dev/null 2>&1; echo $?)"

# purity: stub gh+git+devin to record invocation, snapshot the state dir, paint
mkdir -p "$G/pure" && cat >"$G/pure/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >>"${PURE_LOG:-/dev/null}"; exit 1
STUB
cat >"$G/pure/git" <<'STUB'
#!/usr/bin/env bash
echo "git $*" >>"${PURE_LOG:-/dev/null}"; exit 1
STUB
cat >"$G/pure/devin" <<'STUB'
#!/usr/bin/env bash
echo "devin $*" >>"${PURE_LOG:-/dev/null}"; exit 1
STUB
chmod +x "$G/pure"/{gh,git,devin}
PURE_LOG="$(mktemp)"; export PURE_LOG
state_sum="$(find "$D" -type f | sort | xargs md5 -q 2>/dev/null | md5 -q)"
PATH="$G/pure:$G:$PATH" ./pr-agent _layout "$SNAP" 100 >/dev/null 2>&1
check "layout made no tool calls"      "0" "$(wc -l <"$PURE_LOG" | tr -d ' ')"
check "layout wrote no state"          "$state_sum" "$(find "$D" -type f | sort | xargs md5 -q 2>/dev/null | md5 -q)"

echo "status_snapshot: snapshot boundary rejects incomplete input"

rc=0; ./pr-agent _layout /dev/null 100 >/dev/null 2>&1 || rc=$?
check "empty file rejected"            "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
BAD="$(mktemp).json"; echo '{"v":1,"now":123}' >"$BAD"
rc=0; ./pr-agent _layout "$BAD" 100 >/dev/null 2>&1 || rc=$?
check "incomplete doc rejected"        "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"

echo "status_snapshot: concurrent gathers never publish partial caches"

SNAP_A="$(mktemp)"; SNAP_B="$(mktemp)"
./pr-agent _gather 0 >"$SNAP_A" & pa=$!
./pr-agent _gather 0 >"$SNAP_B" & pb=$!
wait "$pa" "$pb"
check "concurrent gather A valid"      "4" "$(jq -r '.prs | length' "$SNAP_A" 2>/dev/null || echo 0)"
check "concurrent gather B valid"      "4" "$(jq -r '.prs | length' "$SNAP_B" 2>/dev/null || echo 0)"
check "status_pending still complete"  "2 1 1 1 4 0" "$(awk '{print $1, $2}' "$D/status_pending" | tr '\n' ' ' | sed 's/ $//')"
check "prs.jsonl still complete"       "4" "$(wc -l <"$D/prs.jsonl" | tr -d ' ')"

echo "status_snapshot: TABLE_ROWS cap and meta anchors"

SNAP2="$(mktemp)"
PR_AGENT_TABLE_ROWS=2 ./pr-agent _gather 0 >"$SNAP2"
FRAME4="$(./pr-agent _layout "$SNAP2" 100)"
check_in "record cap row"   "$FRAME4" "… 2 more (1 open) — TABLE_ROWS=2"

# TABLE_ROWS=1 pushes #1 (pending) below the cap — the pre-pass must still see it
SNAP3="$(mktemp)"
PR_AGENT_TABLE_ROWS=1 ./pr-agent _gather 0 >"$SNAP3"
FRAME5="$(./pr-agent _layout "$SNAP3" 100)"
check_in "cap row: 3 hidden, 2 open"   "$FRAME5" "… 3 more (2 open) — TABLE_ROWS=1"
check_in "hint sees pending below cap" "$FRAME5" "watcher is off — new feedback on #1 won't be handled"
META="$(mktemp)"
./pr-agent _layout "$SNAP" 100 "" "" "$META" >/dev/null
check "meta geometry"                  "1" "$(jq -se 'map(select(.type == "geometry" and .cols == 100)) | length == 1' "$META" >/dev/null && echo 1 || echo 0)"
check "meta records"                   "4" "$(grep -c '"n":' "$META" || true)"
check "meta line numbers grow"         "7 10" "$(jq -r 'select(.n) | "\(.line)"' "$META" | tr '\n' ' ' | sed 's/ $//' | awk '{print $1, $4}')"

echo "status_snapshot: the bounded model phase caches what it can, keeps prior evidence when it can't"

touch -t 202001010000 "$D/status_models"      # stale -> the probe phase must run
SNAP_M="$(mktemp)"
PR_AGENT_MODEL_LOOKUP="$G/model-probe" ./pr-agent _gather 0 >"$SNAP_M"
check "probe model lands in record"    "probe-model" "$(jq -r '.prs[] | select(.n==2) | .model' "$SNAP_M")"
check "status_models cache line"       "1" "$(grep -c '^2 probe-model$' "$D/status_models" 2>/dev/null || true)"

# hung probe: bound at 1s keeps the prior cache line — an unbounded phase
# would sit on the probe's 60s sleep, so the split is unambiguous
touch -t 202001010000 "$D/status_models"
SECONDS=0
SNAP_M2="$(mktemp)"
PR_AGENT_MODEL_LOOKUP="$G/model-probe-hang" PR_AGENT_MODEL_TIMEOUT=1 ./pr-agent _gather 0 >"$SNAP_M2"
el=$SECONDS
check "hung model phase bounded"       "1" "$([ "$el" -lt 30 ] && echo 1 || echo 0)"
check "prior model evidence kept"      "probe-model" "$(jq -r '.prs[] | select(.n==2) | .model' "$SNAP_M2")"
check "prior models file kept"         "1" "$(grep -c '^2 probe-model$' "$D/status_models" 2>/dev/null || true)"

# a probe consuming stdin must not eat the batched row stream: the loop carries
# rows on a non-0 fd, so external commands inherit ordinary stdin instead
cp "$D/map.json" "$G/map.before-stdin"
jq '.prs["1"].session_id = "sess-1"' "$D/map.json" >"$G/map.stdin" && mv "$G/map.stdin" "$D/map.json"
touch -t 202001010000 "$D/status_models"
SNAP_E="$(mktemp)"
PR_AGENT_MODEL_LOOKUP="$G/model-probe-eatstdin" ./pr-agent _gather 0 </dev/null >"$SNAP_E"
check "stdin-eating probe first row"   "probe-model" "$(jq -r '.prs[] | select(.n==2) | .model' "$SNAP_E")"
check "stdin-eating probe later rows"  "probe-model" "$(jq -r '.prs[] | select(.n==1) | .model' "$SNAP_E")"
mv "$G/map.before-stdin" "$D/map.json"

echo "status_snapshot: a bound-out PR keeps its prior pending count"

# #2's issue-comments endpoint hangs 60s past PR_AGENT_PENDING_TIMEOUT=1 — the
# per-PR bound keeps the prior count line instead of stalling the whole phase
printf '1 5\n2 7\n4 2\n' >"$D/status_pending"
touch -t 202001010000 "$D/status_pending"     # stale -> refresh must run
stamp0="$(cat "$D/status_pending.ts")"
SECONDS=0
SNAP_B="$(mktemp)"
GH_SLOW_URL='/issues/2/comments' GH_SLOW_SECS=60 PR_AGENT_PENDING_TIMEOUT=1 \
  ./pr-agent _gather 0 >"$SNAP_B"
el=$SECONDS
check "bound-out pending keeps prior"  "7" "$(jq -r '.prs[] | select(.n==2) | .pending' "$SNAP_B")"
check "prior count in refreshed file"  "2 7" "$(awk '$1 == 2' "$D/status_pending")"
check "bounded pending phase prompt"   "1" "$([ "$el" -lt 30 ] && echo 1 || echo 0)"
check "other PRs still recounted"      "1" "$(jq -r '.prs[] | select(.n==1) | .pending' "$SNAP_B")"
check "stamp survives the bound-out"   "$stamp0" "$(cat "$D/status_pending.ts")"
check "pending_ts is stamp, not mtime" "$stamp0" "$(jq -r '.pending_ts' "$SNAP_B")"
check "stamp lags the republish mtime" "1" "$([ "$stamp0" -lt "$(stat -f %m "$D/status_pending")" ] && echo 1 || echo 0)"
unset GH_SLOW_URL GH_SLOW_SECS PR_AGENT_PENDING_TIMEOUT

echo "status_snapshot: a hung gh pr list degrades to the stale cache inside the bound"

# unbounded list calls were the original "status looks stuck" report: a slow
# network held the gather hostage with zero output. PR_AGENT_GH_TIMEOUT=1 must
# cut the hung call, keep the previously published cache, and flag the badge.
printf '%s\n' "$GH_STUB_LIST" >"$D/prs.jsonl"   # a published cache the degradation can fall back on
SECONDS=0
SNAP_G="$(mktemp)"
GH_SLOW_LIST_SECS=60 PR_AGENT_GH_TIMEOUT=1 ./pr-agent _gather 0 >"$SNAP_G"
el=$SECONDS
check "hung list bounded"                "1" "$([ "$el" -lt 30 ] && echo 1 || echo 0)"
check "gh_error badge set"               "true" "$(jq -r '.gh_error' "$SNAP_G")"
check "stale records still render"       "4" "$(jq -r '.prs | length' "$SNAP_G")"
rm -f "$D/gh_error"
unset GH_SLOW_LIST_SECS PR_AGENT_GH_TIMEOUT

echo "status_snapshot: a torn map degrades instead of aborting the gather"

# crash-torn map states must still paint cache-backed rows: the batched pass
# treats unreadable/invalid JSON as an empty map, so every ordered PR remains a
# log-epoch fallback candidate instead of the whole gather dying at the map read
cp "$D/map.json" "$G/map.before-torn"
printf '1 2 3 4\n' >"$D/targets"
echo '[2026-01-05 10:11:12] PR #1: round 2 finished ✓' >>"$D/watch.log"
want_epoch="$(date -j -f '%Y-%m-%d %H:%M:%S' '2026-01-05 10:11:12' +%s)"
: >"$D/map.json"
SNAP_T0="$(mktemp)"
torn_rc=0; ./pr-agent _gather 0 >"$SNAP_T0" || torn_rc=$?
check "empty map gather survives"      "0" "$torn_rc"
check "empty map records still render" "4" "$(jq -r '.prs | length' "$SNAP_T0" 2>/dev/null || echo 0)"
check "empty map log fallback"         "$want_epoch" "$(jq -r '.prs[] | select(.n==1) | .last_run' "$SNAP_T0" 2>/dev/null || echo 0)"
printf '{"prs":' >"$D/map.json"
SNAP_T1="$(mktemp)"
torn_rc=0; ./pr-agent _gather 0 >"$SNAP_T1" || torn_rc=$?
check "corrupt map gather survives"      "0" "$torn_rc"
check "corrupt map records still render" "4" "$(jq -r '.prs | length' "$SNAP_T1" 2>/dev/null || echo 0)"
check "corrupt map log fallback"         "$want_epoch" "$(jq -r '.prs[] | select(.n==1) | .last_run' "$SNAP_T1" 2>/dev/null || echo 0)"
printf '{"prs":{"1":"bad"}}' >"$D/map.json"
SNAP_T2="$(mktemp)"
torn_rc=0; ./pr-agent _gather 0 >"$SNAP_T2" || torn_rc=$?
check "shape-corrupt map gather survives"      "0" "$torn_rc"
check "shape-corrupt map records still render" "4" "$(jq -r '.prs | length' "$SNAP_T2" 2>/dev/null || echo 0)"
printf '{"prs":{}} {"prs":{}}' >"$D/map.json"
SNAP_T3="$(mktemp)"
torn_rc=0; ./pr-agent _gather 0 >"$SNAP_T3" || torn_rc=$?
check "concatenated map gather survives"      "0" "$torn_rc"
check "concatenated map records still render" "4" "$(jq -r '.prs | length' "$SNAP_T3" 2>/dev/null || echo 0)"
mv "$G/map.before-torn" "$D/map.json"
echo all >"$D/targets"
rm -f "$D/watch.log"

echo "status_snapshot: the gather's jq cost stays flat instead of scaling per key"

# the record loop used to re-parse map.json once per key per record — over 20
# subprocess spawns per PR (623 jq invocations for 34 real-world records).
# A counting shim pins the budget: the whole gather over these four records —
# cache refresh, ordering, pending recounts, model lookups, record assembly —
# must stay flat. Counting is wall-clock independent, so load can't flake it.
JW="$(mktemp -d /tmp/pr-agent-snap-jqwrap.XXXXXX)"
cat >"$JW/jq" <<'EOF'
#!/usr/bin/env bash
echo x >>"$JQ_COUNT" 2>/dev/null
exec "$REAL_JQ" "$@"
EOF
chmod +x "$JW/jq"
: >"$G/jqcount"
JQ_COUNT="$G/jqcount" REAL_JQ="$(command -v jq)" PATH="$JW:$PATH" ./pr-agent _gather 0 >/dev/null
jq_n="$(wc -l <"$G/jqcount" | tr -d ' ')"
check "jq invocations stay bounded"      "1" "$([ "$jq_n" -lt 60 ] && echo 1 || echo 0)"
rm -rf "$JW"

echo
if [ "$fail" -eq 0 ]; then echo "status_snapshot: all checks passed"; else echo "status_snapshot: FAILURES"; exit 1; fi
