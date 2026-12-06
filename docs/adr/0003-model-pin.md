# ADR-0003: Per-repo Devin model pinning

- **Status:** Accepted
- **Date:** 2026-12-04
- **Scope:** `pr-agent` (`MODEL` resolution, `devin` invocation flags,
  `status`, `init`, and the first-run `on` gate)

## Context

Before this change, `pr-agent` launched Devin CLI sessions without ever
passing `--model`. New sessions, resumed sessions, `/agent` follow-ups, and
`attach` therefore inherited whatever Devin resolved globally at that moment.
Empirical investigation showed that this was not merely an unspecified
default: print-mode serving is decided afresh on every invocation and the
CLI's configured default itself drifts when interactive sessions switch
models. An unpinned automation session could therefore change models between
rounds without any user action in the repository.

The status dashboard made the resulting confusion worse. Its `MODEL` column
read `sessions.model` from Devin's sessions index. That column records how
the session was created and is not updated by print-mode resumes, so it could
assert a model the session was no longer serving. Meanwhile the correct fix
could not be local catalog validation: Devin's printed catalog omits valid
aliases, dashed variants, and reasoning-level suffixes.

The feature needed to do four things together:

1. Add an optional per-repository model pin.
2. Emit that pin on every Devin invocation, including resumes.
3. Make the status display authoritative when a pin exists and truthful
   enough when none exists.
4. Let users configure, skip, or remove the pin from `pr-agent init` and the
   first-run `pr-agent on` setup without weakening the reviewer-bot gate or
   introducing partial writes.

### Goals

1. Preserve backward compatibility: an absent/empty `MODEL` passes no
   `--model` flag at all.
2. Make a non-empty per-repo pin deterministic for every print-mode launch
   path, including pre-existing sessions.
3. Pass model identifiers verbatim, including aliases, dashed variants, and
   reasoning-level suffixes.
4. Display the configured pin when pinned, stripping control characters only
   for safe rendering; display the live CLI configured default for unpinned
   sessions when readable.
5. Validate write-time candidates only on a best-effort basis, never turning
   a local configuration action into a fragile network or CLI-version
   dependency.
6. Integrate model setup into interactive and scriptable `init` and into the
   interactive first-run `on` gate.
7. Preserve collect-then-write semantics: Ctrl-C at either prompt writes no
   part of the configuration.

### Non-goals

- No per-PR model overrides; the pin is per repository.
- No validation against Devin's printed model catalog.
- No session migration, reset, or surgery when a pin changes.
- No scrubbing or rewriting of `DEVIN_MODEL` in environments that already
  inherit it, and no expansion of the fixed launchd environment in this
  milestone.
- No interactive-TUI `/model` persistence work and no claim that interactive
  sessions honor `--model`.
- No change to router display conventions such as `adaptive`.
- No runtime revalidation of an already configured model on hot paths.

## Verified codebase and CLI constraints

The Devin CLI facts below were verified empirically on 2026-12-04 against
**Devin CLI 3000.1.27** using scratch sessions in `/tmp`; production sessions
were not touched. Serving evidence came from ATIF transcripts under
`~/.local/share/devin/cli/transcripts/<sid>.json`, specifically the transcript
header/latest run's `agent.model_name`.

That evidence has an important caveat: per-step `model_name` values in an
ATIF transcript are rewritten when the transcript is rewritten on resume.
They are not historical evidence for earlier rounds. Only the header/latest
run is reliable evidence of what the most recent print-mode invocation
served.

The scratch evidence chain was:

- `colossal-crop` — explicit-model creation, override resume, and subsequent
  plain-resume reversion sequence.
- `capricious-tuba` — zero-explicit-selection creation under the built-in
  default, then a plain resume after the configured default drifted.
- `congruous-wallaby` — environment-created session used while establishing
  Devin's environment-variable resolution behavior.
- Additional probe runs in fresh scratch working directories, checked against
  the sessions index afterward.

1. **Print-mode serving follows the invocation, not the session record.**
   `colossal-crop` was created with `--model opus`; its sessions-index row
   recorded `claude-opus-5-5-medium` and its first turn was genuinely served
   by Claude Opus 5.5. A later plain print-mode resume
   (`devin -r <sid> -p …`) served SWE-2.1, the then-current configured
   default. `capricious-tuba` was created with no explicit selection under
   the built-in default (`swe-2-high`, served as SWE-2); after the configured
   default drifted to
   `claude-sonnet-5-5-medium`, a plain resume served Claude Sonnet 5.5. There
   is no sticky per-session model binding in print mode.
2. **`--model` is an ephemeral per-run override on creation and resume.**
   In the `colossal-crop` sequence, resuming with `--model sonnet` served
   Claude Sonnet 5.5 for that run. The next plain resume reverted to the
   configured default. Nothing about the override persists in the session.
3. **The effective default is Devin's mutable `agent.model` configuration.**
   The CLI rewrites its active config file
   (`$XDG_CONFIG_HOME/devin/config.json`, or `~/.config/devin/config.json`
   when XDG is unset) when models are switched interactively. During normal
   use the value was observed drifting from `swe-2-1-max` to
   `claude-sonnet-5-5-medium` and back within about 25 minutes. `--config`
   files received similar in-place write-backs adding keys such as `org_id`,
   `shell`, and `theme_mode`. Unpinned automation therefore floats with
   whatever was last selected anywhere on the machine.
4. **`sessions.model` is creation-time archaeology.** The sessions-index
   column records the creation-time resolution and was not updated by plain
   print-mode resumes or `--model` override resumes. It is not evidence of
   what the next print-mode invocation will serve. Whether interactive
   `/model` switches update that column is unverified.
5. **Print-mode invalid-model validation is fast, pre-inference, and
   probe-safe — but version-sensitive.** `devin --model bogus -p …` exited 1
   immediately with `Error: Unknown model: '<id>'` and a catalog before any
   inference. `devin --model <valid> -p ""` exited 101 from a panic in
   `repl_mode.rs`, also before inference. The rc-101 path fired before any
   session row was written: probe runs left zero probe-working-directory rows
   in the sessions index, while the investigation's only rows were the eight
   real inference sessions. Interactive mode is different: `devin --model bogus`
   without `-p` did not reject the model pre-launch and entered the TUI trust
   flow without a model complaint. These are implementation details of the
   tested CLI version, not a stable API contract.
6. **The printed catalog is not a validation oracle.** Its `Available:` list
   contains base ids such as `swe-2.1` and `gemini-4-neon`, while aliases
   (`opus`, `swe`), dashed variants (`swe-2-1-max`), and reasoning-level
   suffixes (`gemini-4-neon-high`) resolve successfully despite not being
   listed as written. Local catalog-membership validation would reject valid
   input.
7. **`DEVIN_MODEL` participates in Devin's own resolution chain.** The CLI
   help exposes `--model <MODEL>` with `[env: DEVIN_MODEL=]`. A watcher
   launched through the ordinary `nohup` path inherits the environment of the
   `pr-agent on` shell, so an exported `DEVIN_MODEL` can shape every unpinned
   session there. The as-built launchd path is narrower: its plist snapshots a
   fixed environment (`PATH`, `HOME`, repo/state locations, and `DEVIN_BIN`)
   and does not propagate `DEVIN_MODEL`, so launchd-managed unpinned sessions
   resolve without that ambient value. An explicit `--model` command-line
   flag wins over the environment wherever it is emitted.
8. **All Devin launch paths already share one flag builder.** `run_agent`
   (new and resumed sessions) and `cmd_attach` construct their command lines
   through `devin_flags`; `_tell` reaches the same builder through
   `run_agent`. Adding the pin there covers every launch path without
   per-call-site drift.
9. **The settings system treats empty values as absence.** `resolve_str`
   picks the first non-empty env/saved/default layer. An empty `MODEL` must
   therefore mean "no flag", not an empty `--model` argument. `save_config`
   also rewrites managed keys from in-memory provenance, so an interactive
   write or deletion performed inside the first-run gate must synchronize
   `MODEL`/`SRC_MODEL` in-process before `cmd_on` reaches `save_config`.
10. **Prompt capture runs in a subshell.** Interactive prompt results are
    captured with command substitution. A probe launched inside that capture
    cannot append a cleanup path to the parent shell's array, so probe scratch
    space needs a parent-owned root that the parent can clean on every exit
    path.

### Explicitly unverified interactive behavior

Scripted TUI driving was not achieved, so this ADR does **not** claim:

- whether interactive `/model` changes persist;
- whether they update the sessions index; or
- whether interactive sessions honor a passed `--model` at all.

`cmd_attach` inherits the same command-line emission because sharing one flag
builder is safer than omitting the flag, but there is no evidence either way
about its effect inside the TUI. The automation this feature exists to
control is print-mode-only.

## Decisions

### D1 — `MODEL` is a plain optional setting with an empty default

`MODEL` joins `SETTINGS` as a normal `resolve_str` key:

```text
PR_AGENT_MODEL env → saved CFG_MODEL → empty default
```

Empty means exactly the pre-feature behavior: pass no `--model` flag. The
key is not a `DISPLAY_SETTINGS` key and has no `CFG_SRC_MODEL` provenance
marker machinery. Grammar-valid values are passed verbatim; aliases and
reasoning suffixes are not resolved locally. Runtime env/hand-edited values
are deliberately unvalidated, so a whitespace-containing value still hits the
call sites' unquoted `$flags` expansion and word-splits into invalid argv —
a loud failure mode pinned by fixtures, not a supported form.

This makes the feature backward compatible and keeps the pin retroactive by
construction: because print-mode serving is per invocation, saving a pin
changes what future invocations of pre-existing sessions serve without any
session migration.

- **Alternative rejected:** Adding display-key provenance markers or a mode
  default — the key has no mode-dependent default to demote, and extra
  `CFG_SRC_MODEL` machinery would make a simple absent/present setting harder
  to reason about without changing behavior.

### D2 — One continuous emission point

`devin_flags` emits:

```text
--model "$MODEL"
```

whenever `MODEL` is non-empty. Because `run_agent` calls it for both new and
resumed sessions, the flag is re-emitted on every round rather than only at
creation. `_tell` and `cmd_attach` inherit the same behavior. Continuous
re-emission is required by fact 2: a `--model` override is ephemeral, so
omitting it on one resume silently reverts that run to the drifting default.

There is no migration of old sessions and no rewrite of Devin's sessions
index. The creation-time database label is cosmetic residue, not control
state.

- **Alternative rejected:** Emitting the flag only for fresh sessions or
  duplicating it at individual call sites — creation-only pinning would
  silently lose the pin on every resume, and per-call-site drift would
  eventually exempt one launch path.

### D3 — No migration or reset automation

No migration logic exists anywhere. Setting or changing the pin governs the
next print-mode invocation of every mapped session because serving is decided
per invocation. `pr-agent reset N` remains the per-PR escape hatch for users
who want a clean session slate, but reset is not required for the pin to take
effect.

An already running watcher still has its originally loaded in-memory
settings. When `init` performed a write or delete action and a watcher or
launchd job is active, it warns that a restart is needed; it does not restart
the watcher automatically. After the watcher is restarted, no further
migration is needed.

- **Alternative rejected:** Editing sessions-index rows, restarting watchers
  automatically, or resetting sessions when the pin changes — the index is
  not control state, automatic restarts surprise users, and resets destroy
  session context for no required benefit.

### D4 — Pin-authoritative, live-default-aware status display

When `MODEL` survives control-character stripping as non-empty, the status
`MODEL` column prints that sanitized form for every mapped session. That
stripping is display hygiene only: valid aliases and reasoning suffixes
remain exactly as configured, because rewriting them locally would invent
precision `pr-agent` does not have. A surviving non-empty pin wins before
the test probe seam, before the CLI-config lookup, and before any
sessions-index work. If a hand-edited or exported raw value consists only
of control characters, nothing truthful remains to display; the lookup
deliberately treats it as unpinned evidence and falls through to the
probe/config chain rather than emitting a blank or terminal control bytes.

Rows with no mapped session id continue to show `—`; no invocation has been
served yet, although the pin will govern the first one.

For unpinned repositories the as-built display follows the selected
truthfulness option rather than preserving creation-time evidence as primary:
it reads Devin's live configured `agent.model` offline from the CLI config
and uses that for print-mode rows. The reader honors the XDG config location
(and the documented override), tolerates JSONC comments and trailing commas,
and sanitizes control characters from the value it renders. If the config is
missing, malformed, or otherwise unreadable, the bounded lookup falls back to
sessions-index evidence when sqlite3 and the schema are usable and a session
id is mapped. That evidence is matched conservatively on the exact session id
and worktree (with the repository directory as the legacy fallback context),
followed by any pre-existing map/cache evidence and finally the layout-level
`unknown` label. Router values such as `adaptive` remain `adaptive`; the
column never infers a concrete router choice.

The unpinned display cannot reconstruct a watcher process's inherited
`DEVIN_MODEL` after the fact. Reading the CLI config file is the stable,
documented approximation of Devin-native resolution; the environment caveat
is deliberate under D7.

- **Alternative rejected:** Keeping creation-time sessions-index evidence as
  primary, or resolving `adaptive` to a guessed concrete model — the first is
  stale after a resume-time default change, and the second claims knowledge
  of router behavior that `pr-agent` does not have.

### D5 — Header visibility

A non-empty pin also joins both status-header construction paths as
`· model <pin>`, using the same control-character-stripped display form and
including the loading frame emitted before the first gather completes. The
two paths must emit the same extras string so the first frame does not omit
or reorder the pin.

- **Alternative rejected:** Row-only display — a repository-wide control
  would be easy to miss when scrolling, before the first gather, or when the
  visible rows have no mapped sessions.

### D6 — Strict grammar plus a bounded best-effort probe

`normalize_model_input` is pure. It trims surrounding whitespace, accepts
only:

```text
^[A-Za-z0-9][A-Za-z0-9._-]*$
```

under `LC_ALL=C`, treats empty input as the caller's skip signal, rejects
whitespace/metacharacters/non-ASCII with a stderr explanation, and recognizes
case-insensitive `inherit` before applying that grammar. The keyword
canonicalizes to lowercase `inherit`.

Before saving a candidate, `init` runs a probe bounded at five seconds by
`run_bounded`, equivalent to:

```sh
devin --model <candidate> -p ""
```

inside a fresh scratch working directory, using `DEVIN_BIN` when supplied.
The decision table is deliberately based on the observed pre-inference
failure contract, never on catalog membership:

1. an unresolvable/non-executable Devin binary is **unverifiable**;
2. `Unknown model` on stderr is **definitively invalid**, even when the
   process exits with the panic-style rc 101;
3. a bound-out/hung probe is **unverifiable**;
4. otherwise the candidate is **accepted**.

Interactive use re-prompts for grammar errors and definitive unknown-model
verdicts. Unverifiable probes are accepted with a warning. This fail-open
policy mirrors the reviewer-bot existence check: a local configuration write
must not become a hard dependency on a network, binary, or future CLI panic
contract. The probe's reliance on the current print-mode ordering is known
fragility, so fixtures pin the decision table with a stubbed Devin and the
probe still uses a scratch cwd as insurance against a future version writing
session state.

There is no validation when `on`, `_loop`, `run`, `_tell`, or `status` uses a
configured value. Hot paths stay offline; if a bad value was accepted under
the fail-open policy, Devin's own print-mode failure is already fast and
loud in the run transcript.

- **Alternative rejected:** Catalog-membership validation or hard-failing
  every unverifiable probe — the printed catalog rejects valid aliases and
  reasoning suffixes, while hard failure makes a local setup command depend
  on a binary, network, or version-specific panic path.

### D7 — Do not reinterpret `DEVIN_MODEL`

`pr-agent` does not reinterpret or override Devin-native environment
variables for unpinned sessions. On the ordinary `nohup` watcher path, an
exported `DEVIN_MODEL` passes through as part of the CLI configuration the
user chose. The launchd path is a pre-existing fixed-environment snapshot and
currently omits `DEVIN_MODEL`; that is documented as an as-built deployment
difference, not as a model-setting migration or rewrite. A
`PR_AGENT_MODEL`/`CFG_MODEL` pin still wins wherever it is loaded because it
becomes an explicit `--model` command-line argument.

The cost is observational: once a watcher is running, `status` cannot know
what environment it inherited (or, for launchd, merely confirm the ambient
value was never propagated). The unpinned column therefore documents and
implements the stable CLI-config reading rather than pretending process
environment remains available.

- **Alternative rejected:** Scrubbing `DEVIN_MODEL` or copying it into
  `MODEL` — scrubbing overrides a Devin-native user choice, while copying an
  ambient floating value into `MODEL` would turn an intentionally unpinned
  environment into a repository pin.

### D8 — `inherit` deletes; it is not a saved sentinel

`save_config_value` refuses empty values by design, so unpinning uses a
sibling `del_config_value` primitive. It removes anchored `CFG_MODEL=` lines
atomically, collapses duplicates, leaves missing files/keys as successful
no-ops, and preserves unrelated lines.

The write-time keyword is `inherit`, deliberately unlike the reviewer-bot
`none` sentinel:

- bots `none` is **saved** because it is an explicit configured-off state;
- model `inherit` is **not saved** because unpinning means the absence of a
  value.

`inherit` is valid only while writing. It is never a runtime model id. In
particular, a stray exported `PR_AGENT_MODEL=inherit` continues to override
the now-deleted saved pin and is passed literally to Devin, which rejects it.
The ambient-`inherit` init path therefore deletes the pin and warns the user
to unset the environment variable.

One sharp edge is part of the as-built behavior: "never saved" applies when
`inherit` is parsed as a write-time input. `cmd_on`'s generic environment
migration is deliberately unvalidated, so when `on` reaches `save_config`
with literal `PR_AGENT_MODEL=inherit` already exported, it persists that literal
into `CFG_MODEL` just as it would any other unvalidated runtime value. It is
still a user error and still invalid at runtime; it is not interpreted as an
unpin request outside the init/prompt write paths.

- **Alternative rejected:** Saving a bots-style `none` model sentinel or
  writing an empty `CFG_MODEL=` — `none` would become an invalid runtime
  model id, and the config writer deliberately treats empty values as
  misuse rather than as representable state.

### D9 — Init and first-run `on` collect everything before writing

`pr-agent init` accepts:

```text
pr-agent init [--model MODEL|inherit] [bot-logins|none…]
pr-agent init --model=MODEL|inherit [bot-logins|none…]
```

An explicit `--model` value wins over a non-empty ambient `PR_AGENT_MODEL`.
When either source supplies a model and no positional bot arguments are
present, the invocation is model-only even on an interactive terminal: it
does not run bot detection, does not require a TTY, and does not prompt for
reviewer bots. Positional bot arguments retain their pre-existing meaning and
can be combined with a model flag. With neither model input nor positional
bots, interactive `init` runs detection and then asks the optional model
question; noninteractive stdin fails with actionable remediation.

The first-run `on` gate keeps its fail-closed reviewer-bot semantics. When it
prompts interactively, it asks the bot question first and then the optional
model question. Empty input, `q`, or EOF skips the model without blocking the
watcher. If `PR_AGENT_MODEL` is already exported, it bypasses the model
prompt and is later persisted by `cmd_on`'s normal `save_config` migration
path — including the literal-`inherit` edge documented in D8.

Both interactive flows are collect-then-write:

1. collect and normalize the bot answer;
2. collect and normalize the optional model answer, including any probe;
3. only then write or delete the targeted config keys.

Ctrl-C at either prompt therefore leaves zero writes. This deliberately
defers the bots write past the model prompt; every non-abort outcome is the
same as immediate writing, while aborts cannot leave half-configured state.
Model skip writes no model key; `inherit` deletes it. The gate saves bots
first, then the model change, then synchronizes `MODEL` and `SRC_MODEL` in
the current process so `cmd_on`'s subsequent `save_config` cannot resurrect
or strip the just-written value.

A successful write/delete does not mute environment precedence. If a saved
pin differs from a non-empty exported `PR_AGENT_MODEL`, or a deletion happens
while any non-empty value remains exported, `init` warns that the environment
still overrides repo config and must be unset. An exact matching export needs
no warning because the effective value is already the one just written.

Both prompts use `read -p` rather than a separate `printf` followed by
`read`. The split form leaves a Bash-3.2 signal window in which a Ctrl-C
that echoes after the visible prompt can be consumed before `read` has armed
its terminating-signal path; folding prompt emission into `read` shrinks that
race to the builtin itself and proved stable under repeated PTY Ctrl-C
fixtures.

Only targeted keys are written. `init` never calls whole-config `save_config`
because that would fossilize unrelated environment settings into the repo
config.

- **Alternative rejected:** Writing bots immediately before asking the model
  question — a Ctrl-C at the optional second prompt would leave a
  half-configured repository even though the user completed no setup flow.

### D10 — Explicit non-goals stay out

No per-PR override mechanism, no catalog validation, no migration machinery,
no `DEVIN_MODEL` rewriting or launchd environment expansion, no router
inference, and no interactive `/model` integration are part of the accepted
design.

- **Alternative rejected:** Expanding this milestone into interactive-TUI
  model persistence or per-PR policy — the print-mode evidence is strong,
  but those behaviors are unverified or explicitly broader than the repo-pin
  problem being solved.

## Consequences and migration

### Positive

- Pinned repositories are deterministic across creation and every print-mode
  resume.
- Once a watcher or foreground invocation reloads settings, changing the pin
  changes future rounds of existing sessions without touching session state.
- The pinned status display now states the configured control directly, and
  the unpinned display prefers the readable live CLI default over stale
  creation-time data.
- Interactive setup cannot leave a half-written bots/model configuration when
  Ctrl-C lands at either prompt.
- The reviewer-bot gate remains fail-closed and ordered after explicit PR
  validation and Devin preflight. Optional model setup neither bypasses nor
  weakens that gate.

### Breaking changes and backward compatibility

There is no invocation-level breaking change for legacy repositories: absent
`CFG_MODEL` still means no `--model` argument. The intentional display change
is limited to unpinned status rows, whose primary evidence is now the live CLI
configured default rather than creation-time sessions-index data.

| Scenario | Result |
| --- | --- |
| Pre-feature config | Stays byte-identical; no `CFG_MODEL` appears through read-only commands |
| Unpinned repo | Sessions intentionally float with Devin's live resolution |
| Pin saved or changed | Future print-mode invocations use it after the invoking process reloads settings |
| Active watcher when `init` writes | User is warned to restart it; no automatic restart |
| `inherit` through `init` | The saved pin is deleted rather than a sentinel being written |
| Bad runtime value | Remains unvalidated on hot paths and fails loudly at Devin |

### Known limitations and risks

- An exported `DEVIN_MODEL` can still affect unpinned serving for the
  ordinary `nohup` watcher path; the fixed launchd environment currently
  drops it. In both cases the status display reads the CLI config rather than
  pretending it can reconstruct process environment.
- Model aliases are displayed exactly as configured. Their concrete serving
  target may float inside Devin; `pr-agent` does not resolve or freeze that
  meaning locally.
- Probe validation is useful but not authoritative. It is tied to Devin CLI
  3000.1.27's print-mode pre-inference validation ordering and rc-101 empty
  prompt behavior. Future CLI changes can move this into the documented
  fail-open path; they must not turn setup into a hard failure.
- Interactive `attach` receives the same `--model` argument, but its effect
  in the TUI is unverified. No behavior should rely on it.
- Runtime `inherit` is a user error, not a mode. The deletion keyword exists
  only in write-time parsing. As documented in D8, `on`'s generic environment
  migration can persist the literal when a user exports it directly.
