#!/usr/bin/env bash
# Fixtures for the restack engine (#60). Scratch repos + local bare remotes only —
# the engine's git operations run against real repos, while gh is stubbed for the
# full `pr-agent stack --apply` end-to-end runs. Covers the rebase cascade, merge
# fallback, atomic lease push, worktree repair safety, idempotency, and backoff.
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

T="$(mktemp -d /tmp/pr-agent-stack-restack.XXXXXX)"
trap 'rm -rf "$T"' EXIT
us=$'\x1f'
export HOME="$T/home"   # isolate git identity experiments from the real global config
mkdir -p "$HOME"
git config --global user.email harness@example.com
git config --global user.name harness

# --- shared helpers ------------------------------------------------------------------

mkrepo() { # dir -> build origin bare + working repo with main<-feat/a<-feat/b linear chain; pushes all
  local d="$1"
  git init -q --bare "$d/remote.git"
  git init -q "$d/repo"
  git -C "$d/repo" config user.email t@t; git -C "$d/repo" config user.name t
  git -C "$d/repo" commit -qm init --allow-empty
  git -C "$d/repo" checkout -qb main
  echo a >"$d/repo/a"; git -C "$d/repo" add a; git -C "$d/repo" commit -qm a1
  git -C "$d/repo" checkout -qb feat/a; echo fa >"$d/repo/fa"; git -C "$d/repo" add fa; git -C "$d/repo" commit -qm fa1
  git -C "$d/repo" checkout -qb feat/b; echo fb >"$d/repo/fb"; git -C "$d/repo" add fb; git -C "$d/repo" commit -qm fb1
  git -C "$d/repo" remote add origin "$d/remote.git"
  git -C "$d/repo" push -q origin main feat/a feat/b
}

mkstate() { # dir repodir targets -> state dir scaffolding for test/chain
  mkdir -p "$1/repos/test__chain"
  local sd="$1/repos/test__chain"
  echo "test/chain" >"$sd/repo"
  echo alice >"$sd/me"
  echo "$3" >"$sd/targets"
  echo main >"$sd/base"
  echo "$2" >"$sd/repo_dir"
  mkdir -p "$sd/locks" "$sd/running" "$sd/seen" "$sd/feedback" "$sd/logs"
}

mkgh() { # dir -> stubbed gh answering pr list from GH_STUB_LIST, recording comments
  mkdir -p "$1"
  cat >"$1/gh" <<STUB
#!/usr/bin/env bash
case "\$1/\$2" in
  pr/list) printf '%s\n' "\${GH_STUB_LIST:-}" ;;
  pr/comment) echo "comment" >>"$T/comments.log" ;;
  pr/view) echo '{"number":10,"state":"OPEN"}' ;;
  api/*|api) printf 'false\tfalse\n' ;;   # merge execution is outside this fixture's scope; stop at the capability gate
esac
exit 0
STUB
  chmod +x "$1/gh"
}

fix2() { # repodir file -> 2-member chain fixture rows with live origin shas
  cat >"$2" <<EOF
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$1" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$1" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
}

run_apply() { # statedir ghdir fixfile [extra-env...] -> full pr-agent stack --apply run
  env PR_AGENT_STATE_DIR="$1" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$3")" PATH="$2:$PATH" ${4:-} ./pr-agent stack --apply 2>&1
}

contained() { # repo a b -> yes/no: is a an ancestor of b
  git -C "$1" merge-base --is-ancestor "$2" "$3" 2>/dev/null && echo yes || echo no
}

echo "stack-restack: happy-path rebase with a checked-out member worktree"

D="$T/happy"; mkrepo "$D"
# move main forward so the chain is stale
git -C "$D/repo" checkout -q main; echo z >"$D/repo/z"; git -C "$D/repo" add z; git -C "$D/repo" commit -qm z1
git -C "$D/repo" push -q origin main
# member branch feat/b checked out in a per-PR worktree (must not block the rewrite — fact 10)
git -C "$D/repo" worktree add -q "$D/wt11" feat/b 2>/dev/null
S="$T/hstate"; mkstate "$S" "$(cd "$D/repo" && pwd -P)" "10 11"
G="$T/hgh"; mkgh "$G"
FIX="$T/hfix.jsonl"; fix2 "$D/repo" "$FIX"
orig_a="$(git -C "$D/repo" rev-parse origin/feat/a)"
out="$(run_apply "$S" "$G" "$FIX" || true)"
check_in "apply reports ready chain"       "$out" "chain #10 (2 members) — ready"
check_in "apply reports replay"            "$out" "replayed 1 commits"
check_in "apply reports atomic push"       "$out" "atomically (force-with-lease)"
check_in "apply completes"                 "$out" "restack complete"
check "bottom now on destination tip"  "yes" "$(contained "$D/repo" origin/main origin/feat/a)"
check "middle containment restored"    "yes" "$(contained "$D/repo" origin/feat/a origin/feat/b)"
check "linear history (no merge commits)" "0" "$(git -C "$D/repo" log origin/feat/b --merges --format='%H' | wc -l | tr -d ' ')"
check "patch content preserved (fa1 present)" "fa1" "$(git -C "$D/repo" log origin/main..origin/feat/a --format='%s' | head -1)"
check "rewrite actually happened"      "0"   "$([ "$orig_a" = "$(git -C "$D/repo" rev-parse origin/feat/a)" ] && echo 1 || echo 0)"
check "scratch worktree removed"       "0"   "$(ls -d "$D"/*restack* 2>/dev/null | wc -l | tr -d ' ')"
check "member worktree repaired to rewritten ref" "$(git -C "$D/repo" rev-parse origin/feat/b)" "$(git -C "$D/wt11" rev-parse HEAD 2>/dev/null || echo missing)"
check_in "repair reported"             "$out" "repaired worktree"
check "member locks released"          "0"   "$(ls "$S/repos/test__chain/locks" 2>/dev/null | wc -l | tr -d ' ')"
check "scratch worktree not registered" "0"  "$(git -C "$D/repo" worktree list | grep -c -- "-restack-" || true)"

echo "stack-restack: idempotent rerun rewrites nothing"

fix2 "$D/repo" "$FIX"
before_b="$(git -C "$D/repo" rev-parse origin/feat/b)"
out="$(run_apply "$S" "$G" "$FIX" || true)"
check_in "second run is a no-op" "$out" "already current — nothing to rewrite"
check "no rewrite on rerun" "$before_b" "$(git -C "$D/repo" rev-parse origin/feat/b)"

echo "stack-restack: the restacked key is stamped over post-rewrite heads"

# a static fixture can't observe the recompute — the gh shim here serves rows computed live from
# the remote refs, so the post-push refresh inside restack_run_locked sees the rewritten heads
# exactly as real GitHub would. The stamped key must match sha256 over the post-rewrite state;
# the pre-rewrite key (what the old stamping recorded) must not.
DK="$T/keydyn"; mkrepo "$DK"
git -C "$DK/repo" checkout -q main; echo zk >"$DK/repo/zk"; git -C "$DK/repo" add zk; git -C "$DK/repo" commit -qm zk1
git -C "$DK/repo" push -q origin main
SK="$T/keystate"; mkstate "$SK" "$(cd "$DK/repo" && pwd -P)" "10 11"
GK="$T/keygh"; mkdir -p "$GK"
cat >"$GK/gh" <<STUB
#!/usr/bin/env bash
case "\$1/\$2" in
  pr/list)
    ha="\$(git -C "$DK/repo" rev-parse origin/feat/a 2>/dev/null)"
    hb="\$(git -C "$DK/repo" rev-parse origin/feat/b 2>/dev/null)"
    printf '{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"%s","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}\n' "\$ha"
    printf '{"number":11,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"%s","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}\n' "\$hb"
    ;;
  pr/comment) echo "comment" >>"$T/comments.log" ;;
  pr/view) echo OPEN ;;
  api/*|api) printf 'false\tfalse\n' ;;
esac
exit 0
STUB
chmod +x "$GK/gh"
pre_a="$(git -C "$DK/repo" rev-parse origin/feat/a)"
pre_b="$(git -C "$DK/repo" rev-parse origin/feat/b)"
FIXK="$T/keyfix.jsonl"; fix2 "$DK/repo" "$FIXK"
out="$(run_apply "$SK" "$GK" "$FIXK" || true)"
check_in "rewrite happened for the key test" "$out" "restack complete"
main_sha="$(git -C "$DK/repo" rev-parse origin/main)"
post_a="$(git -C "$DK/repo" rev-parse origin/feat/a)"
post_b="$(git -C "$DK/repo" rev-parse origin/feat/b)"
stamp="$(python3 -c "import json;print(json.load(open('$SK/repos/test__chain/map.json'))['prs']['10'].get('stack_restacked_key',''))")"
postkey="$(printf '10:%s\n11:%s\nbase:%s\n' "$post_a" "$post_b" "$main_sha" | shasum -a 256 | awk '{print $1}')"
prekey="$(printf '10:%s\n11:%s\nbase:%s\n' "$pre_a" "$pre_b" "$main_sha" | shasum -a 256 | awk '{print $1}')"
check "restacked key matches the post-rewrite state" "$postkey" "$stamp"
if [ "$prekey" != "$postkey" ] && [ "$stamp" != "$prekey" ]; then echo "  ok   pre-rewrite key not stamped"
else echo "  FAIL pre-rewrite key stamped (pre=$prekey post=$postkey got=$stamp)"; fail=1; fi

echo "stack-restack: drifted chain replays the tip onto the new middle"

D2="$T/drift"
git init -q --bare "$D2/remote.git"
git init -q "$D2/repo"
git -C "$D2/repo" config user.email t@t; git -C "$D2/repo" config user.name t
git -C "$D2/repo" commit -qm init --allow-empty
git -C "$D2/repo" checkout -qb main
echo a >"$D2/repo/a"; git -C "$D2/repo" add a; git -C "$D2/repo" commit -qm a1
git -C "$D2/repo" checkout -qb feat/a; echo fa >"$D2/repo/fa"; git -C "$D2/repo" add fa; git -C "$D2/repo" commit -qm fa1
git -C "$D2/repo" checkout -qb feat/b; echo fb >"$D2/repo/fb"; git -C "$D2/repo" add fb; git -C "$D2/repo" commit -qm fb1
git -C "$D2/repo" checkout -qb feat/c; echo fc >"$D2/repo/fc"; git -C "$D2/repo" add fc; git -C "$D2/repo" commit -qm fc1
git -C "$D2/repo" remote add origin "$D2/remote.git"
git -C "$D2/repo" push -q origin main feat/a feat/b feat/c
# middle gains a commit after the tip branched — the tip no longer contains the middle tip
git -C "$D2/repo" checkout -q feat/b; echo fb2 >>"$D2/repo/fb"; git -C "$D2/repo" commit -qam fb2
git -C "$D2/repo" push -qf origin feat/b
S2="$T/dstate"; mkstate "$S2" "$(cd "$D2/repo" && pwd -P)" "10 11 12"
G2="$T/dgh"; mkgh "$G2"
FIX2="$T/dfix.jsonl"
cat >"$FIX2" <<EOF
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$D2/repo" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$D2/repo" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":12,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$D2/repo" rev-parse "origin/feat/c")","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
check "drift: containment broken before restack" "no" "$(contained "$D2/repo" origin/feat/b origin/feat/c)"
out="$(run_apply "$S2" "$G2" "$FIX2" || true)"
check "drift: bottom containment after restack" "yes" "$(contained "$D2/repo" origin/feat/a origin/feat/b)"
check "drift: tip containment restored"         "yes" "$(contained "$D2/repo" origin/feat/b origin/feat/c)"
check "drift: fb2 not duplicated in middle"     "1"   "$(git -C "$D2/repo" log origin/feat/b --format='%s' | grep -c '^fb2$')"
check "drift: fc1 not duplicated in tip"        "1"   "$(git -C "$D2/repo" log origin/feat/c --format='%s' | grep -c '^fc1$')"
check "drift: linear history"                   "0"   "$(git -C "$D2/repo" log origin/feat/c --merges --format='%H' | wc -l | tr -d ' ')"

echo "stack-restack: main-sync merge commit preserved by the containment guard"

D3="$T/msync"; mkrepo "$D3"
# bottom already contains D0 through a merge commit — must skip rather than flatten
git -C "$D3/repo" checkout -q main; echo z >"$D3/repo/z"; git -C "$D3/repo" add z; git -C "$D3/repo" commit -qm z1
git -C "$D3/repo" push -q origin main
git -C "$D3/repo" checkout -q feat/a
git -C "$D3/repo" merge -q --no-ff --no-edit origin/main >/dev/null 2>&1
git -C "$D3/repo" push -qf origin feat/a
# feat/b no longer contains the new feat/a tip — containment broken at #11 only
pre_a="$(git -C "$D3/repo" rev-parse origin/feat/a)"
S3="$T/mstate"; mkstate "$S3" "$(cd "$D3/repo" && pwd -P)" "10 11"
G3="$T/mgh"; mkgh "$G3"
FIX3="$T/mfix.jsonl"; fix2 "$D3/repo" "$FIX3"
out="$(run_apply "$S3" "$G3" "$FIX3" || true)"
check "bottom carrying main-sync merge is skipped, not flattened" "$pre_a" "$(git -C "$D3/repo" rev-parse origin/feat/a)"
check_in "bottom reported already contained" "$out" "already contained"
check "merge commit survives on feat/a" "1" "$(git -C "$D3/repo" log origin/feat/a --merges --format='%H' | wc -l | tr -d ' ')"
check "tip containment restored" "yes" "$(contained "$D3/repo" origin/feat/a origin/feat/b)"

echo "stack-restack: replay-needed merge-carrying member is preserved, not flattened"

D12="$T/preserve"; mkrepo "$D12"
# main moves ahead; the middle member syncs it with a merge commit before the tip branches.
git -C "$D12/repo" checkout -q main; echo z >"$D12/repo/z"; git -C "$D12/repo" add z; git -C "$D12/repo" commit -qm z1
git -C "$D12/repo" push -q origin main
git -C "$D12/repo" checkout -q feat/b
git -C "$D12/repo" merge -q --no-ff --no-edit main >/dev/null 2>&1
git -C "$D12/repo" push -qf origin feat/b
git -C "$D12/repo" checkout -qb feat/c; echo fc >"$D12/repo/fc"; git -C "$D12/repo" add fc; git -C "$D12/repo" commit -qm fc1
git -C "$D12/repo" push -q origin feat/c
pre_mid_merge="$(git -C "$D12/repo" rev-parse origin/feat/b)"
S12m="$T/pmstate"; mkstate "$S12m" "$(cd "$D12/repo" && pwd -P)" "10 11 12"
G12m="$T/pmgh"; mkgh "$G12m"
FIX12m="$T/pmfix.jsonl"
cat >"$FIX12m" <<EOF
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$D12/repo" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$D12/repo" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":12,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$D12/repo" rev-parse "origin/feat/c")","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF
check "pre-restack replay range contains a merge" "1" "$(git -C "$D12/repo" rev-list --merges --count origin/feat/a..origin/feat/b)"
out="$(run_apply "$S12m" "$G12m" "$FIX12m" || true)"
check_in "merge-preserving route reported" "$out" "merged to preserve merge commits"
check_in "mixed push annotation reported" "$out" "merge-carrying members preserved via merge"
check "original mid merge remains in mid" "yes" "$(contained "$D12/repo" "$pre_mid_merge" origin/feat/b)"
check "mid carries original plus routing merge" "2" "$(git -C "$D12/repo" log origin/feat/b --merges --format='%H' | wc -l | tr -d ' ')"
check "mid containment restored" "yes" "$(contained "$D12/repo" origin/feat/a origin/feat/b)"
check "tip containment restored over preserved mid" "yes" "$(contained "$D12/repo" origin/feat/b origin/feat/c)"
check "tip still carries the original mid merge" "yes" "$(contained "$D12/repo" "$pre_mid_merge" origin/feat/c)"

echo "stack-restack: rebase conflict falls back to merge cascade"

# revert construction: x exists in a1; feat/a edits then reverts x (net zero), so merging main is
# clean — but rebasing replays the intermediate edit onto main's own x edit and conflicts.
D4="$T/fallback"
git init -q --bare "$D4/remote.git"
git init -q "$D4/repo"
git -C "$D4/repo" config user.email t@t; git -C "$D4/repo" config user.name t
git -C "$D4/repo" commit -qm init --allow-empty
git -C "$D4/repo" checkout -qb main
echo base >"$D4/repo/x"; git -C "$D4/repo" add x; git -C "$D4/repo" commit -qm a1
git -C "$D4/repo" checkout -qb feat/a
echo fa >"$D4/repo/fa"; git -C "$D4/repo" add fa; git -C "$D4/repo" commit -qm fa1
echo wip >"$D4/repo/x"; git -C "$D4/repo" add x; git -C "$D4/repo" commit -qm xwip
echo base >"$D4/repo/x"; git -C "$D4/repo" add x; git -C "$D4/repo" commit -qm xrevert
git -C "$D4/repo" checkout -qb feat/b
echo fb >"$D4/repo/fb"; git -C "$D4/repo" add fb; git -C "$D4/repo" commit -qm fb1
git -C "$D4/repo" remote add origin "$D4/remote.git"
git -C "$D4/repo" push -q origin main feat/a feat/b
git -C "$D4/repo" checkout -q main; echo mainedit >"$D4/repo/x"; git -C "$D4/repo" add x; git -C "$D4/repo" commit -qm z1
git -C "$D4/repo" push -q origin main

S4="$T/fstate"; mkstate "$S4" "$(cd "$D4/repo" && pwd -P)" "10 11"
G4="$T/fgh"; mkgh "$G4"
FIX4="$T/ffix.jsonl"; fix2 "$D4/repo" "$FIX4"
out="$(run_apply "$S4" "$G4" "$FIX4" || true)"
check_in "rebase leg conflict detected"      "$out" "rebase leg conflicted — restarting the cascade in merge mode"
check_in "merge fallback completes"          "$out" "restack complete"
check_in "merge fallback announced"          "$out" "merge-cascade fallback — history will contain merge commits"
check "merge commits produced"               "1" "$([ "$(git -C "$D4/repo" log origin/feat/b --merges --format='%H' | wc -l | tr -d ' ')" -ge 1 ] && echo 1 || echo 0)"
check "fallback containment bottom"          "yes" "$(contained "$D4/repo" origin/main origin/feat/a)"
check "fallback containment tip"             "yes" "$(contained "$D4/repo" origin/feat/a origin/feat/b)"
check "rebase_failed_key recorded"           "restacked" "$(python3 -c "import json;print(json.load(open('$S4/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "rebase_failed_key value is the key"   "1" "$(python3 -c "
import json
d=json.load(open('$S4/repos/test__chain/map.json'))['prs']['10']
print(1 if d.get('stack_rebase_failed_key') == d.get('stack_key') and d.get('stack_key') else 0)")"

echo "stack-restack: true content conflict halts with blocked key + deduplicated comment"

# add/add construction: x never existed in a1, both sides add it differently — conflicts in BOTH legs
D5="$T/halt"
git init -q --bare "$D5/remote.git"
git init -q "$D5/repo"
git -C "$D5/repo" config user.email t@t; git -C "$D5/repo" config user.name t
git -C "$D5/repo" commit -qm init --allow-empty
git -C "$D5/repo" checkout -qb main
echo a >"$D5/repo/a"; git -C "$D5/repo" add a; git -C "$D5/repo" commit -qm a1
git -C "$D5/repo" checkout -qb feat/a
echo featedit >"$D5/repo/x"; git -C "$D5/repo" add x; git -C "$D5/repo" commit -qm fa1
git -C "$D5/repo" checkout -qb feat/b
echo fb >"$D5/repo/fb"; git -C "$D5/repo" add fb; git -C "$D5/repo" commit -qm fb1
git -C "$D5/repo" remote add origin "$D5/remote.git"
git -C "$D5/repo" push -q origin main feat/a feat/b
git -C "$D5/repo" checkout -q main; echo mainedit >"$D5/repo/x"; git -C "$D5/repo" add x; git -C "$D5/repo" commit -qm z1
git -C "$D5/repo" push -q origin main

S5="$T/haltstate"; mkstate "$S5" "$(cd "$D5/repo" && pwd -P)" "10 11"
G5="$T/haltgh"; mkgh "$G5"
FIX5="$T/haltfix.jsonl"; fix2 "$D5/repo" "$FIX5"
rm -f "$T/comments.log"
pre_a="$(git -C "$D5/repo" rev-parse origin/feat/a)"
out="$(run_apply "$S5" "$G5" "$FIX5" || true)"
check_in "rebase leg conflict detected (halt)" "$out" "rebase leg conflicted"
check_in "true conflict halts in merge mode"   "$out" "restack halted: merge conflict"
check "remote untouched by halted cascade"     "$pre_a" "$(git -C "$D5/repo" rev-parse origin/feat/a)"
check "no merge commits leaked"                "0" "$(git -C "$D5/repo" log origin/feat/b --merges --format='%H' | wc -l | tr -d ' ')"
check "blocked phase recorded"                 "blocked" "$(python3 -c "import json;print(json.load(open('$S5/repos/test__chain/map.json'))['prs']['10'].get('stack_phase',''))")"
check "halt comment posted once"               "1" "$(grep -c comment "$T/comments.log" 2>/dev/null || echo 0)"
check "scratch cleaned after halt"             "0" "$(ls -d "$D5"/*restack* 2>/dev/null | wc -l | tr -d ' ')"
out="$(run_apply "$S5" "$G5" "$FIX5" || true)"
check "halt comment deduplicated on rerun"     "1" "$(grep -c comment "$T/comments.log" 2>/dev/null || echo 0)"
check "same key goes straight to merge mode"   "1" "$(printf '%s' "$out" | grep -c 'using merge mode')"

echo "stack-restack: conflict vs hard error — missing git identity is a hard error"

D6="$T/noident"; mkrepo "$D6"
git -C "$D6/repo" checkout -q main; echo z >"$D6/repo/z"; git -C "$D6/repo" add z; git -C "$D6/repo" commit -qm z1
git -C "$D6/repo" push -q origin main
# useConfigOnly disables auto-detection; strip all configured identity — commit creation impossible
git -C "$D6/repo" config user.useConfigOnly true
git -C "$D6/repo" config --unset user.email || true
git -C "$D6/repo" config --unset user.name || true
S6="$T/nstate"; mkstate "$S6" "$(cd "$D6/repo" && pwd -P)" "10 11"
G6="$T/ngh"; mkgh "$G6"
FIX6="$T/nfix.jsonl"; fix2 "$D6/repo" "$FIX6"
mkdir -p "$T/nohome"
out="$(env PR_AGENT_STATE_DIR="$S6" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$FIX6")" PATH="$G6:$PATH" HOME="$T/nohome" GIT_CONFIG_NOSYSTEM=1 ./pr-agent stack --apply 2>&1 || true)"
check_in "identity failure is a hard error" "$out" "restack failed: no committer identity"
check "no merge fallback on hard error"  "0" "$(printf '%s' "$out" | grep -c 'restarting the cascade in merge mode')"
check "failure counted for the key"      "1" "$(python3 -c "import json;print(json.load(open('$S6/repos/test__chain/map.json'))['prs']['10'].get('stack_fails','0'))" 2>/dev/null || echo 0)"
check "remote untouched on hard error"   "no" "$(contained "$D6/repo" origin/main origin/feat/a)"

echo "stack-restack: backoff blocks after MAX_FAILS and reset clears the keys"

# same broken setup: run twice more — the third failure blocks the key
out2="$(env PR_AGENT_STATE_DIR="$S6" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$FIX6")" PATH="$G6:$PATH" HOME="$T/nohome" GIT_CONFIG_NOSYSTEM=1 ./pr-agent stack --apply 2>&1 || true)"
out3="$(env PR_AGENT_STATE_DIR="$S6" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$FIX6")" PATH="$G6:$PATH" HOME="$T/nohome" GIT_CONFIG_NOSYSTEM=1 ./pr-agent stack --apply 2>&1 || true)"
check_in "blocked after MAX_FAILS failures" "$out3" "restack blocked after"
check "blocked key recorded" "1" "$(python3 -c "
import json
d=json.load(open('$S6/repos/test__chain/map.json'))['prs']['10']
print(1 if d.get('stack_blocked_key') and d['stack_blocked_key']==d.get('stack_key') else 0)")"
# reset clears the stack keys (dispatch-level; gh stub answers pr view)
python3 - <<PY
import json
p="$S6/repos/test__chain/map.json"
d=json.load(open(p))
e=d["prs"]["10"]
for k in ("stack_key", "stack_restacked_key", "stack_fail_key", "stack_fails",
          "stack_blocked_key", "stack_commented_key", "stack_rebase_failed_key",
          "stack_merge_fail_key", "stack_merge_fails", "stack_merge_commented_key",
          "stack_members", "stack_tip_pr", "stack_tip_sha", "stack_orig_tip_base",
          "stack_merge_style_used", "stack_verify_started_at", "stack_merged_at",
          "stack_strays", "stack_repair_blocked", "stack_phase"):
    e[k]="x"
json.dump(d, open(p, "w"))
PY
env PR_AGENT_STATE_DIR="$S6" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    GH_STUB_LIST="$(cat "$FIX6")" PATH="$G6:$PATH" ./pr-agent reset 10 >/dev/null 2>&1 || true
check "reset clears all stack keys" "0" "$(python3 -c "
import json
d=json.load(open('$S6/repos/test__chain/map.json'))['prs']['10']
print(1 if any(k.startswith('stack_') for k in d) else 0)")"

echo "stack-restack: atomic lease — a moved remote branch rejects the whole batch"

# modules: source the engine + its deps from src/ for direct unit tests. funcs.sh
# is a src_load shim (tests/lib.sh); the probe helper below is appended after
# src_load so sourcing can't redefine it, and run.sh sets STATE_DIR and the
# 010-repo-state paths before sourcing
printf '. %q\nsrc_load repo-context map pr-list worktree main-sync stack-detect stack-restack\n' "$PWD/tests/lib.sh" >"$T/funcs.sh"
cat >>"$T/funcs.sh" <<'EOF'
restack_cleanup_probe() { # wt -> clean wt with RST_WT published, print the post-cleanup global
  RST_WT="$1"
  restack_cleanup "$1"
  printf '%s' "$RST_WT"
}
restack_run_locked_indeterminate() { # chain-id -> run restack_run_locked with containment forced indeterminate; append the final RST_REWROTE marker
  chain_containment() { echo "unknown — fixture override"; return 2; }
  refresh_prs() { return 1; }
  local rc=0
  restack_run_locked "$1" || rc=$?
  printf '__RST_REWROTE=%s__\n' "${RST_REWROTE:-0}"
  return "$rc"
}
EOF
cat >"$T/run.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="\$1"; shift
PRS_CACHE="\$STATE_DIR/prs.jsonl"
PRS_EXTRA="\$STATE_DIR/prs_extra.jsonl"
MAP_FILE="\$STATE_DIR/map.json"
PR_AUTHOR_FILTER="\${PR_AUTHOR_FILTER:-@me}"
. "$T/funcs.sh"
"\$@"
EOF
chmod +x "$T/run.sh"

D7="$T/lease"; mkrepo "$D7"
git -C "$D7/repo" checkout -q main; echo z >"$D7/repo/z"; git -C "$D7/repo" add z; git -C "$D7/repo" commit -qm z1
git -C "$D7/repo" push -q origin main
sd7="$T/lstate"; mkdir -p "$sd7"; echo main >"$sd7/base"; echo "10 11" >"$sd7/targets"
echo "$(cd "$D7/repo" && pwd -P)" >"$sd7/repo_dir"; echo '{"prs":{}}' >"$sd7/map.json"
cat >"$sd7/prs.jsonl" <<EOF
{"number":10,"branch":"feat/a","base":"main","head":"$(git -C "$D7/repo" rev-parse "origin/feat/a")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
{"number":11,"branch":"feat/b","base":"feat/a","head":"$(git -C "$D7/repo" rev-parse "origin/feat/b")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
EOF
wt7="$("$T/run.sh" "$sd7" restack_worktree 10)"
check "scratch worktree created" "1" "$([ -n "$wt7" ] && [ -d "$wt7" ] && echo 1 || echo 0)"
plan7="$("$T/run.sh" "$sd7" restack_plan 10)"
check "plan captures two members" "2" "$(printf '%s\n' "$plan7" | grep -c '^')"
rows7="$("$T/run.sh" "$sd7" restack_rebase_chain "$wt7" "$plan7")"
check "rebase cascade runs clean in scratch" "2" "$(printf '%s\n' "$rows7" | grep -c 'replayed\|skipped')"
# move feat/b on origin behind the engine's back — the lease must reject the whole push
git -C "$D7/repo" checkout -q feat/b; echo sneak >>"$D7/repo/fb"; git -C "$D7/repo" commit -qam sneak
git -C "$D7/repo" push -qf origin feat/b
pre_a7="$(git -C "$D7/repo" rev-parse origin/feat/a)"
pre_b7="$(git -C "$D7/repo" rev-parse origin/feat/b)"
rc7=0; "$T/run.sh" "$sd7" restack_push "$wt7" rebase "$rows7" >/dev/null 2>&1 || rc7=$?
check "lease rejects the batch"              "1" "$rc7"
check "remote feat/a unmoved by failed batch" "$pre_a7" "$(git -C "$D7/repo" rev-parse origin/feat/a)"
check "remote feat/b unmoved by failed batch" "$pre_b7" "$(git -C "$D7/repo" rev-parse origin/feat/b)"
# merge-mode discipline: the same rewritten rows without leases must fail closed (non-ff, never forced)
rc7m=0; "$T/run.sh" "$sd7" restack_push "$wt7" merge "$rows7" >/dev/null 2>&1 || rc7m=$?
check "merge-mode push never forces non-ff"  "1" "$rc7m"
check "merge-mode rejection also unmoved"    "$pre_a7" "$(git -C "$D7/repo" rev-parse origin/feat/a)"
cleared7="$("$T/run.sh" "$sd7" restack_cleanup_probe "$wt7")"
check "cleanup clears the published scratch global" "" "$cleared7"
check "cleanup removes the scratch dir" "0" "$([ -d "$wt7" ] && echo 1 || echo 0)"
check "cleanup unregisters the worktree" "0" "$(git -C "$D7/repo" worktree list | grep -c -- '-restack-' || true)"

echo "stack-restack: an all-skipped cascade does not count as a rewrite"

D15="$T/noop-indeterminate"; mkrepo "$D15"
git -C "$D15/repo" fetch -q origin
sd15="$T/nistate"; mkdir -p "$sd15"
echo main >"$sd15/base"; echo "10 11" >"$sd15/targets"
echo "$(cd "$D15/repo" && pwd -P)" >"$sd15/repo_dir"; echo '{"prs":{}}' >"$sd15/map.json"
cat >"$sd15/prs.jsonl" <<EOF
{"number":10,"branch":"feat/a","base":"main","head":"$(git -C "$D15/repo" rev-parse "origin/feat/a")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
{"number":11,"branch":"feat/b","base":"feat/a","head":"$(git -C "$D15/repo" rev-parse "origin/feat/b")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
EOF
pre_a15="$(git -C "$D15/remote.git" rev-parse refs/heads/feat/a)"
pre_b15="$(git -C "$D15/remote.git" rev-parse refs/heads/feat/b)"
rc15=0
out="$("$T/run.sh" "$sd15" restack_run_locked_indeterminate 10 2>&1)" || rc15=$?
check "indeterminate no-op restack succeeds" "0" "$rc15"
check "both members reported already contained" "2" "$(printf '%s\n' "$out" | grep -c 'already contained' || true)"
marker15="$(printf '%s\n' "$out" | awk '/__RST_REWROTE=/ { v=$0 } END { print v }')"
check "all-skipped cascade leaves rewrite evidence clear" "__RST_REWROTE=0__" "$marker15"
check "bottom ref unmoved by all-skipped cascade" "$pre_a15" "$(git -C "$D15/remote.git" rev-parse refs/heads/feat/a)"
check "tip ref unmoved by all-skipped cascade" "$pre_b15" "$(git -C "$D15/remote.git" rev-parse refs/heads/feat/b)"

echo "stack-restack: worktree repair safety variants"

D8="$T/repair"; mkrepo "$D8"
git -C "$D8/repo" checkout -q main; echo z >"$D8/repo/z"; git -C "$D8/repo" add z; git -C "$D8/repo" commit -qm z1
git -C "$D8/repo" push -q origin main
# wt-dirty: feat/b checked out with an uncommitted change
git -C "$D8/repo" worktree add -q "$D8/wt-dirty" feat/b 2>/dev/null
# wt-unpushed: feat/a checked out, then given a local-only commit
git -C "$D8/repo" worktree add -q "$D8/wt-unpushed" feat/a 2>/dev/null
echo local >"$D8/wt-unpushed/local"; git -C "$D8/wt-unpushed" add local; git -C "$D8/wt-unpushed" commit -qm local1
echo dirtycontent >>"$D8/wt-dirty/fb"
S8="$T/rstate"; mkstate "$S8" "$(cd "$D8/repo" && pwd -P)" "10 11"
G8="$T/rgh"; mkgh "$G8"
FIX8="$T/rfix.jsonl"; fix2 "$D8/repo" "$FIX8"
dirty_before="$(git -C "$D8/wt-dirty" rev-parse HEAD)"
unpushed_before="$(git -C "$D8/wt-unpushed" rev-parse HEAD)"
out="$(run_apply "$S8" "$G8" "$FIX8" || true)"
check "dirty worktree byte-untouched"    "$dirty_before" "$(git -C "$D8/wt-dirty" rev-parse HEAD)"
check "dirty content preserved"          "dirtycontent" "$(tail -1 "$D8/wt-dirty/fb")"
check "unpushed-commit worktree untouched" "$unpushed_before" "$(git -C "$D8/wt-unpushed" rev-parse HEAD)"
check_in "dirty skip reported"           "$out" "is dirty or has local commits — left untouched"
check "repair_blocked key set"           "1" "$(python3 -c "import json;print(json.load(open('$S8/repos/test__chain/map.json'))['prs']['10'].get('stack_repair_blocked','0'))")"

# main checkout holding a member branch is never reset
D9="$T/mainhold"; mkrepo "$D9"
git -C "$D9/repo" checkout -q main; echo z >"$D9/repo/z"; git -C "$D9/repo" add z; git -C "$D9/repo" commit -qm z1
git -C "$D9/repo" push -q origin main
git -C "$D9/repo" checkout -q feat/b   # the user's own checkout holds the member branch
S9="$T/mhstate"; mkstate "$S9" "$(cd "$D9/repo" && pwd -P)" "10 11"
G9="$T/mhgh"; mkgh "$G9"
FIX9="$T/mhfix.jsonl"; fix2 "$D9/repo" "$FIX9"
mainhold_before="$(git -C "$D9/repo" rev-parse HEAD)"
out="$(run_apply "$S9" "$G9" "$FIX9" || true)"
check_in "main checkout skip reported"   "$out" "main checkout holds feat/b — left untouched"
check "main checkout HEAD untouched"     "$mainhold_before" "$(git -C "$D9/repo" rev-parse HEAD)"
check "main checkout still on feat/b"    "feat/b" "$(git -C "$D9/repo" rev-parse --abbrev-ref HEAD)"

echo "stack-restack: deferral on live agents and held locks"

D10="$T/defer"; mkrepo "$D10"
git -C "$D10/repo" checkout -q main; echo z >"$D10/repo/z"; git -C "$D10/repo" add z; git -C "$D10/repo" commit -qm z1
git -C "$D10/repo" push -q origin main
S10="$T/defstate"; mkstate "$S10" "$(cd "$D10/repo" && pwd -P)" "10 11"
G10="$T/defgh"; mkgh "$G10"
FIX10="$T/deffix.jsonl"; fix2 "$D10/repo" "$FIX10"
echo "pid 1 new" >"$S10/repos/test__chain/running/11"
out="$(run_apply "$S10" "$G10" "$FIX10" || true)"
check_in "defers on live agent marker" "$out" "restack deferred: PR #11 has an agent running"
check "no rewrite while deferred"      "no" "$(contained "$D10/repo" origin/main origin/feat/a)"
rm -f "$S10/repos/test__chain/running/11"
mkdir -p "$S10/repos/test__chain/locks/10"
out="$(run_apply "$S10" "$G10" "$FIX10" || true)"
check_in "defers on held member lock"  "$out" "restack deferred: PR #10 is busy"
check "still no rewrite"               "no" "$(contained "$D10/repo" origin/main origin/feat/a)"
rmdir "$S10/repos/test__chain/locks/10"
out="$(run_apply "$S10" "$G10" "$FIX10" || true)"
check_in "proceeds once clear"         "$out" "restack complete"

echo "stack-restack: lock-acquisition contention reports the contended member"

D13="$T/contend"; mkrepo "$D13"
git -C "$D13/repo" checkout -q main; echo z >"$D13/repo/z"; git -C "$D13/repo" add z; git -C "$D13/repo" commit -qm z1
git -C "$D13/repo" push -q origin main
S13="$T/cstate"; mkstate "$S13" "$(cd "$D13/repo" && pwd -P)" "10 11"
G13="$T/cgh"; mkgh "$G13"
FIX13="$T/cfix.jsonl"; fix2 "$D13/repo" "$FIX13"
real_mkdir="$(command -v mkdir)"
cat >"$G13/mkdir" <<EOF
#!/usr/bin/env bash
if [ "\$#" -eq 1 ] && [ "\$1" = "$S13/repos/test__chain/locks/11" ]; then exit 1; fi
exec "$real_mkdir" "\$@"
EOF
chmod +x "$G13/mkdir"
out="$(run_apply "$S13" "$G13" "$FIX13" || true)"
check_in "contention reports the contended member" "$out" "restack deferred: PR #11 is busy"
check "contention does not misreport released member" "0" "$(printf '%s' "$out" | grep -c 'PR #10 is busy')"
check "contention does not misreport the restack lock" "0" "$(printf '%s' "$out" | grep -c 'PR #stack-10 is busy')"
check "partial contention acquisitions rolled back" "0" "$(ls "$S13/repos/test__chain/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-restack: interrupt mid-cascade cleans scratch worktree and locks"

D14="$T/interrupt"; mkrepo "$D14"
git -C "$D14/repo" checkout -q main; echo z >"$D14/repo/z"; git -C "$D14/repo" add z; git -C "$D14/repo" commit -qm z1
git -C "$D14/repo" push -q origin main
S14="$T/istate"; mkstate "$S14" "$(cd "$D14/repo" && pwd -P)" "10 11"
G14="$T/igh"; mkgh "$G14"
FIX14="$T/ifix.jsonl"; fix2 "$D14/repo" "$FIX14"
real_git="$(command -v git)"
cat >"$G14/git" <<EOF
#!/usr/bin/env bash
is_rebase=0 is_worktree_remove=0 prev=''
for a in "\$@"; do
  [ "\$a" = rebase ] && is_rebase=1
  [ "\$prev" = worktree ] && [ "\$a" = remove ] && is_worktree_remove=1
  prev="\$a"
done
if [ "\$is_rebase" = 1 ] && [ ! -f "$T/rebase-entered" ]; then
  echo entered >"$T/rebase-entered"
  sleep 30
fi
if [ "\$is_worktree_remove" = 1 ] && [ ! -f "$T/cleanup-entered" ]; then
  echo entered >"$T/cleanup-entered"
  sleep 3
fi
exec "$real_git" "\$@"
EOF
chmod +x "$G14/git"
cat >"$T/run_interrupt.py" <<'PY'
import os
import signal
import subprocess
import sys
import time

state, ghdir, fixfile, marker, outfile, rcfile = sys.argv[1:7]
cleanup_marker = sys.argv[7] if len(sys.argv) > 7 else ""
second_sent = sys.argv[8] if len(sys.argv) > 8 else ""
env = os.environ.copy()
env.update({
    "PR_AGENT_STATE_DIR": state,
    "PR_AGENT_REPO": "test/chain",
    "PR_AGENT_UPDATE_CHECK": "0",
    "GH_STUB_LIST": open(fixfile).read(),
    "PATH": ghdir + os.pathsep + env.get("PATH", ""),
})
with open(outfile, "wb") as outf:
    proc = subprocess.Popen(
        ["./pr-agent", "stack", "--apply"],
        cwd=os.getcwd(), env=env, stdin=subprocess.DEVNULL,
        stdout=outf, stderr=subprocess.STDOUT, start_new_session=True,
    )
    deadline = time.time() + 30
    while time.time() < deadline and not os.path.exists(marker):
        if proc.poll() is not None:
            break
        time.sleep(0.02)
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGINT)
        except ProcessLookupError:
            pass
    if cleanup_marker:
        deadline = time.time() + 8
        while time.time() < deadline and not os.path.exists(cleanup_marker):
            if proc.poll() is not None:
                break
            time.sleep(0.02)
        if proc.poll() is None and os.path.exists(cleanup_marker):
            try:
                os.killpg(proc.pid, signal.SIGINT)
                if second_sent:
                    with open(second_sent, "w") as sent:
                        sent.write("sent")
            except ProcessLookupError:
                pass
    try:
        rc = proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        open(rcfile, "w").write("timeout")
        raise SystemExit(2)
open(rcfile, "w").write(str(rc))
raise SystemExit(0 if os.path.exists(marker) else 3)
PY
python3 "$T/run_interrupt.py" "$S14" "$G14" "$FIX14" "$T/rebase-entered" "$T/int.out" "$T/int.rc" "$T/cleanup-entered" "$T/second-int-sent" || true
intrc="$(cat "$T/int.rc" 2>/dev/null || echo missing)"
check "interrupt fixture reached rebase" "1" "$([ -f "$T/rebase-entered" ] && echo 1 || echo 0)"
check "interrupt cleanup reached worktree removal" "1" "$([ -f "$T/cleanup-entered" ] && echo 1 || echo 0)"
check "second interrupt sent during cleanup" "1" "$([ -f "$T/second-int-sent" ] && echo 1 || echo 0)"
check "interrupted apply exits through INT conversion" "130" "$intrc"
check "interrupt removes the scratch dir" "0" "$(ls -d "$D14"/*restack* 2>/dev/null | wc -l | tr -d ' ')"
check "interrupt unregisters the scratch worktree" "0" "$(git -C "$D14/repo" worktree list | grep -c -- '-restack-' || true)"
check "interrupt releases member and stack locks" "0" "$(ls "$S14/repos/test__chain/locks" 2>/dev/null | wc -l | tr -d ' ')"

echo "stack-restack: not-ready and out-of-scope chains are refused"

D11="$T/scope"; mkrepo "$D11"
git -C "$D11/repo" checkout -q main; echo z >"$D11/repo/z"; git -C "$D11/repo" add z; git -C "$D11/repo" commit -qm z1
git -C "$D11/repo" push -q origin main
S11="$T/scstate"; mkstate "$S11" "$(cd "$D11/repo" && pwd -P)" "10"
G11="$T/scgh"; mkgh "$G11"
FIX11="$T/scfix.jsonl"; fix2 "$D11/repo" "$FIX11"
out="$(run_apply "$S11" "$G11" "$FIX11" || true)"
check_in "out-of-scope member makes chain not ready" "$out" "not ready, skipped"
check_in "out-of-scope reason printed"             "$out" "#11 out of watch scope"
check "no rewrite for out-of-scope chain"          "no" "$(contained "$D11/repo" origin/main origin/feat/a)"
rcsc=0
env PR_AGENT_STATE_DIR="$S11" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    GH_STUB_LIST="$(cat "$FIX11")" PATH="$G11:$PATH" ./pr-agent stack --apply >/dev/null 2>&1 || rcsc=$?
check "exit 1 when no ready chain exists" "1" "$rcsc"
# paused member: paused flag in the map blocks readiness
S12="$T/pstate"; mkstate "$S12" "$(cd "$D11/repo" && pwd -P)" "10 11"
G12="$T/pgh"; mkgh "$G12"
echo '{"prs":{"11":{"paused":"1"}}}' >"$S12/repos/test__chain/map.json"
out="$(env PR_AGENT_STATE_DIR="$S12" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
    GH_STUB_LIST="$(cat "$FIX11")" PATH="$G12:$PATH" ./pr-agent stack --apply 2>&1 || true)"
check_in "paused member makes chain not ready" "$out" "not ready, skipped"
check_in "paused reason printed"               "$out" "#11 paused"

echo
if [ "$fail" -eq 0 ]; then echo "stack-restack: PASS"; else echo "stack-restack: FAILURES"; exit 1; fi
