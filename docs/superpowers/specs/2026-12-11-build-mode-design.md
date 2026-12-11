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

---

# Revision 2: what gets built (after GPT-6.3-Astra's check)

Astra's full reply is `2026-12-11-build-mode-astra-review.md` next to this file. It kept the core
(turn-ending questions, one persistent session, a single leaf builder) and moved enforcement from
the prompt into the host. Everything below is accepted and replaces the draft above where they
differ. Three facts were measured on the target machine with Codex CLI 0.177.1: a resumed session
recalls its previous turn; a commit from inside `workspace-write` in a linked worktree fails
(`index.lock: Permission denied`); the sandbox blocks network.

## Decisions

1. **Host-enforced lifecycle.** `state.json` carries `phase` for build workers:
   `planning -> awaiting_plan_approval -> implementing -> awaiting_review -> finalization -> done`.
   Claude's messages carry an explicit action in the existing `type` field: `task`, `answer`,
   `adjust`, `go`, `fix`, `accept`. `send` refuses an action the phase does not allow, and the
   listener refuses a reply kind the phase does not allow (a well-formed early `ready` or `done`
   is a protocol error, not a state change). A question suspends the phase; its answer resumes
   it and never approves a plan. `-Queue` is refused for build workers.

   | Phase | Claude may send | Builder may return |
   |---|---|---|
   | planning | task, answer, adjust | plan, question, blocked |
   | awaiting_plan_approval | go, adjust | (go enters implementing) |
   | implementing | go, answer, fix | ready, question, blocked |
   | awaiting_review | fix, accept | (fix returns to implementing) |
   | finalization | accept | done, blocked |
   | done | nothing | terminal |

2. **Sandbox follows the phase.** Planning and finalization turns run `--sandbox read-only`;
   implementing turns run `--sandbox workspace-write`. Independently of the sandbox, the host
   rejects a planning or finalization reply if the candidate tree changed during the turn.
   The smoke test must prove that a resumed session really applies the changed sandbox; if it
   does not, the host check alone stands and the docs say so.

3. **Structured final reply.** Build turns pass `--output-schema` with
   `{"kind": question|plan|ready|done|blocked, "body": string}` (both required, no extras).
   The listener maps `plan`/`ready` to `state = "checkpoint"` + `checkpoint`, the rest to
   `state`. The transport `type` stays `response`. A malformed final reply gets one read-only
   format-repair turn; malformed output never advances the phase or commits. No first-line
   marker fallback.

4. **Guard is an acceptance gate on the current reply.** After every build turn, including
   failed and timed-out ones, the host measures with a temporary index (`GIT_INDEX_FILE`):
   `read-tree <base>`, `add -A`, `write-tree`, then
   `diff --numstat -z --no-renames --no-ext-diff --no-textconv <base> <tree>`. The worker's
   real index, branch and HEAD are never touched, and a change to any of them is itself a
   violation. Changed lines are additions plus deletions including tests; binary or otherwise
   unmeasurable changes are reported and block unless `-AllowBinary`; every changed path
   (deletions too) is checked against `-ForbidPath` globs with documented repository-relative,
   slash-normalised, case-insensitive semantics; a failed measurement blocks. While the guard is
   tripped the host refuses `ready`, `done` and the commit and records the reply as blocked by
   the guard. The reply carries `guard` and `candidate_tree`. The guard measures what remains
   against the base; it does not claim to see temporary or ignored files.

5. **Commit once, after acceptance, by the host.** `ready` never commits. Claude accepts a
   specific tree: `send-worker -Type accept -CandidateTree <id> -CommitMessage <text>`. The host
   recomputes the candidate; a mismatch invalidates the acceptance. On a match it creates one
   commit on the worker's branch with the repository's configured identity and the given
   message, verifies the commit's tree equals the accepted tree, then runs the read-only
   finalization turn. A failed commit leaves the worktree intact and returns an error. Nothing
   is ever auto-reverted.

6. **Durable context in every envelope.** `pair.json` keeps the immutable inputs: original task,
   `-AcceptanceCriteria`, `-OutOfScope`, base commit, branch, worktree, limits, and each rules
   file's resolved path and SHA-256. `state.json` keeps the approved plan, Claude's decisions so
   far, the phase, the outstanding question, the last guard and the last ready snapshot. Every
   envelope re-injects the full text of the rules files (creation fails above a documented total
   size and asks for a shorter checklist), the task, criteria, exclusions, approved plan and
   decisions. A rules file that changed or vanished stops the turn with an error until Claude
   sends with `-RefreshRules`. `-RulesFile` takes an array. Envelope text: Astra's two
   templates in its review, used as written.

7. **Leaf worker, for real.** All modes pass `--disable multi_agent --disable multi_agent_v2`
   and both keys are reserved against generic overrides. Build mode refuses `-AddDir`,
   `-Search`, `-Profile`, generic overrides and `danger-full-access`, at creation and again at
   listener start, and fails closed if its managed worktree is missing or is not the recorded one.

8. **Worktree from a pinned commit.** The managed worktree is created from the captured SHA (not
   a moving `HEAD`), Git exit codes are checked, the checkout is verified, and the SHA is stored
   as `base_commit`. Build isolation is always `worktree`.

9. **Session identity and replay** (shared listener code, all modes): drain stdout fully before
   reading the thread id; a first successful build turn with no thread id is an error; a resumed
   turn that reports a different thread id is an error; never `--last`, never `--ephemeral`;
   keep the active-turn record until the reply is published and the state is saved; write state
   atomically (temp file then rename) as UTF-8 with explicit JSON depth; on recovery reconcile
   outbox and cursor and never replay a completed or ambiguously interrupted writable turn.

10. **Turns and waits.** Build defaults: 12 turns, 900 seconds a turn, six progress updates.
    Only executed builder turns count against the turn limit; rejected, cancelled and failed
    requests do not. For build workers `ask-worker` and `recv-worker` default their wait to the
    turn timeout plus 60 seconds. `ask-worker` returns the full record for build workers
    (state, checkpoint, guard, candidate tree), not only `content`. A timeout is an error that
    needs the worktree inspected; it is never read as a pass and never replayed.

11. **Status.** `list-workers` shows, for build workers: phase, who is awaited (claude or
    builder), turns left, last guard, candidate tree. Build writer leases are handled in
    `ensure-pair`, `end-pair`, `purge-pair` and `list-pairs`. `get-capabilities` lists `build`.

12. **Role default.** `gpt-6.3-astra` at `high`; `xhigh` on explicit request; no service-tier
    override in this change. If the model is not visible in a fresh cache, creation fails for
    build rather than silently falling back.

13. **Review evidence rule** (SKILL.md): a blocking finding needs reproducible evidence
    proportionate to it: a failing test where one can be written, otherwise the exact line and
    the behaviour, compatibility break or project rule it violates. The builder may dispute a
    finding with evidence; a finding shown to be wrong is withdrawn.

14. **Hermetic tests.** `CO_REVIEW_HOME` and `CO_REVIEW_WORKTREE_HOME` override the two state
    roots, and the test suite sets them, so a machine with thousands of old worker folders does
    not slow or break the suite. Tests follow Astra's list in its P2 section, with an extended
    fake Codex that emits schema replies per scenario, plus one opt-in real-CLI smoke test
    (`-RealCli`) in a disposable repository for: schema output, same-thread recall, and
    read-only-to-write resumption.

## Not in this change

No blocking in-turn ask, no `codex queue`, no nested agents, no Fast tier option, no change to
what `review`, `workhorse` and `imagegen` do beyond the shared fixes in decisions 7 and 9, no
project rules shipped in this repository.

## Build order

Four slices, each one planned, built, tested and committed before the next starts:
A. Mode plumbing, pinned worktree, restrictions, leaf flags, hermetic roots, envelope, schema
   reply, lifecycle state machine and phase sandboxes.
B. Guard, candidate tree, acceptance and the single host commit.
C. Session identity, replay windows, atomic state, turn accounting, waits, status and leases.
D. The rest of the tests, the real-CLI smoke test, SKILL.md and README.
