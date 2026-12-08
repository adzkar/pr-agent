# --- formatting ---------------------------------------------------------------------

format_feedback() { # jsonl on stdin -> markdown for the agent prompt
  jq -r -s --arg me "$(me)" '.[] |
    "---\n" +
    (if .kind == "line" then
       "### Line comment on `\(.path):\(.line // "?")` by @\(.author) — comment id \(.reply_to // .id)\(if .reply_to then " (reply in that thread)" else "" end)\n\(.url)\n\n"
       + (if .hunk then "```diff\n" + (.hunk | split("\n") | .[-12:] | join("\n")) + "\n```\n\n" else "" end)
     elif .kind == "review"   then "### Review (\(.state)) by @\(.author)\n\(.url)\n\n"
     elif .kind == "ci"       then "### Failing CI checks\n\n"
     elif .kind == "conflict" then "### Merge conflict\n\n"
     elif .author != null and (.author | ascii_downcase) == ($me | ascii_downcase)
           then "### Instruction from the PR owner (@\(.author))\n\(.url)\n\n"
     else "### PR comment by @\(.author)\n\(.url)\n\n" end)
    + (.body // "") + "\n"'
}

