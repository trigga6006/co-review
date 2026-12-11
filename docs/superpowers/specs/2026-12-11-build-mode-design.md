# Build mode: a Codex builder that works in dialogue with Claude

Status: DRAFT for review by the builder model itself (GPT-6.3-Astra) before any code is written.
Date: 2026-12-11.

## Why

`workhorse` is a bounded delegate: two turns, five minutes, one report. It is the wrong shape when
Codex is the author of a real change that will become its own pull request:

- A long unattended run followed by one big review produces many review rounds. Problems that a
  thirty-second answer would have prevented are found after the code is written.
- The builder has no way to ask the orchestrator a question. It guesses, or it widens the task.
- Nothing mechanical stops a small fix from growing into a rewrite.
- Project rules (how this team ships code) are not loaded; each prompt has to restate them.

`build` mode fixes those four things and nothing else. Claude stays the sole orchestrator and the
builder stays a leaf worker.

## The idea in one paragraph

A `build` worker is one persistent Codex session in its own managed Git worktree. Every turn ends
in exactly one declared state: a **question** for Claude, a **checkpoint** that needs Claude's go,
**done**, or **blocked**. Claude answers by sending the next message, which resumes the same Codex
session, so the builder keeps its full context. Two checkpoints are mandatory: `plan` (before any
file is edited) and `ready` (before the work is handed over). After every turn the listener
measures the worktree against the base commit and reports size and forbidden-path violations as
data, so a growing diff is caught by a tool on the turn it happens. Project rules files are named
at worker creation and the envelope makes them binding.

## Lifecycle

```text
Claude: new-worker -Mode build -RulesFile <...> -MaxChangedLines 200
Claude: send  "task"                      ->  builder reads rules + code, edits nothing
builder: CHECKPOINT plan                  ->  files, failing test, size estimate, risks, questions
Claude: send  "go" / "adjust: ..."        ->  builder writes the failing test, then the change
builder: QUESTION ...                     ->  (any time it would otherwise guess)
Claude: send  "answer: ..."               ->  builder continues in the same session
builder: CHECKPOINT ready                 ->  diff summary, verification evidence, handoff text
Claude: reviews the diff itself, runs the tests itself, optionally starts a separate review worker
Claude: send  "fix: <finding with file:line>"  or  end-worker
builder: DONE                              ->  final handoff
```

Claude never edits the builder's worktree. The builder never pushes, opens a pull request, merges
or deploys: its sandbox has no network, and the handoff is text plus a branch.

## Turn states

The builder's final message of every turn begins with exactly one marker line:

| Marker (first line) | Meaning | What Claude owes |
|---|---|---|
| `CO_REVIEW_QUESTION:` | Cannot continue without an answer. The body states the question, the options considered, and the default it would take. | An answer. |
| `CO_REVIEW_CHECKPOINT: plan` | Read-only pass finished; nothing edited yet. | `go`, or an adjustment. |
| `CO_REVIEW_CHECKPOINT: ready` | Change implemented and verified by the builder. | Review, then findings or acceptance. |
| `CO_REVIEW_DONE:` | Accepted work is final; handoff attached. | Integration. |
| `CO_REVIEW_BLOCKED:` | A stop rule fired (scope, size, forbidden path, rule conflict, failing check it does not own). | A decision; never "keep going anyway". |

The listener parses the marker and writes it into the outbox message as `state`
(`question|checkpoint|done|blocked`) plus `checkpoint` (`plan|ready`) when present. The message
`type` stays `response`, so `send`, `recv`, `ask`, busy detection and interrupted-turn recovery
keep working unchanged. A final message with no marker gets `state = "unmarked"`; in `build` mode
Claude treats that as a protocol error and asks once for the state.

Mid-turn visibility reuses `CO_REVIEW_PROGRESS:`. Build workers default to six progress updates per
turn, thirty seconds apart.

## Why a question ends the turn

`codex exec` cannot receive input mid-turn. Two designs were considered:

1. **Turn-ending question (proposed).** The builder ends its turn with the question; Claude's
   answer arrives as a `codex exec resume` turn. No new moving parts; the session keeps context;
   nothing blocks inside the sandbox; a question that never gets answered costs nothing.
2. **Blocking ask inside the turn.** The builder runs a helper that writes the question to a
   mailbox and polls for an answer file. Keeps one long turn alive, but it holds a Codex turn open
   while idle, depends on shell-call timeouts, and needs a writable mailbox inside the sandbox.

Design 1 is proposed. Design 2 is listed so the builder model can say if it is wrong about this.

## Mechanical guard

After every `build` turn the listener runs, in the worktree and outside the sandbox:

- `git add -A -N` then `git diff --numstat <base>` : changed lines (added + deleted), file count.
- Path check against `-ForbidPath` globs.

It attaches a `guard` object to the outbox message:

```json
{"changed_lines": 143, "files": 4, "max_changed_lines": 200,
 "over_limit": false, "forbidden": []}
```

When `over_limit` is true or `forbidden` is non-empty the listener prepends a guard notice to the
next envelope the builder receives ("You are over the size limit: reduce the change or stop with
CO_REVIEW_BLOCKED"), and `list-workers` shows the worker as `guard-tripped`. The guard never edits,
reverts or deletes anything. It measures; Claude decides.

`<base>` is the commit the managed worktree was created from, stored in `pair.json` as
`base_commit`.

## Commits

A managed worktree keeps its Git metadata in the source repository's `.git/worktrees/...`, which is
outside the builder's writable root. The builder therefore does not commit. On a turn whose state
is `checkpoint: ready` or `done`, the listener commits the worktree to the worker's branch with the
message the builder supplied in its handoff (`COMMIT MESSAGE:` block), authored as the builder.
Open question for the builder model: is this right on the native Windows sandbox, or does
`workspace-write` already allow the commit?

## Rules files

`new-worker.ps1 -Mode build -RulesFile <path> [-RulesFile <path> ...]` records absolute paths in
`pair.json` as `rules_files`. The first envelope tells the builder to read each file in full
before anything else and treats them as binding. Every later envelope repeats a three-line
reminder naming the files, so a long session cannot drift from them after context compaction. The
skill does not ship any rules; they belong to the project.

## Envelope (first turn)

```text
CODEX LEAF WORKER
WORKER: <name>
MODE: build
WORKING DIRECTORY: <managed worktree>
BASE COMMIT: <sha>

You are the author of one bounded change, working in dialogue with Claude, who orchestrates.
You are a leaf worker: do not spawn or coordinate other agents. Your sandbox has no network.
Do not push, open pull requests, merge or deploy. Do not commit; the host commits for you.

RULES (binding; read each file in full before anything else):
- <path 1>
- <path 2>
If the task conflicts with these rules, stop with CO_REVIEW_BLOCKED and say which rule.

PROTOCOL: end every turn with exactly one first-line marker:
  CO_REVIEW_CHECKPOINT: plan   (mandatory first stop: you have edited nothing)
  CO_REVIEW_QUESTION:          (whenever you would otherwise guess)
  CO_REVIEW_CHECKPOINT: ready  (implemented and verified by you)
  CO_REVIEW_DONE:              (only after Claude accepts)
  CO_REVIEW_BLOCKED:           (a stop rule fired)

PLAN CHECKPOINT CONTENT: files you will touch; the test that fails before and passes after; the
expected number of changed lines; risks; open questions with your default for each.

LIMITS: at most <N> changed lines including tests; never touch: <globs>. The host measures the
diff after every turn. If the right fix is larger, stop with CO_REVIEW_BLOCKED; do not grow it.

READY CHECKPOINT CONTENT: what changed and why; commands you ran with their summary lines; what you
did not verify; COMMIT MESSAGE: block; HANDOFF: block (pull request title and body).

Answer review findings one by one: fixed, or not a bug because <evidence>. Fix real bugs only.

TASK FROM CLAUDE:
<task>
```

## Parameters added to `new-worker.ps1` (build mode only)

| Parameter | Default | Meaning |
|---|---|---|
| `-RulesFile <path[]>` | none | Binding project rules. |
| `-MaxChangedLines <n>` | 200 | Size limit measured by the guard. 0 disables. |
| `-ForbidPath <glob[]>` | none | Paths the change must not touch. |
| `-MaxTurns` | 12 | Build default (other modes keep 2). |
| `-TimeoutSec` | 900 | Build default per turn. |
| `-MaxProgressUpdates` | 6 | Build default. |

Fixed for `build`: sandbox `workspace-write` (no `danger-full-access`), isolation `worktree`
(never a shared checkout; a dirty source needs `-AllowDirtyBase`), approval `never`,
`features.multi_agent=false`, role default model `gpt-6.3-astra` at `high` reasoning (`xhigh`
on explicit request).

## Claude's contract (goes into SKILL.md)

- While a build worker is live, wait on it with `recv-worker -Wait` between Claude's own tasks; a
  question or checkpoint should be answered within about a minute, never left for a long batch.
- At `plan`: check the plan against the project rules, ownership and open work. Approve, adjust or
  stop. Most review findings should die here.
- At `ready`: Claude runs the tests itself and reviews the diff itself (the cross-family check).
  A finding counts only with a file and line; a blocking one needs a failing test. If the builder
  shows a finding is wrong, withdraw it. One finding list, not a trickle.
- Never edit the builder's worktree. Never let the same Codex session review what it wrote; a
  `review` worker for a builder's diff is always a separate worker.
- A tripped guard is never waved through silently: reduce, split, or stop.

## Files touched

`scripts/common.ps1` (mode list, role default, envelope, metadata fields, guard helper),
`scripts/new-pair.ps1` and `scripts/new-worker.ps1` (mode, parameters, forced worktree, base
commit), `scripts/codex-listener.ps1` (mode validation, state parsing, guard, commit, guard
notice), `scripts/list-pairs.ps1` (awaiting state, guard-tripped), `scripts/worktrees.ps1`
(return base commit; commit helper), `tests/co-review-tests.ps1` (fake Codex that emits each
marker; guard over limit; forbidden path; unmarked reply; forced worktree; no shared checkout;
resume keeps session), `SKILL.md`, `README.md`.

## Questions for the builder model (GPT-6.3-Astra)

1. Turn-ending question plus `codex exec resume`, or a blocking in-turn ask: which is more
   reliable for you, and is anything lost on resume (context, cached state, cost)?
2. Is a first-line marker the most reliable way for you to declare state, or would a last-line
   marker, a fenced JSON block, or `--output-schema` be more dependable on the current CLI?
3. Commits from inside `workspace-write` in a Git worktree on native Windows: do they work, and
   if not is "the host commits" the right answer?
4. Is 900 seconds per turn right for build work with a real test run, and what should happen
   when a test suite is longer than a turn?
5. Rules files: read from paths on the first turn plus a short reminder each turn, or inject the
   full text every turn? What survives compaction best?
6. Does anything in the envelope conflict with how you treat AGENTS.md or your own instructions?
7. `high` or `xhigh` as the build default, and which service tier?
8. What would make you ask a question too often or too rarely, and how should the envelope word
   the threshold?
9. What is missing that would make you, as the author, ship a worse change than you could?
