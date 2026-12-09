#!/usr/bin/env bash
# Fixtures for ./build + tools/split — the src/ <-> pr-agent converters. Every
# scenario runs in a scratch copy of the repo (pr-agent, build, tools/split);
# no gh, no network. The headline check: split∘build is byte-identical on the
# real pr-agent.
# Run from anywhere: tests/build.sh
set -euo pipefail

T="$(mktemp -d "${TMPDIR:-/tmp}/build-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$T/fx" "$T/s"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1" "got '$2' want '$3'"; }

# scratch NAME [SRC_FILE] -> fresh scratch repo dir on stdout holding build,
# tools/split and pr-agent (default: the real script)
scratch() {
  local d="$T/s/$1"
  [ ! -e "$d" ] || return 1
  mkdir -p "$d/tools" &&
    cp "$REPO/build" "$d/build" &&
    cp "$REPO/tools/split" "$d/tools/split" &&
    cp "${2:-$REPO/pr-agent}" "$d/pr-agent" &&
    chmod 755 "$d/build" "$d/tools/split" "$d/pr-agent" || return 1
  printf '%s\n' "$d"
}

# residue DIR -> names of build/check temp files left in DIR (empty = clean)
residue() { ls -A "$1" | grep -E '^pr-agent[.-](build|check)\.' || true; }

echo "== committed pr-agent matches src/ =="
out="$(cd "$REPO" && ./build --check 2>&1)" && ok "./build --check passes on the checkout" \
  || bad "./build --check passes on the checkout" "$out"

echo "== round trip on the real script =="
R="$(scratch real)"
(cd "$R" && tools/split >/dev/null && ./build)
cmp -s "$REPO/pr-agent" "$R/pr-agent" && ok "split + build is byte-identical to pr-agent" \
  || bad "split + build is byte-identical to pr-agent" "$(cmp "$REPO/pr-agent" "$R/pr-agent" 2>&1 || true)"
eq "built pr-agent is mode 755" "$(stat -f %Lp "$R/pr-agent")" "755"
out="$(cd "$R" && tools/split 2>&1)" && ok "default re-run on an identical src/ is a no-op" \
  || bad "default re-run on an identical src/ is a no-op" "$out"

echo "== region coverage =="
eq "exactly 26 src files" "$(ls "$R"/src/[0-9][0-9][0-9]-*.sh | wc -l | tr -d ' ')" "26"
eq "line counts sum to pr-agent's" \
  "$(cat "$R"/src/*.sh | wc -l | tr -d ' ')" "$(wc -l <"$REPO/pr-agent" | tr -d ' ')"
nobanner=''
for f in "$R"/src/*.sh; do
  case "${f##*/}" in 000-*) continue ;; esac
  head -1 "$f" | grep -q '^# --- ' || nobanner="$nobanner ${f##*/}"
done
eq "every non-header file starts at its banner" "$nobanner" ""
head -1 "$R/src/000-header.sh" | grep -q '^#!' && ok "000-header.sh starts with the shebang" \
  || bad "000-header.sh starts with the shebang" "$(head -1 "$R/src/000-header.sh")"
eq "src file names follow the D4 table" "$(cd "$R/src" && ls | tr '\n' ' ')" \
  "000-header.sh 010-repo-state.sh 020-settings.sh 030-repo-context.sh 040-map.sh 050-pr-list.sh 060-feedback.sh 070-review-retry.sh 080-formatting.sh 090-worktree.sh 100-main-sync.sh 110-stack-detect.sh 112-stack-restack.sh 114-stack-merge.sh 116-stack-watch.sh 120-agent.sh 130-check.sh 140-watcher.sh 150-init.sh 160-commands.sh 170-update.sh 180-status-cells.sh 182-status-gather.sh 184-status-layout.sh 186-status-watch.sh 190-dispatch.sh "

echo "== each module parses alone =="
unparsed=''
for f in "$R"/src/*.sh; do
  bash -n "$f" 2>/dev/null || unparsed="$unparsed ${f##*/}"
done
eq "bash -n passes on every src file" "$unparsed" ""

echo "== --check =="
C="$(scratch check)"
(cd "$C" && tools/split >/dev/null && ./build)
mkdir -p "$T/fx/ctmp"
out="$(cd "$C" && TMPDIR="$T/fx/ctmp" ./build --check 2>&1)" && ok "--check passes on a fresh build" \
  || bad "--check passes on a fresh build" "$out"
printf 'x' >>"$C/pr-agent"
rc=0; out="$(cd "$C" && TMPDIR="$T/fx/ctmp" ./build --check 2>&1)" || rc=$?
eq "--check fails after a one-byte edit to pr-agent" "$rc" "1"
case "$out" in
  *"pr-agent is out of date with src/ — edit src/*.sh and run ./build (never edit pr-agent directly)"*)
    ok "drift message names the edit-src rule" ;;
  *) bad "drift message names the edit-src rule" "$out" ;;
esac
touch -t 202001010000 "$C"/src/*.sh
touch -t 202001020000 "$C/pr-agent"
out="$(cd "$C" && ./build --check 2>&1)" || true
case "$out" in *"looks hand-edited — tools/split --into-src"*) ok "pr-agent newer than src/ prints the porting hint" ;;
  *) bad "pr-agent newer than src/ prints the porting hint" "$out" ;; esac
touch -t 202001030000 "$C/src/080-formatting.sh"
out="$(cd "$C" && ./build --check 2>&1)" || true
case "$out" in *"looks hand-edited"*) bad "no porting hint when a src file is newer" "$out" ;;
  *) ok "no porting hint when a src file is newer" ;; esac
(cd "$C" && ./build)
printf '# edited\n' >>"$C/src/080-formatting.sh"
rc=0; (cd "$C" && TMPDIR="$T/fx/ctmp" ./build --check >/dev/null 2>&1) || rc=$?
eq "--check fails after a src edit without a rebuild" "$rc" "1"
eq "--check leaves no temp files in the repo dir" "$(residue "$C")" ""
eq "--check leaves no temp files in TMPDIR" "$(ls -A "$T/fx/ctmp")" ""

echo "== failure safety =="
F="$(scratch fail)"
(cd "$F" && tools/split >/dev/null && ./build)
cp "$F/pr-agent" "$T/fx/fail.before"
printf 'if then fi\n' >>"$F/src/080-formatting.sh"
rc=0; out="$(cd "$F" && ./build 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && ok "syntax error in src/ makes build exit nonzero" \
  || bad "syntax error in src/ makes build exit nonzero" "rc 0"
cmp -s "$T/fx/fail.before" "$F/pr-agent" && ok "failed build leaves pr-agent byte-identical" \
  || bad "failed build leaves pr-agent byte-identical" "pr-agent changed"
eq "failed build leaves no pr-agent.build.* residue" "$(residue "$F")" ""
E="$(scratch empty)"
rc=0; out="$(cd "$E" && ./build 2>&1)" || rc=$?
eq "build refuses an empty src/ set" "$rc" "1"
cmp -s "$REPO/pr-agent" "$E/pr-agent" && ok "refused build leaves pr-agent alone" \
  || bad "refused build leaves pr-agent alone" "pr-agent changed"
eq "refused build leaves no residue" "$(residue "$E")" ""
D="$(scratch dup)"
(cd "$D" && tools/split >/dev/null)
printf '# dup\n' >"$D/src/080-other.sh"
rc=0; out="$(cd "$D" && ./build 2>&1)" || rc=$?
eq "build refuses two files sharing a prefix" "$rc" "1"
case "$out" in *"duplicate prefix 080"*) ok "duplicate-prefix error names the prefix" ;;
  *) bad "duplicate-prefix error names the prefix" "$out" ;; esac

echo "== unknown and duplicate banners =="
awk 'NR==2000{print "# --- mystery ---"} {print}' "$REPO/pr-agent" >"$T/fx/mystery"
U="$(scratch unknown "$T/fx/mystery")"
rc=0; out="$(cd "$U" && tools/split 2>&1)" || rc=$?
eq "unknown banner makes split exit nonzero" "$rc" "1"
case "$out" in *"# --- mystery ---"*) ok "unknown-banner error names the banner" ;;
  *) bad "unknown-banner error names the banner" "$out" ;; esac
[ ! -e "$U/src" ] && ok "failed split writes no src/" || bad "failed split writes no src/" "src/ exists"
awk 'NR==2000{print "# --- worktree (again) ---"} {print}' "$REPO/pr-agent" >"$T/fx/dupban"
U2="$(scratch dupban "$T/fx/dupban")"
rc=0; out="$(cd "$U2" && tools/split 2>&1)" || rc=$?
eq "duplicate banner makes split exit nonzero" "$rc" "1"
case "$out" in *"# --- worktree (again) ---"*) ok "duplicate-banner error names the banner" ;;
  *) bad "duplicate-banner error names the banner" "$out" ;; esac

echo "== split modes and paths =="
S="$(scratch modes)"
(cd "$S" && tools/split >/dev/null)
printf '# local\n' >>"$S/src/040-map.sh"
rc=0; out="$(cd "$S" && tools/split 2>&1)" || rc=$?
eq "default mode refuses to overwrite a differing src/" "$rc" "1"
printf '# extra\n' >"$S/src/195-extra.sh"
out="$(cd "$S" && tools/split --into-src 2>&1)"
case "$out" in *"changed: src/040-map.sh"*) ok "--into-src lists the changed file" ;;
  *) bad "--into-src lists the changed file" "$out" ;; esac
case "$out" in *"195-extra.sh"*) ok "--into-src warns about extra NNN files" ;;
  *) bad "--into-src warns about extra NNN files" "$out" ;; esac
[ -f "$S/src/195-extra.sh" ] && ok "--into-src keeps extra files" || bad "--into-src keeps extra files" "deleted"
eq "--into-src lists only changed files" "$(printf '%s\n' "$out" | grep -c '^changed:' || true)" "1"
mkdir -p "$S/sub"
(cd "$S/sub" && ../tools/split >/dev/null 2>&1) || true
[ ! -e "$S/sub/src" ] && ok "split from a subdirectory never creates a stray src/" \
  || bad "split from a subdirectory never creates a stray src/" "sub/src exists"
(cd "$S/sub" && ../tools/split ../pr-agent out >/dev/null)
eq "explicit FILE/OUT_DIR resolve against the caller's cwd" \
  "$(ls "$S/sub/out" 2>/dev/null | wc -l | tr -d ' ')" "26"
out="$(cd "$S/sub" && ../tools/split ../pr-agent --into-src 2>&1)"
case "$out" in *"split: no changes"*) ok "--into-src after FILE is still parsed as a flag" ;;
  *) bad "--into-src after FILE is still parsed as a flag" "$out" ;; esac
(cd "$S/sub" && ../tools/split ../pr-agent lateout --into-src >/dev/null)
eq "--into-src after FILE/OUT_DIR is still parsed as a flag" \
  "$(ls "$S/sub/lateout" 2>/dev/null | wc -l | tr -d ' ')" "26"
[ ! -e "$S/sub/--into-src" ] && ok "late --into-src creates no literal option directory" \
  || bad "late --into-src creates no literal option directory" "sub/--into-src exists"

echo "== argument validation =="
rc=0; out="$(cd "$S/sub" && ../tools/split ../pr-agent one two 2>&1)" || rc=$?
eq "split rejects a third positional argument" "$rc" "1"
case "$out" in *"usage: tools/split"*) ok "split positional rejection prints its usage" ;;
  *) bad "split positional rejection prints its usage" "$out" ;; esac
rc=0; out="$(cd "$R" && ./build --check extra 2>&1)" || rc=$?
eq "--check rejects an extra argument" "$rc" "1"
case "$out" in *"usage: ./build --check"*) ok "--check rejection prints its usage" ;;
  *) bad "--check rejection prints its usage" "$out" ;; esac
rc=0; out="$(cd "$R" && ./build --where 1 extra 2>&1)" || rc=$?
eq "--where rejects an extra argument" "$rc" "1"
case "$out" in *"usage: ./build --where N"*) ok "--where rejection prints its usage" ;;
  *) bad "--where rejection prints its usage" "$out" ;; esac

echo "== --where =="
eq "line 1 maps to the header" "$(cd "$R" && ./build --where 1)" "src/000-header.sh:1"
stack_line="$(grep -n '^# --- stacked-pr chains' "$REPO/pr-agent" | cut -d: -f1)"
eq "stack banner maps to 110-stack-detect.sh:1" "$(cd "$R" && ./build --where "$stack_line")" "src/110-stack-detect.sh:1"
eq "last line maps to the end of 190-dispatch.sh" \
  "$(cd "$R" && ./build --where "$(wc -l <"$REPO/pr-agent" | tr -d ' ')")" \
  "src/190-dispatch.sh:$(wc -l <"$R/src/190-dispatch.sh" | tr -d ' ')"
rc=0; (cd "$R" && ./build --where 999999 >/dev/null 2>&1) || rc=$?
eq "--where past EOF fails" "$rc" "1"
rc=0; (cd "$R" && ./build --where abc >/dev/null 2>&1) || rc=$?
eq "--where rejects a non-number" "$rc" "1"
eq "--where works from another cwd" "$(cd "$T" && "$R/build" --where 1)" "src/000-header.sh:1"

echo "== ordering and byte preservation =="
O="$(scratch order)"
(cd "$O" && tools/split >/dev/null)
printf '# inserted 015\n' >"$O/src/015-x.sh"
(cd "$O" && ./build)
after010="$(cat "$O/src/000-header.sh" "$O/src/010-repo-state.sh" | wc -l | tr -d ' ')"
eq "015-x.sh concatenates between 010 and 020" \
  "$(sed -n "$((after010 + 1))p" "$O/pr-agent")" "# inserted 015"
eq "020 follows 015" "$(sed -n "$((after010 + 2))p" "$O/pr-agent")" "$(head -1 "$O/src/020-settings.sh")"
# a latin-1 comment line plus a stray byte inside a banner line itself
{ head -200 "$REPO/pr-agent"; printf '# latin-1 \351t\351 \377\n'; tail -n +201 "$REPO/pr-agent"; } \
  | LC_ALL=C awk -v b="$(printf '\377')" '/^# --- worktree /{sub(/worktree -/, "worktree " b "-")} {print}' >"$T/fx/bytes"
LC_ALL=C grep -q "^# --- worktree $(printf '\377')" "$T/fx/bytes" && ok "byte fixture carries a non-UTF-8 banner line" \
  || bad "byte fixture carries a non-UTF-8 banner line" "awk did not inject"
B="$(scratch bytes "$T/fx/bytes")"
(cd "$B" && LC_ALL=en_US.UTF-8 tools/split >/dev/null && LC_ALL=en_US.UTF-8 ./build)
eq "byte fixture still splits into 26 files" "$(ls "$B"/src/*.sh | wc -l | tr -d ' ')" "26"
cmp -s "$T/fx/bytes" "$B/pr-agent" && ok "non-UTF-8 byte survives split + build under en_US.UTF-8" \
  || bad "non-UTF-8 byte survives split + build under en_US.UTF-8" "$(cmp "$T/fx/bytes" "$B/pr-agent" 2>&1 || true)"
printf '#!/usr/bin/env bash\n# h\n# --- dispatch ---\necho tail' >"$T/fx/nonl"
N="$(scratch nonl "$T/fx/nonl")"
(cd "$N" && tools/split >/dev/null && ./build)
cmp -s "$T/fx/nonl" "$N/pr-agent" && ok "missing final newline is preserved" \
  || bad "missing final newline is preserved" "$(cmp "$T/fx/nonl" "$N/pr-agent" 2>&1 || true)"
eq "newline-less final line maps through --where" \
  "$(cd "$N" && ./build --where 4)" "src/190-dispatch.sh:2"
M="$(scratch midnonl)"
mkdir "$M/src"
printf '#!/usr/bin/env bash\n# h' >"$M/src/000-header.sh"
printf '# --- dispatch ---\necho tail\n' >"$M/src/010-dispatch.sh"
rc=0; out="$(cd "$M" && ./build 2>&1)" || rc=$?
eq "build rejects a non-last src file without a trailing newline" "$rc" "1"
case "$out" in *"src/000-header.sh lacks a trailing newline"*)
  ok "newline rejection names the offending src file" ;;
  *) bad "newline rejection names the offending src file" "$out" ;;
esac
cmp -s "$REPO/pr-agent" "$M/pr-agent" && ok "newline rejection leaves pr-agent unchanged" \
  || bad "newline rejection leaves pr-agent unchanged" "pr-agent changed"

# --- ARCHITECTURE.md code map vs src/ ----------------------------------------
echo "== code map =="
# one File cell per table row, duplicates kept: every src file exactly once, and
# no row without an existing file
mapped="$(LC_ALL=C awk -F'|' '
  /^## / { in_map = ($0 == "## Code map") }
  in_map && /^\|/ && ++row > 2 { gsub(/[ `]/, "", $3); print $3 }
' "$REPO/docs/ARCHITECTURE.md" | LC_ALL=C sort)"
actual="$(cd "$REPO" && printf '%s\n' src/*.sh | LC_ALL=C sort)"
eq "code map File column matches src/*.sh one-for-one" "$mapped" "$actual"

echo "== no harness extracts functions or globals from pr-agent =="
# function-level harnesses source src/ modules via tests/lib.sh src_load; the old
# sed/grep idiom (/^fn()/,/^}/p, /^GLOBAL=/, grep '^fn()') silently lifts the wrong
# text after a rename or move. grep-based global extraction is matched only with
# a pr-agent target or eval context because anchored greps against configs/output
# are legitimate assertions. release.sh's VERSION= reads/bumps are the one exemption.
extract_re='/\^[A-Za-z_][A-Za-z0-9_]*\(\)'
extract_re+='|/\^[A-Za-z_][A-Za-z0-9_]*/,/\^[}]'
extract_re+='|/\^[A-Za-z_][A-Za-z0-9_]*='
extract_re+='|grep[^|]*\^[A-Za-z_][A-Za-z0-9_]*\(\)'
extract_re+='|grep[^|]*\^[A-Za-z_][A-Za-z0-9_]*=[^|;]*pr-agent'
extract_re+='|eval[^|]*grep[^|]*\^[A-Za-z_][A-Za-z0-9_]*='
hits="$(cd "$REPO" && grep -nE "$extract_re" tests/*.sh | grep -v '^tests/build\.sh:' \
  | grep -vE '^tests/release\.sh:[0-9]+:.*\^VERSION=' || true)"
eq "no tests/*.sh uses sed/grep to extract from pr-agent" "$hits" ""
cat >"$T/fx/extract.sh" <<'EOF'
eval "$(sed -n '/^me()/,/^}/p' pr-agent)"
sed -n '/^map_init/,/^}/p' "$P"
sed -n '/^one_liner()/p' pr-agent
sed -n "/^PR_JQ='/,/'$/p" pr-agent
x="$(grep '^me()' pr-agent)"
x="$(grep "^me()" "$P")"
x="$(grep '^PR_JQ=' pr-agent)"
eval "$(grep '^PR_JQ=' "$P")"
eval "$(grep "^PR_JQ=" pr-agent)"
EOF
cat >"$T/fx/extract-negative.sh" <<'EOF'
grep -q '^CFG_BOTS=' "$S/config"
out="$(./pr-agent config | grep '^MODEL=')"
grepcount="$(grep -c '^CFG_MODEL=' "$D/config" || true)"
EOF
eq "the guard catches sed, grep, quote and global extraction variants" \
  "$(grep -cE "$extract_re" "$T/fx/extract.sh" || true)" "9"
eq "the guard ignores legitimate anchored greps" \
  "$(grep -cE "$extract_re" "$T/fx/extract-negative.sh" || true)" "0"

echo
echo "build: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
