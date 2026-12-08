# --- feedback collection ------------------------------------------------------------------
# Items are JSON lines: {key, ts, kind, author, body, url, ...}. `key` changes when an item
# is edited, so an edited review/comment (e.g. a placeholder turned into a real review) is
# picked up again. Handled keys are stored in seen/<pr>.

fetch_feedback() { # pr -> all feedback items as jsonl; non-zero if GitHub can't be reached
  local pr="$1" r; r="$(repo)"
  gh api --paginate "repos/$r/pulls/$pr/reviews" --jq '.[]
      | select((.state == "CHANGES_REQUESTED" or .state == "COMMENTED") and ((.body // "") | length > 0))
      | {key: "r:\(.id):\(.body | length)", ts: .submitted_at, kind: "review", state, id,
         author: .user.login, body, url: .html_url} | tojson' || return 1
  gh api --paginate "repos/$r/pulls/$pr/comments" --jq '.[]
      | {key: "c:\(.id):\(.updated_at)", ts: .created_at, kind: "line", id, author: .user.login, body,
         url: .html_url, path, line: (.line // .original_line), reply_to: .in_reply_to_id, hunk: .diff_hunk} | tojson' || return 1
  gh api --paginate "repos/$r/issues/$pr/comments" --jq '.[]
      | {key: "i:\(.id):\(.updated_at)", ts: .created_at, updated: .updated_at, kind: "comment", id,
         author: .user.login, body, url: .html_url} | tojson' || return 1
  synthetic_feedback "$pr"
}

synthetic_feedback() { # pr -> CI-failure / merge-conflict items (opt-in) from the PR list cache
  local info; info="$(pr_info "$1")"; [ -n "$info" ] || return 0
  echo "$info" | jq -c --arg ci "$CI_TRIGGER" --arg cf "$CONFLICT_TRIGGER" --arg now "$(date -u +%FT%TZ)" '
    (if $ci == "1" and .ci == "fail" then
      {key: "ci:\(.head)", ts: $now, kind: "ci", author: "pr-agent", synthetic: true, url: "",
       body: ("Failing checks on \(.head[0:8]):\n" + ([.ci_failed[] | "- \(.name) \(.url)"] | join("\n")))}
     else empty end),
    (if $cf == "1" and .mergeable == "CONFLICTING" then
      {key: "conflict:\(.head):\(.base)", ts: $now, kind: "conflict", author: "pr-agent", synthetic: true, url: "",
       body: "This branch has merge conflicts with `\(.base)`. Merge `origin/\(.base)` into the branch, resolve, verify, push."}
     else empty end)'
}

seed_seen() { # pr all_file -> create seen/<pr> on first sight, honouring the legacy timestamp cutoff
  local seen="$STATE_DIR/seen/$1" cutoff
  [ -f "$seen" ] && return 0
  cutoff="$(map_get "$1" last_seen_ts)"
  if [ -n "$cutoff" ]; then
    jq -r --arg c "$cutoff" 'select(.ts <= $c) | .key' "$2" >"$seen"
  else
    : >"$seen"
  fi
}

filter_feedback() { # pr all_file [seen_file] -> new, actionable items (jsonl, oldest first);
                    # default seen file: seen/<pr>
  local seen="${3:-$STATE_DIR/seen/$1}"; [ -f "$seen" ] || seen=/dev/null
  jq -c -s --arg me "$(me)" --arg only "$AUTHOR_FILTER" --arg bots "$EBOTS" --arg skip "$SKIP_RE" \
      --arg retry_re "$RETRY_RE" --arg status_re "$BOT_STATUS_RE" --arg trig "$TRIGGER" --rawfile seen "$seen" '
    ($seen | split("\n") | map(select(length > 0) | {(.): true}) | add // {}) as $S
    | ($only | split(",") | map(gsub("^ +| +$"; "") | ascii_downcase) | map(select(length > 0))) as $O
    | ($bots | split(",") | map(gsub("^ +| +$"; "") | ascii_downcase) | map(select(length > 0))) as $B
    | map(select(
        ((.author // "") | ascii_downcase) as $a
        | ($S[.key] | not)
        and ($skip == "" or ((.body // "") | test($skip) | not))
        and ($retry_re == "" or ((($B | map(. == $a) | any)
                                 and ((.body // "") | test($retry_re))) | not))
        and ($status_re == "" or (.kind != "comment")
                                 or ((($a | endswith("[bot]")) or ($B | map(. == $a) | any)) | not)
                                 or ((.body // "") | test($status_re; "i") | not))
        and (.synthetic == true
             or ($a != "" and $a == ($me | ascii_downcase)
                 and $trig != "" and ((.body // "") | ltrimstr(" ") | startswith($trig)))
             or (($a == "" or $a != ($me | ascii_downcase))
                 and (if ($O | length) > 0 then ($O | map(. == $a) | any)
                      elif ($a | endswith("[bot]")) then ($B | map(. == $a) | any)
                      else true end)))))
    | sort_by(.ts) | .[]' "$2"
}

pending_feedback() { # pr -> new items (jsonl); non-zero if GitHub can't be reached
  local all; all="$(mktemp)"
  if ! fetch_feedback "$1" >"$all"; then rm -f "$all"; return 1; fi
  seed_seen "$1" "$all"
  filter_feedback "$1" "$all"
  rm -f "$all"
}

