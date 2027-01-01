# Architecture

`pr-agent` is a single bash script, generated from `src/*.sh` by `./build`. It
polls GitHub for new PR feedback and hands each round to a **persistent Devin
CLI session per PR** running inside that PR's dedicated git worktree — so the
agent keeps context across review rounds and never touches your checkout.

`./build` concatenates `src/NNN-*.sh` in `LC_ALL=C` order into `pr-agent`, which
is committed and is what users install and what releases ship. Edit `src/`,
never `pr-agent`. `./build --check` rebuilds to a temp file and compares it with
the committed script; `release`, `tests/build.sh` and CI all run it, so drift
between the two is caught. `./build --where N` maps line `N` of `pr-agent` back
to its source file. See [ADR-0004](adr/0004-source-split.md).

Source of truth for usage: the header comment at the top of the script (what
`pr-agent help` prints) and `README.md`.

## Code map

One file per section under `src/`, concatenated in prefix order; each file
starts with its `# --- name ---` banner, which `tools/split` relies on. (The
first, `000-header.sh`, starts with the shebang instead.)

| Section | File | Contents |
| --- | --- | --- |
| header | `src/000-header.sh` | Usage doc comment, `set -euo pipefail`, `VERSION`/`UPDATE_REPO`/`DEVIN_BIN`/`SELF` (top-level — `BASH_SOURCE[0]` must be read outside a function), `die`; no filesystem or `$HOME`-derived side effect at source time |
| per-repo state | `src/010-repo-state.sh` | `slug_of`, `git_repo_name`, `migrate_legacy_state` (pre-per-repo flat layout → `repos/<slug>`), `resolve_repo_slug`, `state_paths` (`STATE_DIR`/`REPO_SLUG`/`HOME` → `PID_FILE`, `MAP_FILE`, `LOG_FILE`, `PRS_CACHE`, `PRS_EXTRA`, `PRS_LOCK`, the watcher's `LAUNCHD_LABEL`/`LAUNCHD_PLIST`, status's `STATUS_PENDING`/`STATUS_PENDING_TS`/`STATUS_MODELS`; assignments only), `bootstrap` (called once by dispatch: `STATE_ROOT` → `mkdir repos/` → `migrate_legacy_state` → `REPO_SLUG` → `STATE_DIR` → `state_paths` → state subdirs) — sourcing the module has no side effect |
| settings | `src/020-settings.sh` | `SETTINGS`/`DISPLAY_SETTINGS` key lists, `resolve_str`/`resolve_num`/`resolve_enum`/`load_settings` — env → saved `CFG_*` → default resolution with `SRC_<name>` provenance (a `CFG_SRC_<name>=default` file marker demotes a saved value to `default`, but `cfg_src` gates the consult to `DISPLAY_SETTINGS` keys — foreign markers are inert; `invalid` inputs rejected into `SETTING_NOTES`, files untouched); the documented `PR_AGENT_*` env name is passed explicitly (six differ from `PR_AGENT_<setting>` — `MODE`→`PERM_MODE` etc.; `MODEL` resolves from `PR_AGENT_MODEL` with an empty default, so no model flag exists unless a value is pinned); `setting_src`, `apply_status_defaults`, `save_config` (v2 header; persists only env|saved-provenance keys — defaults stay unpinned; `CFG_SRC_*` lines are managed, foreign lines preserved), `log`, `notify` (osascript) |
| repo context | `src/030-repo-context.sh` | `repo`/`repo_dir`/`me` accessors, `need_repo`, `detect_repo` (writes repo, repo_dir, me, base into state) |
| map | `src/040-map.sh` | `map.json` accessors (`map_get/set/del/rm/num`) behind `with_map_lock`; `map_prs_json` is the batch-read seam that normalizes torn/invalid/concatenated JSON and non-object entries to `{}`; `with_lock` is the generic mkdir lock (~10 s stale break); `run_lock_*` wraps `locks/<name>` acquisition/release with owner-PID metadata, live-owner checks, `lockf`-serialized atomic stale recovery (check → break → recreate → claim), ownership-checked release, and prelocked-handoff rollback |
| PR list | `src/050-pr-list.sh` | `gh_timeout` (validated `PR_AGENT_GH_TIMEOUT` bound, default 30s — a stuck `gh` degrades to stale-cache + `gh_error` instead of holding the caller forever); `refresh_prs` — one bounded `gh pr list` call → `prs.jsonl` cache, published tmp+`mv` (number, title, state, draft, review, updated, branch, head, base, mergeable, ci, ci_failed, body, cross, author — `review` is `reviewDecision`, derived from non-author `reviews` (latest opinionated per reviewer) when empty); `backfill_prs` — one bounded `gh pr view` per tracked PR missing from both caches → `prs_extra.jsonl` (once each ever; `prs_extra_merge` appends under `prs.lock` + tmp/`mv` so concurrent dashboards never see a partial file); `pr_info` (list first, extras fallback), `targets` ("all" mode scoped by `PR_AUTHOR_FILTER` via `PR_AUTHOR_JQ`), `scope_label` (that scope as display text) |
| feedback collection | `src/060-feedback.sh` | `fetch_feedback` (3 `gh api` endpoints + `synthetic_feedback`), `seed_seen`, `filter_feedback` (seen/author/bot/skip rules; optional seen-file arg so status can count without touching watcher markers), `pending_feedback` |
| failed review runs | `src/070-review-retry.sh` | `handle_review_failure` + helpers (`retry_cutoff`, `review_failure_plan`, `retry_reset_if_reviewed`) — pings the review bot (`RETRY_MSG`) on `Review failed:` notices, `RETRY_MAX` cap, `retry_cutoff` keeps pre-existing failures manual-only |
| formatting | `src/080-formatting.sh` | `format_feedback` — jsonl → markdown prompt sections |
| worktree | `src/090-worktree.sh` | `ensure_worktree` (`<repo>-pr-<N>` next to the main checkout), `worktree_holding`/`still_blocked` (local-only `git worktree list` probes — `still_blocked` rc: 0 blocked / 1 confirmed free / 2 indeterminate), `setup_worktree` (copies `.env*`/`config.local.json`, reuses `node_modules` when manifests match else `bun install --frozen-lockfile`, husky prepare), `sync_worktree` |
| main-sync | `src/100-main-sync.sh` | Post-merge catch-up: `sync_scan` → `check_sync` merges base into PR branch **via the PR's agent session**, then `verify_synced` + `apply_unblock` (dep-gated draft unbanner/ready, `sync_unblock` state machine); rc 4 defers like a busy session — no `sync_fails`; `sync_scan watch` skips `worktree_blocked` PRs outright; the frozen-chain-member exclusion is unconditional — a manual `stack --apply` runs its merge legs without holding member locks, so the scan is the only guard against mid-cascade sync corruption; chain-owned skips clear stale `sync_pending`, skips are surfaced in report/apply output, and `reset` releases stranded state |
| stack detection | `src/110-stack-detect.sh` | Chain detection: `chain_rows`/`chain_inflight`/`chain_frozen`/`find_chains` (union-find over the open same-repo PR cache — forks, duplicate heads, cycles, orphaned segments; active `merging`/`verifying` and parked `merge_blocked`/`merge_refused` members excluded from fresh discovery and their chains reconstructed from persisted `stack_members`), `chain_gate` (per-member readiness, pre-restack vs pre-merge conflict strictness), `chain_containment` (fetch + cached-head equality + bottom-up ancestry), `stack_key` (SHA-256 over ordered members/heads + destination SHA), `chain_gate_verdict` |
| stack restack | `src/112-stack-restack.sh` | `restack_*` — per-run detached scratch-worktree rebase cascade with merge fallback, plumbing-state conflict detection, single `--atomic` push (`--force-with-lease` in rebase mode, ff-only in merge mode), clean-worktree repair, ordered lock acquisition with rollback, keyed backoff |
| stack merge | `src/114-stack-merge.sh` | `repo_merge_caps`/`pr_auto_merge_armed`/`merge_tip`/`merge_sequential`/`merge_verify_cascade`/`stack_merge_run_locked`/`stack_merge_run` — in-flight topology persisted before the tip retarget, `--match-head-commit` pinning, pinned-head auto-merge polling without repeat `gh pr merge` calls, counted backoff for transient merge refusals (pending checks, unknown mergeability, and armed auto-merge stay neutral), permanent capability refusals parked immediately as `merge_refused` (cached negatives re-probed fresh so a stale cache never blocks a resume; an externally merged tip resumes through cascade verification), cascade verification with stray surfacing, phase-based resume, and executor-lock mutual exclusion across the whole orchestration |
| stack watch + command | `src/116-stack-watch.sh` | `chain_idle`/`stack_acquire_locks`/`stack_child_adopt`/`stack_fork_child` (`auto`: restack + merge)/`stack_restack_child` (`on`: restack only, never enters `114`)/`chain_ready`/`stack_scan` — watch-mode automation: the `CONCURRENCY` slot is waited for before synchronous lock acquisition, owner-aware stale lock recovery, one non-blocking transition per chain per cycle, and halted-merge exclusion (`merge_refused` bottoms, a `merge_blocked` bottom, or any recorded stray intersecting a rediscovered chain stay manual); `stack_print_chain`/`cmd_stack` — the `pr-agent stack` report and `--apply` entry |
| agent | `src/120-agent.sh` | `build_prompt`, `devin_flags` (permission mode, the optional `MODEL` pin as `--model`, then optional sandbox — emitted on every fresh/resumed invocation), `session_ids`/`new_session_id` (diff `devin list` before/after), `write_running_marker` (temp+`mv` atomic marker publication), `run_agent` (resume `devin -r` else start new; `ensure_worktree` rc 4 → `worktree_blocked`) |
| per-PR check | `src/130-check.sh` | `check_pr` — the per-PR round; `skip_reason` |
| watcher | `src/140-watcher.sh` | `watch_sweep_orphans` (startup cleanup that preserves live-owned locks/live agent pids, serializes stale-lock reclamation, and clears `.stale.*`/aged `.tmp.*` residue), `watch_loop` (re-cd's to `repo_dir` each cycle; re-probes `worktree_blocked` PRs via `still_blocked`), `pid_is_watcher`/`is_running`, `pr_sig`, `install_launchd` (fixed-env launchd plist — `PATH`/`HOME`/repo/state/`DEVIN_BIN`; ambient `DEVIN_MODEL` is not propagated), `cmd_on`, `kill_agents`, `cmd_off` |
| reviewer-bot init | `src/150-init.sh` | First-time reviewer-bot and model initialization: `normalize_bots_input`/`normalize_model_input` (pure parsers), `save_config_value`/`del_config_value` (targeted atomic single-key write/delete), `effective_bots` (the `none` sentinel normalized away — defined beside `load_settings`, which uses it to populate `EBOTS`; consumers read `EBOTS`), `resolve_init_repo` (offline, never the `current` fallback), `detect_reviewer_bots` (one bounded GraphQL query — `__typename == "Bot"` because the API strips `[bot]` suffixes — never `gh pr list`), `probe_model_candidate` (bounded scratch-cwd `devin --model … -p ""` validation, fail-open when unverifiable), `prompt_reviewer_bots`/`prompt_model`/`select_reviewer_bots`/`warn_bots_entry` (interactive collect; `read -p` avoids the visible-prompt Ctrl-C race; probes stage under a parent-owned root because prompt capture cannot append to `INIT_TEMPS`), `cmd_init` (scriptable `--model`/`PR_AGENT_MODEL` or positional bots, interactive collect-then-write; targeted config keys only), `ensure_bots_init` (first-run `on` gate — same optional model prompt, then in-process `MODEL`/`SRC_MODEL` sync so `cmd_on`'s `save_config` cannot strip a saved pin or resurrect a deleted one) |
| manual commands | `src/160-commands.sh` | `need_pr`/`need_real_pr`/`gh_err_not_pr` (every command acting on a user-supplied N — `on`/`add` targets included — resolves it through `need_real_pr`'s `gh pr view` first, `sync --apply` excepted (own resolution); `gh_err_not_pr` reads the stderr — only "Could not resolve to a PullRequest" marks a non-PR), `run`, `tell`/`_tell`, `attach`, `retry`, `peek`, `mark-seen`, `forget_pr`, `gc`, `sync`, `config`, `logs` (`version` is a dispatch one-liner) |
| self-update | `src/170-update.sh` | `ver_gt`, `latest_release_tag`, `cmd_update` — downloads release assets from `UPDATE_REPO`, verifies sha256, atomic-installs over the (symlink-resolved) install; `maybe_update_check`/`pending_update_version` — throttled background release check (OMZ-style), both gated on `UPDATE_CHECK` |
| status cells | `src/180-status-cells.sh` | `fmt_*`, `cell_ops` — one `LC_ALL=C` awk engine for display-cell ops (UTF-8 decode → wcwidth-style classes; ANSI escapes transparent): `len`/`max`/`ws`/`cut`/`trunc`/`proj`/`clip`/`pos` — backing `trunc`/`pad`/`vis_len`/`phys_lines`/`wrap` so `${#var}` is never used as a display width — `draw_*`, `title_disp`/`fmt_rel`; the status globals, `setup_colors`, `term_cols`/`term_lines` |
| status gather | `src/182-status-gather.sh` | `status_prs`, `prs_cache_cat`/`status_prs_states` (batched cache joins — one jq pass instead of per-PR `pr_info` re-parses), `status_pending_count`/`refresh_status_pending` (pending counts without `seed_seen` — an absent marker gets `last_seen_ts` applied in memory), `refresh_blocked_flags` (lazy `still_blocked` re-probe — clears a freed flag even with the watcher off), `devin_config_path`/`jsonc_strip_comments`/`jsonc_strip_trailing_commas`/`devin_default_model`/`sessions_db_path`/`sessions_db_ok`/`status_model_lookup`/`refresh_status_models` — the MODEL column's source chain: non-empty sanitized pin → probe seam → live Devin CLI config default → schema-gated sessions-index fallback (exact session-id + worktree-dir match; `''` = unknown), bounded cache publish, `status_gather` — emits the versioned JSON snapshot and is the *only* side-effecting stage (cache refresh + lock-protected blocked-flag maintenance); `worker_tree`/`worker_kill`/`run_bounded`/`snapshot_valid` (bound and gate background work); `status_skeleton` (the loading snapshot) |
| status layout | `src/184-status-layout.sh` | `review_cell`/`state_cell` (pure: read the record's snapshot fields; only side effect is the `H_*` hint buckets), `recent_event_groups`/`recent_events`, `render_hint`, `status_layout` — pure paint: `status_table` builds the logical grid + scroll geometry (frozen `[0,gutter)` PR gutter, `ST_VREG`/`ST_MAXVOFF`/`ST_MAXHOFF`, per-record line anchors), `status_view` composes one frame — whole table (plain) or a two-axis `[hoff,voff)` window behind pinned rules (watch) — `status_meta` reports the geometry + anchors |
| status watch + command | `src/186-status-watch.sh` | `status_interactive`, `render_status` (gather → temp file → layout), `status_watch` — the interactive `-w` loop: alt-screen + cursor-hidden + `-icanon -echo` lifecycle with an `EXIT` restore trap plus a private `TMPDIR` (`WATCH_TMPD`) the trap `rm -rf`s — the snapshot, `.new`/`.done`, and every gather-internal tempfile can't leak on signal exits — signal traps only set flags (`WATCH_SIG`, `WATCH_RESIZE`) that the input loop drains through the ordinary quit/repaint paths, so nothing runs in trap context — the single background gather worker is spawned inline and bounded/gated by the `182` helpers (deadline-driven adoption, `.new`+`.done` transfer), `status_key`/`key_nav` (CSI/SS3 key decoder → `hoff`/`voff` mutation), `status_anchor`/`anchor_update` (re-anchor the same record line across rebuilds/resizes), `cell_ops clip` frame clip; `cmd_status` (interactive gate + non-interactive fallback), `usage` |
| dispatch | `src/190-dispatch.sh` | `bootstrap` → `load_settings` → `maybe_update_check` preamble (the only source-time side effects), then the `case "$1"` router (`usage` sits just above the banner) — inline cases: `add`/`rm`, `pause`/`resume`, `reset`, `reset-rounds`, `map`, `version`, `help`; `_loop`/`_check`/`_tell`/`_ensure`/`_blocked`/`_gather`/`_layout` are internal entries (`_gather` prints the status snapshot, `_layout` renders one — `tests/status_snapshot.sh` and `tests/status_grid.sh` drive both). Resolving settings in that preamble lets `src_load` source `src/020-settings.sh` without loading repo config. The update notice is skipped for internal/machine-readable commands (`_loop` logs it) |

## On-disk state

`$PR_AGENT_STATE_DIR` (default `~/.local/state/pr-agent`):

```
<root>/
  current                      # repo slug last `on`ed (used outside a repo)
  update_check.ts              # epoch of the last release check (throttle)
  latest_release               # newest upstream tag seen by the update check
  repos/<owner>__<repo>/
    repo repo_dir me base      # written by detect_repo
    targets                    # "all" or explicit PR numbers
    config                     # CFG_* env/saved settings pinned by `pr-agent on`, plus targeted CFG_BOTS/CFG_MODEL writes or CFG_MODEL deletion from `pr-agent init` (v2 header; defaults stay unpinned, foreign lines preserved)
    pid                        # watcher pid
    map.json                   # PR → session/worktree/counters (see below)
    map.lock                   # mkdir lock dir for map writes
    watch.log                  # event log (drives "recent activity")
    prs.jsonl                  # PR list cache (one object per PR; newest ~100; published tmp+mv)
    prs_extra.jsonl            # same objects for tracked PRs that aged out of the list window
    prs.lock                   # mkdir lock dir serializing prs_extra merges
    gh_error                   # exists ⇔ last refresh_prs failed
    cycle_active / last_cycle  # poll-in-progress marker / last poll epoch
    status_pending             # "pr count" lines — counted without seeding seen markers
    status_pending.ts          # epoch of the last fully-recounted rebuild — a bound-out
                               # republish keeps it behind, so it measures data freshness
    status_models              # "pr model" lines — last observed MODEL-column evidence (pin, live CLI default, or sessions-index fallback)
    retry_cutoff               # ISO ts; bot failures older than this stay manual
    locks/<pr>/owner           # owner PID: a check_pr round is in flight
    locks/stack-<bottom>/owner # owner PID: a stack executor (restack + merge/verify orchestration) is in flight
    locks/.mutex               # persistent lockf(1) mutex serializing stale-lock recovery
    locks/.stale.*             # transient move-aside victims; residue is swept at watcher startup
    running/<pr>               # "pid epoch new|resume" while an agent runs; published temp+mv atomically
    running/.tmp.*             # transient atomic marker staging; aged residue is swept at watcher startup
    seen/<pr>                  # handled feedback keys, one per line
    feedback/<pr>.jsonl        # items of the last round (for --force reruns)
    logs/<pr>/<ts>.log         # agent transcripts; latest.log symlink; last 20 kept
```

`map.json` → `{prs: {<pr>: {session_id, worktree, branch, rounds, fail_count,
gave_up, sig, last_seen_ts, last_head_sha, last_run_at, paused, skip_logged,
worktree_blocked, blocked_logged, sync_*, retry_*, stack_*}}}` — all values strings;
`map_num` coerces empty → 0.

Feedback items are jsonl `{key, ts, kind, author, body, url, …}` with
`kind ∈ review|line|comment|ci|conflict`. `key` embeds id + body-length or
`updated_at`, so edited items re-trigger. `seen/<pr>` holds handled keys.

Chain state lives on the bottom PR's `map.json` entry (all lock-protected):
`stack_key` (last attempted chain state hash), `stack_restacked_key`,
`stack_rebase_failed_key` (merge-mode fallback marker), `stack_blocked_key`,
`stack_fails`/`stack_fail_key` (keyed restack backoff),
`stack_merge_fails`/`stack_merge_fail_key`/`stack_merge_commented_key`
(counted merge-refusal backoff + comment dedupe), `stack_commented_key`
(comment dedupe), `stack_repair_blocked`, `stack_phase`
(`restacked`/`merging`/`verifying`/`merged`/`merge_blocked`/`merge_refused`/`blocked`),
`stack_members`/`stack_tip_pr`/`stack_tip_sha`/`stack_orig_tip_base`/
`stack_merge_style_used` (in-flight topology, persisted before the first
mutation — the tip retarget, or the capability-gate park when merge commits
are disallowed; once written it is authoritative across re-parks/resumes),
`stack_verify_started_at`, `stack_merged_at`, `stack_strays`.
`pr-agent reset N` clears them along with the sync/session keys.

## Flows

### `pr-agent on [--launchd] [all|N…]`

`need_devin` (fail-closed preflight: `DEVIN_BIN` must resolve to an executable — bare names via `type -P`; relative path values and relative `type -P` results canonicalized + exported) → `detect_repo` → `need_real_pr` per explicit N (validation precedes the bots prompt) → `ensure_bots_init` (fail-closed reviewer-bot gate: bypassed by any `BOTS`/`none`/`AUTHOR_FILTER` provenance; interactive first runs collect the bots selection and optional model answer before either targeted write — a model skip writes nothing, `inherit` deletes, and `MODEL`/`SRC_MODEL` are synced in-process; noninteractive runs die with remediation — an abort stops the launch before `targets`/config writes) → write `targets` → `save_config` → spawn `pr-agent _loop`:
`nohup … &` normally, or a `~/Library/LaunchAgents/dev.pr-agent.<slug>.plist`
bootstrapped with `KeepAlive` when `--launchd`. `_loop` = `watch_loop` in the
same script.

### Poll cycle (`watch_loop`, every `INTERVAL`s)

Startup first runs `watch_sweep_orphans`: dead `running/` markers are removed
while markers whose recorded agent pid is still alive are preserved, stale
locks are moved aside atomically under the `lockf` recovery mutex before
removal, `.stale.*` move-aside residue is reclaimed (victims never become
legitimate locks again), aged `.tmp.*` marker-publish residue is reclaimed
after its freshness window, and any lock with a live recorded owner is left
untouched.

```
refresh_prs 0                      # one gh pr list; failure → gh_error + warn once
for pr in $(targets):              # all open non-draft PRs (PR_AUTHOR_FILTER scope), or explicit list
    worktree_blocked → still_blocked (local `git worktree list` probe, no gh
        calls): blocked or indeterminate (repo unreadable) → skip, flag kept;
        confirmed free → clear flag + sig → fall through
    skip_reason → paused / round limit / approved / merged|closed
    pr_sig unchanged && cycle % 10 != 0 → skip   # cheap dedupe vs full fetch
    while jobs -rp >= CONCURRENCY: sleep 2       # cap parallel rounds
    ( check_pr pr sig ) &
STACK_MERGE=on (default) → stack_scan watch   # restack ready, out-of-date chains only (before sync)
STACK_MERGE=auto → stack_scan watch   # advance in-flight chains, execute ready ones (before sync)
MAIN_SYNC=1 → sync_scan watch      # catch branches fallen behind base (skips in-flight chain members)
sleep INTERVAL
```

A full feedback fetch is forced every `FULL_CHECK_EVERY` (10) cycles even when
the signature looks unchanged.

### Round (`check_pr`)

```
run_lock_acquire locks/<pr>        # bail if a live owner holds the round lock
fetch_feedback → seed_seen → retry_reset_if_reviewed
filter_feedback → new items (oldest first)
handle_review_failure              # bot-failure pings run even with no feedback
build_prompt → run_agent
  rc 0 → keys → seen/<pr>, rounds++, last_run_at, last_head_sha, notify
  rc 1 → fail_count++; at MAX_FAILS: keys → seen (stop retrying), gave_up=1,
         escalates with a PR comment + notification
  rc 2/3 → session busy / stopped by user: feedback stays pending
  rc 4 → worktree blocked (PR branch checked out in the main checkout):
         not an agent failure — no fail_count/escalation; status shows
         "worktree blocked" and notifies once per block. Freeing the branch
         is local — invisible to pr_sig — so the watcher re-probes each poll
         and runs the round the poll it frees. run_agent clears the flag on
         any non-4 prep outcome; check_sync defers rc 4 like a busy session
```

### Agent run (`run_agent`)

```
ensure_worktree (or fail) → map_set worktree/branch → sync_worktree (ff-only if clean)
session_id set → devin -r <session> -p <prompt>   # resume keeps round context
  - write_running_marker publishes running/<pr> atomically before wait
  - "already open in another process" → rc 2 (retry next poll)
  - dies < 30s in → fall through to a fresh session
else → devin -p <prompt>             # new session
  - write_running_marker publishes running/<pr> atomically before wait
  → new_session_id: devin list diff (new since start, not already mapped)
  → map_set session_id
```

The prompt (`build_prompt`) tells the agent: fetch first, address every
finding, run project verification, reply to each line-comment thread, post a
summary comment asking for re-review.

### Stack report/apply (`cmd_stack`)

Report mode refreshes `prs.jsonl`, then stays read-only: `find_chains` is a
pure cache projection (open same-repo PRs linked `next.base == prev.branch`,
with forks, duplicate heads, orphaned segments, and cycles reported as
ineligible), `chain_gate` applies the per-member readiness/scope rules, and
`chain_containment` fetches exact remote refs, rejects stale cache heads, and
verifies destination/member ancestry. `--apply` uses the same discovery and
gate, then runs each ready chain bottom-up:

```
stack_merge_run bottom
  manual mode: run_lock_acquire locks/stack-<bottom> before any
    restack/merge/verify step; a live owner defers rc 2 while a dead/ownerless
    stale lock is broken and reclaimed
  install EXIT cleanup; convert INT/TERM to ordinary exits
restack_run bottom (skipped when already converged or mid-flight)
  defer (rc 2) when a member agent/foreign lock is live
  manual mode: member locks in ascending PR order (recorded in RST_LOCKS as
    acquired; contention rolls back only our locks). A prelocked watch child
    instead inherits the parent's synchronous acquisition: the exact
    PRAGENT_STACK_MEMBERS list enters RST_LOCKS for the post-restack release,
    and a membership drift against the current cache defers rather than
    rewriting or releasing the wrong chain. The chain lock stays in
    RST_STACK_LOCK until the orchestrator returns/child exit so merge legs
    can't be duplicated by a watcher resume or a second manual apply
  key = sha256(ordered number:head lines + destination sha when resolvable)
  restack_plan
    fetch origin/<default-base> + every member branch
    fresh remote tips must equal the cached heads — otherwise defer as stale
    bottom cutoff = merge-base(destination, original bottom tip)
    upper cutoff  = original parent tip
  scratch = detached worktree beside the repo (never the user's checkout),
    published to RST_WT so the EXIT trap can remove it
  restack_rebase_chain, bottom-up:
    rewritten parent already ancestor → keep the member unchanged
    replay range contains merge commits → merge the rewritten parent into the
      original member tip instead (preserves merge topology; never flattens)
    otherwise → git rebase --onto <rewritten-parent> <cutoff> <original-tip>
  rebase-leg conflict → record stack_rebase_failed_key=key, abort cleanly,
    restart the cascade with restack_merge_chain; the same key later goes
    straight to merge mode
  merge-mode conflict → abort, leave every remote unchanged, record
    stack_blocked_key=key + stack_phase=blocked, post one deduped explanatory
    comment, and halt rc 3
  restack_push
    one atomic push of all changed branches — either everything lands or nothing
    rebase-led mode pins each branch with --force-with-lease=<branch>:<orig-tip>
    merge fallback is fast-forward by construction and never force-pushes
  repair only member worktrees that are clean and still exactly at the
    original tip; dirty trees, local commits, and the main checkout are left
    untouched, with skips recorded in stack_repair_blocked
  success → stack_key=key, stack_restacked_key=post-rewrite key when the
    post-push cache refresh succeeds (pre-rewrite key otherwise),
    stack_phase=restacked, and failure-count/block/comment markers are cleared
```

Hard cascade/push failures (rc 1) increment `stack_fails` while
`stack_fail_key` is unchanged; at `MAX_FAILS` the run records
`stack_blocked_key` and `stack_phase=blocked`. Deferrals (rc 2) are neutral.
`RST_LOCKS`/`RST_WT`/`RST_STACK_LOCK` are globals because EXIT traps cannot
see function locals after unwinding; the EXIT trap masks INT/TERM before
cleanup so a repeated signal cannot strand locks, and `restack_cleanup`
clears `RST_WT` only after successful removal so a failed cleanup can be
retried. `RST_LOCKS` records member locks released after the restack leg;
`RST_STACK_LOCK` is the chain executor lock — acquired by the manual
`stack_merge_run` wrapper or inherited from the watch parent — held through
the merge legs and released when the orchestrator returns (or at child exit).
`pr-agent reset` clears the stack keys.

### Restack-only watch (`STACK_MERGE=on`)

```
stack_scan (parent, each poll)
  in-flight pass skipped — every in-flight transition is a merge step
  per chain: skip merging/verifying/merge_blocked/merge_refused, halted strays,
    any member failing the pre-restack gate
  fetch origin/<base> once per poll, only when a chain passed the gate — the
    chain key reads the local ref, which nothing else refreshes with MAIN_SYNC=0
  skip when key == stack_blocked_key (backoff), or when phase is restacked and
    key == stack_restacked_key (converged: no fork, push or log line)
  chain_idle → CONCURRENCY slot → stack_acquire_locks → record STACK_CLAIMED
  ( stack_restack_child bottom members ) &
stack_restack_child
  stack_child_adopt                  # same lock handoff + traps as the auto child
  refresh_prs 0 → re-check phase and gate under the locks (the slot wait may have
    outlived an approval, or a manual --apply may have started a merge)
  restack_run → log only a push, a failure or a conflict halt
```

`stack_restack_child` calls `restack_run` directly, so no retarget or merge code
is reachable from it. A chain that is current but was never stamped forks once,
silently, so `restack_run_locked` can record its key. `STACK_CLAIMED` holds the
members forked this poll: `sync_scan watch` skips them, since a sync queued for
the restack's slot would otherwise start on a stale "behind" verdict.

### Feedback filtering (`filter_feedback`)

An item is actionable when: not in `seen/<pr>` AND not matching `SKIP_RE`
(default: HTML "in-progress" markers) AND not a bot failure notice (handled by
the retry path) AND not bot status narration — `[bot]`/`BOTS` comment items
matching `BOT_STATUS_RE` are filtered (reviews and line comments always pass,
so findings can't be status-filtered) so placeholder chatter can't spawn
rounds — AND
one of:

- synthetic CI/conflict item (opt-in), or
- authored by you and starting with `TRIGGER` (`/agent`), or
- authored by someone else where `AUTHOR_FILTER` includes them — empty filter
  means anyone except `[bot]` logins not listed in `BOTS`.

### Status screen (`status_gather` → snapshot → `status_layout`)

`render_status [ttl] [term-rows] [watch-every]` orchestrates two stages through
a temp file so the data/paint boundary is explicit rather than a set of
command-substitution globals:

- **`status_gather <ttl>`** — the only side-effecting stage; prints a versioned
  JSON snapshot on stdout (exportable across subshell/worker boundaries —
  `_gather` dispatches to it). Side effects, all enumerated: `refresh_prs` /
  `backfill_prs` → `prs.jsonl`/`prs_extra.jsonl`/`gh_error` (every `gh` call
  bounded by `gh_timeout`), `refresh_status_pending` → `status_pending` (counts via
  `status_pending_count`, never `seed_seen` — an absent marker gets
  `last_seen_ts` applied in memory), `refresh_status_models` → `status_models`
  (bounded cache publish), `refresh_blocked_flags` (lock-protected
  `map_del`s), `map_init`. Everything else is a read: markers, `map.json`,
  `targets`, `watch.log`, pid/cycle files. The snapshot carries the clock
  (`now`), watcher/poll state, resolved display `cfg`, `watch`/`update`/
  `gh_error`, an ordered `prs` array (`status_prs` order — identity, state,
  review/draft, raw title, pending, rounds/fail counts, skip, blocked/sync
  flags, agent marker, session id, last-run epoch, model evidence), and the
  collapsed `activity` groups. `STATUS_PR_ORDER` is computed once right after
  the refresh (the ordering inputs are stable for the rest of the gather) and
  shared by all three consumer phases; the record rows themselves come from
  `status_records` — one jq assembly pass joining cache objects, map fields,
  pending counts, and model lines in memory, because per-key `map_get`/`pr_info`
  lookups cost ~20 subprocess spawns per record on bash 3.2. bash feeds it only
  what data can't: `kill -0` liveness, lock dirs, and the rare local-time log
  epochs (one collapsed grep pass + one `date` conversion per candidate, zero
  when every record carries `last_run_at`). The batched map reads flow through
  `map_prs_json` normalization: a missing, empty, unreadable, or invalid
  `map.json` degrades to an empty object instead of aborting the gather, so
  cache-backed rows still paint and every ordered PR remains a log-fallback
  candidate. `skip` logic is replicated exactly inside the jq program — the
  watcher's own `skip_reason` stays authoritative for poll decisions.
- **`status_layout <snap> <cols> [term-rows] [watch-every] [meta-out] [hoff] [voff]`** —
  pure paint: validates the snapshot is complete (`v` + required blocks —
  incomplete input is rejected), freezes the clock to `snapshot.now` so
  repeated paints are byte-identical, and touches no `gh`/Devin calls, no
  worktree probes, no config/map/seen writes — repaints and resizes repeat it
  freely. `meta-out` optionally receives a geometry line (cols, title_w,
  gutter, logical_w, hoff, projected, spans/caps) plus per-record frame-line
  anchors (jsonl) for scroll/resize consumers.

Layout composes the frame: header (watcher state, targets, settings, poll
countdown) → PR table → activity → hint (→ `-w` footer). `status_prs` = watch
targets ∪ PRs with map history, **most recent activity first** (max of
`updated`, `last_seen_ts`, `last_run_at`), then **open first, merged/closed
dimmed** via the two render passes over the snapshot records. One pre-pass
walks the records in that draw order: `review_cell`/`state_cell` render the
REVIEW and AGENT STATE cells once each (cached in the `o*` arrays for the
draw loop) and fill the `H_*` buckets that pick the one-line `render_hint` —
the hint text is therefore known before the table is drawn, and covers
records beyond any `TABLE_ROWS` cap.

The table is a **logical grid** built at its own width, then emitted whole
(plain `status` — the complete grid prints; a narrow terminal may soft-wrap
that noninteractive output so nothing is unreachable) or **projected** into
the bounded `-w` viewport. Cells reserve one space on both sides
(`␣content␣│`); core columns are `PR | TITLE | REVIEW | AGENT STATE | ROUNDS |
MODEL` (a non-empty pin is authoritative display state: every mapped row
shows the pin with control bytes stripped and otherwise unchanged; unpinned
print-mode rows use the live Devin CLI configured default when readable,
with creation-time sessions-index or prior map/cache evidence only as fallback —
`adaptive` stays `adaptive`, never a guessed concrete LLM — `unknown` when a
session is mapped but no source has evidence, `—` when no session exists), every
metadata column measured at its real heading/content width via `cell_ops max` — long
agent states and model ids scroll off-screen rather than being truncated.
`TITLE` gets the largest useful width beside the frozen PR gutter:
`min(widest title cell, cols − gutter)` — content- and viewport-bounded, no
fixed minimum and no old 100-char ceiling; a positive `TITLE_W` pins the
logical width, even when oversized (floored at the heading's 5 cells).
`LAST RUN` and `SESSION` are optional and join only when they fully fit
the width left after the core columns. Each TITLE cell wraps over up to
`TITLE_LINES` lines (`1` = truncate, `0` = no cap) at that one logical
width via `wrap` — word-boundary
greedy in display cells (CJK 2, combining/ANSI 0), over-wide words hard-split,
over-cap remainder folded into a `…`-ended last line — while the other cells
render on the row's first line and continuation lines keep blank metadata
cells (the `… N more` cap row stays one line via `draw_span`'s merged
TITLE..last cell). `TITLE_LINES` resolves env → saved → mode default:
`apply_status_defaults` gives interactive (`-w`) `0` and plain `status` `3`
when neither env nor a saved value exists (provenance `mode-default`), and
the cap is **never** shrunk to fit the screen — a saved legacy
`CFG_TITLE_LINES=3` stays authoritative in both modes.

`TABLE_ROWS` counts **records**, not screen lines: `0` (default) renders every
record in draw order and `N` keeps the first `N`, collapsing the rest into the
`… N more — TABLE_ROWS=N` row (`N` counts PRs; records are never dropped for
terminal height). In `-w` mode the table lines pass through `cell_ops proj`:
the `[0,gutter)` PR prefix stays frozen and the window emits `cols − gutter`
logical cells starting at `gutter + hoff` — i.e. `[gutter+hoff,
gutter+hoff+cols−gutter)` — wrap points and record heights never change under
horizontal movement, lines never soft-wrap, and each line is `C_RESET`-
terminated so clipped styles can't bleed. `term-rows` shrinks optional chrome
first — the activity section emits at most the count that leaves the body
intact (header + hint + footer are the last to go) — and `status_watch` then
clips the composed frame: `cell_ops clip` counts physical height (ANSI-stripped,
soft-wrap at `cols`), keeps the prefix that fits `rows − 1`, and returns a
sentinel so the watch can append a `cols`-truncated `… N more lines` line
(naming `TABLE_ROWS` when a cap is set). Very small terminals (`cols < 30` or
`rows < 8`) get a compact safe state instead of a clipped grid. In `-w` the
keyboard scrolls both axes through that window: `status_key` decodes CSI/SS3
input into keys (an unrecognized sequence byte is requeued so it dispatches as
its own key), `key_nav` moves `hoff`/`voff` inside the `ST_MAX*` bounds, and
`status_anchor`/`anchor_update` re-anchor the same record line across refresh
rebuilds, evictions, and resizes.

#### `status -w` refresh contract (async gather)

The interactive dashboard never blocks on gathering. `status_watch` owns the
terminal loop; `status_gather` runs in exactly one bounded background worker:

- **Deadline-driven, one worker in flight.** `next_gather` is an absolute
  deadline advanced when the worker spawns — a refresh cannot slip because
  keys stream (navigation mutates offsets first, then worker events and the
  deadline break before the nav repaint). A worker out at `next_gather +
  PR_AGENT_GATHER_TIMEOUT` (default 60s) is killed via `worker_kill` and the
  footer flips to `⚠ refresh failed` — the last good snapshot stays on screen
  (stale beats blank). While a worker is out the footer shows `↻ refreshing`.
- **Atomic transfer.** The worker writes the complete snapshot to
  `$snap.new`, then publishes a completion marker `$snap.done` (itself
  tmp+`mv`). The parent adopts only after `snapshot_valid` confirms the
  `v`-versioned doc is complete — a killed or failed gather never replaces
  the live snapshot.
- **Bounded sub-gathers.** `refresh_status_pending` wraps each PR's
  three-endpoint count in `run_bounded $PR_AGENT_PENDING_TIMEOUT` (default
  15s — a stalled PR keeps its prior count, and the `status_pending.ts`
  freshness stamp stays behind so the footer's age note still fires), and
  `refresh_status_models` wraps the whole model phase in `run_bounded
  $PR_AGENT_MODEL_TIMEOUT` (default 10s — a hung source keeps prior
  evidence). Inside it, `status_model_lookup` resolves each mapped
  session's model in strict order: a non-empty `MODEL` pin, sanitized for
  display (with no probe or database read), the `PR_AGENT_MODEL_LOOKUP`
  probe-command test seam, then the Devin CLI's live configured default
  read offline from `devin_config_path` (`$XDG_CONFIG_HOME/devin/config.json`,
  or `~/.config/devin/config.json` when XDG is unset; `PR_AGENT_DEVIN_CONFIG`
  overrides) at `agent.model` by `devin_default_model`
  (`jsonc_strip_comments` + `jsonc_strip_trailing_commas` string-aware
  JSONC normalization + jq, read once per collect and passed through the
  per-row lookups, control bytes stripped). Only when that config is missing,
  malformed, keyless, or otherwise unreadable does lookup fall back to the
  sessions index — `$XDG_DATA_HOME/devin/cli/sessions.db`
  (`PR_AGENT_SESSIONS_DB` overrides): `sessions_db_ok` gates once per process
  on the file being present, `sqlite3` existing, and a bare
  `SELECT model FROM sessions` succeeding (the column ships in the CLI's
  initial schema), and the lookup then reads `sqlite3 -readonly` matching the
  exact session id AND the mapped worktree dir (`repo_dir` when none is
  recorded — the session's directory is the cross-association guard, so
  another repo's session can never donate its model). A final map-evidence
  fallback preserves a previously associated label. The column is therefore
  not a sticky per-session selection: pins are authoritative display state,
  unpinned rows display the live configured CLI default that print-mode serving
  follows, and sessions-index rows are creation-time-only fallback
  evidence. Interactive `/model` persistence is unverified and not claimed. A
  session-id reset re-queries cleanly, and every failure mode
  (missing/foreign/old-schema index, no sqlite3, empty model) degrades to
  `''` → `unknown`, never a stall or a write.
  `PR_AGENT_MODEL_LOOKUP` remains as an external probe-command seam for
  tests.
- **`run_bounded`/`worker_kill`** are the BSD/macOS timeout+tree primitives:
  the bounded command runs under a detached sleeper-killer that sweeps the
  whole descendant tree (`pgrep -P` walk while still parented, TERM then a
  KILL resweep) — a bound-out command returns 124 and nothing leaks. `wait`
  on a TERM'd child must be `|| rc=$?`-guarded: it returns >128, and
  `set -e` would otherwise abort the caller at bound-out.
- **Signals are deferred.** `INT`/`TERM`/`HUP` only set `WATCH_SIG`; the
  input loop converts the flag into the ordinary quit path (kill the worker,
  restore the tty) — running kills/termios restores inside a trap handler
  used to SIGSEGV bash. `WINCH` similarly just flags `WATCH_RESIZE`.
- **Loading skeleton.** Before the first snapshot lands, `status_skeleton`
  paints the same layout the real data will fill (`loading: true` in the
  snapshot shape), so navigation is interactive immediately.

### Self-update (`cmd_update`)

`latest_release_tag` picks the target (latest release, or the `X.Y.Z` arg —
`ver_gt` decides upgrade vs reinstall vs downgrade) → `gh release download`
of the `pr-agent` + `pr-agent.sha256` assets into `UPDATE_TMP` (`mktemp -d`)
→ sha256 verified **before** anything is staged → `install`ed to
`<dir>/.pr-agent.new.$$` → `mv` over the invoked copy's resolved real path
(a symlinked install keeps its link and replaces the target; a copy inside a
git worktree refuses unless `--force`). `UPDATE_TMP`/`UPDATE_STAGED` are
globals so an `EXIT` trap removes both: a dead download, a checksum
mismatch, or a failed stage leaves the previous executable. No per-repo
state is mutated — configs, `map.json`, `seen/`, and logs carry forward
verbatim, and the downgrade path is the supported rollback.
A still-running watcher keeps the code it launched with (no hot-swap): the
update prints a restart note when a `pid` file exists, and restart guidance
preserves the original `on` arguments (explicit targets, `--launchd`) rather
than re-deriving them — a bare `on` would reset targets to "all".

### Concurrency & locking

- `map.lock` (mkdir) serializes `map.json` writes; stale locks broken ~10 s.
- `prs.lock` (mkdir) serializes `prs_extra.jsonl` merges; every shared cache
  (`prs.jsonl`, `prs_extra.jsonl`, `status_pending`, `status_models`) is
  published tmp+`mv`, so concurrent dashboards/watchers never read a partial
  file. The `-w` watch's own snapshot moves the same way: worker → `.new`
  then `.done`, parent adopts only a `snapshot_valid` doc.
- `seen/<pr>` markers belong to the watcher/check_pr path — status counting
  never creates or rewrites them (absent markers get `last_seen_ts` applied
  in memory), which keeps older watchers' semantics intact.
- `locks/<pr>` serializes rounds per PR through `run_lock_*`: the `owner`
  PID inside the lock dir marks a live holder; dead-owner or ownerless locks
  older than ~10 s are broken and reclaimed. The stale check, atomic
  move-aside, recreation, and owner claim are serialized through the
  persistent `locks/.mutex` `lockf` mutex, so a competing breaker cannot
  move aside a just-recreated lock. Chain execution adds
  `locks/stack-<bottom>` plus *every* member `locks/<pr>`, always acquired in
  ascending PR-number order with rollback on contention — in watch mode the
  parent waits for a `CONCURRENCY` slot, then acquires synchronously before
  forking (no TOCTOU and no locks held while queued). The child must claim
  every lock before mutation; an adoption failure rolls back the handoff
  with a serialized parent-aware release (a truncated/empty owner degrades
  to normal ownerless stale recovery). On success the child owns release:
  member locks right after worktree repair, the stack lock by exit trap.
  `sync_scan` skips PRs listed in a frozen chain's `stack_members`
  in every mode — in-flight/parked chains own their members regardless of
  `STACK_MERGE`, since a manual `--apply` merge leg holds no member locks —
  clears stale `sync_pending` on those members, and `stack_scan` runs before
  it, so a ready chain wins its bottom PR.
- `running/<pr>` files list live agent pids — published atomically through
  `write_running_marker`, read with empty-marker tolerance, and deleted before
  the pid is killed, so `run_agent` reads it as "stopped by user" (rc 3).
  Aged `.tmp.*` marker-publish residue is swept at watcher startup.
- Parallelism is bounded by `jobs -rp < CONCURRENCY` in the poll loop, not a
  queue — rounds are started as background subshells.

### Failure & escalation model

- Agent round fails `MAX_FAILS`× → `gave_up`, feedback marked seen (stops the
  retry loop), escalation comment posted on the PR.
- Review-bot failure notices → script pings the bot directly (`RETRY_MSG`),
  `RETRY_MAX`× per PR before `retry_gave_up`. `retry_reset_if_reviewed` clears
  the state when the bot produces a real review.
- `gh` unreachable → `gh_error` marker, dashboard warns, loop keeps polling.
