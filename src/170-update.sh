# --- self-update ---------------------------------------------------------------------
# 'pr-agent update' pulls the pr-agent + pr-agent.sha256 assets published by ./release
# and swaps them over $SELF atomically — a running watcher keeps its old inode until
# restarted, so the swap is safe mid-run.

ver_gt() { # a b -> 0 when a is a higher semver than b (bare X.Y.Z; BSD sort has no -V)
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<<"$1"; IFS=. read -r b1 b2 b3 <<<"$2"
  a1=${a1:-0}; a2=${a2:-0}; a3=${a3:-0}; b1=${b1:-0}; b2=${b2:-0}; b3=${b3:-0}
  [ "$a1" -ne "$b1" ] && { [ "$a1" -gt "$b1" ]; return; }
  [ "$a2" -ne "$b2" ] && { [ "$a2" -gt "$b2" ]; return; }
  [ "$a3" -gt "$b3" ]
}

latest_release_tag() { # -> tag of the newest upstream release; empty when none published, non-zero on gh failure
  gh release list --repo "$UPDATE_REPO" --limit 1 --json tagName -q '.[0].tagName' \
    --exclude-drafts --exclude-pre-releases 2>/dev/null
}

cmd_update() { # [--check] [--force] [X.Y.Z] -> download a release and install it over this script
  local check=0 force=0 want="" a
  for a in "$@"; do
    case "$a" in
      --check) check=1 ;;
      --force) force=1 ;;
      -*) die "unknown flag '$a'" ;;
      *) [ -z "$want" ] || die "too many arguments"; want="${a#v}" ;;
    esac
  done
  command -v gh >/dev/null || die "update needs gh (https://cli.github.com)"

  local tag
  if [ -n "$want" ]; then
    [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "bad version '$want' — want X.Y.Z"
    if ! gh release view "v$want" --repo "$UPDATE_REPO" >/dev/null 2>&1; then
      gh release list --repo "$UPDATE_REPO" --limit 1 >/dev/null 2>&1 \
        || die "can't reach releases for $UPDATE_REPO (gh auth ok?)"
      die "no release v$want"
    fi
    tag="v$want"
  else
    tag="$(latest_release_tag)" || die "can't reach releases for $UPDATE_REPO (gh auth ok?)"
    [ -n "$tag" ] || die "no releases published yet"
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected release tag '$tag' — want vX.Y.Z"
  fi
  local latest="${tag#v}"

  if [ "$check" = "1" ]; then
    local what="latest"; [ -n "$want" ] && what="target"
    echo "installed $VERSION · $what $tag"
    if [ "$latest" = "$VERSION" ]; then echo "up to date"
    elif ver_gt "$latest" "$VERSION"; then
      echo "update available — run 'pr-agent update${want:+ $want}'"
    else echo "newer than $what (dev build?)"; fi
    return 0
  fi

  if [ "$latest" = "$VERSION" ] && [ "$force" = "0" ]; then
    echo "already on $VERSION — nothing to do (--force to reinstall)"; return 0
  fi

  local dir self l; self="$SELF"
  while [ -L "$self" ]; do   # installed via symlink: swap the real target, keep the link
    l="$(readlink "$self")"; case "$l" in /*) self="$l" ;; *) self="$(dirname "$self")/$l" ;; esac
  done
  dir="$(dirname "$self")"
  if [ "$force" = "0" ] && git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    die "$self is inside a git worktree — refusing to overwrite it (--force to override)"
  fi
  [ -w "$dir" ] || die "$dir not writable — retry with: sudo pr-agent update $tag"

  UPDATE_TMP="$(mktemp -d)"; UPDATE_STAGED="$dir/.pr-agent.new.$$"   # globals: EXIT traps can't see locals under set -u
  trap 'rm -rf "$UPDATE_TMP"; rm -f "$UPDATE_STAGED"' EXIT
  gh release download "$tag" --repo "$UPDATE_REPO" --dir "$UPDATE_TMP" --clobber \
      -p pr-agent -p pr-agent.sha256 >/dev/null 2>&1 \
    || die "couldn't download $tag assets"
  (cd "$UPDATE_TMP" && shasum -a 256 -c pr-agent.sha256 >/dev/null 2>&1) \
    || die "$tag checksum verification failed — not installing"

  install -m 755 "$UPDATE_TMP/pr-agent" "$UPDATE_STAGED" 2>/dev/null \
    || die "couldn't stage the new script in $dir"
  mv -f "$UPDATE_STAGED" "$self" 2>/dev/null || die "couldn't install over $self"
  rm -rf "$UPDATE_TMP"; trap - EXIT

  if ver_gt "$latest" "$VERSION"; then echo "updated $VERSION → $latest at $self"
  else echo "installed $tag at $self (was $VERSION)"; fi
  local pf pid
  for pf in "$STATE_ROOT"/repos/*/pid; do
    [ -f "$pf" ] || continue
    pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -n "$pid" ] && pid_is_watcher "$pid"; then
      echo "note: a watcher still runs $VERSION — restart it: pr-agent off, then your original 'pr-agent on' args (a bare 'on' resets the watch list to all and drops --launchd)"
      break
    fi
  done
  return 0
}

# OMZ-style update check: every invocation refreshes $STATE_ROOT/latest_release in a
# detached, throttled background job; the NEXT invocation (or status badge) notices.
# State is global, not per-repo — $STATE_ROOT/update_check.ts (epoch) + latest_release.

maybe_update_check() { # -> spawn a background release check at most every UPDATE_CHECK_EVERY secs
  [ "$UPDATE_CHECK" = "1" ] || return 0
  local stamp="$STATE_ROOT/update_check.ts" now last
  now="$(date +%s)"
  last="$(cat "$stamp" 2>/dev/null || echo 0)"; [[ "$last" =~ ^[0-9]+$ ]] || last=0
  [ "$last" -gt "$now" ] && last=0   # a future stamp is corrupt, not "recently checked"
  [ $(( now - last )) -lt "$UPDATE_CHECK_EVERY" ] && return 0
  echo "$now" 2>/dev/null >"$stamp" || return 0   # stamp first — no gh stampede; an unwritable stamp can't throttle, so bail
  ( latest="$(latest_release_tag)" && [ -n "$latest" ] \
      && printf '%s' "$latest" >"$STATE_ROOT/.latest_release.$$" \
      && mv -f "$STATE_ROOT/.latest_release.$$" "$STATE_ROOT/latest_release" ) >/dev/null 2>&1 </dev/null &
}

pending_update_version() { # -> release version newer than VERSION from the last check, or nothing; empty when checks are disabled
  [ "$UPDATE_CHECK" = "1" ] || return 1
  local v; v="$(cat "$STATE_ROOT/latest_release" 2>/dev/null || true)"; v="${v#v}"
  { [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$v" != "$VERSION" ] && ver_gt "$v" "$VERSION"; } || return 1
  echo "$v"
}

