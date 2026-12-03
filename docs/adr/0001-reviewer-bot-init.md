# ADR-0001: Reviewer-bot initialization and Devin CLI preflight

- **Status:** Proposed
- **Date:** 2026-12-03
- **Scope:** `pr-agent` (`init`, `on`, `BOTS` consumers, Devin CLI preflight)

## Context

`pr-agent` ignores `[bot]`-suffixed PR feedback unless the bot's login is
explicitly listed in `PR_AGENT_BOTS` (`CFG_BOTS` in the per-repo config).
That default is intentionally safe, but it fails silently: `pr-agent on`
starts a watcher cleanly even when every actionable review on the repository
comes from a bot that is being filtered out (for example, `averrooes[bot]`
on `adzkar/badminton-tournament-api` with an empty `BOTS`).

A second startup hazard shares the same "starts fine, works never" failure
mode: `cmd_on` never checks whether `DEVIN_BIN` (default `devin`) resolves
to an executable. Because the watcher inherits the `on` shell's environment
(via `nohup`) or snapshots `PATH`/`HOME`/`DEVIN_BIN` into a launchd plist at
install time, a missing binary at `on` time guarantees every subsequent
agent round fails.

### Goals

1. Make reviewer-bot configuration explicit before a watcher starts.
2. Provide an explicit `pr-agent init` command supporting interactive
   auto-detection (select by number, typed logins, or mixed) and
   noninteractive positional arguments.
3. Persist reviewer bots strictly to the current repository's
   `$STATE_DIR/config`, preserving unrelated config content and never
   pinning unrelated environment variables.
4. Fail closed on noninteractive `pr-agent on` when no reviewer bot (or
   explicit `AUTHOR_FILTER`) is configured.
5. Provide an explicit `none` escape hatch for users who intentionally opt
   out of bot feedback.
6. Fail closed in `cmd_on` when `DEVIN_BIN` does not resolve to an
   executable file.

### Non-goals

- No global/user-level `BOTS` configuration — per-repo scope is intentional.
- No automatic watcher restart after `pr-agent init` (print a restart
  warning instead).
- No change to feedback-filtering semantics once `BOTS` is configured.
- No automatic trust classification of detected bots — detection is a
  convenience; the user must explicitly confirm/select.
- No prompting or failure from `_loop`, launchd, `status`, `config`, `peek`,
  `logs`, or any other read-only command.
- No Devin CLI authentication/version check (no cheap offline check exists,
  and auth failures already surface loudly in run transcripts).
- No validation of `PR_AUTHOR_FILTER` targeting (watching zero PRs can be
  a legitimate state).

## Verified codebase and API constraints

All constraints below were verified against `pr-agent` v0.4.0, macOS
Bash 3.2.57 / BSD userland, and live GitHub GraphQL/REST responses:

1. **Feedback filtering gates `[bot]` on `BOTS`.** `filter_feedback` drops
   any `[bot]`-suffixed author not present (case-insensitively) in `BOTS`.
   Non-`[bot]` authors pass as humans regardless, so suffixless logins are
   a silent no-op in the feedback allowlist branch.
2. **`AUTHOR_FILTER` overrides human/bot logic completely.** A non-empty
   `AUTHOR_FILTER` (env or saved) is already an explicit reviewer allowlist;
   `pr-agent on` must not prompt for a second overlapping decision.
3. **Empty config values fall through.** `resolve_str` picks the first
   non-empty layer, so `CFG_BOTS=` is indistinguishable from unset. The
   explicit opt-out must be a non-empty sentinel (`none`).
4. **The `none` sentinel is not automatically collision-free.** While the
   allowlist branch only checks `BOTS` for `[bot]` authors, three other
   consumers compare `BOTS` without a `[bot]` gate: `filter_feedback`'s
   `RETRY_RE` and `BOT_STATUS_RE` suppression clauses, `review_failure_plan`,
   and `retry_reset_if_reviewed`. Furthermore, `status_gather` and
   `status_skeleton` format `humans + $BOTS`, and `none` is a valid GitHub
   username. All consumers must read through one `effective_bots` helper
   that maps case-insensitive `none` to empty.
5. **`save_config` pins every `env|saved` setting.** Calling `save_config`
   from `cmd_init` would fossilize unrelated env vars (`PR_AGENT_INTERVAL`,
   display settings, etc.) into the repo config. `init` requires a targeted
   single-key writer. `CFG_SRC_*` markers only govern `DISPLAY_SETTINGS`
   keys and are inert for `BOTS`.
6. **GraphQL `Actor.login` strips `[bot]`.** `gh pr list --json number,reviews`
   uses GraphQL without `__typename` and omits `[bot]` from GitHub App bots
   (verified on `adzkar/pr-agent` PR #54: `gh pr list` returns
   `{"login": "averrooes"}`, whereas REST `pulls/54/reviews` used by
   `fetch_feedback` returns `{"login": "averrooes[bot]", "type": "Bot"}`).
   Detection must therefore use `gh api graphql` selecting
   `author { __typename login }`, filtering `__typename == "Bot"`, and
   appending `[bot]` to match REST `.user.login`.
7. **Repo resolution and bootstrap side effects.** `REPO_SLUG` resolves
   `PR_AGENT_REPO` → `git_repo_name` (offline, `github.com`-only regex) →
   `$STATE_ROOT/current` fallback → `_none`. Top-level bootstrap runs
   `mkdir -p "$STATE_DIR"/{locks,running,seen,feedback,logs}` and
   `maybe_update_check` before command dispatch. The `repo`/`repo_dir`/`me`/
   `base` files exist only after `detect_repo` runs in `cmd_on`, so `init`
   in a fresh repo must resolve `owner/name` without `detect_repo` or
   `current`.
8. **Watcher lifecycle and environment inheritance.** `watch_loop` writes
   its own pid, so `is_running` covers live launchd loops, while a freshly
   bootstrapped or `KeepAlive`-throttled launchd job may transiently lack a
   live pid while `$LAUNCHD_PLIST` exists. `watch_loop` runs
   `cd "$(repo_dir)"` and `run_agent` runs `(cd "$wt" && exec "$DEVIN_BIN" ...)`,
   so relative `DEVIN_BIN` paths break inside worktrees unless canonicalized.
9. **Load-bearing test and runtime invariants.** `tests/smoke.sh` verifies a
   rejected `on 6` writes no `targets` (requiring PR validation before bot
   init, plus a `devin` stub so preflight does not mask validation).
   `tests/upgrade.sh` pins `cmd_config`'s footer substring
   `(saved by 'pr-agent on'`. All code must stay compatible with macOS
   Bash 3.2 and BSD userland under `set -euo pipefail`.
