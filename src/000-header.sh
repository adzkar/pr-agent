#!/usr/bin/env bash
# pr-agent — watch GitHub PRs for new review feedback and address it with a
# persistent Devin CLI session per PR.
#
# Unlike a spawn-per-event watcher, each PR gets its own long-lived Devin
# session stored in a map (pr -> session_id + worktree). New feedback resumes
# that session (`devin -r`) so the agent keeps context across review rounds.
#
# Usage:
#   pr-agent init [--model MODEL|inherit] [bots|none]
#                                   Configure this repo's reviewer bots — comma-separated
#                                     [bot] logins, or 'none' to disable bot feedback —
#                                     and optionally its Devin model pin. With no arguments:
#                                     detects bots and prompts for both (interactive only);
#                                     explicit --model/PR_AGENT_MODEL writes just the model
#                                     noninteractively. 'inherit' deletes the pin
#   pr-agent on [--launchd] [all | N...]  Start watching (default: your open non-draft PRs —
#                                         @all = everyone; --launchd survives reboot/crash)
#   pr-agent off [--now]            Stop the watcher (--now also kills running agents)
#   pr-agent status [-w [SECS]]     Dashboard (-w: live refresh, default 5s).
#                                   -w keys: ↑↓/jk and ←→/hl scroll, PgUp/PgDn,
#                                   g/G top/bottom, 0/$ left/right edges; q, ^C,
#                                   or end-of-input exits. Without a tty it
#                                   prints one plain snapshot — no controls.
#   pr-agent logs [N] [-f]          Event log, or PR N's latest agent transcript (-f follow)
#   pr-agent add | rm N...          Add/remove PR numbers from an explicit watch list
#   pr-agent run N [--force]        Process PR N now in the foreground (--force: redo last round)
#   pr-agent tell N "message"       Send your own instruction to PR N's session (background)
#   pr-agent attach N               Open PR N's session interactively in its worktree
#   pr-agent peek N                 Show unprocessed feedback for PR N (no action)
#   pr-agent mark-seen N            Mark current feedback as handled (no action)
#   pr-agent pause | resume N       Stop/restart automatic runs for one PR
#   pr-agent retry N [--dry-run]    Ping the review bot if its latest review run failed
#   pr-agent reset N                Forget PR N's session (next round starts fresh)
#   pr-agent reset-rounds N         Reset PR N's round counter (lifts the MAX_ROUNDS limit)
#   pr-agent gc [--yes]             Clean up worktrees/branches/state of merged & closed PRs
#                                   and stale state for numbers that aren't PRs
#   pr-agent sync [--apply [N]]     Report open PRs whose branch is behind their base;
#                                   --apply merges the base into them via their agent
#                                   sessions. Optional N: only PRs whose 'do not review'
#                                   banner depends on merged PR N.
#   pr-agent stack [-v] [--apply [chain-id]]
#                                   Report stacked-PR chains: per-member merge readiness and the
#                                   containment invariant (-v also shows chain keys). --apply runs
#                                   ready chains end-to-end: restack (rebase cascade, merge-carrying
#                                   members preserved via merge rather than flattened, conflict merge
#                                   fallback, atomic push) → retarget tip → merge → verify the cascade
#                                   (PR_AGENT_STACK_STYLE tip|sequential).
#   pr-agent config                 Show effective settings
#   pr-agent map                    Show the raw PR → session/worktree map
#   pr-agent version                Print the installed version
#   pr-agent update [--check] [--force] [X.Y.Z]  Self-update this script from a GitHub
#                                                release (latest, or given; --force
#                                                reinstalls / allows a repo copy)
#
# A PR comment by you that starts with "/agent" is treated as feedback.
#
# Env (saved per repo by `pr-agent on`, env always wins):
#   PR_AGENT_INTERVAL     Poll seconds (default 120)
#   PR_AGENT_MODE         devin --permission-mode (default dangerous)
#   PR_AGENT_SANDBOX      1 = pass --sandbox to devin (default 0)
#   PR_AGENT_MODEL        devin --model for every agent invocation (default empty:
#                         pass no flag). The pin applies to every later run,
#                         including resumes of pre-existing sessions, and is
#                         authoritative in the status MODEL column. Save/remove it
#                         with `pr-agent init --model MODEL` / `--model inherit`;
#                         inherit is a write-time keyword, never a valid runtime id
#   PR_AGENT_AUTHOR       Comma list; only react to these logins (default: anyone but you)
#   PR_AGENT_BOTS         Comma list of [bot] logins to react to — or 'none' to
#                         explicitly disable bot feedback (default: unset);
#                         other bots are ignored unless listed in PR_AGENT_AUTHOR
#   PR_AGENT_PR_AUTHOR    Comma list of PR authors to watch in "all" mode
#                         (@me = your login, @all = everyone; default @me)
#   PR_AGENT_TRIGGER      Prefix that turns your own comment into feedback (default /agent)
#   PR_AGENT_MAX_FAILS    Consecutive failed runs per round before giving up (default 3)
#   PR_AGENT_MAX_ROUNDS   Stop auto-runs on a PR after this many rounds (default 10, 0 = off)
#   PR_AGENT_STOP_ON_APPROVE  1 = stop auto-runs once the PR is approved (default 1)
#   PR_AGENT_CONCURRENCY  Parallel agent runs across PRs (default 2)
#   PR_AGENT_CI           1 = treat failing CI checks as feedback (default 0)
#   PR_AGENT_CONFLICTS    1 = treat merge conflicts as feedback (default 0)
#   PR_AGENT_NOTIFY       1 = macOS notifications (default 1)
#   PR_AGENT_RETRY        1 = ping the review bot when it reports a failed review run
#                         (default 1; handled by the script — no agent session needed)
#   PR_AGENT_RETRY_MAX    Consecutive retry pings per PR before giving up (default 3)
#   PR_AGENT_RETRY_RE     jq regex on bot comment bodies that marks a failed run
#                         (default ^Review failed:)
#   PR_AGENT_RETRY_MSG    Ping comment template; {reviewer} becomes the bot's handle
#   PR_AGENT_SKIP_RE      Regex; feedback bodies matching it are ignored
#                         (default: HTML "in-progress" markers, e.g. a review bot's
#                          placeholder)
#   PR_AGENT_BOT_STATUS_RE  jq regex marking a bot's "working on it" chatter —
#                         applied only to top-level comments from [bot]/BOTS authors
#                         (reviews and line comments always pass, so bot findings
#                         can't be filtered). Case-insensitive and unanchored; the
#                         default omits "in progress" — too common in findings
#                         prose — but a comment using a shipped phrase mid-sentence
#                         is still filtered. Tighten via env, or have bots mark
#                         chatter with the SKIP_RE HTML marker
#                         (default: \b(underway|already running|queued)\b)
#   PR_AGENT_SETUP        Command run inside a newly created worktree instead of the
#                         built-in setup (env files + node_modules/bun)
#   PR_AGENT_MAIN_SYNC    1 = each poll also auto-syncs open PRs whose branch falls behind
#                         the default base — includes drafts & approved PRs that the
#                         review watcher skips. After a verified sync push, dep-gated
#                         drafts ('do not review before #N' banner, all N merged) are
#                         marked ready and unbannered. (default 0)
#   PR_AGENT_STACK_MERGE  on = each poll restacks fully-approved stacked chains that fell out of
#                         date (atomic force-with-lease push) — never retargets or merges, and
#                         leaves in-flight merges alone. auto = also advances in-flight chains and
#                         executes ready ones end-to-end (restack → tip retarget → merge → cascade
#                         verification; the repo must allow merge-commit merges). off = no stack
#                         automation. The push can dismiss approvals where branch protection
#                         dismisses stale reviews. (default on)
#   PR_AGENT_STACK_STYLE  tip (default) = retarget just the tip PR and let GitHub's merge cascade
#                         absorb the chain; sequential = retarget + merge members bottom-up.
#                         Sequential halts on repos requiring up-to-date branches. (default tip)
#   PR_AGENT_TABLE_ROWS   PR records in the status table (default 0 = every
#                         record renders; a positive N caps the list — whatever
#                         doesn't fit falls to the frame clip)
#   PR_AGENT_ACTIVITY_LINES  Lines in the status "recent activity" section
#                         (default 6, 0 = hide — frees rows for the table)
#   PR_AGENT_TITLE_W      Title column width in the status table (default 0 =
#                         auto — largest useful width from title content and the
#                         viewport beside the PR column; >0 pins a logical width
#                         (min 5), which may exceed the viewport — metadata
#                         columns scroll off-screen rather than squeeze the title)
#   PR_AGENT_TITLE_LINES  Max lines a TITLE cell wraps over in the status table
#                         (1 = truncate to one line, 0 = no cap; default 3 for
#                         plain status, 0 for status -w). Never shrunk to fit
#                         the screen — only env/saved values change it
#   PR_AGENT_UPDATE_CHECK 1 = check for newer releases in the background; the notice
#                             lands on a later run (default 1, 0 = fully off)
#   PR_AGENT_UPDATE_CHECK_EVERY  Seconds between release checks (default 86400)
#   PR_AGENT_REPO         owner/name to act on when not inside the repo
#   PR_AGENT_STATE_DIR    State root (default ~/.local/state/pr-agent)
#   DEVIN_BIN             Devin CLI binary (default devin)
#   PR_AGENT_DEVIN_CONFIG Devin user config read first for status MODEL (JSONC;
#                         default $XDG_CONFIG_HOME/devin/config.json, else ~/.config/devin/config.json)
#   PR_AGENT_SESSIONS_DB  fallback sessions index (default $XDG_DATA_HOME/devin/cli/sessions.db)
#                         `adaptive` stays `adaptive`; `unknown` = mapped, no evidence,
#                         `—` = no session; bounded refresh keeps last-observed evidence on lapse
#
# Examples:
#   # one-off:
#   PR_AGENT_TABLE_ROWS=10 pr-agent status -w
#   # persist per-repo (watcher must be off: pr-agent off first):
#   PR_AGENT_TABLE_ROWS=10 pr-agent on

# GENERATED from src/ by ./build — edit src/*.sh, never this file.
set -euo pipefail

VERSION="1.0.2"   # release identity — bumped by ./release, shown by 'pr-agent version'
UPDATE_REPO="adzkar/pr-agent"   # upstream home of this script — where 'update' pulls releases from
DEVIN_BIN="${DEVIN_BIN:-devin}"
# SELF stays top-level: BASH_SOURCE[0] names a different frame inside a function.
# STATE_ROOT and every other $HOME-derived global is set by bootstrap (010).
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

die() { echo "pr-agent: $*" >&2; exit 1; }

