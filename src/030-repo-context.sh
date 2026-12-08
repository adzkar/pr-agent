# --- repo context -------------------------------------------------------------------

repo()      { cat "$STATE_DIR/repo" 2>/dev/null; }
repo_dir()  { cat "$STATE_DIR/repo_dir" 2>/dev/null; }
me()        { cat "$STATE_DIR/me" 2>/dev/null; }

need_repo() {
  repo >/dev/null || die "no repo recorded — run 'pr-agent on' from inside the repo first"
}

detect_repo() {
  local dir name
  dir="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git repo"
  dir="$(dirname "$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir)")"   # main checkout, even from a worktree
  name="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)" \
    || die "cannot resolve GitHub repo (gh auth ok?)"
  echo "$name" >"$STATE_DIR/repo"
  echo "$dir" >"$STATE_DIR/repo_dir"
  gh api user -q .login >"$STATE_DIR/me"
  gh repo view "$name" --json defaultBranchRef -q .defaultBranchRef.name >"$STATE_DIR/base" 2>/dev/null || true
  echo "$REPO_SLUG" >"$STATE_ROOT/current"
}

