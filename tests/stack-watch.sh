#!/usr/bin/env bash
# Fixtures for the watcher automation layer (#62). Extracted-function harness: the scan machinery
# runs for real over fixture caches and scratch state; the heavy merge engine is stubbed. Covers
# settings resolution, scan gating (idle/blocked/scope/lock rules), owner-aware serialized
# stale-lock recovery, synchronous lock acquisition with rollback, forked-child lock
# adoption/ownership/cleanup, and the sync_scan in-flight exclusion plus stale sync_pending cleanup.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
check() { # name want got -> report
  if [ "$2" = "$3" ]; then echo "  ok   $1"
  else echo "  FAIL $1 — want '$2' got '$3'"; fail=1; fi
}
check_in() { # name haystack needle -> report
  case "$2" in *"$3"*) echo "  ok   $1" ;; *) echo "  FAIL $1 — missing '$3' in: $2"; fail=1 ;; esac
}

T="$(mktemp -d /tmp/pr-agent-stack-watch.XXXXXX)"
trap 'rm -rf "$T"' EXIT

# --- extraction ------------------------------------------------------------------------

sed -n '/^RST_WT=/p
        /^run_lock_live()/,/^}/p;/^run_lock_claim()/,/^}/p;/^run_lock_owned()/,/^}/p;/^run_lock_owned_or_parent()/,/^}/p;/^run_lock_mutex_enter()/,/^}/p;/^run_lock_mutex_exit()/,/^}/p;/^run_lock_break()/,/^}/p;/^run_lock_break_stale()/,/^}/p;/^run_lock_acquire()/,/^}/p;/^run_lock_release()/,/^}/p;/^run_lock_release_inherited()/,/^}/p
        /^watch_sweep_orphans()/,/^}/p;/^kill_agents()/,/^}/p
        /^restack_release_locks()/,/^}/p;/^restack_trap_cleanup()/,/^}/p;/^restack_cleanup()/,/^}/p;/^restack_run()/,/^}/p
        /^chain_rows()/,/^}/p;/^chain_inflight()/,/^}/p;/^chain_frozen()/,/^}/p;/^chain_merge_blocked_members()/,/^}/p;/^find_chains()/,/^}/p;/^chain_members()/,/^}/p
        /^chain_member_rows()/,/^}/p;/^chain_gate()/,/^}/p;/^chain_gate_verdict()/,/^}/p;/^stack_key()/,/^}/p
        /^chain_idle()/,/^}/p;/^stack_acquire_locks()/,/^}/p
        /^stack_fork_child()/,/^}/p;/^stack_scan()/,/^}/p;/^scan_sync_candidates()/,/^}/p;/^sync_scan()/,/^}/p
        /^targets()/,/^}/p;/^me()/p;/^repo()/p;/^repo_dir()/p;/^default_base()/,/^}/p;/^base_sha()/,/^}/p
        /^branch_head()/,/^}/p;/^sync_key()/,/^}/p;/^pr_behind_base()/,/^}/p;/^fetch_base()/,/^}/p
        /^depf_match()/,/^}/p;/^unblock_pending()/,/^}/p;/^apply_unblock()/,/^}/p;/^scope_label()/,/^}/p
        /^pr_info()/,/^}/p
        /^map_init()/p;/^map_get()/,/^}/p;/^map_set()/p;/^map_del()/p;/^map_num()/p
        /^with_map_lock()/,/^}/p;/^_map_jq()/,/^}/p;/^with_lock()/,/^}/p;/^notify()/,/^}/p;/^log()/,/^}/p
        /^PR_AUTHOR_JQ=/,/^$/p' \
  pr-agent >"$T/funcs.sh"

mkh() { # name -> harness state dir
  local sd="$T/$1"
  mkdir -p "$sd/locks" "$sd/running" "$sd/seen" "$sd/feedback" "$sd/logs"
  echo main >"$sd/base"
  echo "10 11" >"$sd/targets"
  echo alice >"$sd/me"
  echo test/chain >"$sd/repo"
  echo "/nonexistent" >"$sd/repo_dir"
  echo '{"prs":{}}' >"$sd/map.json"
  printf '%s' "$sd"
}

FIX="$T/fix.jsonl"
cat >"$FIX" <<'EOF'
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"h10","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"h11","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF

runscan() { # statedir [extraenv...] -> run stack_scan watch with the fixture cache; spy log on stdout afterwards
  local sd="$1"; shift
  rm -f "$sd/spy.log"
  env -i PATH=/usr/bin:/bin STATE_DIR="$sd" PRS_CACHE="$FIX" PRS_EXTRA="$sd/none.jsonl" MAP_FILE="$sd/map.json" \
      LOG_FILE="$sd/logs/l" PR_AUTHOR_FILTER=@me CONCURRENCY=4 MAX_FAILS=3 NOTIFY=0 \
      STATE_DIR="$sd" "$@" bash -c '
    . "'"$T"'/funcs.sh"
    # spies/stubs: the forked child just records its invocation; merge machinery never runs here
    stack_fork_child() { echo "fork bottom=$1 members=$(shift; echo $*)" >>"$STATE_DIR/spy.log"; }
    check_sync() { echo "sync $1" >>"$STATE_DIR/spy.log"; }
    export -f stack_fork_child check_sync 2>/dev/null || true
    stack_scan watch
    wait 2>/dev/null || true   # the spy children exit immediately; wait keeps negative scans fast too
    cat "$STATE_DIR/spy.log" 2>/dev/null || true
  ' 2>"$sd/scanerr.log"
}

runsync() { # statedir [extraenv...] -> run sync_scan ${SYNCMODE:-watch} with the fixture cache; spy log + scan output on stdout afterwards
  local sd="$1"; shift
  rm -f "$sd/spy.log"
  env -i PATH=/usr/bin:/bin STATE_DIR="$sd" PRS_CACHE="$FIX" PRS_EXTRA="$sd/none.jsonl" MAP_FILE="$sd/map.json" \
      LOG_FILE="$sd/logs/l" PR_AUTHOR_FILTER=@me CONCURRENCY=4 MAX_FAILS=3 NOTIFY=0 MAIN_SYNC=1 "$@" bash -c '
    . "'"$T"'/funcs.sh" 2>/dev/null
    check_sync() { echo "sync $1" >>"$STATE_DIR/spy.log"; }
    fetch_base() { return 0; }
    base_sha() { echo deadbeef; }
    branch_head() { echo head$1; }
    pr_behind_base() { return 0; }   # everything behind — would sync unless excluded
    scan_sync_candidates() { echo "10 11"; }
    sync_scan "${SYNCMODE:-watch}"
    wait 2>/dev/null || true
    cat "$STATE_DIR/spy.log" 2>/dev/null || true
  ' 2>"$sd/syncerr.log"
}

echo "stack-watch: settings resolution"

# extraction covers resolve_enum already (display-settings.sh); here assert the watch defaults end-to-end
out="$(env -i PATH=/usr/bin:/bin HOME="$T" PR_AGENT_STATE_DIR="$T/cfgstate" PR_AGENT_UPDATE_CHECK=0 bash -c '
  mkdir -p "$PR_AGENT_STATE_DIR/repos/test__chain"
  sd="$PR_AGENT_STATE_DIR/repos/test__chain"
  echo test/chain >"$sd/repo"; echo alice >"$sd/me"; echo "10" >"$sd/targets"; echo main >"$sd/base"; echo /nonexistent >"$sd/repo_dir"
  ./pr-agent config 2>/dev/null | grep -i "stack_merge" || true')"
case "$out" in *off*) echo "  ok   STACK_MERGE defaults off" ;; *) echo "  FAIL STACK_MERGE default — got: $out"; fail=1 ;; esac
out2="$(env -i PATH=/usr/bin:/bin HOME="$T" PR_AGENT_STATE_DIR="$T/cfgstate" PR_AGENT_UPDATE_CHECK=0 PR_AGENT_STACK_MERGE=bogus bash -c './pr-agent config 2>/dev/null | grep -i "stack_merge\|notes" || true')"
case "$out2" in *off*) echo "  ok   invalid STACK_MERGE falls back to off" ;; *) echo "  FAIL invalid enum fallback — got: $out2"; fail=1 ;; esac

echo "stack-watch: lock owner metadata follows the holding shell"

SD0="$(mkh s0)"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD0" bash -c '
  . "'"$T"'/funcs.sh"
  run_lock_acquire x
  o="$(cat "$STATE_DIR/locks/x/owner" 2>/dev/null || true)"
  kill -0 "$o" 2>/dev/null && echo live
  run_lock_release x
')"
check "claimed lock owner stays live" "live" "$out"

echo "stack-watch: a failed owner claim fails closed without deleting the lock dir"

SD0B="$(mkh s0b)"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD0B" bash -c '
  . "'"$T"'/funcs.sh"
  sh() { return 1; }
  if run_lock_acquire x; then echo acquired; else echo failed; fi
')"
check "failed claim rejects acquisition" "failed" "$out"
check "failed claim leaves lock evidence intact" "1" "$([ -d "$SD0B/locks/x" ] && echo 1 || echo 0)"

echo "stack-watch: releases never remove a re-acquired foreign lock"

SD0A="$(mkh s0a)"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD0A" bash -c '
  . "'"$T"'/funcs.sh"
  run_lock_acquire x
  sleep 30 & lp=$!
  echo "$lp" >"$STATE_DIR/locks/x/owner"
  run_lock_release x
  kill "$lp" 2>/dev/null || true
  wait "$lp" 2>/dev/null || true
  [ -d "$STATE_DIR/locks/x" ] && echo preserved
')"
check "foreign-owned lock preserved on release" "preserved" "$out"

echo "stack-watch: inherited cleanup releases a parent-owned lock when child adoption fails"

SDI="$(mkh sinherit)"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SDI" bash -c '
  . "'"$T"'/funcs.sh"
  log() { :; }
  run_lock_acquire x || exit 1
  run_lock_acquire stack-10 || exit 1
  chmod 444 "$STATE_DIR/locks/x/owner" "$STATE_DIR/locks/stack-10/owner"   # child adoption cannot overwrite these, so the parent pid remains
  ( stack_fork_child 10 x ) 2>/dev/null &
  child=$!
  wait "$child" 2>/dev/null || true
  [ ! -d "$STATE_DIR/locks/x" ] && [ ! -d "$STATE_DIR/locks/stack-10" ] && echo released
')"
check "failed adoption still releases the handoff lock" "released" "$out"

echo "stack-watch: racing stale-lock breakers elect one holder"

SDR="$(mkh srace)"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SDR" bash -c '
  . "'"$T"'/funcs.sh"
  for round in 0 1 2 3 4; do
    mkdir "$STATE_DIR/locks/race$round"; echo 999999 >"$STATE_DIR/locks/race$round/owner"
    for racer in 0 1 2 3 4 5; do
      ( if run_lock_acquire "race$round"; then touch "$STATE_DIR/won.$round.$racer"; sleep 1; fi ) &
    done
    wait
  done
  ls "$STATE_DIR"/won.* 2>/dev/null | wc -l | tr -d " "
')"
check "one winner per racing stale lock" "5" "$out"

echo "stack-watch: an externally held recovery mutex blocks stale reclamation"

SDM="$(mkh smutex)"
mkdir -p "$SDM/locks/x"; echo 999999 >"$SDM/locks/x/owner"
(
  exec 9<>"$SDM/locks/.mutex"
  lockf -s -t 0 9 2>/dev/null || exit 1
  : >"$SDM/mutex.ready"
  sleep 30 9>&-
) & holdpid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$SDM/mutex.ready" ] && break; sleep 0.1; done
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SDM" bash -c '
  . "'"$T"'/funcs.sh"
  if run_lock_acquire x; then echo acquired; else echo blocked; fi
')"
kill "$holdpid" 2>/dev/null || true
wait "$holdpid" 2>/dev/null || true
check "contended stale recovery defers" "blocked" "$out"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SDM" bash -c '
  . "'"$T"'/funcs.sh"
  if run_lock_acquire x; then echo acquired; run_lock_release x; else echo blocked; fi
')"
check "released mutex permits stale recovery" "acquired" "$out"

echo "stack-watch: startup sweep preserves live locks and removes stale ones"

SDS="$(mkh ssweep)"
mkdir -p "$SDS/locks/live" "$SDS/locks/dead" "$SDS/locks/fresh" "$SDS/locks/.stale.dead.1" "$SDS/locks/.stale.live.1"
sleep 30 & livepid=$!
echo "$livepid" >"$SDS/locks/live/owner"
echo "$livepid" >"$SDS/locks/.stale.live.1/owner"
echo 999999 >"$SDS/locks/dead/owner"
echo 999999 >"$SDS/locks/.stale.dead.1/owner"
echo "pid 1 new" >"$SDS/running/10"
echo "$livepid 1 new" >"$SDS/running/11"
: >"$SDS/running/12"
echo partial >"$SDS/running/.tmp.fresh"
echo partial >"$SDS/running/.tmp.stale"
touch -t 202001010000 "$SDS/running/.tmp.stale"
sweep_rc=0
env -i PATH=/usr/bin:/bin STATE_DIR="$SDS" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  watch_sweep_orphans
' 2>/dev/null || sweep_rc=$?
kill "$livepid" 2>/dev/null || true
wait "$livepid" 2>/dev/null || true
check "startup sweep completes"             "0" "$sweep_rc"
check "live lock survives startup sweep"    "1" "$([ -d "$SDS/locks/live" ] && echo 1 || echo 0)"
check "dead-owner lock swept"               "0" "$([ -d "$SDS/locks/dead" ] && echo 1 || echo 0)"
check "fresh ownerless lock survives sweep" "1" "$([ -d "$SDS/locks/fresh" ] && echo 1 || echo 0)"
check "dead stale-break victim swept"       "0" "$([ -d "$SDS/locks/.stale.dead.1" ] && echo 1 || echo 0)"
check "live-owner stale-break victim swept" "0" "$([ -d "$SDS/locks/.stale.live.1" ] && echo 1 || echo 0)"
check "orphaned running marker swept"       "0" "$([ -f "$SDS/running/10" ] && echo 1 || echo 0)"
check "live running marker preserved"       "1" "$([ -f "$SDS/running/11" ] && echo 1 || echo 0)"
check "empty running marker swept"          "0" "$([ -f "$SDS/running/12" ] && echo 1 || echo 0)"
check "fresh marker temp preserved"         "1" "$([ -f "$SDS/running/.tmp.fresh" ] && echo 1 || echo 0)"
check "stale marker temp swept"             "0" "$([ -f "$SDS/running/.tmp.stale" ] && echo 1 || echo 0)"

echo "stack-watch: kill_agents survives an empty running marker"

SDK="$(mkh skillagents)"
: >"$SDK/running/13"
kill_rc=0
env -i PATH=/usr/bin:/bin STATE_DIR="$SDK" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  kill_agents >/dev/null
' 2>/dev/null || kill_rc=$?
check "kill_agents completes"               "0" "$kill_rc"
check "kill_agents removes empty marker"    "0" "$([ -f "$SDK/running/13" ] && echo 1 || echo 0)"

echo "stack-watch: auto-off scans nothing"

SD1="$(mkh s1)"
out="$(runscan "$SD1" STACK_MERGE=off)"
check "no fork when off"        "" "$out"
check "no stack lock when off"  "0" "$([ -d "$SD1/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-watch: ready chain executes under auto"

SD2="$(mkh s2)"
out="$(runscan "$SD2" STACK_MERGE=auto)"
case "$out" in *"fork bottom=10"*) echo "  ok   ready chain forked" ;; *) echo "  FAIL ready chain fork — got: $out"; echo "  scanerr: $(cat "$SD2/scanerr.log" 2>/dev/null | head -3)"; fail=1 ;; esac
check "member locks acquired synchronously" "1" "$([ -d "$SD2/locks/10" ] && [ -d "$SD2/locks/11" ] && echo 1 || echo 0)"
check "stack lock acquired"                 "1" "$([ -d "$SD2/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-watch: running marker defers the whole chain"

SD3="$(mkh s3)"
echo "pid 1 new" >"$SD3/running/11"
out="$(runscan "$SD3" STACK_MERGE=auto)"
check "no fork with live agent"  "" "$out"
check "no locks when deferred"   "0" "$([ -d "$SD3/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-watch: held member lock defers; partial acquisition rolls back"

SD4="$(mkh s4)"
mkdir -p "$SD4/locks/11"
out="$(runscan "$SD4" STACK_MERGE=auto)"
check "no fork with held lock"        "" "$out"
check "stack lock rolled back"        "0" "$([ -d "$SD4/locks/stack-10" ] && echo 1 || echo 0)"
check "no stray member lock grabbed"  "0" "$([ -d "$SD4/locks/10" ] && echo 1 || echo 0)"

echo "stack-watch: held executor lock blocks in-flight refork"

SD4D="$(mkh s4d)"
echo '{"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"}}}' >"$SD4D/map.json"
mkdir -p "$SD4D/locks/stack-10"   # live executor mid-merge-leg: member locks already released
out="$(runscan "$SD4D" STACK_MERGE=auto)"
check "in-flight chain not reforked"      "" "$out"
check "member locks not grabbed on refork" "0" "$([ -d "$SD4D/locks/10" ] && echo 1 || echo 0)"
check "foreign executor lock left intact"  "1" "$([ -d "$SD4D/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-watch: dead-owner stale locks are broken"

SD4H="$(mkh s4h)"
echo '{"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"}}}' >"$SD4H/map.json"
mkdir -p "$SD4H/locks/stack-10" "$SD4H/locks/10" "$SD4H/locks/11"
for l in stack-10 10 11; do echo 999999 >"$SD4H/locks/$l/owner"; done
out="$(runscan "$SD4H" STACK_MERGE=auto)"
case "$out" in *"fork bottom=10"*) echo "  ok   stale locks broken" ;; *) echo "  FAIL stale locks broken — got: $out"; fail=1 ;; esac

echo "stack-watch: a live owner is never broken"

SD4I="$(mkh s4i)"
echo '{"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"}}}' >"$SD4I/map.json"
mkdir -p "$SD4I/locks/stack-10"
sleep 30 & livepid=$!
echo "$livepid" >"$SD4I/locks/stack-10/owner"
out="$(runscan "$SD4I" STACK_MERGE=auto)"
kill "$livepid" 2>/dev/null || true
check "live executor lock not broken" "" "$out"
check "live executor lock preserved" "1" "$([ -d "$SD4I/locks/stack-10" ] && echo 1 || echo 0)"

echo "stack-watch: forked child releases pre-acquired locks at exit"

SD4B="$(mkh s4b)"
mkdir -p "$SD4B/locks/10" "$SD4B/locks/11" "$SD4B/locks/stack-10"
env -i PATH=/usr/bin:/bin STATE_DIR="$SD4B" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  stack_merge_run() { return 0; }   # no-restack transition: everything stays owned by the exit trap
  stack_fork_child 10 10 11
'
check "no-restack child releases every lock" "0" "$(ls "$SD4B/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-watch: post-restack merge leg retains only the chain lock"

SD4C="$(mkh s4c)"
mkdir -p "$SD4C/locks/10" "$SD4C/locks/11" "$SD4C/locks/stack-10"
env -i PATH=/usr/bin:/bin STATE_DIR="$SD4C" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  stack_merge_run() {
    restack_release_locks   # what restack_run does once the rewrite leg finishes
    [ -d "$STATE_DIR/locks/stack-10" ] && echo 1 >"$STATE_DIR/mid_stack"
    [ ! -d "$STATE_DIR/locks/10" ] && [ ! -d "$STATE_DIR/locks/11" ] && echo 1 >"$STATE_DIR/mid_members"
    return 0
  }
  stack_fork_child 10 10 11
'
check "member locks release before merge leg" "1" "$(cat "$SD4C/mid_members" 2>/dev/null || echo 0)"
check "chain lock survives into merge leg"    "1" "$(cat "$SD4C/mid_stack" 2>/dev/null || echo 0)"
check "chain lock releases at child exit"     "0" "$(ls "$SD4C/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-watch: prelocked membership drift keeps the parent's lock record"

SD4E="$(mkh s4e)"
mkdir -p "$SD4E/locks/10" "$SD4E/locks/11" "$SD4E/locks/stack-10"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD4E" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  chain_members() { echo "10 12"; }   # cache drifted after the parent locked 10 11
  restack_run_locked() { echo ran >"$STATE_DIR/rewrite-ran"; return 0; }
  stack_merge_run() { restack_run "$1"; }
  stack_fork_child 10 10 11
' 2>&1)"
check_in "membership drift defers the rewrite" "$out" "membership changed while locked"
check "drifted rewrite never ran"          "0" "$([ -f "$SD4E/rewrite-ran" ] && echo 1 || echo 0)"
check "departed parent-held lock released" "0" "$([ -d "$SD4E/locks/11" ] && echo 1 || echo 0)"
check "no lock leaked after drift"         "0" "$(ls "$SD4E/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-watch: prelocked child accepts an unchanged member list"

SD4F="$(mkh s4f)"
mkdir -p "$SD4F/locks/10" "$SD4F/locks/11" "$SD4F/locks/stack-10"
env -i PATH=/usr/bin:/bin STATE_DIR="$SD4F" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  chain_members() { echo "10 11"; }
  restack_run_locked() { echo ran >"$STATE_DIR/rewrite-ran"; return 0; }
  stack_merge_run() { restack_run "$1"; }
  stack_fork_child 10 10 11
'
check "unchanged prelocked rewrite ran" "1" "$([ -f "$SD4F/rewrite-ran" ] && echo 1 || echo 0)"
check "prelocked child released every lock" "0" "$(ls "$SD4F/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-watch: drifted-in foreign member lock is never released"

SD4G="$(mkh s4g)"
mkdir -p "$SD4G/locks/10" "$SD4G/locks/11" "$SD4G/locks/12" "$SD4G/locks/stack-10"
out="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD4G" bash -c '
  set -euo pipefail
  . "'"$T"'/funcs.sh"
  chain_members() { echo "10 12"; }   # 12 drifted in while its own executor holds locks/12
  restack_run_locked() { echo ran >"$STATE_DIR/rewrite-ran"; return 0; }
  stack_merge_run() { restack_run "$1"; }
  stack_fork_child 10 10 11
' 2>&1)"
check_in "foreign drifted member defers" "$out" "PR #12 is busy"
check "foreign-drift rewrite never ran"   "0" "$([ -f "$SD4G/rewrite-ran" ] && echo 1 || echo 0)"
check "foreign drifted lock preserved"    "1" "$([ -d "$SD4G/locks/12" ] && echo 1 || echo 0)"
check "only the foreign lock remains"     "1" "$(ls "$SD4G/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-watch: blocked key skips automation"

SD5="$(mkh s5)"
python3 - <<PY
import json, subprocess
# compute the chain key the same way the resolver would — simpler: seed any key and the matching block
d = {"prs":{"10":{"stack_blocked_key":"k","stack_key":"k"}}}
json.dump(d, open("$SD5/map.json","w"))
PY
# the key won't match unless it is the real chain key — compute it through the extraction
key="$(env -i PATH=/usr/bin:/bin STATE_DIR="$SD5" PRS_CACHE="$FIX" MAP_FILE="$SD5/map.json" PR_AUTHOR_FILTER=@me bash -c '. "'"$T"'/funcs.sh" 2>/dev/null; stack_key 10' 2>/dev/null || echo k)"
python3 - <<PY
import json
d = {"prs":{"10":{"stack_blocked_key":"$key","stack_key":"$key"}}}
json.dump(d, open("$SD5/map.json","w"))
PY
out="$(runscan "$SD5" STACK_MERGE=auto)"
check "blocked chain not forked"  "" "$out"

echo "stack-watch: merge-blocked chains stay manual"

SD8B="$(mkh s8b)"
echo '{"prs":{"10":{"stack_phase":"merge_blocked","stack_members":"10 11"}}}' >"$SD8B/map.json"
out="$(runscan "$SD8B" STACK_MERGE=auto)"
check "merge-blocked chain not forked" "" "$out"

echo "stack-watch: merge-refused chains stay manual"

SD8D="$(mkh s8d)"
echo '{"prs":{"10":{"stack_phase":"merge_refused","stack_members":"10 11"}}}' >"$SD8D/map.json"
out="$(runscan "$SD8D" STACK_MERGE=auto)"
check "merge-refused chain not forked" "" "$out"

echo "stack-watch: merge-blocked strays stay manual under a shifted bottom"

FIXB="$T/fix-blocked.jsonl"
cat >"$FIXB" <<'EOF'
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"h11","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":12,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"h12","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
SD8C="$(mkh s8c)"
echo "11 12" >"$SD8C/targets"
echo '{"prs":{"10":{"stack_phase":"merge_blocked","stack_members":"10 11 12","stack_strays":"11 12"}}}' >"$SD8C/map.json"
out="$(runscan "$SD8C" STACK_MERGE=auto PRS_CACHE="$FIXB")"
check "shifted merge-blocked strays not forked" "" "$out"

echo "stack-watch: out-of-scope member keeps the chain parked"

SD6="$(mkh s6)"
echo "10" >"$SD6/targets"
out="$(runscan "$SD6" STACK_MERGE=auto)"
check "out-of-scope chain not forked" "" "$out"

echo "stack-watch: paused member keeps the chain parked"

SD7="$(mkh s7)"
echo '{"prs":{"11":{"paused":"1"}}}' >"$SD7/map.json"
out="$(runscan "$SD7" STACK_MERGE=auto)"
check "paused chain not forked" "" "$out"

echo "stack-watch: sync_scan skips in-flight chain members"

SD8="$(mkh s8)"
python3 - <<PY
import json
d = {"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"}}}
json.dump(d, open("$SD8/map.json","w"))
PY
out="$(runsync "$SD8" STACK_MERGE=auto)"
check "in-flight members not synced" "" "$out"

echo "stack-watch: sync_scan skips parked chain members under auto"

SD11="$(mkh s11)"
python3 - <<PY
import json
d = {"prs":{"10":{"stack_phase":"merge_refused","stack_members":"10 11"}}}
json.dump(d, open("$SD11/map.json","w"))
PY
out="$(runsync "$SD11" STACK_MERGE=auto)"
check "merge-refused members not synced" "" "$out"

SD12="$(mkh s12)"
python3 - <<PY
import json
d = {"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"},"11":{"sync_pending":"1"}}}
json.dump(d, open("$SD12/map.json","w"))
PY
out="$(runsync "$SD12" STACK_MERGE=auto)"
check "chain-owned stale pending cleared" "" "$(python3 -c "import json;print(json.load(open('$SD12/map.json'))['prs']['11'].get('sync_pending',''))")"
check "chain-owned stale pending member not synced" "" "$out"

echo "stack-watch: sync exclusion protects in-flight chains even when automation is off"

# a manual 'stack --apply' under the default off mode runs its merge legs without holding member
# locks — the unconditional frozen-member scan is the only thing keeping main-sync out of the
# live cascade (e.g. a watcher with MAIN_SYNC=1 running alongside the manual apply)
SD10="$(mkh s10)"
python3 - <<PY
import json
d = {"prs":{"10":{"stack_phase":"merging","stack_members":"10 11"}}}
json.dump(d, open("$SD10/map.json","w"))
PY
out="$(runsync "$SD10" STACK_MERGE=off)"
check "in-flight members not synced when off" "" "$out"

echo "stack-watch: chain-owned skips are visible in report mode"

out="$(runsync "$SD10" STACK_MERGE=off SYNCMODE=report)"
case "$out" in *"skipped chain member(s) 10 11"*) echo "  ok   skip note names the members" ;; *) echo "  FAIL skip note — got: $out"; fail=1 ;; esac
case "$out" in *"pr-agent reset"*) echo "  ok   skip note mentions the release path" ;; *) echo "  FAIL skip note release path — got: $out"; fail=1 ;; esac

echo "stack-watch: members without an active chain still sync"

SD9="$(mkh s9)"
out="$(runsync "$SD9" STACK_MERGE=auto)"
check "members sync when not in-flight" "2" "$(printf '%s\n' "$out" | grep -c '^sync' || true)"

echo
if [ "$fail" -eq 0 ]; then echo "stack-watch: PASS"; else echo "stack-watch: FAILURES"; exit 1; fi
