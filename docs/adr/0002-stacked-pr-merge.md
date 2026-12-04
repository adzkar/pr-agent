# ADR-0002: Stacked-PR merge — detection, restack engine, cascade execution, watcher automation

- **Status:** Accepted
- **Date:** 2026-12-04
- **Landed in:** unreleased at write time — the milestone PRs land after
  `v0.4.0` (the current release); expected in the next minor release.
- **Scope:** `pr-agent` (`stack` command, `STACK_MERGE`/`STACK_STYLE` settings, watch-loop integration)

## Context

`pr-agent` has always handled stacked work implicitly: review rounds iterate
on each PR, and `main-sync` catches branches up with the default base. But
when a chain of stacked PRs is fully approved, nothing completes the
journey — the user must manually re-linearize the branches and merge them
in the right order. This is exactly what happened with
`adzkar/badminton-tournament-api`: ten chained PRs (#10–#19, each one's
base the previous one's head branch) sat approved, and the user hand-drove
the final rebase + merge sequence on 2026-12-03.

The manual endgame that worked there:

1. Re-linearize the stack so every intermediate branch tip is contained in
   the tip branch.
2. Merge the tip PR into the destination branch with a merge commit.
3. GitHub auto-marked every chained PR as merged within seconds, because
   each one's head commit was now contained in the destination — a single
   merge commit landed the whole chain.

This feature automates that endgame: detect chains and their readiness,
re-linearize ("restack") approved chains, merge them into the destination
branch with a tip-merge cascade by default or sequentially when configured,
and optionally automate the whole flow in the watcher behind a config key
that defaults OFF.

### Terminology

- **Chain**: a linear sequence of open, same-repo PRs where each PR's base
  branch is the head branch of the previous one, bottoming out at the
  destination (default) branch.
- **Bottom**: the chain member whose base IS the destination branch.
  **Tip**: the last member, whose branch contains the whole chain's
  commits.
- **Containment invariant**: every chain member's head commit is an
  ancestor of the tip branch. Required for the tip-merge cascade; it
  breaks whenever an intermediate branch receives new commits after its
  children branched off, or when history is rewritten mid-chain.
- **Restack**: rewriting the chain's branches bottom-up so containment
  holds again and the bottom branch sits on the current destination tip.

### Goals

1. Detect chains of stacked PRs from the existing PR cache and report
   readiness and containment.
2. Re-linearize approved chains on demand or automatically, without ever
   touching the user's checkout or losing uncommitted work.
3. Merge a fully approved chain into the destination branch with one
   command — or, when explicitly opted in, automatically in the watcher.
4. Resume safely from every halt — never leave a half-rewritten remote or
   an unresumable in-flight merge.
5. Zero behavior change for existing users who don't opt in.

### Non-goals

- No support for forked/branched stacks, cyclic graphs, or cross-repo
  chains in v1 (detected and reported as ineligible).
- No squash/rebase-merge execution styles — containment, and therefore the
  cascade, survives only a merge-commit merge.
- No agent-driven conflict resolution in v1 — conflicts halt with a
  resumable state, a deduplicated comment, and clear instructions.
- No merge queue integration, no chain creation/authoring tooling, no
  automatic branch deletion after the cascade.

## Verified constraints

All constraints below were verified against the shipped implementation on
macOS Bash 3.2.57 / BSD userland, git 2.37+, and live GitHub behavior
originally verified on `adzkar/badminton-tournament-api` (2026-12-03) —
re-checked where cheap during implementation (2026-12-04):

1. **The tip-merge cascade is real.** On the motivating repository, PRs
   #10–#19 all report the *same* `mergeCommit` oid `7ae20d70`, with
   `mergedAt` cascading bottom-up 1–2 s apart. The commit is
   `Merge pull request #19` with parents `[master-tip, tip-head]` —
   exactly one merge-commit merge landed all ten PRs. Because the scan
   conditions are GitHub-internal, the implementation *verifies* the
   cascade after the tip merge (each member must transition to MERGED
   within a bounded window) and surfaces strays loudly instead of
   assuming success — it never auto-closes or force-merges anything.
2. **No retargeting or deletion of intermediates is required.** The
   intermediate head branches still exist on the remote and the merged
   PRs still show their original intermediate `baseRefName` — yet all
   were marked MERGED. GitHub's merged detection keys on head-commit
   containment in the destination branch. Only the tip is retargeted —
   exactly one `gh pr edit` — because its merge commit's first parent
   must be the destination tip. The retargeting caveat is real:
   changing the tip's base immediately expands its diff to the entire
   stack (which can revoke mergeability under `CODEOWNERS` or
   path-scoped checks) and breaks the tip's `base → branch` edge in
   `prs.jsonl` — so in-flight merge state persists the member list and
   original tip base *before* the edit.
3. **Merge method constrains the strategy.** Containment — and therefore
   the cascade — survives only a merge-commit merge. A squash or rebase
   merge of the tip mints new commits; the intermediate heads are not in
   them, nothing cascades. The engine probes
   `gh api repos/<repo> --jq '[.allow_merge_commit, .allow_auto_merge] | @tsv'`
   once per repo (cached in `$STATE_DIR/merge_caps`, re-probed whenever a
   merge attempt errors) and hard-halts on repos without merge-commit
   capability.
4. **`git branch -f` refuses checked-out branches, and checkout is
   exclusive across worktrees.** Verified on git 2.37: not only is a
   branch checkout exclusive, `git branch -f <branch> <sha>` exits 128
   (`cannot force update the branch '<branch>' checked out at '<path>'`)
   when any worktree holds it. Since `pr-agent` maintains one worktree
   per active PR, the restack engine never checks out member branches and
   never runs `git branch -f`: it works in a per-run detached scratch
   worktree (`git worktree add --detach`, always removed afterwards) and
   pushes rewritten detached commits directly via explicit refspecs
   (`<newsha>:refs/heads/<branch>`).
5. **`git push --atomic` with per-branch `--force-with-lease` is
   all-or-nothing.** Verified in the restack harness: moving any one
   remote ref behind the engine's back rejects the *entire* push — no
   branch moves — so a concurrent push never leaves a half-rewritten
   chain. Rebase-mode pushes carry `--force-with-lease=<branch>:<orig-sha>`
   per branch; merge-mode pushes are fast-forward-only by construction
   and carry no leases. Plain `--force` is never used anywhere.
6. **`gh` argument shapes as shipped.** `gh pr edit <n> --repo <r>
   --base <branch>` retargets without other mutation.
   `gh pr merge <n> --repo <r> --match-head-commit <sha> --auto --merge`
   arms GitHub auto-merge pinned to the verified head sha; GitHub rejects
   `--auto` when a PR is already in clean status, so the engine falls
   back immediately to direct `--merge` on any `--auto` failure (and
   skips `--auto` entirely when `.allow_auto_merge` is false).
   `--match-head-commit` is always passed so an unreviewed push landing
   between gate verification and merge cannot be merged silently.
7. **`git rebase` failure classification requires plumbing state, and
   even that is insufficient alone.** `git rebase` returns 1 for
   conflicts *and* other failures; the engine inspects
   `rebase-merge`/`rebase-apply`/`MERGE_HEAD` after a non-zero exit.
   Implementation testing revealed a gap in the original draft's model:
   a missing committer identity fails *after* git has already created
   `rebase-merge` state, so plumbing alone misclassifies it as a
   conflict. The shipped engine therefore probes
   `git var GIT_COMMITTER_IDENT` upfront and fails fast with a hard
   error before any cascade leg runs.
8. **The `prs.jsonl` cache carries everything detection needs — within
   its window.** `refresh_prs` fetches `--state all --limit 100`
   repo-wide with the derived fields chain detection consumes. Detection
   is a pure function of the cache — no extra API calls for structure.
   Because `--state all` mixes closed/merged and open PRs into one
   100-PR budget, a long-lived open bottom PR can age out in high-churn
   repos; the orphaned upper segments surface as ineligible rather than
   silently dropping.
9. **The per-PR loop is blind to approved chains — by design.**
   `skip_reason` short-circuits approved PRs when `STOP_ON_APPROVE=1`
   (the default), so a fully approved chain is invisible to per-PR
   machinery. Chain execution must live beside it (like `sync_scan`),
   not inside `check_pr`.
10. **`sync_scan` is the integration template — with strict lock
    ordering.** `stack_scan` copies its mechanics (cache-driven scan,
    keyed backoff, `CONCURRENCY`-bounded forks) but runs *before* it in
    `watch_loop` so a ready chain wins its bottom PR over a redundant
    sync agent session, acquires member `locks/<pr>` in sorted ascending
    PR-number order synchronously before forking (plus
    `locks/stack-<bottom>`), and `sync_scan` in turn skips any PR listed
    in an active `merging`/`verifying` chain's `stack_members`.
11. **Fixture constraints that shaped the implementation.** Internal row
    serialization uses `\x1f` throughout (tab is Bash IFS whitespace and
    collapses adjacent empty fields). `SETTINGS=` appeared twice in
    `pr-agent` — the implementation deduplicated it to a single
    declaration (the duplicate was verbatim). `resolve_enum` had to join
    `tests/display-settings.sh`'s sed extraction list. `watch_loop`'s
    in-loop `cd` discipline is preserved. `watch_loop`'s startup lock
    sweep (`rm -rf "$STATE_DIR"/locks/*/`) automatically cleans orphaned
    `locks/stack-*` directories after a crashed watcher.
12. **Extraction harnesses are sensitive to one-line functions.** A
    recurrent test-authoring trap: `sed -n '/^fn()/,/^}/p'` ranges never
    close for one-line functions like `map_set() { ...; }` (the closing
    brace is not at column 0), silently swallowing unrelated code into
    extractions. The shipped harnesses extract those with single-line
    patterns. (Recorded here because it cost real debugging time in
    three of the four harnesses and will bite future extraction tests.)

## Design decisions as built

**D1 — Chain definition is strict and linear.** Members must be open,
same-repo PRs linked `next.base == prev.branch` with length ≥ 2,
bottoming at the default base. A non-default branch that is the base of
two or more PRs (forked stack), duplicate head branches, any cycle, or
an orphaned multi-PR segment makes the structure ineligible — reported
as such, never half-executed. Detection is a union-find pass over the
cache in `find_chains`; multiple unrelated PRs targeting the default
branch are *not* a fork (each is a length-1 component and simply not a
chain).

**D2 — The readiness gate is unanimous and fresh.** Every member: state
OPEN, not draft, not paused, `.review == APPROVED`, in watch scope.
Pre-restack, `mergeable == CONFLICTING` is tolerated on non-bottom
members (a drifted intermediate naturally shows conflicting); post-
restack the pre-merge gate requires every member non-conflicting.
Evaluation forces a cache refresh before merging — merging on stale
approval state is the worst failure mode this feature has. A regression
post-restack halts with the specific message
`approval dismissed during restack — re-approve and re-run`, and the
idempotent restack skip means the re-run goes straight to the gate.

**D3 — Restack is script-mechanical, rebase-first, merge-fallback, with
a hard halt on conflict.** As shipped: `restack_worktree` creates a
per-run detached scratch worktree; `restack_plan` captures the
destination tip and every member's original sha from freshly fetched
`origin/<branch>` refs (never from cache — a mismatch defers as stale,
rc 2, never a hard failure); `restack_rebase_chain` replays each
member's own commits onto its parent's rewritten tip with the original
parent sha as the rebase cutoff, *skipping* members whose parent is
already contained (so a bottom branch carrying a `main-sync` merge
commit is never flattened); a rebase conflict (plumbing-state detected)
aborts and restarts the local cascade in merge mode from the original
shas (`--no-ff --no-edit` merge commits); a merge conflict halts with a
notification, a deduplicated bottom-PR comment, and resumable state —
nothing was pushed. `restack_push` performs the single atomic refspec
push; `restack_repair_worktrees` fast-forwards member worktrees only
when they are clean, exactly at the original sha, and not the user's
main checkout — dirty trees, unpushed commits, and the main checkout are
left byte-untouched and flagged via `stack_repair_blocked` without
blocking the server-side merge.

**D4 — Tip-merge is the default; sequential is configurable.** Both
require merge-commit capability. Before the one retargeting edit, the
engine persists `stack_members`, `stack_tip_pr`, `stack_tip_sha`,
`stack_orig_tip_base`, and `stack_phase=merging` on the bottom PR's map
entry — `find_chains` reconstructs `merging`/`verifying` chains from
that state and excludes their members from fresh topology discovery, so
a crash or re-run mid-flight resumes instead of rediscovering a shorter
chain. Verification polls member states (bounded ~10 min for the tip,
~2 min for the cascade in manual mode) and records `merge_blocked` with
the stray list on partial completion; re-running a `merge_blocked`
chain re-verifies (the strays may have been resolved manually), and the
comment dedupe key prevents repeat spam. Sequential style retargets and
merges bottom-up per member, with the documented strict-protection
caveat: on repos requiring up-to-date branches, each merge advances the
base and strands the next member — sequential halts with an explanation
there. `STACK_STYLE=tip|sequential` (default `tip`) resolves through
`resolve_enum`.

**D5 — Manual first, automation opt-in and OFF by default.**
`pr-agent stack` (report) and `pr-agent stack --apply [chain-id]`
(end-to-end execution) work regardless of `STACK_MERGE`. Watcher
automation requires `STACK_MERGE=auto` explicitly. Both enum keys join
`SETTINGS` via the new `resolve_enum` helper with the usual env → saved
→ default fallthrough, `SETTING_NOTES` rejection reporting, and
`save_config` pinning rules; neither is a display key, so no `CFG_SRC_*`
marker involvement.

**D6 — Chain execution is race-free and non-blocking in watch mode.**
Any member with a live `running/` marker or held `locks/<pr>` defers the
whole chain. In `watch_loop`, `stack_scan` runs before `sync_scan`; the
parent acquires `locks/stack-<bottom>` plus sorted member locks
synchronously (rolling back partial acquisitions — no TOCTOU), then
forks the child. The child runs with `PRAGENT_STACK_PRELOCKED=1` so
`restack_run` skips re-acquisition but still releases member locks
immediately after worktree repair; the child's exit trap sweeps the
stack lock and any member locks left by early deferral paths. In watch
mode every state transition is non-blocking — one step per chain per
cycle, never a sleep-poll — so a waiting stack never occupies a
`CONCURRENCY` slot.

**D7 — Idempotency keys on chain state.** `stack_key` is the SHA-256 of
ordered `<number>:<head>` lines plus `base:<dest-sha>` when resolvable,
recorded as the *last attempted* key before any leg can fail. The
no-op gate is semantic, not key-based: when containment already holds,
`restack_run` records `stack_restacked_key`/`stack_phase=restacked` and
rewrites nothing — notably there is *no* phase-based skip in
`stack_merge_run`, because a chain that drifted after reaching
`restacked` must rewrite again (the containment check is the only
correct no-op gate; this corrects an implementation revision made
during #61). Rebase-fallback memory (`stack_rebase_failed_key`) is keyed
to the chain key so new commits re-enable rebase. Failures back off per
key with the `MAX_FAILS` pattern into `stack_blocked_key`; manual
`--apply` ignores the backoff exactly like `sync --apply` does, while
watch-mode automation skips blocked chains.

**D8 — Automation never merges through failing protection.** CI
freshness after a force-push is owned by GitHub (auto-merge /
mergeability), not cache heuristics. A `gh pr merge` refusal is a
retryable deferral in watch mode, never a reason to force anything.

### Diverged from the original draft

Recorded for traceability — the issue-chain drafts otherwise match what
shipped:

1. **Committer-identity probing was added** (constraint 7): the draft
   assumed plumbing-state detection alone separates conflicts from hard
   errors, but git creates rebase state before an identity failure
   surfaces — so the engine probes identity upfront instead.
2. **`SETTINGS` was deduplicated to one declaration** (the draft allowed
   either; both copies were verbatim duplicates).
3. **In-flight chains bypass the pre-restack gate in `--apply`**:
   members legitimately flip MERGED mid-cascade — that is progress, not
   a regression — so chains in `merging`/`verifying`/`merge_blocked`
   resume without re-gating.
4. **`merge_blocked` re-verifies on re-run** rather than deadlocking on
   a "resolve first" message — the strays may have been merged manually,
   and the dedupe key still caps comments at one per chain state.
5. **No phase-based restack skip exists in the orchestrator** — see D7.
6. **The `--force-with-lease` failure of a merge-mode push is exercised
   in the harness as a discipline check** (merge-mode pushes must be
   rejected non-fast-forward rather than forced) — a stronger guarantee
   than the draft's text implied.

## Rejected alternatives

- **Bottom-up-sequential as the default style** — rejected as default
  because strict "require branches to be up-to-date" protection strands
  every member after the first merge; kept as `STACK_STYLE=sequential`
  with the caveat documented and a clean halt.
- **Agent-driven conflict resolution** — deferred; conflicts halt with
  resumable state. The existing main-sync agent machinery is the obvious
  future substrate.
- **Merge-cascade as the primary rewrite mode** — kept as the fallback;
  rebase-first preserves linear history in the common case.
- **Squash/rebase-merge support** — rejected for v1: containment does
  not survive either, so the cascade cannot work. Repos without
  merge-commit capability halt with a clear explanation.
- **Auto-retargeting intermediate PRs** — rejected: the verified cascade
  does not need it, and every edit is noise in 10+ notification streams.
- **Branch deletion as a cascade trigger** — rejected: unnecessary per
  the verified behavior, and deletion policy belongs to the user/repo.
- **`git branch -f` + per-branch push loops** — rejected: fails on
  checked-out worktrees (fact 4) and risks half-rewritten remotes.
- **Blocking poll loops in watch mode** — rejected: a sleeping chain
  would starve `CONCURRENCY` for minutes; watch mode advances one
  non-blocking step per cycle instead.
- **Key-based restack idempotency** — rejected during implementation in
  favor of the semantic containment check, which is correct under both
  convergence and re-drift where a bare key comparison is not.

## Consequences

Positive:

- One command (`pr-agent stack --apply`) completes an approved chain
  end-to-end: no manual rebase endgame, no ordering mistakes.
- Opt-in automation (`STACK_MERGE=auto`) finishes chains as they become
  ready, without ever racing review rounds or main-sync.
- Every halt is resumable and specific — the command's output is the
  incident report.
- The remote is never half-rewritten: one atomic push, lease-pinned.

Costs and risks:

- The narrow force-push exception: restack rewrites *are* force-pushes
  (lease-pinned, atomic). Anyone with a local checkout of a member
  branch must reset — the repair handles clean cases and flags the rest.
- Approval dismissal on push (branch protection) can strip approvals
  mid-flight; the gate re-check halts rather than loops, but the human
  re-approval round-trip remains.
- `CODEOWNERS`/expanded-diff interaction with tip retargeting can
  revoke mergeability at the last step; the halt names the exact unwind
  command.
- Merge-commit-only constraint excludes squash/rebase-only repos.
- The `prs.jsonl --limit 100` window can age out long-lived bottoms in
  high-churn repos; surfaces as orphaned/ineligible rather than wrong
  behavior, but the chain is invisible until the window includes it
  again.
- The cascade itself is GitHub-internal behavior: verified in practice,
  bounded in time, always verified post-merge — but not contractual.

## Migration and compatibility

Fully additive. `STACK_MERGE` defaults to `off`; absent keys resolve to
defaults — no config migration is needed or performed. Read-only
commands never evaluate or mutate chain state. The only new writes in
the default configuration are none: nothing happens until the user runs
`pr-agent stack --apply` or sets `STACK_MERGE=auto`. `pr-agent reset N`
clears the `stack_*` keys along with existing sync/session state.
`watch_loop`'s startup lock sweep cleans orphaned `locks/stack-*` after
crashed watchers.

## Rollout and verification summary

Landed as four stacked implementation layers, each with its own harness:

1. **Chain detection + report** (`tests/stack-detect.sh`) — union-find
   detection over cache fixtures, readiness gate precedence, containment
   against scratch git repos, key stability, report goldens, ineligible
   structure classification.
2. **Restack engine** (`tests/stack-restack.sh`) — local scratch repos
   and bare remotes only: happy-path rebase with worktree repair,
   idempotent rerun, drifted-chain replay, `main-sync` merge-commit
   preservation, rebase-conflict → merge fallback, hard-error vs
   conflict separation (incl. missing identity), merge-conflict halt
   with untouched remotes, atomic lease rejection with zero partial
   updates, repair safety for dirty/diverged/main-checkout trees,
   backoff and reset, deferral on agents/locks.
3. **Merge execution** (`tests/stack-merge.sh`) — stubbed-`gh` shim with
   a call log: tip-merge happy path (exactly one retarget,
   `--match-head-commit` pinning, never squash), auto-merge fallbacks,
   capability gate, approval regression halt, in-flight resume across
   retargeting, cascade strays with deduplicated comment, sequential
   order, settings resolution.
4. **Watcher automation** (`tests/stack-watch.sh`) — extracted-function
   scan gating: off-by-default, readiness/scope/pause enforcement,
   idle/lock deferral, blocked-key skip, synchronous sorted lock
   acquisition with rollback, `sync_scan` in-flight exclusion.

All harnesses pass on macOS Bash 3.2 alongside the pre-existing suite
(`smoke`, `review_verdict`, `author_match`, `title_wrap`,
`display-settings`, `status_*`, `upgrade`, `release`, `update-check`).
`bash -n` clean; shellcheck clean where available.
