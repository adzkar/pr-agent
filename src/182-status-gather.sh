# --- status gather ----------------------------------------------------------------
status_prs() { # -> PR numbers shown in status, most recent activity first: watch targets ∪ agent history
  local want map f; local -a files=()
  want="$( { targets | tr ' ' '\n'; jq -r '.prs | keys[]' "$MAP_FILE" 2>/dev/null || true; } \
           | { grep -E '^[0-9]+$' || true; } | sort -un )"
  [ -n "$want" ] || return 0
  for f in "$PRS_EXTRA" "$PRS_CACHE"; do [ -f "$f" ] && files+=( "$f" ); done
  map="$(map_prs_json)"
  { [ "${#files[@]}" -gt 0 ] && cat "${files[@]}" || true; } | jq -rs \
    --arg want "$want" --argjson map "$map" '
    (map({key: (.number | tostring), value: .updated}) | from_entries) as $upd
    | $map as $m
    | [ $want | split("\n")[] | select(length > 0) | tonumber ]
    | map(. as $n | ($n | tostring) as $k
        | { n: $n,
            t: ([ $upd[$k], $m[$k].last_seen_ts,
                  ($m[$k].last_run_at | tonumber? | todate?) ]
                | map(select(. != null)) | max // "") })
    | sort_by(.t) | reverse | .[].n'
}

prs_cache_cat() { # file-out -> the PR caches concatenated into file-out (list first, extras
                  # second — the priority order pr_info reads them in) for one batched jq
                  # pass; both files may be absent, empty output is valid input for it
  { [ -f "$PRS_CACHE" ] && cat "$PRS_CACHE" || true
    [ -f "$PRS_EXTRA" ] && cat "$PRS_EXTRA" || true; } >"$1"
}

status_prs_states() { # ordered-prs -> "pr state" lines in that order, one jq pass — the
                      # batched replacement for per-PR pr_info state lookups (empty state
                      # when the cache has no object, exactly as a pr_info miss reads)
  local cf; cf="$(mktemp)"
  prs_cache_cat "$cf"
  jq -r -n --arg order "$1" --slurpfile cache "$cf" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | ($cache | reverse | map({key: (.number | tostring), value: .}) | from_entries) as $cby
    | $nums[] | . as $n | ($cby[($n | tostring)] // {}) as $c
    | "\($n) \($c.state // "")"' 2>/dev/null || true
  rm -f "$cf"
}

worker_tree() { # pid -> live descendants of pid, deepest first (pgrep -P walk).
                # Collect while the worker still parents them — once it dies the
                # children reparent to launchd and become invisible to -P.
  local c
  for c in $(pgrep -P "$1" 2>/dev/null || true); do
    worker_tree "$c"; echo "$c"
  done
  return 0
}

worker_kill() { # pid -> cancel a dashboard-owned worker subtree and reap the
                # worker: collect descendants first (the worker still anchors
                # them), TERM the lot, resweep for anything forked mid-kill,
                # then wait. Only pids collected while parented to the worker
                # are touched — never watcher/agent processes.
  local p="$1" kids i
  for i in 1 2; do
    kids="$(worker_tree "$p")"
    [ -n "$kids" ] && kill -TERM $kids 2>/dev/null || true
    kill -TERM "$p" 2>/dev/null || true
  done
  kids="$(worker_tree "$p")"
  [ -n "$kids" ] && kill -KILL $kids 2>/dev/null || true
  wait "$p" 2>/dev/null || true
  return 0
}

run_bounded() { # secs cmd... -> run cmd as a background child bounded at secs;
                # rc = the command's rc, 124 when the deadline TERM'd its
                # subtree. BSD-safe — sleep+kill+wait, no GNU timeout needed.
                # The killer's fds are detached: it must never inherit a
                # command-substitution capture pipe — a held-open pipe blocks
                # the caller's read, and its orphaned sleep would leak it for
                # the full bound.
  local secs="$1" pid rc=0 killer; shift
  "$@" & pid=$!
  ( sleep "$secs"; worker_kill "$pid" ) </dev/null >&- 2>&- &
  killer=$!
  wait "$pid" 2>/dev/null || rc=$?    # || — a TERM'd bound-out command returns
  worker_kill "$killer"   # reaps the sleeper too — a bare kill orphans it mid-sleep
                          # >128 and set -e must not abort the caller on it
  [ "$rc" -gt 128 ] && return 124
  return "$rc"
}

snapshot_valid() { # file -> 0 when the snapshot is complete enough to paint —
                   # the gate every stage transition uses so a partial snapshot
                   # is never published or laid out.
  jq -e '(.v == 1) and (.now | type == "number") and (.repo | type == "string")
         and (.watcher | type == "object") and (.cfg | type == "object")
         and (.prs | type == "array") and (.activity | type == "array")' \
    "$1" >/dev/null 2>&1
}

status_pending_count() { # pr -> unprocessed-feedback count as status reports it — never creates or
                         # rewrites seen/<pr> (the watcher owns those): when the marker is absent
                         # the legacy last_seen_ts cutoff is applied in memory, exactly the keys
                         # seed_seen would have written
  local pr="$1" all seen cutoff n=0
  all="$(mktemp)"
  if fetch_feedback "$pr" >"$all" 2>/dev/null; then
    seen="$STATE_DIR/seen/$pr"
    if [ ! -f "$seen" ]; then
      seen="$(mktemp)"
      cutoff="$(map_get "$pr" last_seen_ts 2>/dev/null || true)"
      if [ -n "$cutoff" ]; then jq -r --arg c "$cutoff" 'select(.ts <= $c) | .key' "$all" >"$seen"; fi
    fi
    n="$(filter_feedback "$pr" "$all" "$seen" | wc -l | tr -d ' ')"
    if [ "$seen" != "$STATE_DIR/seen/$pr" ]; then rm -f "$seen"; fi
  fi
  rm -f "$all"
  echo "${n:-0}"
}

refresh_status_pending() { # ttl -> recount unprocessed feedback per open PR unless younger than ttl.
                           # Each PR's three-endpoint fetch runs under run_bounded: a PR
                           # that can't finish inside PR_AGENT_PENDING_TIMEOUT seconds
                           # keeps its prior count line, so one stalled endpoint can't
                           # hold the whole phase hostage; the file still publishes
                           # atomically (tmp+mv) — a killed phase keeps the old counts.
                           # status_pending.ts stamps only a fully-recounted rebuild:
                           # a bound-out republishes a carried count behind a fresh
                           # mtime, so mtime can't measure data freshness — the stamp
                           # stays behind and the footer's age note can still fire.
  if [ -f "$STATUS_PENDING" ] && [ $(( $(date +%s) - $(stat -f %m "$STATUS_PENDING") )) -lt "$1" ]; then return 0; fi
  local tmp pr n bound full=1 state; tmp="$(mktemp)"
  bound="${PR_AGENT_PENDING_TIMEOUT:-15}"
  [[ "$bound" =~ ^[0-9]+$ ]] || bound=15; bound=$((10#$bound)); [ "$bound" -lt 1 ] && bound=15
  # state lookup once per refresh, not twice per PR — a merged/closed skip must
  # not cost two jq re-parses of the cache each (the list order is unchanged:
  # the pairs arrive in status_prs order and the published file keeps it)
  while read -r -u3 pr state; do
    [ -n "$pr" ] || continue
    if [ "$state" = "CLOSED" ] || [ "$state" = "MERGED" ]; then continue; fi
    if ! n="$(run_bounded "$bound" status_pending_count "$pr")"; then
      n="$(awk -v n="$pr" '$1 == n { print $2; exit }' "$STATUS_PENDING" 2>/dev/null)"   # prior count stands
      full=0
    fi
    echo "$pr ${n:-0}" >>"$tmp"
  done 3<<<"$(status_prs_states "${STATUS_PR_ORDER:-$(status_prs)}")"
  mv "$tmp" "$STATUS_PENDING"
  if [ "$full" -eq 1 ]; then date +%s >"$STATUS_PENDING_TS" 2>/dev/null || true; fi
}

devin_config_path() { # -> the Devin CLI config path read for model resolution
  echo "${PR_AGENT_DEVIN_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/devin/config.json}"
}

jsonc_strip_comments() { # file -> JSONC on stdout with comments as whitespace, strings preserved
                         # Devin CLI configs are JSONC. The scan is string-aware so
                         # comment-looking text inside values ("https://…", escaped
                         # quotes, literal /*…*/) survives; bare awk keeps this BSD-only.
                         # stdin (not an argv operand) keeps even a `-…` relative path safe.
  awk '
    { text = text $0 "\n" }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        ch = substr(text, i, 1)
        nxt = substr(text, i + 1, 1)
        if (in_block) {
          if (ch == "*") {
            j = i + 1
            look = substr(text, j, 1)
            while (look == " " || look == "\t" || look == "\n" || look == "\r") {
              j++
              look = substr(text, j, 1)
            }
            if (look == "/") { in_block = 0; i = j }
          }
          continue
        }
        if (in_string) {
          printf "%s", ch
          if (escaped) escaped = 0
          else if (ch == "\\") escaped = 1
          else if (ch == "\"") in_string = 0
          continue
        }
        if (ch == "\"") { in_string = 1; printf "%s", ch; continue }
        if (ch == "/" && nxt == "/") {
          while (i <= n && substr(text, i, 1) != "\n") i++
          i--
          continue
        }
        if (ch == "/" && nxt == "*") { printf " "; in_block = 1; i++; continue }
        printf "%s", ch
      }
    }
  ' <"$1"
}

jsonc_strip_trailing_commas() { # stdin -> JSONC on stdout with trailing object/array commas removed
                                # Devin's JSONC reader accepts trailing commas, which jq
                                # rejects. Comments are already whitespace when this runs;
                                # the scan remains string-aware so commas/braces inside
                                # values are preserved byte-for-byte.
  awk '
    { text = text $0 "\n" }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        ch = substr(text, i, 1)
        if (in_string) {
          printf "%s", ch
          if (escaped) escaped = 0
          else if (ch == "\\") escaped = 1
          else if (ch == "\"") in_string = 0
          continue
        }
        if (ch == "\"") { in_string = 1; printf "%s", ch; continue }
        if (ch == ",") {
          j = i + 1
          while (j <= n) {
            look = substr(text, j, 1)
            if (look != " " && look != "\t" && look != "\n" && look != "\r") break
            j++
          }
          look = substr(text, j, 1)
          if (look == "}" || look == "]") continue
        }
        printf "%s", ch
      }
    }
  '
}

devin_default_model() { # -> DEVIN_CFG_MODEL: the Devin CLI's configured default
                        # model ('' = unreadable), read offline and memoized in the
                        # caller's process. status_models_collect hoists one read
                        # out of the per-row loop and refresh_status_models supplies
                        # the outer bound/cache, so a malformed or missing config
                        # degrades to sessions-index evidence.
  local cfg="$(devin_config_path)"
  if [ -z "${DEVIN_CFG_PROBED:-}" ]; then
    DEVIN_CFG_PROBED=1
    DEVIN_CFG_MODEL=''
    if [ -f "$cfg" ]; then
      DEVIN_CFG_MODEL="$(jsonc_strip_comments "$cfg" 2>/dev/null \
        | jsonc_strip_trailing_commas 2>/dev/null \
        | jq -r '.agent.model // empty | strings' 2>/dev/null \
        | head -1 | tr -d '[:cntrl:]' || true)"
    fi
  fi
  return 0
}

sessions_db_path() { # -> the Devin CLI sessions index the MODEL column reads
  echo "${PR_AGENT_SESSIONS_DB:-${XDG_DATA_HOME:-$HOME/.local/share}/devin/cli/sessions.db}"
}

sessions_db_ok() { # -> 0 when the sessions index is usable: sqlite3 present, the
                   # file opens read-only, and sessions.model exists (the column
                   # ships in the CLI's initial schema — the SELECT is the schema
                   # check). Probed once per process; the verdict can't change
                   # mid-collect.
  case "$SESSIONS_DB_OK" in 0) return 0;; 1) return 1;; esac
  SESSIONS_DB_OK=1
  [ -f "$(sessions_db_path)" ] || return 1
  command -v sqlite3 >/dev/null 2>&1 || return 1
  sqlite3 -readonly "$(sessions_db_path)" 'SELECT model FROM sessions LIMIT 0' \
    >/dev/null 2>&1 && SESSIONS_DB_OK=0
  [ "$SESSIONS_DB_OK" = 0 ]
}

status_model_lookup() { # pr session_id [pre-read devin default] -> observed model label ('' = unknown).
                        # A non-empty MODEL pin is authoritative and short-circuits
                        # every evidence probe. Otherwise PR_AGENT_MODEL_LOOKUP names
                        # an external probe command (test seam), then the Devin CLI's
                        # live configured default answers for print-mode sessions.
                        # The sessions index is fallback evidence when that config is
                        # unreadable: sessions.model is creation-time state, matched on
                        # the exact mapped session id AND its worktree (repo dir when
                        # none is recorded) so a foreign session can't cross-associate.
                        # refresh_status_models bounds the whole phase, so a hung or
                        # failed source keeps prior evidence and can't stall records.
  local pin
  if [ -n "$MODEL" ]; then
    pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
    [ -n "$pin" ] && { printf '%s\n' "$pin"; return 0; }
  fi
  local probe="${PR_AGENT_MODEL_LOOKUP:-}"
  if [ -n "$probe" ]; then "$probe" "$1" "${2:-}" 2>/dev/null || true; return 0; fi
  local mdl ctx ctx_real
  if [ "$#" -ge 3 ]; then mdl="$3"; else devin_default_model; mdl="$DEVIN_CFG_MODEL"; fi
  if [ -z "$mdl" ] && [ -n "${2:-}" ] && sessions_db_ok; then
    if [ "$#" -ge 4 ]; then ctx="$4"; else ctx="$(map_get "$1" worktree)"; fi
    [ -n "$ctx" ] || ctx="$(repo_dir)"
    ctx_real="$(cd "$ctx" 2>/dev/null && pwd -P || true)"; ctx_real="${ctx_real:-$ctx}"
    mdl="$(sqlite3 -readonly "$(sessions_db_path)" \
      "SELECT model FROM sessions WHERE id='${2//\'/''}' AND working_directory IN ('${ctx//\'/''}','${ctx_real//\'/''}') LIMIT 1" \
      2>/dev/null | head -1 | tr -d '[:cntrl:]' || true)"
  fi
  # source miss → map evidence (passed as $5 when the caller already holds it)
  if [ "$#" -ge 5 ]; then [ -n "$mdl" ] || mdl="$5"
  else [ -n "$mdl" ] || mdl="$(map_get "$1" model)"; fi
  printf '%s\n' "$mdl"
}

status_models_collect() { # -> "pr model" lines for every record carrying a session_id.
                          # A non-empty sanitized MODEL short-circuits lookup before the
                          # probe/db evidence; pinned rows still publish through this same bounded cache shape.
                          # The per-PR map fields come from one jq pass — not a map_get re-parse per key.
  local num sid mdl pin='' cli_default='' wt mm mprs
  [ -n "$MODEL" ] && pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  if [ -z "$pin" ] && [ -z "${PR_AGENT_MODEL_LOOKUP:-}" ]; then
    devin_default_model; cli_default="$DEVIN_CFG_MODEL"   # one config read per collect, not per row
  fi
  mprs="$(map_prs_json)"
  while IFS=$'\x1f' read -r -u3 num sid wt mm; do
    [ -n "$num" ] || continue
    [ -n "$sid" ] || continue
    mdl="$(status_model_lookup "$num" "$sid" "$cli_default" "$wt" "$mm")"
    [ -n "$mdl" ] && echo "$num $mdl"
  done 3<<<"$(jq -r -n --arg order "${STATUS_PR_ORDER:-$(status_prs)}" --argjson mprs "$mprs" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | $mprs as $m
    | $nums[] | . as $n | ($m[($n | tostring)] // {}) as $r
    | "\($n)\u001f\($r.session_id // "")\u001f\($r.worktree // "")\u001f\($r.model // "")"' 2>/dev/null || true)"
  return 0    # an empty list is success — the last loop's [ -n ] isn't the result
}

refresh_status_models() { # ttl -> refresh the session-model cache unless younger than
                          # ttl (status_models: "pr model" lines, published tmp+mv like
                          # the other shared caches). The whole phase is bounded at
                          # PR_AGENT_MODEL_TIMEOUT seconds — a bound-out or failed
                          # phase keeps the prior file, so a slow model source can
                          # never hold back otherwise usable PR data.
  if [ -f "$STATUS_MODELS" ] && [ $(( $(date +%s) - $(stat -f %m "$STATUS_MODELS") )) -lt "$1" ]; then return 0; fi
  local tmp bound; tmp="$(mktemp)"
  bound="${PR_AGENT_MODEL_TIMEOUT:-10}"
  [[ "$bound" =~ ^[0-9]+$ ]] || bound=10; bound=$((10#$bound)); [ "$bound" -lt 1 ] && bound=10
  if run_bounded "$bound" status_models_collect >"$tmp"; then mv "$tmp" "$STATUS_MODELS"
  else rm -f "$tmp"; fi
}

refresh_blocked_flags() { # -> still_blocked re-probe per flagged PR so a freed branch un-stales the display when the watcher is off; rc 2 (indeterminate) keeps the flag
  local pr rc
  for pr in $(jq -r '.prs | to_entries[] | select(.value.worktree_blocked == "1") | .key' "$MAP_FILE" 2>/dev/null || true); do
    rc=0; still_blocked "$pr" || rc=$?
    if [ "$rc" -eq 1 ]; then map_del "$pr" worktree_blocked; map_del "$pr" blocked_logged; map_del "$pr" sig; fi
  done
}

status_records() { # ordered-prs model-pin -> the gather's record rows as jsonl, one jq assembly
                   # pass replacing ~22 subprocess spawns per record (a map.json re-parse per
                   # key, pr_info per lookup, skip_reason per row). jq joins every data source
                   # — cache objects, map fields, pending counts, model lines; bash feeds only
                   # what data can't: kill -0 liveness, lock dirs, and local-time log epochs.
  local order="$1" pin="$2"
  local n marker apid started agent astarted agents='' logruns='' missing collapsed ts ep mprs
  mprs="$(map_prs_json)"
  # liveness per PR — pure builtins except run_lock_live, which only spawns when a
  # lock dir actually exists (none in the common case)
  for n in $order; do
    agent='' astarted=0
    marker="$STATE_DIR/running/$n"
    if [ -f "$marker" ]; then
      read -r apid started _ <"$marker" || apid=''
      if kill -0 "$apid" 2>/dev/null; then agent=working; astarted="${started:-0}"
      else agent=interrupted; fi
    elif run_lock_live "$n"; then agent=reading; fi
    agents+="$n"$'\x1f'"$agent"$'\x1f'"$astarted"$'\n'
  done
  # log-epoch fallback candidates: ordered PRs whose map entry lacks last_run_at.
  # One grep pass collapsed to the last run-finish line per candidate, then one
  # date conversion each — zero spawns when every record carries the map value.
  missing="$(jq -r -n --arg order "$order" --argjson mprs "$mprs" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | $mprs as $m
    | [ $nums[] | . as $n | select((($m[($n | tostring)] // {}).last_run_at // "") == "") ] | join(" ")' \
    2>/dev/null || true)"
  if [ -n "$missing" ]; then
    collapsed="$(grep -E '^\[[0-9: -]+\] PR #[0-9]+: (round .*done|round .*finished|agent run failed)' "$LOG_FILE" 2>/dev/null \
      | awk -v want="$missing" 'BEGIN { nw = split(want, w, " "); for (i = 1; i <= nw; i++) keep[w[i]] = 1 }
          { if (match($0, /PR #[0-9]+/)) { p = substr($0, RSTART + 4, RLENGTH - 4)
              if (p in keep) ts[p] = substr($0, 2, 19) } }
          END { for (p in ts) print p "\t" ts[p] }' 2>/dev/null || true)"
    while IFS=$'\t' read -r -u3 n ts; do
      [ -n "$n" ] || continue
      ep="$(date -j -f '%Y-%m-%d %H:%M:%S' "$ts" +%s 2>/dev/null || true)"
      [ -n "$ep" ] && logruns+="$n"$'\x1f'"$ep"$'\n'
    done 3<<<"$collapsed"
  fi
  local cf pendf=/dev/null mdlf=/dev/null rc=0
  cf="$(mktemp)"; prs_cache_cat "$cf"
  [ -f "$STATUS_PENDING" ] && pendf="$STATUS_PENDING"
  [ -f "$STATUS_MODELS" ] && mdlf="$STATUS_MODELS"
  jq -c -n \
    --arg order "$order" --arg agents "$agents" --arg logruns "$logruns" \
    --arg pin "$pin" --arg maxr "$MAX_ROUNDS" --arg soa "$STOP_ON_APPROVE" \
    --argjson mprs "$mprs" --slurpfile cache "$cf" \
    --rawfile pend "$pendf" --rawfile mdls "$mdlf" '
    ($order | split("\n") | map(select(length > 0) | tonumber)) as $nums
    | ($cache | reverse | map({key: (.number | tostring), value: .}) | from_entries) as $cby
    | $mprs as $m
    | ($pend | split("\n") | map(select(length > 0)) | map(split(" ") | {key: .[0], value: (.[1] // "0")}) | from_entries) as $pby
    | ($mdls | split("\n") | map(select(length > 0)) | reverse
        | map(. as $l | ($l | index(" ")) as $sp | select($sp != null)
            | {key: $l[0:$sp], value: $l[$sp+1:]}) | from_entries) as $mby
    | ($agents | split("\n") | map(select(length > 0) | split("\u001f"))
        | map({key: .[0], value: {a: .[1], s: .[2]}}) | from_entries) as $ag
    | ($logruns | split("\n") | map(select(length > 0) | split("\u001f"))
        | map({key: .[0], value: .[1]}) | from_entries) as $lr
    | ($maxr | tonumber? // 0) as $maxrn
    | [ $nums[] | . as $n | ($n | tostring) as $k
        | ($cby[$k] // {}) as $info
        | ($m[$k] // {}) as $r
        | ($info.state // "") as $state
        | ($info.review // "") as $review
        | (($r.rounds // "0") | tonumber? // 0) as $rounds
        | (if ($state != "") and ($state != "OPEN") then ($state | ascii_downcase)
           elif ($r.paused // "") == "1" then "paused"
           elif ($maxrn > 0) and ($rounds >= $maxrn) then "round limit"
           elif ($soa == "1") and ($review == "APPROVED") then "approved"
           else "" end) as $skip
        | {n: $n,
           state: (if $state == "" then "OPEN" else $state end),
           title: ($info.title // ""),
           review: $review,
           draft: ($info.draft // false),
           updated: ($info.updated // ""),
           pending: (($pby[$k] // "0") | tonumber? // 0),
           rounds: $rounds,
           fail_count: (($r.fail_count // "0") | tonumber? // 0),
           gave_up: ($r.gave_up // ""),
           retry_gave_up: ($r.retry_gave_up // ""),
           worktree_blocked: ($r.worktree_blocked // ""),
           sync_blocked: ($r.sync_blocked // ""),
           sync_pending: ($r.sync_pending // ""),
           skip: $skip,
           agent: ($ag[$k].a // ""),
           agent_started: (($ag[$k].s // "0") | tonumber? // 0),
           session_id: ($r.session_id // ""),
           last_run: ((if ($r.last_run_at // "") != "" then $r.last_run_at else ($lr[$k] // "") end) | tonumber? // 0),
           model: (if $pin != "" then (if ($r.session_id // "") != "" then $pin else "" end)
                   elif ($mby[$k] // "") != "" then $mby[$k]
                   else ($r.model // "") end)}
      ] | .[]' || rc=$?   # || so the temp file is reaped before the failure propagates
  rm -f "$cf"
  return "$rc"
}

# gather -> snapshot -> layout/paint:
#   status_gather ttl — the ONLY side-effecting stage; prints a versioned JSON snapshot on
#     stdout so results cross subshell/worker boundaries explicitly instead of relying on
#     command-substitution globals surviving in the parent. Side effects, all enumerated:
#       refresh_prs / backfill_prs → prs.jsonl, prs_extra.jsonl (locked merge), gh_error
#       refresh_status_pending     → status_pending + status_pending.ts (counts via
#                                    status_pending_count — no seen-marker writes;
#                                    those belong to the watcher)
#       refresh_status_models      → status_models (bounded phase; prior file kept on
#                                    bound-out — model lookups can never stall records)
#       refresh_blocked_flags      → lock-protected worktree_blocked map_dels
#       map_init                   → creates map.json when absent
#     Everything else is a read: map.json, targets, seen/, running/, locks/, watch.log,
#     pid/cycle files. Layout and painting perform none of these.
#   status_layout snap cols [rows [every [meta-out [hoff [voff]]]]] — pure: renders the
#     ANSI frame from the snapshot alone — status_table builds the logical grid into
#     ST_* parts, status_view paints one frame at hoff/voff (empty every = the whole
#     table), status_meta writes the anchor jsonl — no gh/Devin calls, no worktree
#     probes, no config/map/seen writes, so repaints and resizes may repeat it freely.
#   render_status — thin orchestrator: gather to a temp file, then lay it out.

status_gather() { # ttl -> status snapshot (JSON v1) on stdout — see the inventory above
  map_init
  refresh_prs "$1" || true
  STATUS_PR_ORDER="$(status_prs)"   # computed once per gather: the ordering inputs
                                    # (targets, refreshed caches, map timestamps) are
                                    # stable afterwards — the three consumer phases
                                    # otherwise recompute it with 2-3 jq passes each
  refresh_status_pending "$1"
  refresh_status_models "$1"
  refresh_blocked_flags

  local now running=0 pid='' launchd=0 cyc=0 last_cycle=0 t watch_lbl reacts extras='' model_pin=''
  local gh_err=0 upd recs act
  now="$(date +%s)"
  if is_running; then running=1; pid="$(cat "$PID_FILE" 2>/dev/null)"; fi
  [ -f "$LAUNCHD_PLIST" ] && launchd=1
  [ -f "$STATE_DIR/cycle_active" ] && cyc=1
  [ -f "$STATE_DIR/last_cycle" ] && last_cycle="$(cat "$STATE_DIR/last_cycle")"
  t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then watch_lbl="$(scope_label)"; else watch_lbl="$(hash_list "$t")"; fi
  if [ -n "$AUTHOR_FILTER" ]; then reacts="$AUTHOR_FILTER"; else reacts="humans"; [ -n "$EBOTS" ] && reacts+=" + $EBOTS"; fi
  [ "$SANDBOX" = "1" ] && extras+=" · sandbox"
  [ "$CI_TRIGGER" = "1" ] && extras+=" · CI"
  [ "$CONFLICT_TRIGGER" = "1" ] && extras+=" · conflicts"
  [ "$MAIN_SYNC" = "1" ] && extras+=" · main-sync"
  [ -n "$MODEL" ] && model_pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  [ -n "$model_pin" ] && extras+=" · model $model_pin"
  [ -f "$STATE_DIR/gh_error" ] && gh_err=1
  upd="$(pending_update_version || true)"

  recs="$(mktemp)"; act="$(mktemp)"
  local pts=0 mts=0
  if [ -f "$STATUS_PENDING" ]; then
    pts="$(cat "$STATUS_PENDING_TS" 2>/dev/null || true)"   # last full recount —
    [[ "$pts" =~ ^[0-9]+$ ]] || pts="$(stat -f %m "$STATUS_PENDING" 2>/dev/null || echo 0)"   # mtime: pre-stamp cache
  fi
  [ -f "$STATUS_MODELS" ] && mts="$(stat -f %m "$STATUS_MODELS" 2>/dev/null || echo 0)"
  status_records "$STATUS_PR_ORDER" "$model_pin" >"$recs"
  recent_event_groups >"$act"
  jq -n --argjson now "$now" --arg repo "$(repo)" --arg update "$upd" \
    --arg running "$running" --arg pid "$pid" --arg launchd "$launchd" \
    --arg cycle_active "$cyc" --arg last_cycle "$last_cycle" --arg gh_err "$gh_err" \
    --arg watch "$watch_lbl" --arg interval "$INTERVAL" --arg perm_mode "$PERM_MODE" \
    --arg extras "$extras" --arg concurrency "$CONCURRENCY" \
    --arg max_rounds "$MAX_ROUNDS" --arg max_fails "$MAX_FAILS" --arg retry_max "$RETRY_MAX" \
    --arg reacts "$reacts" --arg table_rows "$TABLE_ROWS" --arg activity_lines "$ACTIVITY_LINES" \
    --arg title_w "$TITLE_W" --arg title_lines "$TITLE_LINES" \
    --argjson pending_ts "${pts:-0}" --argjson models_ts "${mts:-0}" \
    --slurpfile prs "$recs" --rawfile activity "$act" \
    '{v: 1, now: $now, repo: $repo, update: $update, gh_error: ($gh_err == "1"),
      pending_ts: $pending_ts, models_ts: $models_ts,
      watcher: {running: ($running == "1"), pid: $pid, launchd: ($launchd == "1"),
                cycle_active: ($cycle_active == "1"),
                last_cycle: ($last_cycle | tonumber? // 0), interval: ($interval | tonumber? // 120)},
      watch: $watch,
      cfg: {perm_mode: $perm_mode, extras: $extras, concurrency: ($concurrency | tonumber? // 2),
            max_rounds: ($max_rounds | tonumber? // 10), max_fails: ($max_fails | tonumber? // 3),
            retry_max: ($retry_max | tonumber? // 3), reacts: $reacts,
            table_rows: ($table_rows | tonumber? // 0), activity_lines: ($activity_lines | tonumber? // 6),
            title_w: ($title_w | tonumber? // 0), title_lines: ($title_lines | tonumber? // 3)},
      prs: $prs,
      activity: ($activity | split("\n") | map(select(length > 0)))}'
  rm -f "$recs" "$act"
}

status_skeleton() { # -> the "loading" snapshot: live watcher/cfg reads, empty
                    # prs/activity, loading:true. status -w paints it through the
                    # normal layout path so the first frame is immediate instead
                    # of waiting on the gather worker. Read-only like the layout
                    # side — the field set mirrors status_gather's jq emission.
  local now running=0 pid='' launchd=0 cyc=0 last_cycle=0 t watch_lbl reacts extras='' model_pin=''
  local gh_err=0 upd
  now="$(date +%s)"
  if is_running; then running=1; pid="$(cat "$PID_FILE" 2>/dev/null)"; fi
  [ -f "$LAUNCHD_PLIST" ] && launchd=1
  [ -f "$STATE_DIR/cycle_active" ] && cyc=1
  [ -f "$STATE_DIR/last_cycle" ] && last_cycle="$(cat "$STATE_DIR/last_cycle")"
  t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then watch_lbl="$(scope_label)"; else watch_lbl="$(hash_list "$t")"; fi
  if [ -n "$AUTHOR_FILTER" ]; then reacts="$AUTHOR_FILTER"; else reacts="humans"; [ -n "$EBOTS" ] && reacts+=" + $EBOTS"; fi
  [ "$SANDBOX" = "1" ] && extras+=" · sandbox"
  [ "$CI_TRIGGER" = "1" ] && extras+=" · CI"
  [ "$CONFLICT_TRIGGER" = "1" ] && extras+=" · conflicts"
  [ "$MAIN_SYNC" = "1" ] && extras+=" · main-sync"
  [ -n "$MODEL" ] && model_pin="$(printf '%s' "$MODEL" | tr -d '[:cntrl:]' || true)"
  [ -n "$model_pin" ] && extras+=" · model $model_pin"
  [ -f "$STATE_DIR/gh_error" ] && gh_err=1
  upd="$(pending_update_version || true)"
  jq -n --argjson now "$now" --arg repo "$(repo)" --arg update "$upd" \
    --arg running "$running" --arg pid "$pid" --arg launchd "$launchd" \
    --arg cycle_active "$cyc" --arg last_cycle "$last_cycle" --arg gh_err "$gh_err" \
    --arg watch "$watch_lbl" --arg interval "$INTERVAL" --arg perm_mode "$PERM_MODE" \
    --arg extras "$extras" --arg concurrency "$CONCURRENCY" \
    --arg max_rounds "$MAX_ROUNDS" --arg max_fails "$MAX_FAILS" --arg retry_max "$RETRY_MAX" \
    --arg reacts "$reacts" --arg table_rows "$TABLE_ROWS" --arg activity_lines "$ACTIVITY_LINES" \
    --arg title_w "$TITLE_W" --arg title_lines "$TITLE_LINES" \
    '{v: 1, now: $now, repo: $repo, update: $update, gh_error: ($gh_err == "1"),
      loading: true, pending_ts: 0, models_ts: 0,
      watcher: {running: ($running == "1"), pid: $pid, launchd: ($launchd == "1"),
                cycle_active: ($cycle_active == "1"),
                last_cycle: ($last_cycle | tonumber? // 0), interval: ($interval | tonumber? // 120)},
      watch: $watch,
      cfg: {perm_mode: $perm_mode, extras: $extras, concurrency: ($concurrency | tonumber? // 2),
            max_rounds: ($max_rounds | tonumber? // 10), max_fails: ($max_fails | tonumber? // 3),
            retry_max: ($retry_max | tonumber? // 3), reacts: $reacts,
            table_rows: ($table_rows | tonumber? // 0), activity_lines: ($activity_lines | tonumber? // 6),
            title_w: ($title_w | tonumber? // 0), title_lines: ($title_lines | tonumber? // 3)},
      prs: [], activity: []}'
}

