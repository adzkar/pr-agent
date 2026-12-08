# --- PR list (one gh call per cycle, shared with status) --------------------------------
# prs.jsonl: one compact object per PR: number title state draft review updated head base
#            mergeable ci (pass|fail|pending|none) ci_failed [{name,url}]
#            review = reviewDecision; when empty (base has no required reviewers —
#            GitHub only computes it for protected branches) falls back to each
#            non-author reviewer's latest opinionated state (APPROVED /
#            CHANGES_REQUESTED — COMMENTED can't erase a verdict, DISMISSED
#            drops out): CHANGES_REQUESTED > APPROVED > none
# prs_extra.jsonl: same shape, for map/target PRs that aged out of the list's --limit
#            window — backfilled once each by backfill_prs so status keeps title/state.
#            Read by pr_info only; targets/pr_sig must NOT see it (stale state).

PR_JSON_FIELDS='number,title,state,isDraft,reviewDecision,reviews,updatedAt,headRefName,headRefOid,baseRefName,mergeable,statusCheckRollup,body,isCrossRepository,author'
PR_JQ='([.statusCheckRollup[]? | {name: (.name // .context), url: (.detailsUrl // .targetUrl // ""),
           bad: ((.conclusion // .state // "") | test("FAILURE|TIMED_OUT|CANCELLED|ACTION_REQUIRED|ERROR")),
           wait: ((.status // .state // "") | test("IN_PROGRESS|QUEUED|PENDING|EXPECTED|WAITING"))}]) as $c
       | (.author.login // "") as $al
       | ([.reviews[]? | select(.author.login != $al)
           | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED")]
          | group_by(.author.login) | map(max_by(.submittedAt // "") | .state)) as $lr
       | {number, title, state, draft: .isDraft,
          review: (if (.reviewDecision // "") != "" then .reviewDecision
                   elif any($lr[]; . == "CHANGES_REQUESTED") then "CHANGES_REQUESTED"
                   elif any($lr[]; . == "APPROVED") then "APPROVED"
                   else "" end),
          updated: .updatedAt,
          branch: .headRefName, head: .headRefOid, base: .baseRefName, mergeable,
          body, cross: .isCrossRepository, author: (.author.login // ""),
          ci: (if ($c|length) == 0 then "none" elif any($c[]; .wait) then "pending"
               elif any($c[]; .bad) then "fail" else "pass" end),
          ci_failed: [$c[] | select(.bad) | {name, url}]} | tojson'

# jq fragment for "all"-mode author scoping (needs --arg pa $PR_AUTHOR_FILTER --arg me $(me)):
# true when the object's .author is in the comma list (case-insensitive) — "@me" maps to your
# login; "@all" or a blank filter means any author, missing .author (or unresolvable @me)
# never matches.
PR_AUTHOR_JQ='($pa | split(",") | map(gsub("^ +| +$"; "") | ascii_downcase
              | if . == "@me" then ($me | ascii_downcase) else . end)
              | map(select(length > 0))) as $A
             | ($pa | gsub(" "; "") | length) == 0 or ($A | index("@all")) != null
               or ((.author // "") | ascii_downcase as $a | any($A[]; . == $a))'

gh_timeout() { # -> validated seconds bound for one gh call in the cache-refresh paths.
               # A bounded failure degrades to stale-cache + gh_error; an unbounded
               # gh can otherwise hold a status gather (or a watcher poll) hostage
               # for as long as the network feels like it.
  local b="${PR_AGENT_GH_TIMEOUT:-30}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=30; b=$((10#$b)); [ "$b" -lt 1 ] && b=30
  echo "$b"
}

refresh_prs() { # ttl -> refresh prs.jsonl unless younger than ttl seconds; 1 on GitHub failure
  local ttl="$1" tmp
  if [ -f "$PRS_CACHE" ] && [ $(( $(date +%s) - $(stat -f %m "$PRS_CACHE") )) -lt "$ttl" ]; then return 0; fi
  tmp="$(mktemp)"
  if ! run_bounded "$(gh_timeout)" gh pr list --repo "$(repo)" --state all --limit 100 \
      --json "$PR_JSON_FIELDS" --jq ".[] | $PR_JQ" >"$tmp" 2>/dev/null; then
    rm -f "$tmp"; touch "$STATE_DIR/gh_error"; return 1
  fi
  rm -f "$STATE_DIR/gh_error"
  mv "$tmp" "$PRS_CACHE"
  backfill_prs
}

prs_extra_merge() { # additions-file -> append into prs_extra.jsonl via a locked, atomic rewrite
                    # (several dashboards/watchers may share the cache — never leave a partial file)
  local add="$1" tmp; tmp="$(mktemp)"
  if [ -f "$PRS_EXTRA" ]; then cat "$PRS_EXTRA" >"$tmp"; fi
  cat "$add" >>"$tmp"
  mv "$tmp" "$PRS_EXTRA"
}

backfill_prs() { # -> one gh pr view per tracked PR missing from both prs caches (once each ever)
  local known cand
  known="$( { jq -r '.number' "$PRS_CACHE" 2>/dev/null || true
              [ -f "$PRS_EXTRA" ] && jq -r '.number' "$PRS_EXTRA" 2>/dev/null || true; } | sort -u )"
  cand="$( { jq -r '.prs | keys[]' "$MAP_FILE" 2>/dev/null || true
             [ -f "$STATE_DIR/targets" ] && tr ' ' '\n' <"$STATE_DIR/targets" || true; } \
           | { grep -E '^[0-9]+$' || true; } | sort -u )"
  [ -n "$cand" ] || return 0
  local n tmp; tmp="$(mktemp)"
  for n in $(comm -23 <(printf '%s\n' "$cand") <(printf '%s\n' "$known")); do
    run_bounded "$(gh_timeout)" gh pr view "$n" --repo "$(repo)" --json "$PR_JSON_FIELDS" --jq "$PR_JQ" >>"$tmp" 2>/dev/null || true
  done
  [ -s "$tmp" ] && with_lock "$PRS_LOCK" prs_extra_merge "$tmp"
  rm -f "$tmp"
}

pr_info() { # pr [field] -> the PR's cached object (or one field of it); PRS_EXTRA covers aged-out PRs
  local -a files=()
  [ -f "$PRS_CACHE" ] && files+=( "$PRS_CACHE" )
  [ -f "$PRS_EXTRA" ] && files+=( "$PRS_EXTRA" )
  [ "${#files[@]}" -gt 0 ] || return 0
  jq -r --argjson n "$1" --arg f "${2:-}" \
    'select(.number == $n) | if $f == "" then tojson else (.[$f] // "" | tostring) end' \
    "${files[@]}" | head -1
}

targets() { # -> PR numbers to watch (from prs.jsonl)
  local t; t="$(cat "$STATE_DIR/targets" 2>/dev/null || true)"
  if [ "$t" = "all" ] || [ -z "$t" ]; then
    jq -r --arg pa "$PR_AUTHOR_FILTER" --arg me "$(me)" \
      'select(.state == "OPEN" and (.draft | not) and ('"$PR_AUTHOR_JQ"')) | .number' \
      "$PRS_CACHE" 2>/dev/null | tr '\n' ' '
  else
    echo "$t"
  fi
}

scope_label() { # -> display label for the "all"-mode watch scope ("@all"/blank = "all open PRs")
  local e
  for e in ${PR_AUTHOR_FILTER//,/ }; do
    [ "$(echo "$e" | tr '[:upper:]' '[:lower:]')" = "@all" ] && { echo "all open PRs"; return; }
  done
  if [ -n "${PR_AUTHOR_FILTER// /}" ]; then echo "open PRs by $PR_AUTHOR_FILTER"; else echo "all open PRs"; fi
}

