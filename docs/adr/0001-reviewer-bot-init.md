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

## Decisions

### D1 — Offline repo resolution for `init`, explicit repo parameter for shared flow

`resolve_init_repo` resolves `owner/name` from `PR_AGENT_REPO` (validated
to contain a single `/` with non-empty halves), else `git_repo_name` from
the local `origin` remote, else dies with actionable instructions. It never
consults `$STATE_ROOT/current` and never calls `detect_repo`, so `init`
cannot accidentally configure the last-watched repo or write `repo`/
`repo_dir`/`me`/`base`.

The shared interactive orchestration helper
`select_reviewer_bots <repo> <candidates-file>` takes `owner/name`
explicitly: `cmd_init` passes `resolve_init_repo`, while `cmd_on`'s
`ensure_bots_init` passes `"$(repo)"` (already resolved by `detect_repo`
via `gh repo view`, which also works for non-`github.com` remotes and
local test remotes). The caller creates and registers the candidates file
before stdout-capturing the helper — a registration inside the
command-substitution subshell would never reach the parent's `EXIT` trap.

- **Alternative rejected:** Running `detect_repo` inside `init` or falling
  back to `current` — `detect_repo` adds three GitHub calls and mutates
  state files beyond `config`, while `current` risks writing config into an
  unrelated repo.

### D2 — Targeted single-key config persistence (`save_config_value`)

`cmd_init` writes `CFG_BOTS` through a dedicated atomic single-key writer
(`save_config_value NAME VALUE`) instead of `save_config`:

- Stages a temp file inside `$STATE_DIR` (`mkdir -p "$STATE_DIR"` +
  `mktemp "$STATE_DIR/config.XXXXXX"`) and replaces via `mv -f` so renames
  are always same-filesystem atomic.
- Validates `NAME` (`^[A-Z0-9_]+$`), rejects empty `VALUE`, and performs an
  anchored `^CFG_<NAME>=` strip so comments or unknown keys merely
  mentioning `CFG_BOTS` survive untouched, while duplicate `CFG_BOTS=`
  lines collapse to one.
- Uses `printf %q` to match `save_config` quoting and round-trip through
  shell sourcing.
- Creates a missing config with `# pr-agent config v2`; preserves existing
  headerless legacy configs without unsolicited modernization.

In `cmd_on`, `ensure_bots_init` sets `BOTS` and `SRC_BOTS=saved` in memory
and relies on `cmd_on`'s existing `save_config` call — one save path, no
double write.

- **Alternative rejected:** Reusing `save_config` in `cmd_init` — would
  silently persist unrelated `PR_AGENT_*` env overrides from the user's
  shell into the repo config.

### D3 — Strict GitHub login grammar, canonicalization, and suffixless warnings

`normalize_bots_input <raw> <candidates-file>` is pure (no `gh`, no TTY, no
config writes) and enforces:

- Comma splitting with whitespace trimming; leading, trailing, and
  consecutive commas are rejected (avoiding Bash 3.2's `IFS=, read -ra`
  trailing-empty-field drop).
- Numeric tokens map 1-based to rows in `<candidates-file>` in displayed
  order, guarded against octal coercion (`10#`) and integer overflow
  (over-length digit strings rejected before arithmetic).
- Logins match the GitHub grammar under `LC_ALL=C` (ASCII letters, digits,
  hyphens; no leading/trailing hyphen; 1–39 base chars; optional literal
  `[bot]` suffix matched case-insensitively with regex stored in a `local`
  variable for Bash 3.2 `\[`/`\]` safety).
- Case-insensitive deduplication across numeric and manual entries (e.g.
  `1,1` or `1,averrooes[bot]`), preserving first base-login spelling and
  order while canonicalizing `[BOT]` → `[bot]`.
- Suffixless logins are accepted (needed for retry-ping matching of
  user-account-style bots), but `warn_bots_entry` emits a loud stderr
  warning in both interactive and noninteractive paths explaining that
  bare logins will not match `[bot]`-suffixed reviewers.

- **Alternative rejected:** Blocking suffixless logins outright — breaks
  legitimate retry-ping configuration for user-account-style review bots.

### D4 — `none` sentinel and `effective_bots`

`none` (case-insensitive) is the explicit opt-out sentinel. It must appear
alone (`none,foo[bot]` and `none,1` are rejected) and canonicalizes to
lowercase `none` in `normalize_bots_input`.

A single helper `effective_bots` whitespace-trims comma entries and drops
case-insensitive `none` wherever it appears (init-written values can only
contain it alone, but env/hand-edited configs cannot be validated at write
time). It is wired into every `BOTS` consumer in Issue 2 alongside
`pr-agent init none`:

- `filter_feedback`, `review_failure_plan`, and `retry_reset_if_reviewed`
  (prevents sentinel collisions in `RETRY_RE`/`BOT_STATUS_RE`/retry paths),
- `status_gather` and `status_skeleton` (prevents `humans + none` in the
  dashboard header).

`cmd_config` continues to print `BOTS  none (saved)` so the opt-out stays
explicit.

- **Alternative rejected:** Leaving `none` raw in filters and fixing only
  the two status strings in Issue 3 — would ship a broken `humans + none`
  status header in Issue 2 and leave `RETRY_RE`/`BOT_STATUS_RE` exposed to
  a `none` author collision.

### D5 — GraphQL auto-detection with bounded execution

`detect_reviewer_bots <repo>` runs one bounded `gh api graphql` call under
`run_bounded` (8–10s deadline) over the 50 most recently updated PRs and
their last 50 reviews:

```graphql
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    pullRequests(first: 50, orderBy: {field: UPDATED_AT, direction: DESC}) {
      nodes {
        number
        reviews(last: 50) {
          nodes { state submittedAt author { __typename login } }
        }
      }
    }
  }
}
```

- Filters `(.author.__typename // "") == "Bot"`, `(.author.login // "") != ""`,
  and `state` in `APPROVED|CHANGES_REQUESTED|COMMENTED`.
- Synthesizes `<login>[bot]` (unless already `[bot]`-suffixed), groups
  case-insensitively preserving first spelling, counts reviews and distinct
  PRs, tracks the latest PR number, sorts by latest `submittedAt`
  descending, and caps output at 5 TSV rows.
- Any failure, timeout, or empty result degrades cleanly to manual input.

- **Alternative rejected:** `gh pr list --json number,reviews` — GraphQL
  `Actor.login` strips `[bot]` and `gh pr list` omits `__typename`, causing
  zero detections for every GitHub App bot.

### D6 — Interactive prompt semantics, abort escapes, and `init_tty`

- `init_tty` checks `[ -t 0 ]` only — piped stdin is always noninteractive
  even when a controlling terminal exists.
- `prompt_reviewer_bots` writes all instructions, candidates, current
  value/provenance (`$BOTS ($SRC_BOTS)`), and errors to **stderr**; only
  the normalized value is printed to **stdout** for capture.
- Invalid input re-prompts indefinitely with a clear reason; abort (exit
  nonzero, save nothing) occurs on empty/whitespace input, `q`/`quit`
  (case-insensitive), Ctrl-C, or EOF (`IFS= read -r` guarded under
  `set -euo pipefail`).
- Temporary candidates files use an explicit `${TMPDIR:-/tmp}` template
  (macOS bare `mktemp` ignores `TMPDIR`), are registered in a global by the
  caller before the stdout capture, and are cleaned by an `EXIT` trap
  (required under Bash 3.2 `set -u`, where `EXIT` traps cannot read
  function `local`s).
- `cmd_init` warns when `PR_AGENT_BOTS` env overrides the saved value and
  when a watcher is active (live pid *or* `$LAUNCHD_PLIST`). `cmd_on`
  keeps its existing `is_running` guard so Issue 3 stays focused on
  initialization.

- **Alternative rejected:** Aborting on first typo or probing `/dev/tty` —
  aborting on typo frustrates first-run `on`, while `/dev/tty` probing can
  hang scripted invocations with piped stdin.

### D7 — Best-effort warn-only login existence check (`warn_bots_entry`)

`warn_bots_entry <normalized-list> [candidates-file]` checks manually
entered logins (skipping any login already present case-insensitively in
`candidates-file` and skipping `none`) via tightly bounded (~2–3s)
`gh api "users/$item"` calls, where `$item` is the exact normalized entry
including any `[bot]` suffix (stripping the suffix can 404 a real GitHub
App bot or resolve an unrelated user/organization):

- Warns on stderr **only** when stderr reports HTTP 404 (`HTTP 404` /
  `Not Found`, mirroring `gh_err_not_pr`), never on bare nonzero exit.
- Auth errors, rate limits, 5xxs, and timeouts (`rc 124`) skip silently and
  short-circuit remaining lookups so offline multi-entry saves do not
  multiply timeouts.
- Called from both `cmd_init` and `ensure_bots_init` (via
  `select_reviewer_bots`).

- **Alternative rejected:** Making login existence a hard error — turns a
  local config write into a fragile network dependency.

### D8 — Fail-closed `cmd_on` ordering and Devin CLI preflight

`cmd_on` adopts the following order:

```text
is_running die
need_devin                                        (Issue 4 — zero-network, zero-state-write)
detect_repo
map_init
validate explicit N arguments with need_real_pr   (all branch validates nothing)
ensure_bots_init                                  (Issue 3 — prompt if TTY, else die)
write targets                                     (hoisted out of both if/else branches)
save_config
spawn nohup or install launchd
```

- `bots_init_needed` is true iff `SRC_BOTS=default` (empty) and
  `AUTHOR_FILTER` is empty.
- `need_devin` verifies a real executable file:
  - Path-shaped (`*/*`): `[ -f "$DEVIN_BIN" ] && [ -x "$DEVIN_BIN" ]`; if
    relative (no leading `/`), canonicalizes to an absolute path and
    `export DEVIN_BIN` so `watch_loop`/`run_agent` `cd`s into worktrees and
    launchd plists resolve the same binary.
  - Bare name: `resolved="$(type -P "$DEVIN_BIN" 2>/dev/null)"` (rejects
    shell builtins and functions like `cd`/`die` that `command -v` accepts
    in Bash 3.2) plus `[ -f "$resolved" ] && [ -x "$resolved" ]`.
- Running `need_devin` before `detect_repo`/`map_init` ensures missing
  `devin` fails immediately with zero `gh` calls and zero state writes.
- Running `need_real_pr` before `ensure_bots_init` prevents prompting on a
  mistyped PR number and preserves `tests/smoke.sh`'s no-targets invariant.

- **Alternative rejected:** Warning-only preflight or running `need_devin`
  after `detect_repo` — a one-time warning is forgotten while a broken
  watcher runs indefinitely, and running after `detect_repo` wastes three
  GitHub calls and writes state before failing.

## Consequences and migration

### Positive

- Eliminates the silent "watcher running, all bot reviews dropped" failure
  mode for both interactive and automated `pr-agent on` setups.
- Eliminates silent watcher startup when the Devin CLI binary is missing,
  non-executable, or misconfigured.
- Keeps per-repo config clean: `pr-agent init` modifies only `CFG_BOTS`
  without pinning ambient `PR_AGENT_*` env overrides or rewriting foreign
  lines.
- Keeps all read-only commands (`status`, `config`, `peek`, `logs`) and
  already-running watchers completely unaffected.

### Breaking changes and backward compatibility

Issue 3 (`ensure_bots_init` in `cmd_on`) is an intentional behavior change
for uninitialized `pr-agent on`, and Issue 4 adds a new fail-closed guard
for missing `DEVIN_BIN`:

| Scenario | Behavior after change |
| --- | --- |
| Interactive `pr-agent on`, no `BOTS` and no `AUTHOR_FILTER` | Prompts once per repo before writing `targets`/config or starting the watcher |
| Noninteractive `pr-agent on`, no `BOTS` and no `AUTHOR_FILTER` | Fails closed with actionable remediation (`pr-agent init`, `PR_AGENT_BOTS='name[bot]'`, or `PR_AGENT_BOTS=none`) |
| Existing saved `CFG_BOTS` (including `none`) | Authoritative; bypasses initialization |
| Existing `PR_AGENT_BOTS` env workflow (including `none`) | Bypasses prompt and pins `CFG_BOTS` via normal `save_config` |
| Non-empty `AUTHOR_FILTER` (env or saved) | Bypasses initialization |
| Empty `CFG_BOTS=` in config | Treated as uninitialized (falls through to default) |
| Already-running watchers / read-only commands | Unaffected; never prompt or fail |
| `pr-agent on` with unresolvable `DEVIN_BIN` | Fails closed immediately before `detect_repo`/`map_init` |

- **Migration for intentional no-bot users:** Run `pr-agent init none` once
  in the repo, or `PR_AGENT_BOTS=none pr-agent on` (which pins
  `CFG_BOTS=none` via the existing env-pinning path).
- **Release notes:** `./release` groups changelog entries from PR titles
  (`feat:*`/`feat(*`/`feat!:*` under Features). The PR landing Issue 3 must
  mark the breaking change clearly in its title (e.g.
  `feat!: fail closed when no reviewer bot is configured`).

### Known limitations and risks

- **Comment-only bots are not auto-detected:** `detect_reviewer_bots`
  inspects GraphQL `reviews` only, not issue comments or inline comments
  posted outside review objects. Manual entry covers these bots.
- **GitHub Enterprise / custom SSH host aliases in `init`:** `resolve_init_repo`
  inherits `git_repo_name`'s `github.com`-only regex; those checkouts must
  set `PR_AGENT_REPO=owner/name` when running `pr-agent init` (whereas
  `pr-agent on` uses `detect_repo`'s `gh repo view`).
- **Bash 3.2 PTY + `SIGINT` plumbing:** Capturing `select_reviewer_bots`
  stdout via `$(...)` while reading stdin, writing to stderr, running
  `run_bounded`, and cleaning temp files on Ctrl-C under `set -euo pipefail`
  is subtle and must be verified end-to-end with a real PTY harness.
- **Top-level bootstrap directory creation:** `pr-agent` creates empty
  `$STATE_DIR/{locks,running,seen,feedback,logs}` directories before
  dispatch (including under `repos/_none/` when outside a repo with no
  `PR_AGENT_REPO`/`current`). `cmd_init` itself writes only `config`.
- **GraphQL latency on large repos:** `first: 50` × `last: 50` with an
  8–10s bound balances completeness and responsiveness, but very large
  repos may still hit the deadline and fall back cleanly to manual input.

## Phased rollout and verification plan

Implementation is split into four independently landable issues (land
1 → 2 → 3 in sequence; Issue 4 may land anywhere in the sequence, including
first):

| Phase | Scope | Depends on | User-visible? |
| --- | --- | --- | --- |
| **1 — Init foundations** | Pure `normalize_bots_input` + atomic `save_config_value` in new `# --- reviewer-bot init ---` section | — | No (internal primitives) |
| **2 — `pr-agent init`** | `effective_bots` (wired into filters + status), `init_tty`, GraphQL `detect_reviewer_bots`, `prompt_reviewer_bots`, `resolve_init_repo`, `warn_bots_entry`, `select_reviewer_bots`, `cmd_init`, dispatch, usage/README/ARCHITECTURE updates | Phase 1 | Yes — additive command |
| **3 — `pr-agent on` integration** | `bots_init_needed`, `ensure_bots_init`, hoisted `targets` write in `cmd_on`, quick-start/migration docs | Phase 2 | Yes — breaking for uninitialized noninteractive `on` |
| **4 — Devin CLI preflight** | `need_devin` in `cmd_on` (before `detect_repo`/`map_init`), `tests/smoke.sh` stub update | — (independent) | Yes — new fail-closed guard in `on` |

### Verification harnesses

All phases must pass `bash -n pr-agent`, `shellcheck pr-agent` (when
available), and the relevant existing harnesses on macOS Bash 3.2 / BSD
userland. Every new harness exports `PR_AGENT_UPDATE_CHECK=0` and uses
temp directories + stubbed `gh` (no live GitHub calls, no real watchers,
and a temp `HOME` for any launchd plist fixture):

- **Phase 1:**
  - `tests/init-parser.sh` — single/multi/mixed numeric+manual inputs,
    whitespace trimming, case-insensitive dedupe (including `1,1` and
    numeric+manual overlaps), canonicalization (`NONE` → `none`,
    `Foo[BOT]` → `Foo[bot]`), trailing/leading/consecutive commas, octal
    (`08`/`09`) and integer-overflow numerics, invalid GitHub logins,
    mixed `none` rejections, suffixless pass-through.
  - `tests/init-config.sh` — missing config creation (`# pr-agent config v2`),
    foreign comment / unknown `CFG_*` / inert `CFG_SRC_*` / headerless
    legacy config preservation, anchored `^CFG_BOTS=` replacement (comments
    mentioning `CFG_BOTS` survive), duplicate collapse, shell-sourcing
    round-trip, empty value rejection, no pinning of unrelated env vars.
- **Phase 2:**
  - `tests/init-detect.sh` — stubbed `gh api graphql` fixtures covering
    `__typename == "Bot"` → `[bot]`, `__typename == "User"` ignored,
    `author: null` safety, state filtering, grouping/sorting/top-5 cap,
    failure survival, and `run_bounded` timeout (extracting
    `worker_tree`..`run_bounded` if run as an extracted-function harness).
  - `tests/init-command.sh` — interactive/noninteractive matrix, positional
    comma-joining, `none` sentinel + `effective_bots` status/filter checks,
    env override warning, live pid and temp-`HOME` launchd plist warnings,
    D2 suffixless + D8 404-only warnings (skipping candidate-observed
    logins and transport/timeout errors), D1 repo resolution & invalid
    `PR_AGENT_REPO` rejection, fresh-repo config-only writes.
  - `tests/init-pty.sh` + `tests/init_pty.py` — real-PTY candidate picking,
    typed/mixed inputs, typo re-prompting, blank/`q`/Ctrl-C/EOF abort
    (with zero config writes or temp-file leaks), piped-stdin
    noninteractive enforcement.
- **Phase 3:**
  - `tests/init-on.sh` — noninteractive fail-closed with zero watcher side
    effects, env/saved/`none`/`AUTHOR_FILTER` bypasses, empty `CFG_BOTS=`
    still requiring init, PR-number validation firing before prompt,
    hoisted `targets` write (untouched on abort), interactive completion
    persisting via `save_config`, `PR_AGENT_BOTS=none pr-agent on` status
    regression check.
  - Existing harness sweep: `tests/smoke.sh`, `tests/upgrade.sh` (verifying
    `cmd_config`'s `(saved by 'pr-agent on'` footer),
    `tests/status_snapshot.sh`, `tests/status_pty.sh`,
    `tests/display-settings.sh`.
- **Phase 4:**
  - `tests/devin-preflight.sh` — nonexistent path, non-executable file,
    directory (`/tmp`), shell builtin/function (`cd`, `die`), missing from
    `PATH`, relative path canonicalization (`./stub-devin`), zero `gh`
    calls / zero state writes on failure, firing before `detect_repo` and
    `need_real_pr`.
  - Update `tests/smoke.sh` to provide a stub `devin` in `$G` and assert
    `"not a pull request"` on `on 6` stderr so preflight cannot mask PR
    validation regressions on clean machines.
