# --- worktree -----------------------------------------------------------------------

setup_worktree() { # src wt -> copy gitignored env/config files and dependencies into a new worktree
  local src="$1" wt="$2" f rel ws same=1 husky=''
  if [ -n "$SETUP_CMD" ]; then (cd "$wt" && SRC="$src" bash -c "$SETUP_CMD") || true; return 0; fi
  find "$src" -name node_modules -prune -o -name vendor -prune -o -name .git -prune -o \
       -type f \( -name '.env' -o -name '.env.*' -o -name 'config.local.json' \) -print 2>/dev/null \
    | { grep -vE '\.(example|sample|template)$' || true; } | while IFS= read -r f; do
        rel="${f#"$src"/}"
        [ -e "$wt/$rel" ] && continue
        mkdir -p "$wt/$(dirname "$rel")"; cp "$f" "$wt/$rel"
      done
  [ -f "$wt/package.json" ] || return 0
  local wss; wss=". $(jq -r '.workspaces // [] | if type == "object" then .packages else . end | .[] | select(test("[*]") | not)' "$wt/package.json" 2>/dev/null | tr '\n' ' ')"
  [ -d "$src/node_modules" ] || same=0
  for f in bun.lock package.json; do cmp -s "$src/$f" "$wt/$f" || same=0; done
  for ws in $wss; do cmp -s "$src/$ws/package.json" "$wt/$ws/package.json" || same=0; done
  if [ "$same" -eq 1 ]; then
    for ws in $wss; do
      if [ -d "$src/$ws/node_modules" ] && [ ! -e "$wt/$ws/node_modules" ]; then cp -R "$src/$ws/node_modules" "$wt/$ws/"; fi
    done
  elif command -v bun >/dev/null; then
    (cd "$wt" && bun install --frozen-lockfile) || true
  fi
  for ws in $wss; do
    if jq -e '.scripts.prepare // "" | test("husky")' "$wt/$ws/package.json" >/dev/null 2>&1; then husky="$ws"; break; fi
  done
  if [ -n "$husky" ] && command -v bun >/dev/null; then (cd "$wt/$husky" && bun run prepare) || true; fi
}

worktree_holding() { # rd branch -> worktree path(s) where branch is checked out, one per line (skips prunable stale registrations)
  git -C "$1" worktree list --porcelain \
    | awk -v b="refs/heads/$2" '
        /^worktree /{if (hit && !prun) print w; w=substr($0, 10); hit=0; prun=0}
        /^branch /{if ($2 == b) hit=1}
        /^prunable /{prun=1}
        END{if (hit && !prun) print w}'
}

ensure_worktree() { # pr branch -> prints worktree abs path (never the main checkout); rc 4 = branch checked out in the main checkout (deterministic block, not a transient failure)
  local pr="$1" branch="$2" rd rd_real wt existing; rd="$(repo_dir)"
  [ -n "$branch" ] || { echo "PR #$pr: unknown head branch" >&2; return 1; }
  [ -n "$rd" ] || { echo "PR #$pr: no repo_dir recorded" >&2; return 1; }   # grep -qxF on an empty $rd would false-positive the block check below
  # worktree paths come back canonicalized — compare against the real path too,
  # or a symlinked repo_dir slips through and the agent would run in the main checkout
  rd_real="$(cd "$rd" 2>/dev/null && pwd -P || true)"; rd_real="${rd_real:-$rd}"
  existing="$(map_get "$pr" worktree)"
  if [ -n "$existing" ] && [ -d "$existing" ] && [ "$existing" != "$rd" ] && [ "$existing" != "$rd_real" ]; then echo "$existing"; return 0; fi

  wt="$(worktree_holding "$rd" "$branch")"
  if printf '%s\n' "$wt" | grep -qxF "$rd" || printf '%s\n' "$wt" | grep -qxF "$rd_real"; then
    echo "PR #$pr: branch $branch is checked out in the main checkout — refusing to run there; switch it to another branch" >&2
    return 4
  fi
  wt="$(printf '%s\n' "$wt" | head -1)"   # a branch lives in at most one worktree — take the first live entry
  if [ -n "$wt" ] && [ -d "$wt" ]; then echo "$wt"; return 0; fi

  wt="$(dirname "$rd")/$(basename "$rd")-pr-$pr"
  if [ ! -d "$wt" ]; then
    git -C "$rd" worktree prune 2>/dev/null || true   # drop stale registrations or a leftover "checked out" blocks the add below
    git -C "$rd" fetch origin "$branch" >&2 2>/dev/null || git -C "$rd" fetch origin "pull/$pr/head:pr-$pr" >&2
    if git -C "$rd" show-ref --verify --quiet "refs/heads/$branch"; then
      git -C "$rd" worktree add "$wt" "$branch" >&2
    elif git -C "$rd" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      git -C "$rd" worktree add --track -b "$branch" "$wt" "origin/$branch" >&2
    else
      git -C "$rd" worktree add "$wt" "pr-$pr" >&2
    fi
    setup_worktree "$rd" "$wt" >&2
  fi
  [ -d "$wt" ] && echo "$wt"
}

still_blocked() { # pr -> 0 still blocked; 1 confirmed free; 2 indeterminate (callers: keep flag + sig, skip — a forced round would burn fail_count)
  local rd rd_real wt branch
  rd="$(repo_dir)"; branch="$(pr_info "$1" branch)"
  [ -n "$rd" ] && [ -n "$branch" ] || return 2
  git -C "$rd" rev-parse --git-dir >/dev/null 2>&1 || return 2   # moved/deleted repo or broken .git — a probe here would lie
  # a renamed branch name can freeze in prs_extra — don't trust a probe on a ref that isn't there
  git -C "$rd" show-ref --verify --quiet "refs/heads/$branch" \
    || git -C "$rd" show-ref --verify --quiet "refs/remotes/origin/$branch" || return 1
  rd_real="$(cd "$rd" 2>/dev/null && pwd -P || true)"; rd_real="${rd_real:-$rd}"
  wt="$(worktree_holding "$rd" "$branch")" || return 2   # worktree list failed on a live repo — can't determine
  printf '%s\n' "$wt" | grep -qxF "$rd" || printf '%s\n' "$wt" | grep -qxF "$rd_real"
}

sync_worktree() { # wt branch -> fast-forward to origin if the tree is clean (best effort)
  [ -z "$(git -C "$1" status --porcelain 2>/dev/null)" ] || return 0
  git -C "$1" fetch -q origin "$2" 2>/dev/null && git -C "$1" merge -q --ff-only "origin/$2" 2>/dev/null || true
}

