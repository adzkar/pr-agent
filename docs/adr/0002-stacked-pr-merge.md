# ADR-0002: Stacked-PR merge — detection, restack engine, cascade execution, watcher automation

- **Status:** Accepted
- **Date:** 2026-12-04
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
