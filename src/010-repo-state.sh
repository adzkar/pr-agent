# --- per-repo state -------------------------------------------------------------
# State lives in $STATE_ROOT/repos/<owner>__<name>. Commands run inside a repo act
# on that repo; elsewhere they act on the repo last started with `pr-agent on`.

slug_of() { echo "$1" | sed 's#/#__#'; }

git_repo_name() { # -> owner/name from the current dir's origin remote (no network)
  local url; url="$(git remote get-url origin 2>/dev/null)" || return 1
  echo "$url" | sed -nE 's#^.*github\.com[:/]([^/]+/[^/]+)$#\1#p' | sed 's/\.git$//' | grep . 
}

migrate_legacy_state() { # move the pre-per-repo flat layout into repos/<slug>
  [ -f "$STATE_ROOT/map.json" ] && [ -f "$STATE_ROOT/repo" ] || return 0
  local slug dest f; slug="$(slug_of "$(cat "$STATE_ROOT/repo")")"; dest="$STATE_ROOT/repos/$slug"
  mkdir -p "$dest"
  for f in map.json repo repo_dir me targets watch.log last_cycle config status_cache status_error locks running; do
    [ -e "$STATE_ROOT/$f" ] && mv "$STATE_ROOT/$f" "$dest/" 2>/dev/null || true
  done
  rm -f "$STATE_ROOT/pid" "$STATE_ROOT/cycle_active"
  [ -f "$STATE_ROOT/current" ] || echo "$slug" >"$STATE_ROOT/current"
}
migrate_legacy_state

resolve_repo_slug() {
  local name
  if [ -n "${PR_AGENT_REPO:-}" ]; then slug_of "$PR_AGENT_REPO"; return; fi
  if name="$(git_repo_name 2>/dev/null)"; then slug_of "$name"; return; fi
  cat "$STATE_ROOT/current" 2>/dev/null || echo "_none"
}

REPO_SLUG="$(resolve_repo_slug)"
STATE_DIR="$STATE_ROOT/repos/$REPO_SLUG"
PID_FILE="$STATE_DIR/pid"
MAP_FILE="$STATE_DIR/map.json"
LOG_FILE="$STATE_DIR/watch.log"
PRS_CACHE="$STATE_DIR/prs.jsonl"
PRS_EXTRA="$STATE_DIR/prs_extra.jsonl"
PRS_LOCK="$STATE_DIR/prs.lock"
mkdir -p "$STATE_DIR"/{locks,running,seen,feedback,logs}

