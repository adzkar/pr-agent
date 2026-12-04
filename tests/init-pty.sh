#!/usr/bin/env bash
# Real-PTY fixtures for `pr-agent init` — see tests/init_pty.py. Builds the
# scratch git repo + stubbed gh/devin (two detected candidates; `bogus` is a
# definitive unknown model) and hands over.
# Run from anywhere: tests/init-pty.sh  (needs python3)
set -euo pipefail

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

mkdir -p "$T/bin"

# stub gh — logs invocations to $GH_STUB_LOG; graphql emits two bot candidates
# (plus a User reviewer who must not appear); users/<login> succeeds
cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_STUB_LOG:-/dev/null}"
case "$1" in
  api)
    case "$2" in
      graphql) cat <<'JSON'
{"data":{"repository":{"pullRequests":{"nodes":[
  {"number":1,"reviews":{"nodes":[
    {"state":"APPROVED","submittedAt":"2026-01-05T10:00:00Z","author":{"login":"averrooes","__typename":"Bot"}},
    {"state":"COMMENTED","submittedAt":"2026-01-04T10:00:00Z","author":{"login":"humanreviewer","__typename":"User"}},
    {"state":"COMMENTED","submittedAt":"2026-01-02T10:00:00Z","author":{"login":"other-review","__typename":"Bot"}}
  ]}}
]}}}}
JSON
        ;;
      users/*) u="${2#users/}"; echo '{"login":"'"$u"'"}' ;;
      *) echo '{}' ;;
    esac ;;
esac
exit 0
STUB
chmod +x "$T/bin/gh"

# devin probes reject the fixed id 'bogus' with the CLI's definitive signature;
# every other probe exits cleanly. on preflights devin and spawns nohup — both stubbed
cat >"$T/bin/devin" <<'STUB'
#!/usr/bin/env bash
model=''
while [ $# -gt 0 ]; do
  if [ "$1" = "--model" ]; then model="${2:-}"; shift 2; continue; fi
  shift
done
if [ "$model" = "bogus" ]; then echo "Error: Unknown model: 'bogus'" >&2; exit 101; fi
exit 0
STUB
chmod +x "$T/bin/devin"
for b in nohup launchctl; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/$b"; chmod +x "$T/bin/$b"
done

# scratch git repo with a github-shaped origin — resolves to test/ptyrepo
R="$T/scratch"
mkdir -p "$R"
git -C "$R" init -q
git -C "$R" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
git -C "$R" remote add origin "git@github.com:test/ptyrepo.git"

python3 "$REPO/tests/init_pty.py" "$REPO" "$T/bin" "$R"
