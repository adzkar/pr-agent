# pr-agent

Watch GitHub PRs for new review feedback and address it with a persistent
[Devin CLI](https://devin.ai) session per PR.

Unlike a spawn-per-event watcher, each PR gets its own long-lived Devin session
stored in a PR → session/worktree map. New feedback resumes that session
(`devin -r`), so the agent keeps context across review rounds instead of
starting cold.

## Requirements

- macOS (uses BSD `date -j`, `stat -f`, `lockf`, `osascript`, `launchctl`)
- `bash`, `git`, `jq`
- [`gh`](https://cli.github.com) — authenticated
- Devin CLI in `PATH` as `devin` (or point `DEVIN_BIN` at it) — `pr-agent on`
  fails fast when it doesn't resolve to an executable, since a watcher without
  it can only fail every agent round

## Install

```sh
install -m 755 pr-agent /usr/local/bin/pr-agent
```

Once installed, `pr-agent update` replaces it with the latest GitHub release
(`--check` peeks first; releases are published by `./release`). `update` swaps
whichever copy you invoke — it refuses one inside a git worktree, like this
repo's editable file, unless `--force`.

The install is atomic — the new script is downloaded, its sha256 verified,
staged next to the target, then `mv`ed over the resolved real file (a symlinked
install keeps its link) — so a dead download, bad checksum, or failed stage
leaves the previous executable in place. Per-repo state is never touched:
config, session/worktree map, seen markers, and logs all carry forward.
`update X.Y.Z` pins a version, and that path doubles as rollback — downgrading
reinstalls an older release, which keeps working on newer state files.

A running watcher keeps the old executable until you restart it (the update
prints a restart note when one is detected) — restart it the way it was
started, not with a bare `pr-agent on`, which would reset an explicit `on N…`
watch list to "all your PRs" and drop `--launchd` supervision. An open
`status -w` likewise keeps rendering with the code it launched on; close and
reopen it for the new renderer.

## Quick start

```sh
cd your-repo
pr-agent init          # first time only: pick reviewer bots + optionally pin a Devin model
pr-agent on            # watch your open non-draft PRs, poll every 2m
pr-agent status -w     # live dashboard — arrow keys / jkhl scroll both axes, q or Ctrl-C to exit
```

`on` needs to know which `[bot]` reviewers to react to: with none configured it
prompts once per repo (interactive) or fails closed with remediation
(noninteractive) — a watcher that silently ignores bot feedback is worse than
no watcher. Opt out explicitly with `pr-agent init none` or
`PR_AGENT_BOTS=none`; a non-empty `PR_AGENT_AUTHOR` also bypasses the check.

The same first-time setup offers an optional per-repo Devin model pin. Empty
input keeps the supported inherit-the-CLI-default behavior; entering a model
id saves it for every later agent invocation. The noninteractive forms are
`pr-agent init --model <id>` (or `PR_AGENT_MODEL=<id> pr-agent init`) and
`pr-agent init --model inherit` removes the pin. `inherit` is only a
write-time keyword — unlike the bots `none` sentinel it is never a valid
runtime setting. Init probes candidates against `devin` when possible;
a probe that cannot reach a verdict (for example offline or an unresolvable
binary) is noted and does not block setup. If an exported `PR_AGENT_MODEL`
would continue overriding the write or deletion, init warns that it must be
unset.

New feedback on a watched PR — a review, a line comment, or a comment starting
with `/agent` — triggers an agent round in that PR's own worktree. `status`
shows where every PR stands.

## Commands

| Command | What it does |
| --- | --- |
| `pr-agent init [--model MODEL\|inherit] [bots \| none]` | Configure this repo's reviewer bots and optional Devin model pin. Bots are comma-separated `[bot]` logins, or `none` to explicitly disable bot feedback. With no arguments in an interactive terminal: detects reviewer bots and prompts for bots, then an optional model. `--model`/`PR_AGENT_MODEL` is the scriptable model-only path; `inherit` deletes the pin. Writes only targeted keys in the repo config. |
| `pr-agent on [--launchd] [all \| N...]` | Start watching (default: your open non-draft PRs — `PR_AGENT_PR_AUTHOR` sets which authors, `@all` = everyone). `--launchd` runs under launchd so the watcher survives reboots/crashes. Requires reviewer-bot configuration — prompts once per repo when interactive, fails closed otherwise (see `init`). |
| `pr-agent off [--now]` | Stop the watcher (`--now` also kills running agents) |
| `pr-agent status [-w [SECS]]` | Dashboard (`-w`: live refresh, default 5s) |
| `pr-agent logs [N] [-f]` | Event log, or PR N's latest agent transcript (`-f` follow) |
| `pr-agent add \| rm N...` | Add/remove PR numbers from an explicit watch list |
| `pr-agent run N [--force]` | Process PR N now in the foreground (`--force`: redo last round) |
| `pr-agent tell N "message"` | Send your own instruction to PR N's session (background) |
| `pr-agent attach N` | Open PR N's session interactively in its worktree |
| `pr-agent peek N` | Show unprocessed feedback for PR N (no action) |
| `pr-agent mark-seen N` | Mark current feedback as handled (no action) |
| `pr-agent pause \| resume N` | Stop/restart automatic runs for one PR |
| `pr-agent retry N [--dry-run]` | Ping the review bot if its latest review run failed |
| `pr-agent reset N` | Forget PR N's session — the next round starts a fresh session |
| `pr-agent reset-rounds N` | Reset PR N's round counter — lifts the `PR_AGENT_MAX_ROUNDS` auto-run limit, keeps the session |
| `pr-agent gc [--yes]` | Clean up worktrees/branches/state of merged & closed PRs and stale non-PR state |
| `pr-agent sync [--apply [N]]` | Report open PRs whose branch is behind their base; `--apply` merges the base into them via their agent sessions. Optional N: only PRs whose "do not review" banner depends on merged PR N. |
| `pr-agent stack [-v] [--apply [chain-id]]` | Report stacked-PR chains: a chain is a linear sequence of open same-repo PRs where each PR's base is the previous PR's head branch, bottoming out at the default base. Shows per-member merge readiness (draft/paused/review/conflicts/watch scope), the containment invariant (whether every member head is an ancestor of the tip — i.e. a restack is needed), and ineligible structures (forked/duplicate-head/cyclic/orphaned). `-v` also prints the chain key. `--apply` restacks and merges every ready chain (or the given one): rebases merge-free members bottom-up onto the destination tip in a detached scratch worktree, preserves merge-carrying members by merging the rewritten parent into them rather than flattening their history, falls back to a merge cascade on rebase conflicts, pushes all rewritten branches in one atomic force-with-lease batch, and repairs clean member worktrees. Already-current chains skip rewriting; conflicting chains halt safely with nothing pushed. Once restacking converges, re-verifies the pre-merge gate, containment, and merge-commit capability, then merges via `PR_AGENT_STACK_STYLE` (`tip` default: retargets only the tip onto the default base and merges with `--match-head-commit`, auto-merge first with direct fallback, verifying every intermediate cascades to `MERGED`; `sequential`: retargets and merges bottom-up), resuming cleanly from persisted in-flight state if interrupted. See **Stacked PRs** below. |
| `pr-agent config` | Show effective settings and where each came from (env/saved/default) |
| `pr-agent map` | Show the raw PR → session/worktree map (JSON) |
| `pr-agent version` | Print the installed version |
| `pr-agent update [--check] [--force] [X.Y.Z]` | Self-update the invoked copy to the latest (or given) release — `--force` reinstalls and permits a git-worktree copy |

## Stacked PRs

A **chain** is a linear sequence of open same-repo PRs where each PR's base is the previous PR's
head branch, bottoming out at the default base — the shape `git rebase` stacking workflows and
Graphite-style tooling produce. `pr-agent stack` reports every chain in the watch scope with
per-member readiness and the containment invariant; `pr-agent stack --apply` executes ready
chains end-to-end:

1. **Restack** — merge-free members are rebased onto their parent's rewritten tip in a detached
   scratch worktree (never touching your checkout or per-PR worktrees). Members whose replay
   range contains merge commits instead receive a merge of the rewritten parent, preserving
   merge topology rather than flattening it; a rebase-leg conflict falls back to a merge
   cascade. All rewritten branches push in a single `--atomic` batch with per-branch
   `--force-with-lease` — the only force-push the tool ever performs — so a concurrent push or
   a mid-cascade failure leaves the remote completely untouched, never half-restacked. Members
   already containing their parent are skipped (a bottom branch carrying a main-sync merge
   commit is never flattened), and clean member worktrees fast-forward to the rewritten refs
   afterwards; dirty trees and unpushed local commits are left byte-untouched.
2. **Merge** — in the default tip style, the tip PR is retargeted onto the default base (exactly
   one edit) and merged with `--match-head-commit` pinning the reviewed sha; sequential style
   retargets and merges members bottom-up. Auto-merge is armed when the repo allows it, with an
   immediate direct-merge fallback; once armed for the pinned head it is polled rather than
   re-armed. The cascade is then verified: every member must reach MERGED. **Requires the repo
   to allow merge-commit merges** — squash/rebase merging breaks the cascade, so a repo without
   it is a permanent refusal: the chain parks in `merge_refused` (one explanatory comment,
   automation stopped) until the setting changes and a manual `--apply` re-runs — a stale
   cached capability never blocks the resume, it is re-probed fresh.
3. **Resume** — everything is keyed and persisted before mutation, so re-running `--apply`
   after a halt picks up where it stopped rather than restarting. If a parked chain was
   resolved manually (for example, its tip merged by hand), the resume recognizes the completed
   merge and verifies the cascade instead of re-running a stale member gate.

Configuration:

| Key | Values | Meaning |
| --- | --- | --- |
| `PR_AGENT_STACK_MERGE` | `on` (default) / `auto` / `off` | `on` lets the watcher restack fully-ready chains that fell out of date — it never retargets or merges a PR, and leaves in-flight and parked merges alone. `auto` restacks *and* merges: it executes fully-ready chains end-to-end and advances in-flight ones every poll cycle. `off` means no watcher automation. An unrecognized value falls back to the default (`on`) and is reported by `pr-agent config`. Manual `--apply` executes chains end-to-end, merge included, under every value, and chain-owned members stay excluded from main-sync either way; see the caveats. |
| `PR_AGENT_STACK_STYLE` | `tip` (default) / `sequential` | `tip` retargets just the tip PR and lets GitHub's cascade absorb the chain. `sequential` retargets and merges members bottom-up; on repos with "require branches to be up-to-date" protection, sequential halts after the first merge (each merge advances the base, making the next member out-of-date) — tip style doesn't hit this. |

Caveats worth knowing:

- **The default force-pushes approved stacks.** With `PR_AGENT_STACK_MERGE=on` the watcher
  rewrites a chain's branches (one atomic `--force-with-lease` push) once every member is open,
  approved, not a draft, not paused and in the watch scope, the bottom PR isn't conflicting, and
  the chain is behind the default base or its own parents. Local copies of those branches then
  need a reset or rebase, and repos that dismiss stale approvals lose them on each restack — if
  the default branch moves often this repeats: approve, restack, dismissed, approve again. Set
  `PR_AGENT_STACK_MERGE=off` and restart the watcher to turn it off. Standalone PRs are never
  restacked.
- **Switching `auto` → `on` doesn't cancel a merge already under way.** The watcher stops
  advancing it, but auto-merge already armed on GitHub still fires; disarm it there, then finish
  the chain with `--apply` or release it with `pr-agent reset <bottom-pr>`.
- **Approval dismissal is a hard halt.** If a review is dismissed or a member turns conflicting
  after the restack lands, the merge refuses to proceed — re-approve and re-run; the idempotent
  restack skip means the re-run goes straight to merge.
- **CODEOWNERS/expanded-diff:** retargeting expands the tip's diff to the whole stack, which can
  revoke mergeability under strict CODEOWNERS rules. The halt output names the exact unwind
  command (`gh pr edit <tip> --base <original-base>`).
- **Backoff:** a chain whose restack conflicts, or fails repeatedly, blocks on its chain key. The
  watcher tries again once a member branch or the default base changes (a persisting conflict is
  then commented again); a manual `--apply` retries immediately, and also merges. Merge refusals use the same `MAX_FAILS` budget: pending checks, unknown
  post-retarget mergeability, and an armed auto-merge don't consume it, but a permanent
  protection/head-pin refusal leaves the chain in `merge_refused` and automation parked until a
  manual `--apply` — no silent retry spin.
- In the watcher, chains defer while another stack executor is active or any member has an agent
  running or a lock held by a live owner, and a ready chain wins over `main-sync` on its bottom
  PR — no wasted sync sessions. Executor/member locks carry owner metadata: dead-owner stale
  locks are reclaimed instead of blocking forever, while watcher startup leaves live manual
  applies and still-running agents untouched.
- **Chain members are excluded from `main-sync` while the chain owns them.** Any member of a
  chain with persisted in-flight (`merging`/`verifying`) or parked (`merge_blocked`/
  `merge_refused`) state is skipped by sync in every mode, including `STACK_MERGE=off` — the
  merge legs of a manual `--apply` run without holding member locks, so this scan is what keeps
  a concurrent watcher from merging `origin/<base>` into a member mid-cascade and breaking the
  head pin. Skips are printed in `sync` report/apply output and clear a stale
  `sync_pending` dashboard marker. Resume the chain with
  `pr-agent stack --apply`; if the state is stranded (interrupted run you don't intend to
  finish), `pr-agent reset <bottom-pr>` clears it and sync coverage resumes. If you never run
  the stack commands or `auto`, no such state exists. In `on` mode, members being restacked in a
  poll also sit out that poll's sync.

## The dashboard

`pr-agent status` prints the state of everything being watched; `-w` repaints
it live on the terminal's alt screen. The live view never blocks on GitHub:
refresh runs in a bounded background worker — a `↻ refreshing` footer shows
while it's out, and a `⚠ refresh failed` footer keeps the last good snapshot
on screen if a gather overruns `PR_AGENT_GATHER_TIMEOUT` (default 60s).

```
pr-agent v0.3.1  ● watching (pid 10391)   owner/repo
watching open PRs by @me · every 2m · mode dangerous · conflicts · 2 parallel · max 10 rounds · reacts to humans + review-bot[bot] · next poll in 1m34s

┌──────┬───────────────────────────────────────────┬────────────────┬───────────────────────┬────────┬───────────┬──────────┬─────────────┐
│ PR   │ TITLE                                     │ REVIEW         │ AGENT STATE           │ ROUNDS │ MODEL     │ LAST RUN │ SESSION     │
├──────┼───────────────────────────────────────────┼────────────────┼───────────────────────┼────────┼───────────┼──────────┼─────────────┤
│ #266 │ payment changes for the currency refactor │ ✗ changes req. │ ↻ agent working 2m30s │ 9      │ swe-2-max │ 2m ago   │ pumped-leaf │
│ #252 │ activate the watcher when a repo is added │ ✓ approved     │ merged — done         │ 2      │ adaptive  │ 6d ago   │ calm-river  │
│      │ … 2 more — TABLE_ROWS=2                                                                                                          │
└──────┴───────────────────────────────────────────┴────────────────┴───────────────────────┴────────┴───────────┴──────────┴─────────────┘

recent activity  (full log: pr-agent logs · agent transcript: pr-agent logs N)
  Jan 06 19:04  #330   round 1 done at 19:04
  Jan 06 18:51  #329   linked to session pumped-leaf

↻ agent is addressing feedback on #266. Follow along: pr-agent logs 266 -f  · steer: pr-agent attach 266
```

- **Open PRs come first**, then merged/closed history (dimmed); within each
  group rows are ordered by **latest activity** (GitHub updates and agent
  runs). PRs that aged out of the live list keep their title/state from a
  side cache (`prs_extra.jsonl`).
- **AGENT STATE** is the live verdict per PR: working, new items pending,
  failed/retrying, worktree blocked (the PR branch is checked out in the main
  checkout), paused, hit the round limit, gave up, waiting for review,
  all feedback handled, or done.
- The table is a **logical grid wider than the terminal can be**: `PR`,
  `TITLE`, `REVIEW`, `AGENT STATE`, `ROUNDS`, and `MODEL` always render, and
  metadata columns are measured at their real content width rather than
  squeezed or dropped to make the row fit. `status -w` shows a bounded
  window of that grid — the PR column stays pinned on the left and the rest
  is reachable by scrolling right (`←`/`→` or `h`/`l`, `0`/`$` for the
  edges); plain `pr-agent status` still prints the complete table.
- Titles wrap over up to `PR_AGENT_TITLE_LINES` lines (`1` = truncate, `0` =
  no cap; default `3` for plain `status`, `0` for `status -w`) at one logical
  width, and the cap is never shrunk to fit the screen — only env or saved
  values change it. The other cells render on the first line; continuation
  lines keep the title text with blank metadata cells.
- `PR_AGENT_TABLE_ROWS` counts PR records, not screen lines: `0` (default)
  renders every record — in `-w` the record region scrolls vertically
  (`↑`/`↓` or `k`/`j`, `PgUp`/`PgDn`, `g`/`G` for top/bottom) so every body
  line stays reachable; a positive `N` keeps the first `N` records and
  summarizes the rest in a `… N more` row (also scrollable into view). To
  leave more room for records, shrink or hide the activity block via
  `PR_AGENT_ACTIVITY_LINES`.
- **recent activity** tails the deduplicated event log; the last line is a
  contextual "what now" hint with the command to run.
- `MODEL` shows a non-empty `PR_AGENT_MODEL`/`CFG_MODEL` pin for every
  mapped session when one is configured (control bytes are stripped for
  display, and the header echoes `· model <pin>`); rows without a mapped
  session id still show `—`.
  Without a pin, print-mode sessions follow the Devin CLI's current default,
  so the column reads `agent.model` offline from the Devin user config —
  `$XDG_CONFIG_HOME/devin/config.json`, or `~/.config/devin/config.json`
  when XDG is unset — including the CLI's JSONC comments and trailing
  commas. If that config is missing or unreadable it falls back to
  per-session evidence from the Devin sessions index —
  `unknown` means a session is mapped but no source has readable evidence.
  Router choices like `adaptive` stay `adaptive`; the column never infers a
  concrete model. Evidence refreshes on a bounded background pass
  (`PR_AGENT_MODEL_TIMEOUT`, default 10s); when it lapses the last observed
  value stays. `LAST RUN` and `SESSION` are optional: they join the grid only
  when they fully fit in the spare width after the core columns.
- On a very small terminal (under ~30 columns or 8 rows) the dashboard
  degrades to a compact safe state instead of a clipped grid.
- In `-w`, `↑`/`↓` or `k`/`j` and `←`/`→` or `h`/`l` scroll each axis,
  `PgUp`/`PgDn` page the body, `g`/`G` (or `Home`/`End`) and `0`/`$` jump to
  the vertical and horizontal edges, and `q`, `Ctrl-C`, or end-of-input
  exits — the terminal (modes, cursor, alt screen) is always handed back on
  the way out, including on `SIGINT`/`SIGTERM`.
- Piped or without a terminal, `status` and `status -w` print one plain
  snapshot and exit — no cursor controls, no waiting on keys. `NO_COLOR=1`
  strips colors; terminals without capabilities get literal fallbacks.

## What counts as feedback

- Submitted reviews and line-level review comments
- Issue comments on the PR — including review-bot notices
- **Your own comments starting with `/agent`** (configurable via `PR_AGENT_TRIGGER`)
- Bot logins listed in `PR_AGENT_BOTS` (unset by default — run `pr-agent init`
  to detect and configure your review bots, e.g. `PR_AGENT_BOTS=review-bot[bot]`,
  or `none` to explicitly opt out); other bots are ignored
  unless listed in `PR_AGENT_AUTHOR`
- Optionally: failing CI checks (`PR_AGENT_CI=1`) and merge conflicts
  (`PR_AGENT_CONFLICTS=1`)
- Review-bot failure notices (`Review failed: …`) are handled by the script
  itself — it pings the bot on the PR, no agent session needed (`pr-agent retry`)

## Configuration

Every setting resolves env → saved → default: `PR_AGENT_*` env vars win,
then the per-repo config saved by `pr-agent on`, then the built-in default
(`pr-agent config` shows each effective value with its source — `env`,
`saved`, or `default` — plus any rejected invalid values). `on` only pins
values that came from env or an earlier save — a setting still at its
built-in default stays unpinned, so defaults like `TITLE_LINES` can vary
by mode. Across the display keys `0` is consistently the permissive/off
choice — `TABLE_ROWS` and `TITLE_LINES` uncapped, `TITLE_W` auto,
`ACTIVITY_LINES` hidden. A one-off env never touches the file; e.g.
`PR_AGENT_TITLE_LINES=0 pr-agent status` shows full titles for that
invocation only.

`PR_AGENT_MODEL` is passed as `--model` on every Devin invocation,
including resumes, so saving it later also applies to the next run of a
session created before the pin — no session reset or migration is needed
(a running watcher picks it up after restart).
Leaving it empty preserves the Devin CLI's own resolution. Identifiers are
passed verbatim — short aliases can float, and reasoning suffixes such as
`-high` are part of the identifier. Unpinned sessions inherit Devin's own
resolution chain: the live `agent.model` setting supplies the default,
interactive model switching rewrites that setting, and unpinned automation
therefore drifts with whatever was last selected interactively. On the
ordinary `nohup` watcher path the chain also includes an exported
`DEVIN_MODEL`; `--launchd` snapshots a fixed environment and does not
propagate `DEVIN_MODEL`. An explicit `PR_AGENT_MODEL` pin wins because it is
passed as the CLI flag. `inherit` is a write-time keyword accepted by `init`
to delete the pin, not a runtime model id: a stray exported
`PR_AGENT_MODEL=inherit` is passed literally and Devin rejects it (and `on`'s
usual env migration saves that invalid literal while it remains exported).
Because process environment is not stable evidence later, the unpinned status
display reads the CLI config file rather than trying to reconstruct a
watcher's inherited `DEVIN_MODEL`.

| Var | Default | Meaning |
| --- | --- | --- |
| `PR_AGENT_INTERVAL` | `120` | Poll seconds |
| `PR_AGENT_MODE` | `dangerous` | `devin --permission-mode` |
| `PR_AGENT_SANDBOX` | `0` | Pass `--sandbox` to devin |
| `PR_AGENT_MODEL` | — | Pass `--model` verbatim to every devin invocation; empty passes no flag |
| `PR_AGENT_AUTHOR` | anyone but you | Comma list; only react to these logins |
| `PR_AGENT_PR_AUTHOR` | `@me` | Comma list; in `all` mode only watch PRs by these authors (`@me` = your login, `@all` = everyone). Explicit targets (`on N…`) are unaffected |
| `PR_AGENT_BOTS` | — | Comma list of `[bot]` logins to react to (e.g. your review bot), or `none` to explicitly disable bot feedback — usually set per repo via `pr-agent init` |
| `PR_AGENT_TRIGGER` | `/agent` | Prefix that turns your own comment into feedback |
| `PR_AGENT_MAX_FAILS` | `3` | Consecutive failed runs before giving up |
| `PR_AGENT_MAX_ROUNDS` | `10` | Stop auto-runs after this many rounds (`0` = off) |
| `PR_AGENT_STOP_ON_APPROVE` | `1` | Stop auto-runs once the PR is approved |
| `PR_AGENT_CONCURRENCY` | `2` | Parallel agent runs across PRs |
| `PR_AGENT_CI` | `0` | Treat failing CI checks as feedback |
| `PR_AGENT_CONFLICTS` | `0` | Treat merge conflicts as feedback |
| `PR_AGENT_NOTIFY` | `1` | macOS notifications |
| `PR_AGENT_RETRY` | `1` | Ping the review bot on failed review runs |
| `PR_AGENT_RETRY_MAX` | `3` | Retry pings per PR before giving up |
| `PR_AGENT_RETRY_RE` | `^Review failed:` | jq regex on bot bodies marking a failed run |
| `PR_AGENT_RETRY_MSG` | — | Ping comment template; `{reviewer}` → the bot's handle |
| `PR_AGENT_SKIP_RE` | in-progress markers | Regex; matching feedback bodies are ignored |
| `PR_AGENT_BOT_STATUS_RE` | `\b(underway\|already running\|queued)\b` | jq regex (case-insensitive, unanchored); top-level comments from `[bot]`/`BOTS` authors that are just status narration, not findings — reviews/line comments always pass, and "in progress" is deliberately absent (too common in findings prose) |
| `PR_AGENT_SETUP` | — | Command run inside a new worktree instead of the built-in env-file + `node_modules`/bun setup |
| `PR_AGENT_MAIN_SYNC` | `0` | Each poll also auto-syncs open PRs behind the default base |
| `PR_AGENT_STACK_MERGE` | `on` | Watcher automation for fully approved stacked chains: `on` (restack only — force-pushes, never merges), `auto` (restack and merge) or `off` — see **Stacked PRs** |
| `PR_AGENT_STACK_STYLE` | `tip` | Merge strategy for `pr-agent stack --apply`: `tip` (retarget only the tip PR onto the default base so GitHub cascades the intermediates) or `sequential` (retarget and merge bottom-up) |
| `PR_AGENT_TABLE_ROWS` | `0` | PR records in the status table (`0` = every record renders — interactive overflow scrolls/clips; `N` = cap the list) |
| `PR_AGENT_ACTIVITY_LINES` | `6` | Lines in the status "recent activity" section (`0` = hide — frees rows for the table) |
| `PR_AGENT_TITLE_W` | `0` | Title column width in the status table (`0` = auto — the largest useful width the title content and the viewport beside the PR column allow; `>0` pins a logical width (min 5), which may exceed the viewport) |
| `PR_AGENT_TITLE_LINES` | `3` plain / `0` `-w` | Max lines a TITLE cell wraps over in the status table (`1` = truncate to one line, `0` = no cap). The interactive default is uncapped; never auto-shrunk — set it explicitly to cap titles |
| `PR_AGENT_GATHER_TIMEOUT` | `60` | Seconds a `status -w` background refresh may run before it's killed and the dashboard keeps the last snapshot (marked stale) |
| `PR_AGENT_PENDING_TIMEOUT` | `15` | Seconds each PR's pending-feedback fetch may take inside a status gather |
| `PR_AGENT_MODEL_TIMEOUT` | `10` | Seconds the whole session-model refresh may take inside a status gather |
| `PR_AGENT_GH_TIMEOUT` | `30` | Seconds a single `gh` call in the cache-refresh paths (`pr list`, backfill `pr view`) may take before it's killed — a broken network degrades to stale-cache + the gh-error badge instead of a silent stall |
| `PR_AGENT_DEVIN_CONFIG` | `$XDG_CONFIG_HOME/devin/config.json` (`~/.config/devin/config.json` when unset) | Devin CLI config the status `MODEL` column reads for the live unpinned default (read-only) |
| `PR_AGENT_SESSIONS_DB` | `$XDG_DATA_HOME/devin/cli/sessions.db` | Devin sessions index used as fallback `MODEL` evidence when the CLI config is unreadable (read-only) |
| `PR_AGENT_UPDATE_CHECK` | `1` | Check for newer releases in the background; notice appears on a later run (`0` disables the check and any pending notice) |
| `PR_AGENT_UPDATE_CHECK_EVERY` | `86400` | Seconds between release checks |
| `PR_AGENT_REPO` | — | `owner/name` to act on when not inside the repo |
| `PR_AGENT_STATE_DIR` | `~/.local/state/pr-agent` | State root |
| `DEVIN_BIN` | `devin` | Devin CLI binary |

To use it, e.g. for `PR_AGENT_TABLE_ROWS`:

```sh
# one-off
PR_AGENT_TABLE_ROWS=10 pr-agent status -w

# persist per-repo (watcher must be off: pr-agent off first)
PR_AGENT_TABLE_ROWS=10 pr-agent on
```

## State & how it works

- State lives under `~/.local/state/pr-agent/repos/<owner>__<repo>`: the
  PR → session/worktree map (`map.json`), event log (`watch.log`), PID,
  feedback caches, agent transcripts.
- The dashboard keeps its own read-friendly caches alongside — `prs.jsonl`
  (the PR list), `prs_extra.jsonl` (aged-out PRs), `status_pending`
  (unprocessed-feedback counts), `status_models` (last observed session
  models) — rebuilt per refresh and published atomically. Gathering status
  never creates or rewrites `seen/` markers.
- Each agent round runs in a dedicated worktree for the PR's branch, so your
  own checkout is never touched.
- Commands run inside a repo act on that repo; elsewhere they act on the repo
  last started with `pr-agent on` (or `PR_AGENT_REPO`).
- `pr-agent gc` removes worktrees, branches, and state for merged/closed PRs —
  plus stale state for numbers that turn out not to be PRs. Run it periodically
  to reclaim disk.

## Contributing

Edit `src/*.sh`, run `./build`, then run the test list in
[AGENTS.md](AGENTS.md). `pr-agent` is generated from `src/` and committed, so
commit both and never edit it directly.

The tool ships as one bash script — see [AGENTS.md](AGENTS.md) for
edit/verify/install rules and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for
the code map and execution flows. Maintainers cut releases with
`./release [patch|minor|major|X.Y.Z]`, which bumps `VERSION`, tags `vX.Y.Z`,
and publishes a GitHub release with the script + checksum assets — see
[docs/RELEASING.md](docs/RELEASING.md) for the step-by-step. It's
resumable after an interrupted run, and `./release X.Y.Z` mints the
checked-in `VERSION` if it was never released.
