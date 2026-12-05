#!/usr/bin/env bash
# Fixtures for the stacked-chain detection/report layer (#59). Drives the extracted
# pure detection functions over fixture caches (chain shapes, gate precedence) and a
# scratch git repo (containment/key), plus full `pr-agent stack` golden-output runs
# against a stubbed gh. No real GitHub, no watcher.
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

T="$(mktemp -d /tmp/pr-agent-stack-detect.XXXXXX)"
trap 'rm -rf "$T"' EXIT
us=$'\x1f'

# --- extraction: the detection functions + the deps they call ----------------------
sed -n '/^chain_rows()/,/^}/p;/^chain_inflight()/,/^}/p;/^chain_frozen()/,/^}/p;/^find_chains()/,/^}/p;/^chain_members()/,/^}/p
        /^chain_row_field()/,/^}/p;/^chain_member_rows()/,/^}/p;/^chain_gate()/,/^}/p
        /^chain_gate_verdict()/,/^}/p;/^chain_containment()/,/^}/p;/^stack_key()/,/^}/p
        /^stack_print_chain()/,/^}/p
        /^targets()/,/^}/p;/^me()/,/^}/p;/^repo_dir()/,/^}/p;/^default_base()/,/^}/p
        /^base_sha()/,/^}/p;/^map_init()/,/^}/p;/^map_get()/,/^}/p;/^PR_AUTHOR_JQ=/,/^$/p' \
  pr-agent >"$T/funcs.sh"
for f in chain_rows chain_frozen find_chains chain_members chain_gate chain_containment stack_key; do
  check "extracted $f" "1" "$(grep -c "^$f()" "$T/funcs.sh")"
done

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

prj() { # num branch base head state draft review mergeable ci cross author -> one prs.jsonl row
  printf '{"number":%s,"branch":"%s","base":"%s","head":"%s","state":"%s","draft":%s,"review":"%s","mergeable":"%s","ci":"%s","cross":%s,"author":"%s"}\n' "$@"
}
mkstate() { # dir base targets -> write the base/targets/map scaffolding
  mkdir -p "$1"
  echo "$2" >"$1/base"
  echo "$3" >"$1/targets"
  echo '{"prs":{}}' >"$1/map.json"
}

echo "stack-detect: chain shapes from fixture caches"

D="$T/fx-linear"; mkstate "$D" main "10 11 19 20"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 19 feat/c feat/b h19 OPEN false APPROVED CONFLICTING pass false alice
  prj 20 feat/x main h20 OPEN false '' MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "linear chain of 3, members bottom-first" "10${us}10 11 19${us}" "$("$T/run.sh" "$D" find_chains)"
check "single unstacked PR #20 not reported" "1" "$("$T/run.sh" "$D" find_chains | grep -c '^' || true)"
check "chain_members 10" "10 11 19" "$("$T/run.sh" "$D" chain_members 10)"

D="$T/fx-frozen"; mkstate "$D" main "10 11 19"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 19 feat/c main h19 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
cat >"$D/map.json" <<'EOF'
{"prs":{"10":{"stack_phase":"merge_refused","stack_members":"10 11 19"}}}
EOF
check "parked chain topology reconstructed" "10${us}10 11 19${us}" "$("$T/run.sh" "$D" find_chains)"
check "parked chain_members use frozen topology" "10 11 19" "$("$T/run.sh" "$D" chain_members 10)"

D="$T/fx-two"; mkstate "$D" main "10 11 20 21 30 31"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 20 feat/x main h20 OPEN false APPROVED MERGEABLE pass false alice
  prj 21 feat/y feat/x h21 OPEN false APPROVED MERGEABLE pass false alice
  prj 30 feat/s1 main h30 OPEN false '' MERGEABLE pass false alice
  prj 31 feat/s2 main h31 OPEN false '' MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "two independent chains, sorted by bottom id" \
  "$(printf "10${us}10 11${us}\n20${us}20 21${us}")" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-poison"; mkstate "$D" main "10 11 20 30 40"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 20 feat/x main h20 OPEN false APPROVED MERGEABLE pass false alice
  prj 30 feat/y feat/x h30 OPEN false APPROVED MERGEABLE pass false alice
  prj 40 feat/z feat/x h40 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "default-base siblings do not absorb unrelated chains" \
  "$(printf "10${us}10 11${us}\n20${us}20 30 40${us}forked at feat/x")" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-poison-dup"; mkstate "$D" main "10 11 20 21"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 20 feat/x main h20 OPEN false APPROVED MERGEABLE pass false alice
  prj 21 feat/x main h21 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "duplicate default-bottom heads do not absorb unrelated chains" \
  "$(printf "10${us}10 11${us}\n20${us}20 21${us}duplicate head feat/x")" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-fork"; mkstate "$D" main "10 30 40"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 30 feat/b feat/a h30 OPEN false APPROVED MERGEABLE pass false alice
  prj 40 feat/c feat/a h40 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "forked stack ineligible" "10${us}10 30 40${us}forked at feat/a" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-dup"; mkstate "$D" main "10 11 12"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/a main h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 12 feat/b feat/a h12 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "duplicate head ineligible" "10${us}10 11 12${us}duplicate head feat/a" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-cycle"; mkstate "$D" main "10 11 12 15"
{
  prj 10 feat/a feat/c h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED MERGEABLE pass false alice
  prj 15 feat/x main h15 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "pure cycle reported cyclic" "10${us}10 11 12${us}cyclic" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-db-cycle"; mkstate "$D" main "10 11 12 13"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED MERGEABLE pass false alice
  prj 13 main feat/c h13 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "cycle through the default base reported cyclic" \
  "10${us}10 11 12 13${us}cyclic" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-db-cycle-neighbors"; mkstate "$D" main "10 11 20 21 22 23"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 20 feat/x main h20 OPEN false APPROVED MERGEABLE pass false alice
  prj 21 feat/y feat/x h21 OPEN false APPROVED MERGEABLE pass false alice
  prj 22 feat/z feat/y h22 OPEN false APPROVED MERGEABLE pass false alice
  prj 23 main feat/z h23 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "default-base cycle does not swallow a neighbor chain" \
  "$(printf "10${us}10 11${us}\n20${us}20 21 22 23${us}cyclic")" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-db-head-single"; mkstate "$D" main "10 20"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 20 main feat/x h20 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "lone default-head PR is not a cycle" "" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-broken"; mkstate "$D" main "10 11 12 13 14 16"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 14 feat/a2 feat/a h14 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a2 h11 CLOSED false '' UNKNOWN none false alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED MERGEABLE pass false alice
  prj 13 feat/d feat/c h13 OPEN false APPROVED MERGEABLE pass false alice
  prj 16 feat/e feat/gone h16 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "closed intermediate: valid bottom + orphaned upper" \
  "$(printf "10${us}10 14${us}\n12${us}12 13${us}orphaned base feat/b")" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-cross"; mkstate "$D" main "10 11 12 13"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass true alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED MERGEABLE pass false alice
  prj 13 feat/d feat/c h13 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
check "cross-repo member breaks linkage" "12${us}12 13${us}orphaned base feat/b" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-empty"; mkstate "$D" main "10"
: >"$D/prs.jsonl"
check "empty cache -> empty result" "" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-nocache"; mkstate "$D" main "10"
rm -f "$D/prs.jsonl"
check "missing cache file -> empty result" "" "$("$T/run.sh" "$D" find_chains)"

D="$T/fx-notargets"; mkdir -p "$D"
echo main >"$D/base"; : >"$D/targets"; echo '{"prs":{}}' >"$D/map.json"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
echo alice >"$D/me"
check "empty targets file falls back to all-mode derivation" \
  "$(printf "10${us}ok\n11${us}ok")" "$(PR_AUTHOR_FILTER=alice "$T/run.sh" "$D" chain_gate 10)"

D="$T/fx-column"; mkstate "$D" main "10 11"
{
  prj 10 feat/a main h10 OPEN false '' MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false '' MERGEABLE pass false alice
} >"$D/prs.jsonl"
# empty .review must survive as an empty column without shifting the row (tab IFS would collapse it)
check "empty review rows keep column count" "10" \
  "$("$T/run.sh" "$D" chain_rows | awk -v us="$us" '{ split($0, f, us); if (f[7] == "" && NF > 0) print f[1] }' | head -1)"
check "empty review row field positions" "MERGEABLE" \
  "$("$T/run.sh" "$D" chain_rows | awk -v us="$us" -v n=11 '{ split($0, f, us); if (f[1] == n) print f[8] }')"

echo "stack-detect: readiness gate precedence"

D="$T/gate"; mkstate "$D" main "10 11 12"
{
  prj 10 feat/a main h10 OPEN true CHANGES_REQUESTED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false '' MERGEABLE pending false alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED UNKNOWN fail false alice
} >"$D/prs.jsonl"
echo '{"prs":{"12":{"paused":"1"}}}' >"$D/map.json"
gout="$("$T/run.sh" "$D" chain_gate 10)"
check "draft beats changes-requested"   "draft"        "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==10) print f[2] }')"
check "empty review -> no approval"     "no approval"  "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==11) print f[2] }')"
check "paused beats review/mergeable"   "paused"       "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==12) print f[2] }')"

echo '{"prs":{"12":{"paused":"1"},"99":{"paused":"1"}}}' >"$D/map.json"
rc=0; gout2="$("$T/run.sh" "$D" chain_gate 10)" || rc=$?
check "multiple paused PRs do not abort the gate" "0" "$rc"
check "multiple paused PRs keep member verdicts" "paused" \
  "$(printf '%s\n' "$gout2" | awk -v us="$us" '{ split($0,f,us); if (f[1]==12) print f[2] }')"

D="$T/gate2"; mkstate "$D" main "10 12"
{
  prj 10 feat/a main h10 OPEN false APPROVED CONFLICTING pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 12 feat/c feat/b h12 OPEN false CHANGES_REQUESTED MERGEABLE pass false alice
} >"$D/prs.jsonl"
gout="$("$T/run.sh" "$D" chain_gate 10)"
check "bottom conflicting blocks pre-restack" "conflicting"       "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==10) print f[2] }')"
check "out-of-scope member flagged"           "out of watch scope" "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==11) print f[2] }')"
check "changes requested verdict"             "changes requested"  "$(printf '%s\n' "$gout" | awk -v us="$us" '{ split($0,f,us); if (f[1]==12) print f[2] }')"

D="$T/gate25"; mkstate "$D" main "10 11"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false REVIEW_REQUIRED UNKNOWN pass false alice
} >"$D/prs.jsonl"
check "REVIEW_REQUIRED -> no approval, UNKNOWN mergeable passes review order" \
  "$(printf "10${us}ok\n11${us}no approval")" "$("$T/run.sh" "$D" chain_gate 10)"

D="$T/gate3"; mkstate "$D" main "10 11 12"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 12 feat/c feat/b h12 OPEN false APPROVED CONFLICTING pass false alice
} >"$D/prs.jsonl"
check "non-bottom conflicting annotated pre-restack" \
  "$(printf "10${us}ok\n11${us}ok\n12${us}ok (conflicting before restack)")" "$("$T/run.sh" "$D" chain_gate 10)"
check "pre-merge blocks any conflicting" \
  "$(printf "10${us}ok\n11${us}ok\n12${us}conflicting")" "$("$T/run.sh" "$D" chain_gate 10 pre-merge)"

D="$T/gate4"; mkstate "$D" main all
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false bob
} >"$D/prs.jsonl"
echo alice >"$D/me"
check "all-mode scope: member by other author out of scope" \
  "$(printf "10${us}ok\n11${us}out of watch scope")" \
  "$(PR_AUTHOR_FILTER=alice "$T/run.sh" "$D" chain_gate 10)"
check "all-mode scope: @all admits every member" \
  "$(printf "10${us}ok\n11${us}ok")" \
  "$(PR_AUTHOR_FILTER=@all "$T/run.sh" "$D" chain_gate 10)"

echo "stack-detect: member table cache drift"

D="$T/drift"; mkstate "$D" main "10 11 19"
{
  prj 10 feat/a main h10 OPEN false APPROVED MERGEABLE pass false alice
  prj 11 feat/b feat/a h11 OPEN false APPROVED MERGEABLE pass false alice
  prj 19 feat/c feat/b h19 OPEN false APPROVED MERGEABLE pass false alice
} >"$D/prs.jsonl"
cat >"$T/drift.sh" <<'EOF2'
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="$1"
PRS_CACHE="$STATE_DIR/prs.jsonl"
PRS_EXTRA="$STATE_DIR/prs_extra.jsonl"
MAP_FILE="$STATE_DIR/map.json"
PR_AUTHOR_FILTER="${PR_AUTHOR_FILTER:-@me}"
. "$2"
chain_member_rows() { # test double: the middle member vanished after detection
  local us=$'\x1f'
  printf '10%sfeat/a%smain%sh10%spass\n' "$us" "$us" "$us" "$us"
  printf '19%sfeat/c%sfeat/b%sh19%spass\n' "$us" "$us" "$us" "$us"
}
stack_print_chain 10 "10 11 19" "orphaned base feat/z" ""
EOF2
chmod +x "$T/drift.sh"
out="$("$T/drift.sh" "$D" "$T/funcs.sh")"
check_in "missing middle member renders as unknown" "$out" "#11 ?"
check "missing middle member does not inherit the tip branch" "0" \
  "$(printf '%s\n' "$out" | grep -cF '#11 feat/c' || true)"

echo "stack-detect: containment against a scratch git repo"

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

D="$T/cont"; mkstate "$D" main "10 11 19"
echo "$(cd "$R" && pwd -P)" >"$D/repo_dir"
wcache() { # rewrite the fixture cache with the live remote shas
  cat >"$D/prs.jsonl" <<EOF2
{"number":10,"branch":"feat/a","base":"main","head":"$(git -C "$R" rev-parse "origin/feat/a")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
{"number":11,"branch":"feat/b","base":"feat/a","head":"$(git -C "$R" rev-parse "origin/feat/b")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
{"number":19,"branch":"feat/c","base":"feat/b","head":"$(git -C "$R" rev-parse "origin/feat/c")","state":"OPEN","draft":false,"review":"APPROVED","mergeable":"MERGEABLE","ci":"pass","cross":false,"author":"alice"}
EOF2
}
wcache
rc=0; cout="$("$T/run.sh" "$D" chain_containment 10)" || rc=$?
check "linear ancestry holds"            "0"     "$rc"
check "holds detail"                     "holds" "$cout"

# rewrite the middle branch forward — the tip no longer contains it
git -C "$R" checkout -q feat/b; echo fb2 >>"$R/fb"; git -C "$R" commit -qam fb2
git -C "$R" push -qf origin feat/b
wcache
rc=0; cout="$("$T/run.sh" "$D" chain_containment 10)" || rc=$?
check "rewritten middle breaks containment" "1"                            "$rc"
check "broken detail names the child"       "broken at #19 — restack needed" "$cout"

# repair the tip (restack it onto the new middle), then move the destination ahead
git -C "$R" checkout -q feat/c
git -C "$R" rebase -q --onto origin/feat/b 'origin/feat/b~1' feat/c 2>/dev/null || true
git -C "$R" push -qf origin feat/c
git -C "$R" checkout -q main; echo z >"$R/z"; git -C "$R" add z; git -C "$R" commit -qm z1
git -C "$R" push -q origin main
wcache
rc=0; cout="$("$T/run.sh" "$D" chain_containment 10)" || rc=$?
check "destination ahead breaks at bottom" "1"                                        "$rc"
check "bottom detail"                      "bottom behind destination — restack needed" "$cout"

# stale cache: a head sha that no longer matches the remote ref is indeterminate
sed -i '' 's/"head":"[0-9a-f]*"/"head":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"/' "$D/prs.jsonl" 2>/dev/null || true
rc=0; cout="$("$T/run.sh" "$D" chain_containment 10)" || rc=$?
check "stale cache sha indeterminate" "2" "$rc"
check "stale detail"                  "unknown — stale cache / concurrent push — re-run" "$cout"

echo "stack-detect: chain key stability"

wcache
git -C "$RB" update-ref -d refs/heads/feat/c
rc=0; cout="$("$T/run.sh" "$D" chain_containment 10)" || rc=$?
check "deleted member ref is indeterminate" "2" "$rc"
check "deleted member ref detail" "unknown — origin/feat/c unfetchable" "$cout"
git -C "$R" push -q origin feat/c
k1="$("$T/run.sh" "$D" stack_key 10)"
check "key stable across calls" "$k1" "$("$T/run.sh" "$D" stack_key 10)"
check "key is a sha256 hex"     "1"   "$(printf '%s' "$k1" | grep -cE '^[0-9a-f]{64}$')"
git -C "$R" checkout -q main; echo z2 >"$R/z2"; git -C "$R" add z2; git -C "$R" commit -qm z2
git -C "$R" push -q origin main
k2="$("$T/run.sh" "$D" stack_key 10)"
check "key changes when destination moves" "0" "$([ "$k1" = "$k2" ] && echo 1 || echo 0)"
sed -i '' '1s/"head":"[0-9a-f]*"/"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"/' "$D/prs.jsonl"
check "key changes when a member head changes" "0" "$([ "$k2" = "$("$T/run.sh" "$D" stack_key 10)" ] && echo 1 || echo 0)"
wcache
check "key restored with original members" "$k2" "$("$T/run.sh" "$D" stack_key 10)"
sed -i '' 's/"number":19/"number":20/' "$D/prs.jsonl"
check "key changes when a member number changes" "0" "$([ "$k2" = "$("$T/run.sh" "$D" stack_key 10)" ] && echo 1 || echo 0)"

echo "stack-detect: report goldens (full pr-agent stack, stubbed gh)"

G="$T/gh"; mkdir -p "$G"
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
case "$1/$2" in
  pr/list) printf '%s\n' "${GH_STUB_LIST:-}" ;;
esac
exit 0
STUB
chmod +x "$G/gh"

S="$T/state"; mkdir -p "$S/repos/test__chain"
SD="$S/repos/test__chain"
echo "test/chain" >"$SD/repo"
echo "alice"     >"$SD/me"
echo "10 11 19"  >"$SD/targets"
echo "main"      >"$SD/base"
echo "$(cd "$R" && pwd -P)" >"$SD/repo_dir"

FIX="$T/fixture.jsonl"

# fresh linear chain repo for the golden runs: main <- feat/a <- feat/b <- feat/c
R2="$T/repo2"; RB2="$T/remote2.git"
git init -q --bare "$RB2"
git init -q "$R2"
git -C "$R2" config user.email t@t; git -C "$R2" config user.name t
git -C "$R2" commit -qm init --allow-empty
git -C "$R2" checkout -qb main
echo a >"$R2/a"; git -C "$R2" add a; git -C "$R2" commit -qm a1
git -C "$R2" checkout -qb feat/a; echo fa >"$R2/fa"; git -C "$R2" add fa; git -C "$R2" commit -qm fa1
git -C "$R2" checkout -qb feat/b; echo fb >"$R2/fb"; git -C "$R2" add fb; git -C "$R2" commit -qm fb1
git -C "$R2" checkout -qb feat/c; echo fc >"$R2/fc"; git -C "$R2" add fc; git -C "$R2" commit -qm fc1
git -C "$R2" remote add origin "$RB2"
git -C "$R2" push -q origin main feat/a feat/b feat/c
echo "$(cd "$R2" && pwd -P)" >"$SD/repo_dir"

FIX="$T/fixture.jsonl"
wfix() { # regenerate the fixture cache with the live R2 remote shas
  cat >"$FIX" <<EOF2
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$R2" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$R2" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":19,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$R2" rev-parse "origin/feat/c")","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF2
}
wfix

run_stack() { # args... -> full report run against the fixture state
  env PR_AGENT_STATE_DIR="$S" PR_AGENT_REPO=test/chain PR_AGENT_UPDATE_CHECK=0 \
      GH_STUB_LIST="$(cat "$FIX")" PATH="$G:$PATH" ./pr-agent stack "$@" 2>&1
}

out="$(run_stack)"
exp="chain #10 (3 members) — ready
  #10 feat/a ok
  #11 feat/b ok
  #19 feat/c ok
  containment: holds
  merge style: tip (default) — run 'pr-agent stack --apply' to restack + merge"
check "golden: ready chain report" "$exp" "$out"
check "unknown chain id explained" \
  "no chain #11 — chain ids are bottom PR numbers" "$(run_stack 11)"

# not-ready: mid loses approval
cat >"$FIX" <<EOF2
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$R2" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":11,"title":"mid","state":"OPEN","draft":false,"review":"","updated":"2026-01-01","branch":"feat/b","head":"$(git -C "$R2" rev-parse "origin/feat/b")","base":"feat/a","mergeable":"MERGEABLE","ci":"pending","ci_failed":[],"cross":false,"author":"alice"}
{"number":19,"title":"tip","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"$(git -C "$R2" rev-parse "origin/feat/c")","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF2
out="$(run_stack)"
exp="chain #10 (3 members) — not ready
  #10 feat/a ok
  #11 feat/b no approval  ci:pending
  #19 feat/c ok
  containment: holds"
check "golden: not-ready chain report, ci annotated" "$exp" "$out"

# empty: no chains
cat >"$FIX" <<EOF2
{"number":10,"title":"lonely","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"$(git -C "$R2" rev-parse "origin/feat/a")","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF2
check "golden: empty state" "no chains — no open PRs are stacked on each other" "$(run_stack)"

# forked: ineligible structure prints the reason, no member table
cat >"$FIX" <<EOF2
{"number":10,"title":"bottom","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/a","head":"h10","base":"main","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":30,"title":"fork1","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/b","head":"h30","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":40,"title":"fork2","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"h40","base":"feat/a","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF2
out="$(run_stack)"
exp="chain #10 (3 members) — ineligible: forked at feat/a"
check "golden: forked ineligible, no member table" "$exp" "$out"

# orphaned: linear upper segment with members
cat >"$FIX" <<EOF2
{"number":12,"title":"o1","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/c","head":"h12","base":"feat/b","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
{"number":13,"title":"o2","state":"OPEN","draft":false,"review":"APPROVED","updated":"2026-01-01","branch":"feat/d","head":"h13","base":"feat/c","mergeable":"MERGEABLE","ci":"pass","ci_failed":[],"cross":false,"author":"alice"}
EOF2
out="$(run_stack)"
exp="chain #12 (2 members) — ineligible: orphaned base feat/b
  #12 feat/c out of watch scope
  #13 feat/d out of watch scope"
check "golden: orphaned segment report" "$exp" "$out"

# verbose mode shows the chain key; the report writes nothing but the cache refresh
wfix
out="$(run_stack -v)"
check_in "verbose shows chain key" "$out" "  key: "
before="$(cd "$SD" && ls | sort | tr '\n' ' ')"
sums_before="$(cd "$SD" && for f in base me repo repo_dir targets; do md5 -q "$f" 2>/dev/null; done | tr '\n' ' ')"
run_stack >/dev/null
after="$(cd "$SD" && ls | sort | tr '\n' ' ')"
sums_after="$(cd "$SD" && for f in base me repo repo_dir targets; do md5 -q "$f" 2>/dev/null; done | tr '\n' ' ')"
check "state file set unchanged by the report" "$before" "$after"
check "state file contents unchanged by the report" "$sums_before" "$sums_after"
check "no feedback/seen/lock artifacts" "0" "$(find "$SD/feedback" "$SD/seen" "$SD/locks" "$SD/running" -type f 2>/dev/null | grep -c . || true)"

echo
if [ "$fail" -eq 0 ]; then echo "stack-detect: PASS"; else echo "stack-detect: FAILURES"; exit 1; fi
