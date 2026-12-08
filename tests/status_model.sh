#!/usr/bin/env bash
# Fixtures for status_model_lookup's pin/live-default/sessions-evidence chain.
# Drives _gather against a scratch state dir + stubbed gh with a real sqlite
# sessions index and an isolated HOME. Asserts: exact session-id + worktree
# fallback matching, selected-model/router truthfulness ('adaptive' stays
# 'adaptive'), live CLI-default precedence and drift refresh (including XDG
# relocation and JSONC comment/trailing-comma tolerance), pin authority
# (including probe-seam skip + header extras; control-only pins fall through),
# model-switch/session-reset refresh, canonicalized dirs, repo-dir fallback,
# cross-repo isolation, safe unknowns for missing/corrupt/old-schema sources,
# and read-only acquisition.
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

if ! command -v sqlite3 >/dev/null 2>&1; then
  echo "status_model: no sqlite3 — skipping (the adapter reports unknown without it)"
  exit 0
fi

PR_AGENT_STATE_DIR="$(mktemp -d /tmp/pr-agent-mdl-state.XXXXXX)"; export PR_AGENT_STATE_DIR
export PR_AGENT_REPO=test/mdl PR_AGENT_UPDATE_CHECK=0
G="$(mktemp -d /tmp/pr-agent-mdl-gh.XXXXXX)"
R="$(mktemp -d /tmp/pr-agent-mdl-repo.XXXXXX)"
WT_A="$(mktemp -d /tmp/pr-agent-mdl-wtA.XXXXXX)"
WT_B="$(mktemp -d /tmp/pr-agent-mdl-wtB.XXXXXX)"
WT_C="$(mktemp -d /tmp/pr-agent-mdl-wtC.XXXXXX)"
WT_LREAL="$(mktemp -d /tmp/pr-agent-mdl-wtLR.XXXXXX)"
H="$(mktemp -d /tmp/pr-agent-mdl-home.XXXXXX)"
export HOME="$H"   # hermetic: the live Devin default comes only from configs written below
trap 'rm -rf "$PR_AGENT_STATE_DIR" "$G" "$R" "$WT_A" "$WT_B" "$WT_C" "$WT_LREAL" "$H"' EXIT

# stub gh — `pr list` prints $GH_STUB_LIST; everything else stays quiet
cat >"$G/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in pr) [ "$2" = list ] && printf '%s\n' "${GH_STUB_LIST:-}" ;; esac
exit 0
STUB
chmod +x "$G/gh"
export PATH="$G:$PATH"
unset PR_AGENT_MODEL_LOOKUP   # these fixtures exercise the real adapter, not the probe seam
unset PR_AGENT_MODEL          # nor an ambient pin — pin cases pass it explicitly below
unset PR_AGENT_DEVIN_CONFIG   # nor an ambient config override — the isolated HOME is authoritative
unset XDG_CONFIG_HOME         # nor an ambient XDG relocation — XDG cases pass it explicitly below
export PR_AGENT_MODEL_TIMEOUT=60   # these fixtures test correctness, not the refresh bound

echo "status_model: JSONC normalization is string- and path-safe"

# jsonc LIB -> the JSONC strippers, sourced from src/180-status.sh in the
# caller's (already cd'd) subshell; scratch STATE_DIR first — the module
# derives STATUS_* paths from it at source time
jsonc() { STATE_DIR="$G/jsonc-state"; . "$1"; src_load status; }
LIB="$PWD/tests/lib.sh"
printf '%s\n' '{"agent":{"model":"dash-config",},}' >"$G/-jsonc-dash"
JSONC_DASH="$(cd "$G" && jsonc "$LIB" && jsonc_strip_comments -jsonc-dash | jsonc_strip_trailing_commas | jq -r '.agent.model' || true)"
check "dash-prefixed config path read" "dash-config" "$JSONC_DASH"
printf '%s\n' '{"agent":{"model":"x"},"flag":tr/*x*/ue}' >"$G/jsonc-invalid"
JSONC_BAD="$(cd "$G" && jsonc "$LIB" && jsonc_strip_comments jsonc-invalid || true)"
case "$JSONC_BAD" in *"tr ue"*) got=kept-separate;; *) got="$JSONC_BAD";; esac
check "block comment remains whitespace" "kept-separate" "$got"

# WT_LINK exercises the pwd -P rescue: the map holds the symlinked spelling
# while the sessions index records the canonical dir
WT_LINK="$G/wt-link"; ln -s "$WT_LREAL" "$WT_LINK"
WT_LCANON="$(cd "$WT_LREAL" && pwd -P)"

git -C "$R" init -q
R="$(cd "$R" && pwd -P)"

D="$PR_AGENT_STATE_DIR/repos/test__mdl"
mkdir -p "$D"
echo "test/mdl" >"$D/repo"
echo "alice"    >"$D/me"
echo "all"      >"$D/targets"
echo "$R"       >"$D/repo_dir"

cat >"$D/map.json" <<EOF
{"prs":{"1":{},
        "2":{"session_id":"sess-fixed","worktree":"$WT_A"},
        "3":{"session_id":"sess-adaptive","worktree":"$WT_B"},
        "4":{"session_id":"sess-foreign","worktree":"$WT_A"},
        "5":{"session_id":"sess-empty","worktree":"$WT_B"},
        "6":{"session_id":"sess-link","worktree":"$WT_LINK"},
        "7":{"session_id":"sess-repo"},
        "8":{"session_id":"sess-switch","worktree":"$WT_C"},
        "9":{"session_id":"sess-long","worktree":"$WT_C"}}}
EOF

# the sessions index — same table shape the CLI ships (model is initial-schema)
DB="$G/sessions.db"; export PR_AGENT_SESSIONS_DB="$DB"
sqlite3 "$DB" <<EOF
CREATE TABLE sessions (id TEXT PRIMARY KEY, working_directory TEXT NOT NULL,
  backend_type TEXT NOT NULL, model TEXT NOT NULL, agent_mode TEXT NOT NULL,
  created_at INTEGER NOT NULL, last_activity_at INTEGER NOT NULL);
INSERT INTO sessions VALUES
  ('sess-fixed',   '$WT_A',           'w', 'swe-2-max',        'bypass', 1, 10),
  ('sess-adaptive','$WT_B',           'w', 'adaptive',         'bypass', 1, 10),
  ('sess-foreign', '/somewhere/else', 'w', 'claude-opus-5-5',  'bypass', 1, 10),
  ('sess-empty',   '$WT_B',           'w', '',                 'bypass', 1, 10),
  ('sess-link',    '$WT_LCANON',      'w', 'swe-1-6-fast',     'bypass', 1, 10),
  ('sess-repo',    '$R',              'w', 'gpt-6-luna-medium','bypass', 1, 10),
  ('sess-switch',  '$WT_C',           'w', 'swe-2-medium',     'bypass', 1, 10),
  ('sess-long',    '$WT_C',           'w', 'swe-2-ultra-max-experimental-2000', 'bypass', 1, 10);
EOF

mdl() { jq -r --argjson n "$1" '.prs[] | select(.n == $n) | .model' "$SNAP"; }

echo "status_model: verified rows report the session's selected model or router"

dbsum="$(md5 -q "$DB")"
SNAP="$(mktemp "$G/snap.XXXXXX")"
./pr-agent _gather 0 >"$SNAP"
check "snapshot parses"           "1"   "$(jq -e 'type == "object"' "$SNAP" >/dev/null && echo 1 || echo 0)"
check "fixed model reported"      "swe-2-max"         "$(mdl 2)"
check "router stays adaptive"     "adaptive"          "$(mdl 3)"
check "foreign dir isolated"      ""                  "$(mdl 4)"
check "empty model -> unknown"    ""                  "$(mdl 5)"
check "canonicalized wt rescued"  "swe-1-6-fast"      "$(mdl 6)"
check "repo-dir fallback"         "gpt-6-luna-medium" "$(mdl 7)"
check "pre-switch model"          "swe-2-medium"      "$(mdl 8)"
check "long id kept whole"        "swe-2-ultra-max-experimental-2000" "$(mdl 9)"
check "cache file: pr line"       "2 swe-2-max"       "$(awk '$1 == 2' "$D/status_models")"
check "index never written"       "$dbsum"            "$(md5 -q "$DB")"

FRAME="$(./pr-agent _layout "$SNAP" 160)"
check_in "no-session shows em dash"  "$FRAME" "—"
check_in "no-evidence shows unknown" "$FRAME" "unknown"
check_in "long model id reachable"   "$FRAME" "swe-2-ultra-max-experimental-2000"

echo "status_model: switches and resets refresh with the source"

sqlite3 "$DB" "UPDATE sessions SET model = 'claude-opus-5-5-max' WHERE id = 'sess-switch'"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "model switch reflected"    "claude-opus-5-5-max" "$(mdl 8)"

jq '.prs["8"].session_id = "sess-gone"' "$D/map.json" >"$D/map.tmp" && mv "$D/map.tmp" "$D/map.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "session reset drops model" ""                  "$(mdl 8)"

echo "status_model: unusable sources degrade to unknown — never a stall, never a write"

PR_AGENT_SESSIONS_DB="$G/missing.db" ./pr-agent _gather 0 >"$SNAP"
check "missing index -> unknown"  ""                  "$(mdl 2)"

echo "this is not sqlite" >"$G/corrupt.db"
PR_AGENT_SESSIONS_DB="$G/corrupt.db" ./pr-agent _gather 0 >"$SNAP"
check "corrupt index -> unknown"  ""                  "$(mdl 2)"

sqlite3 "$G/old.db" "CREATE TABLE sessions (id TEXT PRIMARY KEY, working_directory TEXT NOT NULL)"
PR_AGENT_SESSIONS_DB="$G/old.db" ./pr-agent _gather 0 >"$SNAP"
check "old schema -> unknown"     ""                  "$(mdl 2)"

mkdir -p "$G/bad" && printf '#!/usr/bin/env bash\nexit 1\n' >"$G/bad/sqlite3" && chmod +x "$G/bad/sqlite3"
PR_AGENT_SESSIONS_DB="$DB" PATH="$G/bad:$G:$PATH" ./pr-agent _gather 0 >"$SNAP"
check "failing sqlite3 -> unknown" ""                 "$(mdl 2)"

echo "status_model: the live Devin CLI default answers before sessions evidence"

mkdir -p "$H/.config/devin"
printf '%s\n' '{"agent":{"model":"cli-default"}}' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "cli default reported"        "cli-default"       "$(mdl 2)"
check "cli default covers foreign row" "cli-default"    "$(mdl 4)"
check "cli default covers empty evidence" "cli-default" "$(mdl 5)"
check "cli default covers repo fallback" "cli-default"  "$(mdl 7)"
check "cli default cache line"      "2 cli-default"     "$(awk '$1 == 2' "$D/status_models")"

printf '%s\n' '{"agent":{"model":"adaptive"}}' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "live default drift refresh"  "adaptive"          "$(mdl 2)"
check "router default stays adaptive" "adaptive"        "$(mdl 3)"

mkdir -p "$G/xdg/devin"
printf '%s\n' '{"agent":{"model":"xdg-default"}}' >"$G/xdg/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"
XDG_CONFIG_HOME="$G/xdg" ./pr-agent _gather 0 >"$SNAP"
check "XDG config home default reported" "xdg-default" "$(mdl 2)"

PR_AGENT_DEVIN_CONFIG="$G/no-such-devin-config" ./pr-agent _gather 0 >"$SNAP"
check "explicit missing config override falls back" "swe-2-max" "$(mdl 2)"

cat >"$H/.config/devin/config.json" <<'EOF'
// user config
{
  // Agent behavior
  "agent": {
    "model": "jsonc-default" // inline comment
  },
  /* block
     comment *
/
  "mcpServers": {
    "remote": {
      "url": "https://mcp.example.com//not-a-comment",
      "note": "escaped \" // still inside the string",
      "block": "/* not a comment inside a string */",
    },
  },
}
EOF
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "JSONC config default reported" "jsonc-default" "$(mdl 2)"
check "JSONC config covers foreign row" "jsonc-default" "$(mdl 4)"

echo "status_model: unreadable CLI config falls back to sessions evidence"

printf '%s\n' 'this is not json' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "malformed config falls back" "swe-2-max"         "$(mdl 2)"
check "malformed keeps router evidence" "adaptive"      "$(mdl 3)"
printf '%s\n' '{}' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "missing key falls back"      "swe-2-max"         "$(mdl 2)"
check "missing key keeps repo evidence" "gpt-6-luna-medium" "$(mdl 7)"

jq -n '{agent:{model:"weird\u001fmodel"}}' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "config control bytes stripped" "weirdmodel"      "$(mdl 2)"
jq -n '{agent:{model:"line1\nline2"}}' >"$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "config newline truncated like sqlite evidence" "line1" "$(mdl 2)"

printf '%s\n' '{"agent":{"model":"cli-default"}}' >"$H/.config/devin/config.json"
chmod 000 "$H/.config/devin/config.json"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
chmod 600 "$H/.config/devin/config.json"
check "unreadable config falls back" "swe-2-max"        "$(mdl 2)"

echo "status_model: a MODEL pin is authoritative and skips evidence probes"

printf '%s\n' '# pr-agent config v2' 'CFG_MODEL=saved-pin' >"$D/config"
SNAP="$(mktemp "$G/snap.XXXXXX")"; ./pr-agent _gather 0 >"$SNAP"
check "saved pin reported"          "saved-pin"         "$(mdl 2)"
check "saved pin reaches header"    "true" "$(jq -r '.cfg.extras | contains("· model saved-pin")' "$SNAP")"

cat >"$G/probe" <<EOF
#!/usr/bin/env bash
echo called >>"$G/probe.called"
printf 'probe-model\n'
EOF
chmod +x "$G/probe"
rm -f "$G/probe.called"
SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=pin-x PR_AGENT_MODEL_LOOKUP="$G/probe" PR_AGENT_SESSIONS_DB="$G/no-such-pin.db" ./pr-agent _gather 0 >"$SNAP"
check "env pin beats saved pin"     "pin-x"             "$(mdl 2)"
check "pin covers reset session"    "pin-x"             "$(mdl 8)"
check "pin skips the probe seam"    ""                  "$(cat "$G/probe.called" 2>/dev/null)"
check "pin returned with no db"     "pin-x"             "$(mdl 2)"
check "pin reaches header extras"   "true" "$(jq -r '.cfg.extras | contains("· model pin-x")' "$SNAP")"
check "pin cache line"              "2 pin-x"           "$(awk '$1 == 2' "$D/status_models")"

SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=swe PR_AGENT_SESSIONS_DB="$G/no-such-alias.db" ./pr-agent _gather 0 >"$SNAP"
check "short alias pin stays verbatim" "swe"            "$(mdl 2)"

SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=$'pin\x1f-model' ./pr-agent _gather 0 >"$SNAP"
check "pin control bytes stripped"  "pin-model"         "$(mdl 2)"
check "pin header strips control bytes" "true" "$(jq -r '.cfg.extras | contains("· model pin-model")' "$SNAP")"
check "pin cache strips control bytes" "2 pin-model"    "$(awk '$1 == 2' "$D/status_models")"

rm -f "$G/probe.called"
SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=$'\x1f' PR_AGENT_MODEL_LOOKUP="$G/probe" ./pr-agent _gather 0 >"$SNAP"
check "control-only pin falls through" "probe-model"    "$(mdl 2)"
check "control-only pin reaches probe" "8"              "$(grep -c '^called$' "$G/probe.called" 2>/dev/null || true)"
check "control-only pin not in header" "false" "$(jq -r '.cfg.extras | contains("· model")' "$SNAP")"
check "control-only pin uses fallback cache" "2 probe-model" "$(awk '$1 == 2' "$D/status_models")"

SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=$'\x1f' PR_AGENT_SESSIONS_DB="$G/no-such-control.db" ./pr-agent _gather 0 >"$SNAP"
check "control-only pin reaches live default" "cli-default" "$(mdl 2)"
check "live-default fallback leaves header unpinned" "false" "$(jq -r '.cfg.extras | contains("· model")' "$SNAP")"

SNAP="$(mktemp "$G/snap.XXXXXX")"
PR_AGENT_MODEL=$'pin\x1f-model' ./pr-agent _gather 0 >"$SNAP"
check "unmapped snapshot model empty" ""                "$(mdl 1)"
FRAME="$(./pr-agent _layout "$SNAP" 160)"
check_in "pinned model renders"        "$FRAME" "pin-model"
check_in "unmapped record keeps em dash" "$FRAME" "—"

echo
if [ "$fail" -eq 0 ]; then echo "status_model: all checks passed"; else echo "status_model: FAILURES"; exit 1; fi
