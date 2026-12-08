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

resolve_repo_slug() {
  local name
  if [ -n "${PR_AGENT_REPO:-}" ]; then slug_of "$PR_AGENT_REPO"; return; fi
  if name="$(git_repo_name 2>/dev/null)"; then slug_of "$name"; return; fi
  cat "$STATE_ROOT/current" 2>/dev/null || echo "_none"
}

state_paths() { # STATE_DIR, REPO_SLUG, HOME -> path globals (assignments only; touches no files)
  PID_FILE="$STATE_DIR/pid"
  MAP_FILE="$STATE_DIR/map.json"
  LOG_FILE="$STATE_DIR/watch.log"
  PRS_CACHE="$STATE_DIR/prs.jsonl"
  PRS_EXTRA="$STATE_DIR/prs_extra.jsonl"
  PRS_LOCK="$STATE_DIR/prs.lock"
  LAUNCHD_LABEL="dev.pr-agent.$REPO_SLUG"   # watcher (140)
  LAUNCHD_PLIST="$HOME/Library/LaunchAgents/$LAUNCHD_LABEL.plist"
  STATUS_PENDING="$STATE_DIR/status_pending"   # status (180)
  STATUS_PENDING_TS="$STATE_DIR/status_pending.ts"   # epoch of the last fully-recounted rebuild
  STATUS_MODELS="$STATE_DIR/status_models"
}

# Sourcing the modules has no filesystem or $HOME/$STATE_* side effect: dispatch
# calls bootstrap once, before load_settings, so tests can src_load 000/010.
bootstrap() { # env + cwd -> STATE_ROOT, REPO_SLUG, STATE_DIR + state_paths globals; creates the state dirs
  STATE_ROOT="${PR_AGENT_STATE_DIR:-$HOME/.local/state/pr-agent}"
  mkdir -p "$STATE_ROOT/repos"
  migrate_legacy_state
  REPO_SLUG="$(resolve_repo_slug)"
  STATE_DIR="$STATE_ROOT/repos/$REPO_SLUG"
  state_paths
  mkdir -p "$STATE_DIR"/{locks,running,seen,feedback,logs}
}

