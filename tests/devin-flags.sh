#!/usr/bin/env bash
# Module-sourcing fixtures for devin_flags: exact flag emission and ordering,
# including the deliberate whitespace/word-splitting failure mode documented for
# unvalidated env-passed MODEL values. Bash only — no devin invocation.
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# funcs.sh -> the module under test, sourced from src/ (tests/lib.sh src_load);
# callers set inputs (STATE_DIR, PERM_MODE, …) before sourcing it and define
# stubs after, since sourcing redefines every 120-agent.sh function
printf '. %q\nsrc_load agent\n' "$REPO/tests/lib.sh" >"$T/funcs.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1 — $2"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1" "got $(printf '%s' "$2" | sed -n l) want $(printf '%s' "$3" | sed -n l)"; }

emit() { # perm-mode sandbox model -> devin_flags stdout
  ( PERM_MODE="$1" SANDBOX="$2" MODEL="$3"
    . "$T/funcs.sh"
    devin_flags )
}

split_argv() { # perm-mode sandbox model -> argv after the call sites' intentional unquoted $flags expansion
  ( PERM_MODE="$1" SANDBOX="$2" MODEL="$3"
    . "$T/funcs.sh"
    flags="$(devin_flags)"
    # shellcheck disable=SC2086
    set -- $flags
    printf '<%s>\n' "$@" )
}

echo "devin_flags: emission and ordering"

eq "empty MODEL emits no model flag" \
  "$(emit dangerous 0 '')" \
  "$(printf '%s\n' '--permission-mode' 'dangerous')"

eq "pin emits verbatim model pair" \
  "$(emit dangerous 0 swe)" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '--model' 'swe')"

eq "sandbox ordering without a pin" \
  "$(emit dangerous 1 '')" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '--sandbox')"

eq "model precedes sandbox" \
  "$(emit normal 1 'gemini-4-neon-high')" \
  "$(printf '%s\n' '--permission-mode' 'normal' '--model' 'gemini-4-neon-high' '--sandbox')"

echo "devin_flags: whitespace values fail loudly downstream — never silently"

eq "whitespace value is emitted as one flag payload line" \
  "$(emit dangerous 0 'bad model')" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '--model' 'bad model')"

eq "use-site expansion word-splits whitespace into garbled argv" \
  "$(split_argv dangerous 0 'bad model')" \
  "$(printf '%s\n' '<--permission-mode>' '<dangerous>' '<--model>' '<bad>' '<model>')"

echo "devin_flags: run_agent uses the same emission on fresh and resume paths"

mkdir -p "$T/wt"
printf 'fix the review findings\n' >"$T/prompt"
cat >"$T/devin" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" >>"$T/devin.args"
exit 0
EOF
chmod +x "$T/devin"

run_agent_case() { # label session-id model -> devin argv, one argument per line
  ( label="$1" SESSION="$2" MODEL="$3"
    rm -f "$T/devin.args"
    STATE_DIR="$T/state-$label"; mkdir -p "$STATE_DIR/logs" "$STATE_DIR/running"
    LOG_FILE="$STATE_DIR/watch.log"
    DEVIN_BIN="$T/devin" PERM_MODE=dangerous SANDBOX=0
    export STATE_DIR LOG_FILE DEVIN_BIN PERM_MODE SANDBOX MODEL SESSION
    . "$T/funcs.sh"
    pr_info() { printf '%s\n' main; }
    repo() { printf '%s\n' owner/repo; }
    ensure_worktree() { printf '%s\n' "$T/wt"; }
    map_set() { :; }
    map_del() { :; }
    map_get() { [ "$2" = session_id ] && printf '%s\n' "$SESSION"; }
    sync_worktree() { :; }
    log() { :; }
    session_ids() { :; }
    new_session_id() { :; }
    run_agent 7 "$T/prompt" >/dev/null 2>&1 || true
    cat "$T/devin.args" 2>/dev/null || true )
}

eq "resume argv carries the pin before -r" \
  "$(run_agent_case resume sess-1 pin-model)" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '--model' 'pin-model' '-r' 'sess-1' '-p' 'fix the review findings')"

eq "fresh argv carries the pin before -p" \
  "$(run_agent_case fresh '' pin-model)" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '--model' 'pin-model' '-p' 'fix the review findings')"

eq "fresh argv omits the flag pair when unpinned" \
  "$(run_agent_case fresh-unpinned '' '')" \
  "$(printf '%s\n' '--permission-mode' 'dangerous' '-p' 'fix the review findings')"

echo "devin-flags: running markers publish through the atomic helper"

mkdir -p "$T/state-atomic/running" "$T/mvbin"
cat >"$T/mvbin/mv" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/mv.calls"
i=0
while [ ! -f "$T/mv.release" ] && [ "\$i" -lt 2000 ]; do
  sleep 0.01
  i=\$((i+1))
done
exec /bin/mv "\$@"
EOF
chmod +x "$T/mvbin/mv"
(
  env -i PATH="$T/mvbin:/usr/bin:/bin" STATE_DIR="$T/state-atomic" bash -c '
    set -euo pipefail
    . "'"$T"'/funcs.sh"
    write_running_marker 7 123 456 new
  '
) >/dev/null 2>&1 &
atomic_writer=$!
i=0
while [ ! -f "$T/mv.calls" ] && [ "$i" -lt 1000 ]; do
  sleep 0.01
  i=$((i+1))
done
atomic_seen=no-mv
if [ -f "$T/mv.calls" ]; then
  if [ -f "$T/state-atomic/running/7" ]; then
    atomic_seen="present:$(cat "$T/state-atomic/running/7" 2>/dev/null || true)"
  else
    atomic_seen=missing
  fi
fi
touch "$T/mv.release"
atomic_rc=0; wait "$atomic_writer" || atomic_rc=$?
eq "atomic publish uses mv"      "1" "$([ -s "$T/mv.calls" ] && echo 1 || echo 0)"
eq "marker absent during atomic move" "missing" "$atomic_seen"
eq "atomic publish rc"           "0" "$atomic_rc"
eq "atomic marker content"       "$(cat "$T/state-atomic/running/7" 2>/dev/null || true)" "123 456 new"
eq "no temporary marker residue" "0" "$(find "$T/state-atomic/running" -name '.tmp.*' -print | wc -l | tr -d ' ')"

echo
echo "devin-flags: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
