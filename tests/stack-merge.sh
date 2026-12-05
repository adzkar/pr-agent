#!/usr/bin/env bash
# Fixtures for the merge execution layer (#61). Stubbed-gh shim driven by fixture files + a call
# log — merge logic never needs real git rewriting (restack has its own harness); the scratch git
# repo exists only so the read-only containment check passes. Covers the tip-merge happy path,
# auto-merge fallbacks and armed-poll suppression, capability gate, gate regression, in-flight
# and merge_refused resumes (including externally completed chains), cascade verification,
# sequential style, and watch-mode single-step semantics.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo "  FAIL $1 — want '$2' got '$3'"; fail=1; fi
}
check_in() { # name haystack needle -> substring present
  case "$2" in *"$3"*) echo "  ok   $1" ;; *) echo "  FAIL $1 — '$3' not in: $2"; fail=1 ;; esac
}
countf() { # [--] pattern file -> match count, 0 on missing file or no match
  [ "${1:-}" = "--" ] && shift
  cat "$2" 2>/dev/null | grep -c -- "$1" || true
}
count_nonauto_merge() { # file -> merge-call lines without --auto
  grep '^merge' "$1" 2>/dev/null | grep -v -- '--auto' | grep -c -- '--merge' || true
}

check_not_in() { # name haystack needle -> substring absent
  case "$2" in *"$3"*) echo "  FAIL $1 — unexpected '$3' in: $2" ; fail=1 ;; *) echo "  ok   $1" ;; esac
}

T="$(mktemp -d /tmp/pr-agent-stack-merge.XXXXXX)"
trap 'rm -rf "$T"' EXIT

# --- shared infrastructure -------------------------------------------------------------

# scratch git repo: linear chain so the containment check passes (read-only use)
R="$T/repo"; RB="$T/remote.git"
git init -q --bare "$RB"
git init -q "$R"
git -C "$R" config user.email t@t; git -C "$R" config user.name t
git -C "$R" commit -qm init --allow-empty
git -C "$R" checkout -qb main
echo a >"$R/a"; git -C "$R" add a; git -C "$R" commit -qm a1
git -C "$R" checkout -qb feat/a; echo fa >"$R/fa"; git -C "$R" add fa; git -C "$R" commit -qm fa1
git -C "$R" checkout -qb feat/b; echo fb >"$R/fb"; git -C "$R" add fb; git -C "$R" commit -qm fb1
git -C "$R" checkout -qb feat/c; echo fc >"$R/fc"; git -C "$R" add fc; git -C "$R" commit -qm fc1
git -C "$R" remote add origin "$RB"
git -C "$R" push -q origin main feat/a feat/b feat/c

mkworld() { # name -> isolated state+shim world; prints the world dir (suffixes repeated fixture names)
  local w="$T/$1" n=2
  while [ -e "$w" ]; do w="$T/$1-$n"; n=$(( n + 1 )); done
  mkdir -p "$w/state/repos/test__chain" "$w/gh" "$w/pstate" "$w/pbase" "$w/autoarmed" "$w/heads"
  local sd="$w/state/repos/test__chain"
  echo "test/chain" >"$sd/repo"
  echo alice >"$sd/me"
  echo "10 11 19" >"$sd/targets"
  echo main >"$sd/base"
  echo "$(cd "$R" && pwd -P)" >"$sd/repo_dir"
  mkdir -p "$sd/locks" "$sd/running" "$sd/seen" "$sd/feedback" "$sd/logs"
  cat >"$w/gh/gh" <<'STUB'
#!/usr/bin/env bash
W="@W@"
echo "$*" >>"$W/calls.log"
case "$1/$2" in
  pr/list)
    if [ -f "$W/current.jsonl" ]; then
      cat "$W/current.jsonl"
    elif [ -f "$W/list_b.jsonl" ]; then
      c=$(( $(cat "$W/listcount" 2>/dev/null || echo 0) + 1 ))
      echo "$c" >"$W/listcount"
      if [ "$c" -le 1 ]; then cat "$W/list_a.jsonl"; else cat "$W/list_b.jsonl"; fi
    else
      printf '%s\n' "${GH_STUB_LIST:-}"
    fi ;;
  pr/view)
    case "$*" in
      *autoMergeRequest*)
        h="$(cat "$W/heads/$3" 2>/dev/null || true)"
        if [ -f "$W/autoarmed/$3" ]; then
          printf '{"headRefOid":"%s","autoMergeRequest":{"enabled":true}}\n' "$h"
        else
          printf '{"headRefOid":"%s"}\n' "$h"
        fi ;;
      *baseRefName*)
        [ "${GH_SHIM_VIEW_FAIL:-0}" = "1" ] && exit 1
        cat "$W/pbase/$3" 2>/dev/null || echo main ;;
      *)
        [ "${GH_SHIM_VIEW_FAIL:-0}" = "1" ] && exit 1
        if [ -f "$W/pstate/$3.fail" ]; then exit 1
        elif [ -f "$W/pstate/$3" ]; then cat "$W/pstate/$3"
        else echo OPEN; fi ;;
    esac ;;
  pr/edit)
    echo "edit $*" >>"$W/mutations.log"
    [ "${GH_SHIM_EDIT_FAIL:-0}" != "0" ] && exit "${GH_SHIM_EDIT_FAIL}"
    prev=''
    for arg in "$@"; do
      if [ "$prev" = "--base" ]; then echo "$arg" >"$W/pbase/$3"; fi
      prev="$arg"
    done
    [ -f "$W/postedit.jsonl" ] && cp "$W/postedit.jsonl" "$W/current.jsonl"
    exit 0 ;;
  pr/merge)
    echo "merge $*" >>"$W/mutations.log"
    if [ -f "$W/record_phase_on_merge" ]; then
      python3 -c "import json;print(json.load(open('$W/state/repos/test__chain/map.json'))['prs'].get('10',{}).get('stack_phase',''))" >"$W/phase_at_merge" 2>/dev/null || true
    fi
    if [ -f "$W/record_lock_on_merge" ]; then
      [ -d "$W/state/repos/test__chain/locks/stack-10" ] && echo held >"$W/lock_at_merge" || echo free >"$W/lock_at_merge"
    fi
    case "$*" in
      *--auto*)
        [ "${GH_SHIM_AUTO_FAIL:-0}" = "1" ] && exit 1
        if [ "${GH_SHIM_AUTO_HOLD:-0}" = "1" ]; then
          touch "$W/autoarmed/$3"
          exit 0
        fi ;;
    esac
    if [ "${GH_SHIM_MERGE_FAIL:-0}" = "1" ]; then
      [ -f "$W/caps_after_fail" ] && cp "$W/caps_after_fail" "$W/caps"
      exit 1
    fi
    echo MERGED >"$W/pstate/$3"
    if [ "${GH_SHIM_KILL_AFTER_MERGE:-}" = "$3" ]; then
      kill -TERM "$PPID" 2>/dev/null || true
      exit 143
    fi
    exit 0 ;;
  pr/comment) echo "comment" >>"$W/comments.log" ;;
  api/*|api) cat "$W/caps" 2>/dev/null || printf 'true\ttrue\n' ;;
esac
exit 0
STUB
  sed -i '' "s|@W@|$w|g" "$w/gh/gh"
  chmod +x "$w/gh/gh"
  printf 'true\ttrue\n' >"$w/caps"
  for n in 10 11 19; do echo OPEN >"$w/pstate/$n"; done
  echo main >"$w/pbase/10"; echo feat/a >"$w/pbase/11"; echo feat/b >"$w/pbase/19"
  git -C "$R" rev-parse origin/feat/a >"$w/heads/10"
  git -C "$R" rev-parse origin/feat/b >"$w/heads/11"
  git -C "$R" rev-parse origin/feat/c >"$w/heads/19"
  printf '%s' "$w"
}

fix3() { # file [tipbase] -> 3-member chain fixture rows with live shas; tipbase defaults feat/b
  local tb="${2:-feat/b}"
  cat >"$1" <<EOF
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$R" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$R" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":19,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$R" rev-parse "origin/feat/c")","base":"$tb","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
}

seed() { # world json -> write map.json
  printf '%s\n' "$2" >"$1/state/repos/test__chain/map.json"
}

run_apply() { # world fixfile [extraenv...] -> full pr-agent stack --apply run, output on stdout
  local w="$1" f="$2"; shift 2
  env PR_AGENT_STATE_DIR="$w/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$f")" PATH="$w/gh:$PATH" "$@" ./pr-agent stack --apply 2>&1 || true
}

flip() { # world pr... -> mark PRs MERGED (simulates GitHub's cascade)
  local w="$1"; shift
  local n
  for n in "$@"; do echo MERGED >"$w/pstate/$n"; done
}

echo "stack-merge: tip-merge happy path"

W="$(mkworld w1)"
FIX="$T/fix1.jsonl"; fix3 "$FIX"
seed "$W" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 4; flip "$W" 10 11 ) &
out="$(run_apply "$W" "$FIX")"
check_in "retargeted tip once"         "$out" "merge: retargeted #19 → main"
check_in "auto-merge armed"            "$out" "auto-merge armed"
check_in "tip merged"                  "$out" "#19 merged"
check_in "cascade complete"            "$out" "chain #10 complete — all 3 members merged into main"
check "exactly one edit call"          "1"   "$(countf '^edit' "$W/mutations.log")"
check "edit targets tip with main"     "1"   "$(countf 'edit pr edit 19 --repo test/chain --base main' "$W/mutations.log")"
check "match-head-commit passed"       "1"   "$(countf 'match-head-commit' "$W/mutations.log")"
check "never squash"                   "0"   "$(countf 'squash' "$W/mutations.log")"
check "merge method is --merge"        "1"   "$(countf -- '--merge' "$W/mutations.log")"
check "auto attempted before direct"   "1"   "$(countf -- '--auto --merge' "$W/mutations.log")"
check "tip sha pinned"                 "1"   "$(grep -c "match-head-commit $(git -C "$R" rev-parse origin/feat/c)" "$W/mutations.log" 2>/dev/null || echo 0)"
check "phase merged recorded"          "merged" "$(python3 -c "import json;print(json.load(open('$W/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"

echo "stack-merge: manual executor lock covers the merge legs and releases at return"

W23="$(mkworld w23)"
FIX23="$T/fix23.jsonl"; fix3 "$FIX23"
seed "$W23" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
touch "$W23/record_lock_on_merge"
( sleep 4; flip "$W23" 10 11 ) &
out="$(run_apply "$W23" "$FIX23")"
check_in "locked manual run still merges" "$out" "chain #10 complete"
check "chain lock held during merge leg"  "held" "$(cat "$W23/lock_at_merge" 2>/dev/null || echo missing)"
check "chain lock released after return"  "0" "$(ls "$W23/state/repos/test__chain/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-merge: manual resume defers to a held executor lock"

W24="$(mkworld w24)"
FIX24="$T/fix24.jsonl"; fix3 "$FIX24"
seed "$W24" '{"prs":{"10":{"stack_phase":"merging","stack_members":"10 11 19","stack_merge_style_used":"tip"}}}'
mkdir -p "$W24/state/repos/test__chain/locks/stack-10"
out="$(run_apply "$W24" "$FIX24")"
check_in "held executor deferral reported" "$out" "another stack executor is in flight"
check "no retarget while executor held"    "0" "$(countf '^edit' "$W24/mutations.log")"
check "no merge while executor held"       "0" "$(countf '^merge' "$W24/mutations.log")"
check "foreign executor lock untouched"    "1" "$([ -d "$W24/state/repos/test__chain/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-merge: auto-merge clean-status rejection falls back to direct"

W2="$(mkworld w2)"
FIX2="$T/fix2.jsonl"; fix3 "$FIX2"
seed "$W2" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 4; flip "$W2" 10 11 ) &
out="$(GH_SHIM_AUTO_FAIL=1 run_apply "$W2" "$FIX2")"
check_in "auto failure noted"          "$out" "auto-merge unavailable — trying direct merge"
check_in "direct merge accepted"       "$out" "direct merge accepted"
check "direct merge fired"             "1"   "$(count_nonauto_merge "$W2/mutations.log")"
check "auto attempted first in fallback" "1" "$(countf -- '--auto --merge' "$W2/mutations.log")"

echo "stack-merge: allow_auto_merge=false skips auto entirely"

W3="$(mkworld w3)"
FIX3="$T/fix3.jsonl"; fix3 "$FIX3"
printf 'true\tfalse\n' >"$W3/caps"
rm -f "$W3/state/repos/test__chain/merge_caps"
seed "$W3" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 4; flip "$W3" 10 11 ) &
out="$(run_apply "$W3" "$FIX3")"
check_not_in "no auto attempt"         "$out" "auto-merge armed"
check_in "direct merge used"           "$out" "direct merge accepted"
check "zero auto calls"                "0"   "$(countf -- '--auto' "$W3/mutations.log")"

echo "stack-merge: capability gate parks before any mutation"

W4="$(mkworld w4)"
FIX4="$T/fix4.jsonl"; fix3 "$FIX4"
printf 'false\tfalse\n' >"$W4/caps"
rm -f "$W4/state/repos/test__chain/merge_caps"
seed "$W4" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(run_apply "$W4" "$FIX4")"
check_in "capability halt message"     "$out" "doesn't allow merge-commit merges"
check "zero mutation calls"            "0"   "$(countf . "$W4/mutations.log")"
check "gate park records merge_refused" "merge_refused" "$(python3 -c "import json;print(json.load(open('$W4/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "gate park persists members"     "10 11 19" "$(python3 -c "import json;print(json.load(open('$W4/state/repos/test__chain/map.json'))['prs']['10'].get('stack_members',''))")"
check "capability comment posted"      "1"   "$(countf comment "$W4/comments.log")"
out="$(run_apply "$W4" "$FIX4")"
check "capability comment deduplicated" "1"  "$(countf comment "$W4/comments.log")"
check "re-run still zero mutations"    "0"   "$(countf . "$W4/mutations.log")"

echo "stack-merge: approval regression halts before any merge call"

W5="$(mkworld w5)"
FIX5="$T/fix5.jsonl"; fix3 "$FIX5"
cp "$FIX5" "$W5/list_a.jsonl"
cat >"$W5/list_b.jsonl" <<EOF
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$R" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$R" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":19,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$R" rev-parse "origin/feat/c")","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
seed "$W5" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(run_apply "$W5" "$FIX5")"
check_in "dismissal halt message"      "$out" "approval dismissed during restack"
check "zero mutations on regression"   "0"   "$(countf . "$W5/mutations.log")"

echo "stack-merge: post-retarget topology persistence and resume"

W6="$(mkworld w6)"
FIX6="$T/fix6.jsonl"; fix3 "$FIX6" main   # tip already retargeted to main in the fixture
python3 - <<PY
import json
d={"prs":{"10":{"stack_phase":"merging","stack_key":"k","stack_members":"10 11 19","stack_tip_pr":"19","stack_tip_sha":"$(git -C "$R" rev-parse origin/feat/c)","stack_orig_tip_base":"feat/b","stack_merge_style_used":"tip"}}}
json.dump(d, open("$W6/state/repos/test__chain/map.json","w"))
PY
flip "$W6" 19   # tip already merged — verification path
( sleep 3; flip "$W6" 10 11 ) &
out="$(run_apply "$W6" "$FIX6")"
check "no re-retarget on resume"       "0"   "$(countf '^edit' "$W6/mutations.log")"
check "no re-merge on resume"          "0"   "$(countf '^merge' "$W6/mutations.log")"
check_in "resume completes cascade"    "$out" "chain #10 complete"

echo "stack-merge: stray cascade records merge_blocked and comments once"

W9="$(mkworld w9)"
FIX9="$T/fix9.jsonl"; fix3 "$FIX9"
python3 - <<PY
import json, time
d={"prs":{"10":{"stack_phase":"verifying","stack_key":"k","stack_members":"10 11 19","stack_tip_pr":"19","stack_tip_sha":"$(git -C "$R" rev-parse origin/feat/c)","stack_orig_tip_base":"feat/b","stack_verify_started_at":"$(( $(date +%s) - 300 ))"}}}
json.dump(d, open("$W9/state/repos/test__chain/map.json","w"))
PY
flip "$W9" 19
# started 300s ago — the verification bound is exceeded, members 10/11 still open
out="$(run_apply "$W9" "$FIX9")"
check_in "strays named in output"      "$out" "still open: 10 11"
check "merge_blocked recorded"         "merge_blocked" "$(python3 -c "import json;print(json.load(open('$W9/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "stray comment posted"           "1"   "$(countf comment "$W9/comments.log")"
out="$(run_apply "$W9" "$FIX9")"
check "stray comment deduplicated"     "1"   "$(countf comment "$W9/comments.log")"

echo "stack-merge: counted merge refusals block at MAX_FAILS"

W11="$(mkworld w11)"
FIX11="$T/fix11.jsonl"; fix3 "$FIX11"
cp "$FIX11" "$W11/current.jsonl"
cp "$FIX11" "$W11/postedit.jsonl"
sed -i '' 's/"base":"feat\/b"/"base":"main"/' "$W11/postedit.jsonl"
seed "$W11" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W11" "$FIX11")"
check_in "refusal bound output"        "$out" "merge blocked: #19 reached 1 counted refusals"
check "merge_refused recorded"         "merge_refused" "$(python3 -c "import json;print(json.load(open('$W11/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "refusal comment posted"         "1"   "$(countf comment "$W11/comments.log")"
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W11" "$FIX11")"
check_in "merge-refused chain remains resumable" "$out" "merge blocked: #19"
check "refusal comment deduplicated"   "1"   "$(countf comment "$W11/comments.log")"
env PR_AGENT_STATE_DIR="$W11/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    PATH="$W11/gh:$PATH" ./pr-agent reset 10 >/dev/null 2>&1 || true
check "reset clears merge-refusal count" "" "$(python3 -c "import json;print(json.load(open('$W11/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"
check "reset clears merge-refused phase" "" "$(python3 -c "import json;print(json.load(open('$W11/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"

echo "stack-merge: refusal backoff is keyed across runs"

W16="$(mkworld w16)"
FIX16="$T/fix16.jsonl"; fix3 "$FIX16"
TISHA16="$(jq -r 'select(.number == 19) | .head' "$FIX16" | head -1)"
seed "$W16" "{\"prs\":{\"10\":{\"stack_phase\":\"restacked\",\"stack_key\":\"k\",\"stack_restacked_key\":\"k\",\"stack_merge_fail_key\":\"tip:19:$TISHA16\",\"stack_merge_fails\":\"1\"}}}"
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=2 run_apply "$W16" "$FIX16")"
check_in "second keyed refusal blocks" "$out" "merge blocked: #19 reached 2 counted refusals"
check "keyed refusal count persisted"  "2"   "$(python3 -c "import json;print(json.load(open('$W16/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"

echo "stack-merge: pending checks do not consume the refusal budget"

W12="$(mkworld w12)"
FIX12="$T/fix12.jsonl"; fix3 "$FIX12"
sed -i '' 's/"ci":"pass"/"ci":"pending"/g' "$FIX12"
seed "$W12" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 3; flip "$W12" 10 11 19 ) &
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W12" "$FIX12")"
check_not_in "pending ci not blocked"  "$out" "merge blocked:"
check "pending ci records no refusal count" "" "$(python3 -c "import json;print(json.load(open('$W12/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"
check_in "pending ci run still completes" "$out" "chain #10 complete"

echo "stack-merge: unknown mergeability does not consume the refusal budget"

W17="$(mkworld w17)"
FIX17="$T/fix17.jsonl"; fix3 "$FIX17"
sed -i '' 's/"mergeable":"MERGEABLE"/"mergeable":"UNKNOWN"/g' "$FIX17"
seed "$W17" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 3; flip "$W17" 10 11 19 ) &
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W17" "$FIX17")"
check_not_in "unknown mergeability not blocked" "$out" "merge blocked:"
check "unknown mergeability records no refusal count" "" "$(python3 -c "import json;print(json.load(open('$W17/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"
check_in "unknown mergeability run still completes" "$out" "chain #10 complete"

echo "stack-merge: a moved head is countable even while checks are pending"

W18X="$(mkworld w18x)"
FIX18X="$T/fix18x.jsonl"; fix3 "$FIX18X"
cp "$FIX18X" "$W18X/current.jsonl"
python3 - <<PY
import json
rows=[json.loads(x) for x in open("$FIX18X")]
for row in rows:
    if row["number"] == 19:
        row["head"] = "9999999999999999999999999999999999999999"
        row["ci"] = "pending"
with open("$W18X/postedit.jsonl", "w") as f:
    for row in rows: f.write(json.dumps(row, separators=(",", ":")) + "\n")
PY
seed "$W18X" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W18X" "$FIX18X")"
check_in "moved head blocks despite pending ci" "$out" "merge blocked: #19 reached 1 counted refusals"
check "moved-head merge_refused recorded" "merge_refused" "$(python3 -c "import json;print(json.load(open('$W18X/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"

echo "stack-merge: armed auto-merge does not consume the refusal budget"

W14="$(mkworld w14)"
FIX14="$T/fix14.jsonl"; fix3 "$FIX14"
touch "$W14/autoarmed/19"
seed "$W14" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 3; flip "$W14" 10 11 19 ) &
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 run_apply "$W14" "$FIX14")"
check_not_in "armed auto-merge not blocked" "$out" "merge blocked:"
check "armed auto-merge records no refusal count" "" "$(python3 -c "import json;print(json.load(open('$W14/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"
check_in "armed auto-merge run still completes" "$out" "chain #10 complete"
check "armed auto-merge skips merge calls" "0" "$(countf '^merge' "$W14/mutations.log")"

echo "stack-merge: an armed request on a different head does not suppress the pinned merge"

W27="$(mkworld w27)"
FIX27="$T/fix27.jsonl"; fix3 "$FIX27"
touch "$W27/autoarmed/19"
echo stale-head >"$W27/heads/19"
seed "$W27" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(run_apply "$W27" "$FIX27")"
check_in "stale-armed request still merges" "$out" "auto-merge armed"
check "stale-armed request makes one merge call" "1" "$(countf '^merge' "$W27/mutations.log")"

echo "stack-merge: an armed auto-merge is polled, not re-armed"

W25="$(mkworld w25)"
FIX25="$T/fix25.jsonl"; fix3 "$FIX25"
seed "$W25" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 6; flip "$W25" 10 11 19 ) &
out="$(GH_SHIM_AUTO_HOLD=1 run_apply "$W25" "$FIX25")"
check_in "auto arm reported"          "$out" "auto-merge armed"
check_in "held auto-merge completes"  "$out" "chain #10 complete"
check "exactly one auto merge call"   "1"   "$(countf '^merge' "$W25/mutations.log")"
check "arm marker recorded by shim"   "1"   "$([ -f "$W25/autoarmed/19" ] && echo 1 || echo 0)"

echo "stack-merge: sequential refreshes ci after a retarget refusal"

W15="$(mkworld w15)"
FIX15="$T/fix15.jsonl"; fix3 "$FIX15"
cp "$FIX15" "$W15/list_a.jsonl"
cp "$FIX15" "$W15/list_b.jsonl"
sed -i '' 's/"ci":"pass"/"ci":"pending"/g' "$W15/list_b.jsonl"
seed "$W15" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 3; flip "$W15" 10 11 19 ) &
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 PR_AGENT_STACK_STYLE=sequential run_apply "$W15" "$FIX15")"
check_not_in "sequential pending ci not blocked" "$out" "merge blocked:"
check "sequential pending ci records no refusal count" "" "$(python3 -c "import json;print(json.load(open('$W15/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_fails',''))")"
check_in "sequential pending ci run still completes" "$out" "chain #10 complete"

echo "stack-merge: sequential refusals use the same bound"

W13="$(mkworld w13)"
FIX13="$T/fix13.jsonl"; fix3 "$FIX13"
seed "$W13" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(GH_SHIM_MERGE_FAIL=1 PR_AGENT_MAX_FAILS=1 PR_AGENT_STACK_STYLE=sequential run_apply "$W13" "$FIX13")"
check_in "sequential refusal bound output" "$out" "merge blocked: #10 reached 1 counted refusals"
check "sequential merge_refused recorded"  "merge_refused" "$(python3 -c "import json;print(json.load(open('$W13/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"

echo "stack-merge: sequential style merges bottom-up"

W10="$(mkworld w10)"
FIX10="$T/fix10.jsonl"; fix3 "$FIX10"
seed "$W10" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
( sleep 6; echo MERGED >"$W10/pstate/11"; sleep 2; echo MERGED >"$W10/pstate/19" ) &
out="$(PR_AGENT_STACK_STYLE=sequential run_apply "$W10" "$FIX10")"
check "bottom merged first"            "merge pr merge 10" "$(grep '^merge' "$W10/mutations.log" 2>/dev/null | head -1 | sed 's/ --repo.*//')"
check_in "sequential completion"       "$out" "chain #10 complete"

echo "stack-merge: STACK_STYLE resolves via resolve_enum in config"

outcfg="$(env PR_AGENT_STATE_DIR="$W10/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    PATH="$W10/gh:$PATH" PR_AGENT_STACK_STYLE=sequential ./pr-agent config 2>/dev/null | grep -i stack_style || true)"
check_in "config shows STACK_STYLE"    "$outcfg" "STACK_STYLE"
check_in "config shows sequential"     "$outcfg" "sequential"
outcfg2="$(env PR_AGENT_STATE_DIR="$W10/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    PATH="$W10/gh:$PATH" PR_AGENT_STACK_STYLE=bogus ./pr-agent config 2>/dev/null | grep -i 'stack_style\|notes' || true)"
check_in "invalid enum falls back to tip" "$outcfg2" "tip"

echo "stack-merge: failed retarget resumes and re-retargets before merging"

W11="$(mkworld w11)"
FIX11="$T/fix11.jsonl"; fix3 "$FIX11"
seed "$W11" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(GH_SHIM_EDIT_FAIL=1 run_apply "$W11" "$FIX11")"
check_in "failed retarget halts"        "$out" "could not retarget #19 to main"
check "zero merges after failed edit"   "0"   "$(countf '^merge' "$W11/mutations.log")"
check "tip base still feat/b"           "feat/b" "$(cat "$W11/pbase/19")"
( sleep 3; flip "$W11" 10 11 ) &
out="$(run_apply "$W11" "$FIX11")"
check_in "resume retargets tip"         "$out" "merge: retargeted #19 → main"
check "tip base updated to main"        "main" "$(cat "$W11/pbase/19")"
check_in "resume completes after retry" "$out" "chain #10 complete"

echo "stack-merge: sequential persists merging before first merge and resumes after kill"

W12="$(mkworld w12)"
FIX12="$T/fix12.jsonl"; fix3 "$FIX12"
seed "$W12" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
touch "$W12/record_phase_on_merge"
out="$(PR_AGENT_STACK_STYLE=sequential GH_SHIM_KILL_AFTER_MERGE=10 run_apply "$W12" "$FIX12")"
check "phase already merging at first merge" "merging" "$(cat "$W12/phase_at_merge" 2>/dev/null || true)"
check "member 10 landed remotely"            "MERGED"  "$(cat "$W12/pstate/10")"
# re-run with member 10 gone from open PR list (it already merged on GitHub)
FIX12B="$T/fix12b.jsonl"
grep -v '"number":10' "$FIX12" >"$FIX12B"
out="$(PR_AGENT_STACK_STYLE=sequential run_apply "$W12" "$FIX12B")"
check_not_in "not rediscovered as orphan" "$out" "orphaned"
check_in "sequential resume finishes"     "$out" "chain #10 complete"

echo "stack-merge: reset clears all stack_* keys and non-inflight ignores stale stack_members"

W13="$(mkworld w13)"
FIX13="$T/fix13.jsonl"; fix3 "$FIX13"
seed "$W13" '{"prs":{"10":{"stack_phase":"merged","stack_members":"10 11","stack_tip_pr":"11","stack_tip_sha":"deadbeef","stack_orig_tip_base":"feat/a","stack_merge_style_used":"tip","stack_verify_started_at":"123","stack_merged_at":"456","stack_strays":"11"}}}'
env PR_AGENT_STATE_DIR="$W13/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    PATH="$W13/gh:$PATH" ./pr-agent reset 10 >/dev/null 2>&1
left="$(python3 -c "import json;d=json.load(open('$W13/state/repos/test__chain/map.json'))['prs'].get('10',{});print(' '.join(sorted(k for k in d if k.startswith('stack_'))))")"
check "reset cleared all stack_* keys" "" "$left"

W14="$(mkworld w14)"
FIX14="$T/fix14.jsonl"; fix3 "$FIX14"
seed "$W14" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k","stack_members":"10 11","stack_tip_pr":"11"}}}'
( sleep 3; flip "$W14" 10 11 ) &
out="$(run_apply "$W14" "$FIX14")"
check "stale stack_members ignored — tip 19 retargeted" "1" "$(countf 'edit pr edit 19 --repo test/chain --base main' "$W14/mutations.log")"
check_in "full 3-member chain completed" "$out" "all 3 members merged into main"

echo "stack-merge: gh failure treated as indeterminate, not stray or diverged"

W15="$(mkworld w15)"
FIX15="$T/fix15.jsonl"; fix3 "$FIX15"
python3 - <<PY
import json
d={"prs":{"10":{"stack_phase":"verifying","stack_key":"k","stack_members":"10 11 19","stack_tip_pr":"19","stack_tip_sha":"$(git -C "$R" rev-parse origin/feat/c)","stack_orig_tip_base":"feat/b","stack_verify_started_at":"$(( $(date +%s) - 300 ))"}}}
json.dump(d, open("$W15/state/repos/test__chain/map.json","w"))
PY
flip "$W15" 19
touch "$W15/pstate/10.fail" "$W15/pstate/11.fail"
out="$(run_apply "$W15" "$FIX15")"
check_in "outage reported inconclusive" "$out" "verification inconclusive"
check "phase remains verifying"         "verifying" "$(python3 -c "import json;print(json.load(open('$W15/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "zero false stray comments"       "0"   "$(countf comment "$W15/comments.log")"

W16="$(mkworld w16)"
FIX16="$T/fix16.jsonl"; fix3 "$FIX16"
seed "$W16" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
touch "$W16/pstate/10.fail"
out="$(PR_AGENT_STACK_STYLE=sequential run_apply "$W16" "$FIX16")"
check_not_in "outage not misreported as diverged" "$out" "chain diverged"
check_in "outage notes unreadable state"          "$out" "could not read #10 state"

echo "stack-merge: stack report reflects STACK_STYLE and refreshed caps hard-refuse"

W17="$(mkworld w17)"
FIX17="$T/fix17.jsonl"; fix3 "$FIX17"
outrep_def="$(env PR_AGENT_STATE_DIR="$W17/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    GH_STUB_LIST="$(cat "$FIX17")" PATH="$W17/gh:$PATH" ./pr-agent stack 2>&1 || true)"
check_in "report shows default tip style" "$outrep_def" "merge style: tip (default)"
outrep_seq="$(env PR_AGENT_STATE_DIR="$W17/state" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    GH_STUB_LIST="$(cat "$FIX17")" PATH="$W17/gh:$PATH" PR_AGENT_STACK_STYLE=sequential ./pr-agent stack 2>&1 || true)"
check_in "report shows sequential style"  "$outrep_seq" "merge style: sequential —"

W18="$(mkworld w18)"
FIX18="$T/fix18.jsonl"; fix3 "$FIX18"
printf 'true\tfalse\n' >"$W18/caps"
printf 'false\tfalse\n' >"$W18/caps_after_fail"
seed "$W18" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(GH_SHIM_MERGE_FAIL=1 run_apply "$W18" "$FIX18")"
check_in "refreshed caps hard-refuse parks immediately" "$out" "doesn't allow merge-commit merges"
check "mid-flow hard refusal records merge_refused" "merge_refused" "$(python3 -c "import json;print(json.load(open('$W18/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check_not_in "hard refusal is not counted as transient" "$out" "counted refusals"

echo "stack-merge: a stale negative capability cache never blocks a resume"

# the park run caches amc=false; once the admin enables merge commits the resume must re-probe
# fresh rather than re-parking off the stale cache for the rest of the TTL hour
printf 'true\ttrue\n' >"$W18/caps"
( sleep 3; flip "$W18" 10 11 19 ) &
out="$(run_apply "$W18" "$FIX18")"
check_in "resume after enabling merge commits completes" "$out" "chain #10 complete"

echo "stack-merge: gate park freezes the configured style for the resume dispatch"

# a sequential chain parked at the capability gate never ran a merge leg, so without the park-time
# freeze stack_merge_style_used would be unset — and the resume dispatch would silently merge
# tip-style. The bottom-up merge order on resume is the regression witness: tip-style would open
# with 'merge pr merge 19' instead.
W22="$(mkworld w22)"
FIX22="$T/fix22.jsonl"; fix3 "$FIX22"
printf 'false\tfalse\n' >"$W22/caps"
rm -f "$W22/state/repos/test__chain/merge_caps"
seed "$W22" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
out="$(PR_AGENT_STACK_STYLE=sequential run_apply "$W22" "$FIX22")"
check_in "sequential chain hits the same capability park" "$out" "doesn't allow merge-commit merges"
check "gate park freezes the style" "sequential" "$(python3 -c "import json;print(json.load(open('$W22/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_style_used',''))")"
out="$(run_apply "$W22" "$FIX22")"
check_in "still-disabled resume re-parks" "$out" "doesn't allow merge-commit merges"
check "re-park preserves the frozen style" "sequential" "$(python3 -c "import json;print(json.load(open('$W22/state/repos/test__chain/map.json'))['prs']['10'].get('stack_merge_style_used',''))")"
printf 'true\ttrue\n' >"$W22/caps"
( sleep 6; echo MERGED >"$W22/pstate/11"; sleep 2; echo MERGED >"$W22/pstate/19" ) &
out="$(run_apply "$W22" "$FIX22")"   # no env override — the frozen key must drive the dispatch
check "bottom merged first after park resume" "merge pr merge 10" "$(grep '^merge' "$W22/mutations.log" 2>/dev/null | head -1 | sed 's/ --repo.*//')"
check_in "sequential park resume completes" "$out" "chain #10 complete"

echo "stack-merge: merge_refused resume preserves the original tip base for the unwind recipe"

# scenario: the refusal parked with the tip already retargeted to main; while resolving, the user
# reverted the tip to feat/b by hand — the cache still shows main (stale). The resume must re-pin
# and re-retarget, but never overwrite the persisted original base: when the post-retarget refresh
# then reports CONFLICTING, the unwind recipe must name feat/b, not a self-referential main.
W21="$(mkworld w21)"
FIX21="$T/fix21.jsonl"; fix3 "$FIX21" main   # cache still shows the retargeted base
cp "$FIX21" "$W21/current.jsonl"
cp "$FIX21" "$W21/postedit.jsonl"
sed -i '' '/"number":19/s/"mergeable":"MERGEABLE"/"mergeable":"CONFLICTING"/' "$W21/postedit.jsonl"
python3 - <<PY
import json
d={"prs":{"10":{"stack_phase":"merge_refused","stack_key":"k","stack_members":"10 11 19","stack_tip_pr":"19","stack_tip_sha":"$(git -C "$R" rev-parse origin/feat/c)","stack_orig_tip_base":"feat/b","stack_merge_style_used":"tip"}}}
json.dump(d, open("$W21/state/repos/test__chain/map.json","w"))
PY
echo feat/b >"$W21/pbase/19"   # the user's manual revert — live base differs from the stale cache
out="$(run_apply "$W21" "$FIX21")"
check_in "unwind recipe names the original base" "$out" "unwind manually with: gh pr edit 19 --repo test/chain --base feat/b"
check_not_in "recipe is not self-referential"    "$out" "--base main"
check "persisted original base uncorrupted" "feat/b" "$(python3 -c "import json;print(json.load(open('$W21/state/repos/test__chain/map.json'))['prs']['10'].get('stack_orig_tip_base',''))")"

echo "stack-merge: a merge_refused resume recognizes a hand-completed chain"

W26="$(mkworld w26)"
FIX26="$T/fix26.jsonl"; fix3 "$FIX26"
cp "$FIX26" "$W26/current.jsonl"
python3 - <<PY
import json
rows=[json.loads(x) for x in open("$W26/current.jsonl")]
for row in rows: row["state"] = "MERGED"
with open("$W26/current.jsonl", "w") as f:
    for row in rows: f.write(json.dumps(row, separators=(",", ":")) + "\n")
PY
flip "$W26" 10 11 19
python3 - <<PY
import json
d={"prs":{"10":{"stack_phase":"merge_refused","stack_key":"k","stack_members":"10 11 19","stack_tip_pr":"19","stack_tip_sha":"$(git -C "$R" rev-parse origin/feat/c)","stack_orig_tip_base":"feat/b","stack_merge_style_used":"tip"}}}
json.dump(d, open("$W26/state/repos/test__chain/map.json","w"))
PY
out="$(run_apply "$W26" "$FIX26")"
check_not_in "completed park skips the stale gate" "$out" "pre-merge gate regression"
check_in "externally merged tip verifies"       "$out" "#19 merged — verifying cascade"
check_in "hand-completed park completes"        "$out" "chain #10 complete"
check "hand-completed park records merged"      "merged" "$(python3 -c "import json;print(json.load(open('$W26/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "no retarget after external completion"   "0"   "$(countf '^edit' "$W26/mutations.log")"
check "no merge after external completion"      "0"   "$(countf '^merge' "$W26/mutations.log")"

echo "stack-merge: tip merged by hand before first apply skips the retarget mutation"

W19="$(mkworld w19)"
FIX19="$T/fix19.jsonl"; fix3 "$FIX19"
seed "$W19" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
flip "$W19" 19   # the user merged the tip by hand since the gate ran
( sleep 3; flip "$W19" 10 11 ) &
out="$(run_apply "$W19" "$FIX19")"
check "no edit mutation for hand-merged tip" "0" "$(countf '^edit' "$W19/mutations.log")"
check_in "hand-merged tip goes straight to verify" "$out" "merged — verifying cascade"
check_in "hand-merged cascade completes"           "$out" "chain #10 complete"

echo "stack-merge: tip closed by hand halts truthfully with no mutation and nothing persisted"

W20="$(mkworld w20)"
FIX20="$T/fix20.jsonl"; fix3 "$FIX20"
seed "$W20" '{"prs":{"10":{"stack_phase":"restacked","stack_key":"k","stack_restacked_key":"k"}}}'
echo CLOSED >"$W20/pstate/19"
out="$(run_apply "$W20" "$FIX20")"
check_in "truthful closed halt"      "$out" "#19 was closed without merging"
check_not_in "no false retarget diagnosis" "$out" "could not retarget"
check "no edit mutation for closed tip"    "0" "$(countf '^edit' "$W20/mutations.log")"
check "closed tip persists nothing"        "restacked" "$(python3 -c "import json;print(json.load(open('$W20/state/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"

jobs -p 2>/dev/null | while read -r j; do kill "$j" 2>/dev/null || true; done

echo
if [ "$fail" -eq 0 ]; then echo "stack-merge: PASS"; else echo "stack-merge: FAILURES"; exit 1; fi
