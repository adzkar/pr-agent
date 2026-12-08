# ADR-0004: Split the source into `src/`, ship one generated `pr-agent`

- **Status:** Accepted
- **Date:** 2026-12-08
- **Scope:** `pr-agent` source layout (`src/`, `build`, `tools/split`),
  `release`, test loading, CI drift check

## Context

`pr-agent` was one hand-edited bash file because one file is the easiest thing
to ship: `pr-agent update` downloads one asset, checks one sha256, and swaps it
with one atomic `mv`. That property is worth keeping. As a *source* layout,
though, one file had started to cost real effort in four ways:

1. **The code map drifted on every edit.** `AGENTS.md` recorded it as a trap
   that had bitten: "**`docs/ARCHITECTURE.md` line ranges drift the moment
   `pr-agent` changes.** Refresh the code-map ranges after editing the script
   (`grep -n '^# --- ' pr-agent`) — each section ends one line before the next
   banner, and even a one-line insertion shifts every later section."
2. **Tests extract functions as text.** Harnesses lift functions and multiline
   globals out of `pr-agent` with `sed`/`grep`, so a rename, a changed
   closing-brace style, or a moved helper can quietly pick up the wrong text.
   `AGENTS.md` records one consequence: "Extracted test functions do not
   inherit those shell options: a fixture that relies on `errexit`/`nounset`
   must opt in inside its `bash -c` child […] or it cannot fail on the
   regression it guards."
3. **Two sections are programs of their own.** Stacked-PR chains (about 1,600
   lines) and status rendering (about 1,750) are each larger than most
   standalone tools.
4. **Diffs have no file boundaries.** Every change touched "the file", so
   review got no structural hint about what a change could affect.

### Goals

1. Give each section its own source file.
2. Leave the shipped artifact, the install command, `pr-agent update`, launchd,
   and `$SELF` re-execution exactly as they were.
3. Make the first split provably a no-op.
4. Catch any divergence between source and artifact before it ships.

### Non-goals

- No refactor, reordering, or behavior change as part of the split.
- No change of language and no new dependency.
- No full test suite in CI.

## Verified codebase constraints

Verified against `v1.0.1` (`251697d`).

1. **Sections were already cleanly bannered.** 19 `# --- ` banners plus the
   header make 20 contiguous regions covering the file with no gaps or
   overlaps.
2. **Top-level side effects are concentrated at the top and bottom** (state
   directory bootstrap, repo-slug resolution, `load_settings`, and the final
   update check + dispatch). Other sections only define functions and
   initialize globals.
3. **`$SELF` and `usage()` depend only on the built file.** `usage()` prints
   from line 2 to the first blank line of `$SELF`. Running `src/` files
   directly is not a supported way to invoke the tool.
4. **`release` reads, bumps, commits, and uploads `pr-agent`**, so it has to
   learn where the source of `VERSION` now lives.
5. **There was no CI**, so nothing could stop a bad change before a merge.

## Decisions

### D1 — Ship one file; edit many

`pr-agent` stays the single release asset and the file
`install -m 755 pr-agent /usr/local/bin/pr-agent` copies. `src/*.sh` is the
only place humans and agents edit.

### D2 — Commit the generated `pr-agent`

Install-from-clone, `curl` of the raw file, the end-to-end tests, `release`,
and `update` keep working with no build step for users. The cost is the
possibility of drift, which D5 handles.

### D3 — One file per existing banner, byte-exact

The first split is a pure move: concatenating `src/*.sh` reproduces the previous
`pr-agent` byte for byte. It lands as its own commit so reviewers can verify it
by rebuilding instead of reading it.

### D4 — Three-digit, gapped prefixes

Files are `src/NNN-name.sh` with prefixes `000`, `010`, …, `190`, so a section
can be inserted without renumbering. Concatenation order is `LC_ALL=C` glob
order. The [code map](../ARCHITECTURE.md#code-map) lists every file.

### D5 — Drift is caught four ways

1. `./build --check` rebuilds to a temp file and compares it with the committed
   `pr-agent`.
2. `release` runs that check before it bumps anything.
3. `tests/build.sh` runs it, so the verify-before-committing list catches it.
4. A minimal workflow on `macos-latest` runs it on every pull request and push
   to `main`. It is the one guard that runs before a merge.

A `pre-commit` hook running the same check is documented but not installed.
Conflicts in `pr-agent` are resolved by rebuilding from `src/`, never by hand.

### D6 — `VERSION` lives in `src/000-header.sh`

`release` bumps it there, runs `./build`, and commits both the source file and
`pr-agent`. The artifact's `VERSION=` line is unchanged.

### D7 — `tools/split` is permanent

It splits a `pr-agent` at its banners into `src/`. It performed the initial
split and ports branches written against the single file (see
[Porting in-flight branches](#porting-in-flight-branches)). An unknown banner is
an error: a new section needs a deliberately chosen file name.

### D8 — The generated notice goes after the help block

The `# GENERATED from src/ by ./build` comment sits below the first blank line,
because anything above it would be printed by `pr-agent help`. It is added after
the identity proof of D3.

### D9 — Tests source modules; end-to-end tests run the artifact

Function-level harnesses `source` the `src/` modules they need; CLI tests keep
running `./pr-agent`. D5 guarantees the two are the same code. The harness
migration is a separate change
([#91](https://github.com/adzkar/pr-agent/issues/91)), which also moves the
`load_settings` call into `190-dispatch.sh` so that every module except `000`,
`010`, and `190` is safe to source.

### D10 — Bash stays bash

The build is `cat` in a bash 3.2 / BSD-userland script.

## Alternatives considered

- **Stay single-file.** Rejected: code-map drift and `sed` extraction are
  recurring costs, and they grow with the script.
- **Ship multiple files** (a tarball, or a `lib/` directory sourced at
  runtime). Rejected: it breaks the one-asset sha256 + atomic-`mv` update, the
  `$SELF` re-exec, and the ability to swap the script safely while a watcher is
  running.
- **Don't commit the artifact; build only at release.** Rejected: it breaks
  install-from-clone, the raw-file `curl`, and every end-to-end test that runs
  `./pr-agent`.
- **Rewrite in a compiled language.** Out of scope. Revisit if another feature
  the size of stacked-PR chains lands; the bash-specific traps in `AGENTS.md`
  are the signal to watch.

## Consequences and migration

- Contributors gain a build step: edit `src/`, run `./build`, commit both.
  Users see no change.
- `.gitattributes` marks `pr-agent` as `linguist-generated`, so GitHub PR
  reviews collapse its diff and show the `src/` changes.
- The code map names files instead of line ranges, and `tests/build.sh` fails if
  it and `src/` disagree.
- `git log --follow` does not trace a split file. Use
  `git blame -C -C src/110-stack.sh` to follow lines back across the split.
- Rollback is one revert of the source-split migration as a whole: delete
  `src/`, `build`, `tools/split`, `tests/build.sh`, `.gitattributes`, and
  `.github/workflows/build-check.yml`; drop the `src/` handling from `release`;
  and back out the module-sourcing harness migration (`tests/lib.sh` plus the
  `src_load` callers). The committed `pr-agent` stays valid throughout.

### Porting in-flight branches

Here `<A>` is the commit `refactor: split pr-agent into src/ modules`. It leaves
`pr-agent` byte-identical, so a plain `git rebase <A>` replays a single-file
branch's commits onto `pr-agent` **without conflicting** and silently leaves
`src/` stale. Use `--exec` so each replayed commit is split and rebuilt:

```sh
git checkout my-branch
git rebase <A>^                   # 1. catch up to the last pre-split commit (ordinary conflicts only)
git rebase --exec 'tools/split --into-src && ./build && git add src pr-agent && git commit --amend --no-edit' <A>
git rebase main                   # 3. replay converted commits onto the rest of the split / latest main
```

Step 1 matters: `tools/split --into-src` splits the branch's *whole* `pr-agent`
over `src/`, so the branch must already contain everything `main` had at `<A>^`
before step 2 runs. If a branch commit adds a new section, `tools/split` fails
on the unknown banner and the rebase stops at that commit. Add the banner to
`tools/split`'s table, rerun the exec command by hand, then
`git rebase --continue`.

Conflicts in step 3, and in any later rebase, follow the `AGENTS.md` rule:
resolve `src/` only, then `./build && git add pr-agent`.
