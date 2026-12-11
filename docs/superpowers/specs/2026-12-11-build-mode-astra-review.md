Reply from GPT-6.3-Astra via Codex CLI 0.177.1, read-only, 2026-12-11 6:46 PM ET. Unedited.

## Answers

**Verdict — I would implement build mode, with changes before shipping it.** The installed CLI supports the central idea of a persistent builder working through successive noninteractive turns. The draft overestimates what session resumption guarantees, how much the envelope enforces, and how reliably the existing listener preserves session identity.

The installed version is **`codex-cli 0.177.1`**. I verified that the executable selected by the repository's own `Resolve-CodexBin` is also version `0.177.1`.

### 1. Turn-ending question or blocking in-turn ask?

**Turn-ending question, followed by an explicit resume of the same session ID.**

The installed CLI advertises:

```text
Usage: codex exec resume [OPTIONS] [SESSION_ID] [PROMPT]

[SESSION_ID]
    Conversation/session id (UUID) or thread name.

[PROMPT]
    Prompt to send after resuming the session. If `-` is used, read from stdin
```

The existing implementation already has the right transport.

- `scripts/codex-listener.ps1:260–263` appends `resume`, the saved session ID and `-`.
- Lines 348–353 write the prompt and close stdin.
- Lines 355–364 impose a process timeout.

A blocking mailbox helper would spend that timeout waiting for Claude, require additional writable communication infrastructure and complicate cancellation.

There is an interesting qualification to design line 72. This CLI also has `codex queue --thread <THREAD> --message <TEXT>`. Its help describes queueing and optional daemon resumption. It makes no promise of synchronous delivery into an active `exec` turn. I would leave it out of this design.

**What survives resume?**

| Property | Assessment |
|---|---|
| Conversation identity | Explicitly supported by `exec resume` |
| Persisted conversation history | The intended purpose of resume |
| Exact, uncompacted previous context | No guarantee in the help |
| Previous shell processes, variables and working state | Do not depend on them across CLI processes |
| Files in the managed worktree | Persist independently of Codex |
| Prompt-cache reuse and cost | No guarantee in the help |

The last four assessments are engineering judgment. A subsequent turn incurs another inference request. I would remove the assertion that the builder keeps its *full* context from design line 25.

### 2. First-line marker, last-line marker, fenced JSON or output schema?

**Use `--output-schema` for build mode.** Keep first-line markers as a compatibility fallback if supporting older CLIs is important.

Both `codex exec --help` and `codex exec resume --help` advertise:

```text
--output-schema <FILE>
    Path to a JSON Schema file describing the model's final response shape.
    Not supported with review
```

The restriction on `review` is immaterial here. Your listener invokes `exec` and `exec resume`, including for its existing review workers.

I would use a deliberately small schema.

```json
{
  "type": "object",
  "properties": {
    "kind": {
      "type": "string",
      "enum": ["question", "plan", "ready", "done", "blocked"]
    },
    "body": {
      "type": "string"
    }
  },
  "required": ["kind", "body"],
  "additionalProperties": false
}
```

The listener maps `plan` and `ready` into the proposed `state = checkpoint` and `checkpoint` fields. Everything else maps directly. The body remains ordinary Markdown.

Use `-o` for that final object and `--json` for the event stream. Keep progress separate.

`scripts/codex-listener.ps1:411–429` already prefers the last-message file. This is a natural extension.

My reliability ranking is schema, exact first-line marker, exact last-line marker, fenced JSON. That ranking is judgment. I verified flag availability and argument parsing, but did not run a schema-constrained inference.

### 3. Can I commit inside a native Windows `workspace-write` worktree?

**Unverified on this machine. I would design the workflow without requiring it.**

The CLI describes `workspace-write` as a policy for model-generated shell commands. Its help does not specify whether the linked worktree's administrative directory, shared object database and branch references are writable.

The locally installed Git documentation confirms that linked worktrees have private administrative directories under `$GIT_DIR/worktrees`.

`scripts/worktrees.ps1:37–55` creates precisely that arrangement. Meanwhile, `scripts/common.ps1:383–385` currently tells isolated workhorses to commit. That instruction is not evidence that the operation succeeds.

**Host-side commit is the appropriate ownership boundary.** I disagree with the proposed trigger. Commit once, after Claude explicitly accepts the reviewed snapshot. A `ready` reply alone should never trigger a commit.

I would also use the repository's configured commit identity and its normal attribution conventions. The phrase “authored as the builder” needs an explicit project policy.

### 4. Is 900 seconds appropriate?

**Yes, as an initial per-turn default.** That is judgment, assuming focused implementation and verification.

There is an immediate integration problem.

| Setting | Current behavior |
|---|---|
| `scripts/new-worker.ps1:14–16` | 300 seconds, two turns |
| `scripts/codex-listener.ps1:524` | Supports a per-message timeout override |
| `scripts/recv-worker.ps1:4` | Defaults to a 600-second wait |
| `scripts/ask-worker.ps1:6` | Defaults to a 600-second wait |
| `scripts/ask.ps1:62–67` | Cancels the active turn when that wait expires |

A default synchronous build ask could therefore kill the builder five minutes early.

For predictable long suites:

- Have the builder run the relevant focused tests.
- Give a known long verification turn an explicit larger `-TurnTimeoutSec`.
- Set the caller's wait timeout above the process timeout, with at least 60 seconds of margin.
- Let Claude run the full suite against the frozen ready snapshot when appropriate.
- Require an explicit account of completed, failed, interrupted and unrun checks.

A timeout is an error requiring inspection of the worktree. It must never be interpreted as a successful verification or automatically replayed.

### 5. Rules files and compaction?

**Inject the full text of reasonably sized rules files on every turn.** For very large rule sets, inject a durable mandatory checklist and require rereading the applicable sections before editing and before ready.

Naming the paths repeatedly preserves awareness that rules exist. It does little to preserve their substance.

`scripts/common.ps1:363–436` constructs a new envelope, and `scripts/codex-listener.ps1:535` calls it every turn. You already have the ideal mechanism for refreshing instructions.

I would record each file's resolved path and SHA-256 at creation. Validate it again before dispatch. If a file disappears or changes, pause for Claude to reconcile the change.

The CLI's `--ignore-rules` help refers specifically to execpolicy `.rules` files. It does not establish any behavior for arbitrary Markdown rules supplied by this skill.

This recommendation is judgment about context management. No prompt alone can guarantee compliance after arbitrary compaction. Mechanically check rules that can be mechanically expressed.

### 6. Does the envelope conflict with AGENTS.md or my own instructions?

The basic leaf-worker contract is compatible. Three parts need adjustment.

1. Explicit project rules supplement applicable `AGENTS.md` files and higher-priority instructions. They cannot supersede those instructions.
2. “Read each file before anything else” should mean before substantive task work. Discovering applicable instructions and resolving the files themselves may have to happen first.
3. “Your sandbox has no network” is an assertion about the environment that the current launcher does not establish.

The existing leaf-worker contract is at `scripts/common.ps1:421–435`. `SKILL.md:8–12` establishes Claude's orchestration role.

For this repository specifically, the supplied DCG operator-only policy remains binding. Neither a builder envelope nor a subsequent Claude answer authorizes circumventing a blocked command.

I would require the builder to report irreconcilable instruction conflicts as `blocked`.

### 7. High or xhigh, and which service tier?

**Default to `gpt-6.3-astra`, `high`, ordinary configured service tier.** Permit `xhigh` when explicitly selected.

I checked the local model catalog through `Get-CodexCapabilities` and inspected Astra's catalog entry.

| Property | Installed catalog value |
|---|---|
| Slug | `gpt-6.3-astra` |
| Visibility | `list` |
| Default reasoning | `medium` |
| Supported reasoning | `low`, `medium`, `high`, `xhigh`, `max`, `ultra`, `persistent` |
| Additional speed tier | `fast` |
| Fast service tier ID | `priority` |
| Fast description | `2x speed, increased usage` |

The cache was reported fresh. Both `high` and `xhigh` passed the repository's existing selection validator.

`high` is my judgment for the best default given the bounded scope, mandatory plan, dialogue and independent review. The additional reasoning budget is most useful on difficult architecture and debugging problems.

Neither `exec` help page advertises a dedicated service-tier flag. I would avoid adding a tier override in this change. Make Fast an explicit cost/latency choice later.

### 8. When should I ask a question?

The current wording, “whenever you would otherwise guess,” is too broad. Nearly every implementation requires local judgment. Conversely, a builder trying to conserve its 12 turns might silently decide something consequential.

I would use this threshold:

> Ask when the available instructions and repository evidence leave materially different choices affecting observable behavior, scope, compatibility, ownership, dependencies, data integrity or an irreversible action. Choose routine, reversible implementation details yourself using existing project conventions. Batch related questions, explain the consequence of each choice and recommend a default. Stop before taking the action that depends on the answer.

A known violation of a hard limit or binding rule is `blocked`. An unresolved product or engineering decision is `question`.

This is judgment. The practical reason to specify it carefully is the turn accounting in `scripts/codex-listener.ps1:506–514,570–577`.

### 9. What is missing that would make me ship a worse change?

In descending order of importance:

- **Acceptance criteria and non-goals.** A task description alone leaves the builder to infer what counts as correct.
- **The approved plan and subsequent decisions in every resumed envelope.** A later message containing only `answer: ...` is insufficient durable task context.
- **A distinction between pre-existing failures and regressions.** Without a baseline, a conscientious builder may waste its budget repairing unrelated problems.
- **A stable review artifact.** Claude and any separate reviewer must examine exactly the same worktree contents the builder verified.
- **Permission to challenge a mistaken finding with evidence.** The draft gets this right, although its requirement for a failing test on every blocking finding is too restrictive.

These are judgments. `scripts/new-pair.ps1:115` stores only a task hint, and `scripts/codex-listener.ps1:535` passes only the incoming message and metadata to the envelope builder.

## Will not work or fragile

The following references are to the existing repository. Some identify changes already anticipated by the draft. Others are integration points missing from its file list.

### Creation, isolation and CLI invocation

| Severity | Existing location | Problem |
|---|---|---|
| Blocking | `scripts/new-worker.ps1:4–5`, `scripts/new-pair.ps1:14`, `scripts/common.ps1:223,305`, `scripts/codex-listener.ps1:58` | `build` is currently rejected at multiple boundaries. The lifecycle example also omits mandatory `-Name`. |
| Blocking | `scripts/common.ps1:375–409` | An unrecognized mode falls through to the review contract. I reproduced a synthetic `build` envelope telling me `You MUST NOT edit files.` |
| Blocking | `scripts/new-pair.ps1:71–101` | Writer handling is restricted to workhorse and imagegen. Merely adding `build` to validation leaves it without a managed worktree or writer lease. Existing `auto` isolation also prefers the shared checkout. |
| High | `scripts/new-worker.ps1:11–17,42–49`, `scripts/new-pair.ps1:9–17` | Defaults are bound before dispatch and forwarded unconditionally. Build-specific defaults require checking which parameters the caller supplied. Preserve explicit zero values where supported. |
| High | `scripts/new-pair.ps1:46–53`, `scripts/codex-listener.ps1:57–79,238–255` | Existing options allow additional writable directories, search, profiles, generic overrides and confirmed full access. These can contradict build's isolation contract. Apply build-specific restrictions at creation and listener startup. |
| High | `scripts/codex-listener.ps1:105–109,244` | Missing working directories fall back to the listener's current directory, and the CLI skips its Git repository check. A builder must fail closed if its managed checkout is missing or incorrect. |
| High | `scripts/worktrees.ps1:14–23,47–55` | The helper captures a source SHA but creates the worktree using moving `HEAD`. It also fails to check several Git exit codes. Create from the captured SHA and verify the resulting checkout. |
| High | `scripts/new-pair.ps1:135–137` | The worktree helper already returns `source_head`. Creation discards it. Persist the verified SHA as `base_commit`. |
| High | `scripts/common.ps1:353–360`, `scripts/codex-listener.ps1:254–255` | Only the legacy multi-agent configuration key is reserved and disabled. The installed CLI has a separate stable v2 feature. |
| Medium | `scripts/common.ps1:313–349`, `scripts/get-capabilities.ps1:38–43` | Add the role model and human-readable capability listing. Specify what happens if Astra is unavailable or the cache is stale. |
| Medium | `scripts/new-pair.ps1:38,78–79`, `scripts/worktrees.ps1:9–13,47` | A project supplied as a repository subdirectory becomes a worktree rooted at the repository top level. Preserve the intended relative task scope and applicable rules. |

### Dialogue, state and recovery

| Severity | Existing location | Problem |
|---|---|---|
| Blocking | `scripts/codex-listener.ps1:535–536` | Every turn receives the same configured sandbox. The proposed plan checkpoint is voluntary while the builder has write permission. |
| Blocking | `scripts/send.ps1:63–82,92–101`, `scripts/codex-listener.ps1:493–536` | There is no lifecycle state machine. Any string can be sent, queued or executed after any response. Nothing prevents premature `ready`, `done`, or a stale queued `go`. |
| Blocking | `scripts/end-pair.ps1:17–35`, `scripts/end-worker.ps1:1–3` | Design lines 42–43 are contradictory. `end-worker` stops the listener. It cannot produce a subsequent builder `DONE`. An explicit acceptance message is required if `DONE` is mandatory. |
| High | `scripts/codex-listener.ps1:366–375,400–409,549–554` | The listener stops an unfinished stdout reader immediately after process exit. It can lose the thread-start event. A successful reply without a session ID is nevertheless accepted, allowing the next invocation to start a fresh session. |
| High | `scripts/codex-listener.ps1:400–409,549–553` | Session extraction accepts broad fallback event shapes. A different session ID on resume is silently ignored. Validate the expected thread identity. |
| High | `scripts/codex-listener.ps1:440–445,455–481,554,568–577` | `active-turn.json` is removed before the terminal reply and state save. A crash in that interval can replay a writable request. A crash after publishing the reply but before saving state is another replay window. |
| High | `scripts/codex-listener.ps1:117–128,153–168` | State writes are non-atomic. A missing or unrecognized cursor can cause all messages to be read again. Nested build state also needs an explicit serialization depth. |
| High | `scripts/codex-listener.ps1:417–426` | The fallback reply extractor omits the `item.completed`/`agent_message` shape already recognized by the progress reader at lines 312–313. Concatenating arbitrary deltas is unsafe for a structured final reply. |
| High | `scripts/ask.ps1:72–82` | The ordinary ask result returns only `content`, dropping state, checkpoint and guard fields. Claude must use `-RawJson`, or the wrapper must expose those fields for build. |
| High | `scripts/recv.ps1:36–55` | Bare `recv-worker -Wait` can immediately return historic responses. Correlate each wait using `-InReplyTo` and `-UntilFinal`. Use `-Since` for progress. |
| Medium | `scripts/codex-listener.ps1:506–514,570–577` | Cancelled, rejected and failed requests increment the same completed-turn counter. Clarifications and protocol repairs can exhaust the budget before acceptance. |
| Medium | `scripts/list-pairs.ps1:38,61–70`, `scripts/list-workers.ps1:10–19` | Current status represents listener activity. A worker awaiting approval appears idle. The worker wrapper also projects a fixed field list, dropping any new fields added only to `list-pairs`. |

The existing `type = response` decision **is sound**. `send.ps1:69`, `recv.ps1:51` and `ask.ps1:58` all recognize response/error as terminal transport messages. Preserve that behavior and layer build state on top.

### Guard, commits and rules

| Severity | Existing location | Problem |
|---|---|---|
| Blocking | `scripts/worktrees.ps1:73–76`, proposed guard at design lines 85–100 | `git add -A -N` modifies the real index. Git explicitly describes `-N` as placing an entry in the index. That contradicts the claim that measurement leaves the checkout untouched. |
| Blocking | `scripts/codex-listener.ps1:130–150,538–563` | A guard notice delivered on the next turn comes too late to prevent a violating ready/done reply or automatic commit. Guard results must gate the current response. |
| High | `scripts/worktrees.ps1:7–24,73–76` | The existing Git helpers can interpret failed commands as empty output. Guard measurement failure must produce an explicit error and prevent acceptance. |
| High | `scripts/worktrees.ps1:51–56`, proposed guard at design lines 87–95 | Plain `--numstat` needs explicit handling for binary files, renames, deleted paths, new files, mode-only changes, submodules, quoting and Unicode. Use NUL-delimited records. |
| High | `scripts/codex-listener.ps1:538–563`, proposed commit at design lines 108–110 | Committing on both ready and done creates duplicate/empty commit risks. Repeated ready/fix cycles produce intermediate commits. Git failures, hooks, concurrent changes and missing commit messages are unspecified. |
| High | `scripts/new-worker.ps1:3–29`, design line 116 | PowerShell rejects repeated `-RulesFile` parameters. Use `-RulesFile @('RULES.md','docs/shipping.md')` in the documented PowerShell call-operator workflow. |
| High | `scripts/common.ps1:439–479`, `scripts/new-pair.ps1:108–140` | Absolute source paths can refer to different content from the managed checkout, especially with `-AllowDirtyBase`. Rules need defined resolution, versioning and missing-file behavior. |
| Medium | `scripts/new-pair.ps1:139–140`, `scripts/common.ps1:446`, `scripts/codex-listener.ps1:119` | Metadata is written as UTF-8 without BOM and read without explicit encoding. Windows PowerShell 5.1 can corrupt non-ASCII rule paths and decision text. |
| Medium | `scripts/common.ps1:412–418`, `scripts/codex-listener.ps1:309–320` | Progress is optional, filtered and throttled. Six updates is a ceiling. It cannot guarantee a heartbeat or prove the builder is making progress. |

There is also a fundamental guard limitation. A post-turn Git diff measures the **remaining change against the base**. It cannot prove a forbidden file was never temporarily edited, or that ignored files were never written. Define the guard's promise accordingly.

### Missing lifecycle and test changes

The draft's files-touched list needs these additions.

| File | Required change |
|---|---|
| `scripts/ensure-pair.ps1:16–19` | Reacquire build writer leases on restart. |
| `scripts/end-pair.ps1:35` | Release build writer leases. |
| `scripts/purge-pair.ps1:12` | Release build leases during purge. |
| `scripts/list-pairs.ps1:50–54` | Recognize build writer leases. |
| `scripts/list-workers.ps1:10–19` | Expose build phase, awaiting action, guard and review snapshot. |
| `scripts/get-capabilities.ps1:38–43` | Advertise build in human-readable discovery. |
| `scripts/ask-worker.ps1:6–10`, `scripts/recv-worker.ps1:3–6` | Reconcile caller wait timeouts with build turn timeouts. |
| `SKILL.md:38,98,126–134,209–212` | Scope the two-turn, one-follow-up and ordinary reuse policies to the appropriate modes. |

The current fake Codex at `tests/co-review-tests.ps1:27–83` always emits a fixed reply and thread ID. The resume assertions at lines 373–376 verify argument construction. They do not establish that the real CLI restores context or applies changed sandbox settings.

The recovery test at lines 896–925 covers a stale active marker. It misses the crash windows described above.

## Changes in priority order

### P0. Make the checkpoints real

Add a small persistent build lifecycle to `state.json`.

| Current phase | Claude action | Permitted outcome |
|---|---|---|
| Planning | Task, answer or adjustment | Plan, question, blocked |
| Awaiting plan approval | Go | Enter implementation |
| Implementing | Go, answer or fix | Ready, question, blocked |
| Awaiting review | Fix | Return to implementation |
| Awaiting review | Accept | Finalization |
| Finalization | Accept | Done or blocked |
| Done | None | Terminal |

A question suspends the current phase. Its answer resumes that phase. An answer never implicitly approves a plan.

Use the existing message `type` field for explicit actions such as `task`, `go`, `adjust`, `answer`, `fix` and `accept`. Correlate decisions to the latest applicable reply ID. Disable intentional queueing for build until there is a demonstrated need.

Run planning turns with `--sandbox read-only`, implementation turns with `--sandbox workspace-write`, and finalization with `read-only`.

**Verify the sandbox transition against the real CLI before depending on it.** The installed parser accepts the necessary command shape. Its help does not prove that resumed sessions apply the changed sandbox at runtime.

Independently reject any planning response that has altered the checkout.

### P0. Preserve session identity and prevent replay

In `codex-listener.ps1`:

1. Drain stdout to completion before extracting the thread ID.
2. Require a valid captured thread ID before accepting the initial successful build turn.
3. Check resumed thread identity when the CLI reports it.
4. Keep the active-turn record until the correlated terminal reply and durable state transition are complete.
5. Write state atomically with explicit UTF-8 and sufficient JSON depth.
6. Reconcile the outbox with the state cursor during recovery. Never replay an already completed or ambiguously interrupted writable turn.

Do not use `--last`. Do not use `--ephemeral`. Fail explicitly if the thread cannot be resumed.

### P0. Make the guard an acceptance gate

Reuse the managed worktree helper, pin the creation SHA, and measure the complete candidate change against that immutable base.

My preferred implementation is a temporary Git index owned by the listener. Git documents `GIT_INDEX_FILE` as selecting an alternate index.

The conceptual sequence below operates on that temporary index.

```text
git read-tree <base_commit>
git add -A -- .
git write-tree
git diff --numstat -z --no-renames --no-ext-diff --no-textconv <base_commit> <candidate_tree> --
```

This provides a candidate tree ID that can also identify the reviewed snapshot. It leaves the worker's real index alone, though Git may write objects to the repository's object database. Account for that side effect.

Define these policies explicitly:

- Changed lines are additions plus deletions, including tests.
- `0` disables the line limit only.
- Count rename sources and destinations conservatively.
- Check every changed path, including deletions.
- Define repository-relative slash-normalized glob semantics and Windows case handling.
- Report binary and other unmeasurable changes explicitly. Block them unless the task has an applicable policy.
- Reject unexpected branch, HEAD or real-index changes.
- A failed or incomplete measurement prevents acceptance.
- Measure after errors and interruptions as well as successful turns.

Expose the guard on the **current** reply. Refuse `ready`, `done` and committing while it is tripped.

Claude can then request a reduction, split the assignment or stop.

### P1. Use structured final replies

Implement the small schema from answer 2. Preserve the existing outer mailbox format.

Example outbox record:

```json
{
  "id": "cdx-0003",
  "in_reply_to": "msg-0002",
  "type": "response",
  "state": "checkpoint",
  "checkpoint": "ready",
  "content": "Implementation and verification report",
  "guard": {
    "changed_lines": 143,
    "files": 4,
    "max_changed_lines": 200,
    "over_limit": false,
    "forbidden": [],
    "measurement_ok": true
  },
  "candidate_tree": "<git-tree-id>"
}
```

Validate the schema result and the permitted lifecycle transition separately. A well-formed premature `done` is still a protocol error.

Allow one read-only format-repair turn. Never let malformed output trigger a commit.

### P1. Refresh rules and decisions every turn

Keep immutable creation metadata in `pair.json` and evolving execution state in `state.json`.

The additional durable information I would retain is small:

- Original task, acceptance criteria and exclusions.
- Verified base commit, branch and worktree.
- Rules paths and hashes.
- Approved plan.
- Claude's material decisions.
- Current phase, outstanding question and last guard.
- Most recent ready snapshot and acceptance decision.

Do not rely on a Markdown transcript summary being preserved implicitly by Codex.

### P1. Commit once after acceptance

Have Claude accept a specific candidate tree ID. Recompute the candidate after Claude's verification and before committing. If it differs, invalidate acceptance.

The host then creates one commit using the approved message and normal project attribution, verifies that the commit contains the accepted tree, and reports its SHA.

A failed commit leaves the worktree intact and produces an actionable error. Never auto-revert, automatically weaken project hooks or silently claim completion.

### P2. Complete the integration and tests

Keep the proposed 12-turn, 900-second, six-update defaults. Expose remaining turns and the current deadline.

Extend the fake-Codex tests to cover:

- Question before plan, answer, plan, adjustment, go, question, answer, ready, fix, ready, accept, done.
- Premature ready/done and stale approvals.
- Missing or changed thread IDs.
- Interrupted turns at every persistence boundary.
- Guard failure on a timeout, new file, deletion, rename, binary file and forbidden path.
- Rules changes, missing rules and non-ASCII paths.
- A changed snapshot between ready and acceptance.
- Exactly one commit after acceptance, including retry behavior.
- Lease restoration and release.

Add one opt-in real-CLI smoke test using a disposable Git repository to verify schema output, same-thread recall and read-only-to-write resumption. Fake executable tests cannot answer those three questions.

## Disagreements

### I agree with turn-ending questions

A blocking ask inside a turn is worse for this architecture. It would introduce a second conversation protocol, consume the turn's wall-clock allowance and complicate recovery. The existing listener and mailbox are adequate once session handling is reliable.

### I agree with leaf workers, but the current feature flag is insufficient

This is the most consequential CLI-specific finding.

The installed `codex features list` reports:

```text
multi_agent       deprecated    true
multi_agent_v2    stable        false
```

I tested the two settings together using a temporary command-line configuration for feature inspection. The CLI reported:

```text
multi_agent       deprecated    false
multi_agent_v2    stable        true
```

The local Astra model catalog also contains:

```json
{
  "multi_agent_version": "v2",
  "multi_agent_reasoning_effort": "xhigh"
}
```

The two settings can vary independently. The existing `features.multi_agent=false` is inadequate evidence that all delegation is disabled.

For this installed version I would use:

```text
--disable multi_agent --disable multi_agent_v2
```

Reserve both configuration keys against generic overrides and keep the explicit leaf-worker instruction.

The CLI also labels `-c` as deprecated and recommends dedicated flags where available. Keep `-c model_reasoning_effort=high` for now because this `exec` help does not advertise a dedicated reasoning-effort flag.

I would **not** enable nested agents just because I am the builder. Claude owns coordination and independent review. Giving me subordinate agents complicates scope, verification, attribution and the mechanical guard without directly advancing any of your four goals.

### I disagree with committing at ready

Ready is the point at which Claude can discover that the change is wrong. Committing on every ready response makes that review process unnecessarily awkward.

Freeze the candidate, review it, accept it, then commit once.

### I disagree with treating a reminder as durable rule enforcement

A reminder naming three files is weaker than reinserting the actual mandatory requirements. The work required to implement reliable reinjection is small compared with the cost of a late project-rule violation.

### I disagree with requiring a failing test for every blocking review finding

A failing test is excellent evidence when available. A demonstrable API incompatibility, destructive migration, forbidden dependency, incorrect ownership assumption or binding project-rule violation can also justify blocking a change.

Require reproducible evidence proportionate to the finding. Do not make testability the sole criterion.

### I disagree with treating the sandbox as a complete network guarantee

The installed top-level help explicitly advertises `--search`, and the launcher supports it. Additional directories, profiles and overrides are also available.

The envelope should prohibit external operations directly. The launcher should enforce the intended restrictions independently.

## Envelopes

These are the exact templates I would want, using the structured output recommendation. Placeholders in angle brackets are populated by the listener.

### First turn

```text
CODEX LEAF WORKER
WORKER: <worker_name>
MODE: build
PHASE: planning
WORKING DIRECTORY: <managed_worktree>
BRANCH: <worktree_branch>
BASE COMMIT: <base_commit>
TURN: <turn_number> of <max_turns>
TURN TIMEOUT: <timeout_sec> seconds

You are the sole implementing author of one bounded change.
Claude is the orchestrator and independent reviewer.

Do not spawn, delegate to or coordinate other agents.
Do not broaden the task, permissions or writable scope.
Do not use network services, push, open pull requests, merge or deploy.
Do not stage files, commit, change branches or modify Git metadata.
The host owns Git integration.

Follow all applicable higher-priority instructions and AGENTS.md files.
The project rules below are binding within that instruction hierarchy.
Read them before substantive task work. If instructions conflict or a
required rule cannot be read, return blocked and identify the conflict.

PROJECT RULES
<rules_file_path_and_sha256>
<full_rules_text>
<repeat_for_each_rules_file>
END PROJECT RULES

TASK
<original_task>
END TASK

ACCEPTANCE CRITERIA
<observable_requirements>

OUT OF SCOPE
<explicit_exclusions_and_ownership_boundaries>

LIMITS
Maximum changed lines including tests: <max_changed_lines_or_disabled>
Forbidden repository-relative paths: <forbidden_globs_or_none>

The host measures additions plus deletions against the base commit after
every turn. Stay within the limit. Do not hide changes in ignored files,
generated artifacts or alternative locations. If the correct solution
requires exceeding a limit, return blocked and explain the smallest
necessary change to the assignment.

THIS TURN IS READ-ONLY.
Inspect the relevant code, tests, instructions and existing conventions.
Do not edit files or run commands that modify the checkout.
Do not implement anything until Claude explicitly approves your plan.

Return a plan containing:
- Your understanding of the required behavior and acceptance criteria.
- The files you expect to change and why.
- The focused test or reproduction that demonstrates the current problem.
- Your implementation approach.
- Estimated additions plus deletions, including tests.
- Verification commands and any prerequisites.
- Risks, assumptions and remaining decisions.

Ask a question before planning only when a material unresolved decision
prevents a useful plan. Choose routine reversible details yourself using
repository evidence. Batch related questions and recommend a default.

A question ends the turn. Wait for Claude's answer through the session.
Do not create a mailbox, poll for an answer or ask another agent.

If a high-confidence discovery changes Claude's immediate direction,
you may send a brief non-final update beginning CO_REVIEW_PROGRESS:.
Send at most <max_progress_updates> such updates, separated by at least
<progress_min_interval_sec> seconds. Progress is optional.

FINAL RESPONSE
Return exactly one JSON object matching the supplied output schema.
Use kind "plan", "question" or "blocked" for this turn.
Put the complete human-readable report in body.
Do not wrap the JSON in Markdown fences.
A question must include the decision, alternatives, consequences and
recommended default. A blocked report must identify the stop condition
and the smallest decision or action needed to resolve it.
```

### Later turns

```text
CODEX LEAF WORKER
WORKER: <worker_name>
MODE: build
PHASE: <current_phase>
ACTION FROM CLAUDE: <answer|adjust|go|fix|accept>
WORKING DIRECTORY: <managed_worktree>
BRANCH: <worktree_branch>
BASE COMMIT: <base_commit>
TURN: <turn_number> of <max_turns>
TURN TIMEOUT: <timeout_sec> seconds

Continue the same bounded change in this session.
Claude remains the sole orchestrator and independent reviewer.

Do not spawn or coordinate agents. Do not broaden permissions or scope.
Do not use network services, push, open pull requests, merge or deploy.
Do not stage files, commit, change branches or modify Git metadata.

Follow all applicable higher-priority instructions and AGENTS.md files.
Reapply the binding project rules below before continuing. If context
has been compacted, reconstruct the task from this envelope and inspect
the current checkout before acting. Report any material inconsistency.

PROJECT RULES
<rules_file_path_and_sha256>
<full_rules_text_or_mandatory_checklist_and_required_read_paths>
<repeat_for_each_rules_file>
END PROJECT RULES

ORIGINAL TASK
<original_task>

ACCEPTANCE CRITERIA
<observable_requirements>

OUT OF SCOPE
<explicit_exclusions_and_ownership_boundaries>

APPROVED PLAN
<approved_plan_or_none>

DECISIONS ALREADY MADE
<durable_decision_summary_or_none>

LIMITS
Maximum changed lines including tests: <max_changed_lines_or_disabled>
Forbidden repository-relative paths: <forbidden_globs_or_none>

LATEST HOST MEASUREMENT
<guard_result_and_any_required_remediation>

CLAUDE'S MESSAGE
<current_message>
END CLAUDE'S MESSAGE

ACTION CONTRACT

answer:
Apply the answer to the outstanding question. Resume the previous phase.
An answer does not approve a plan or authorize additional scope.

adjust:
Remain read-only. Revise the plan and return plan.

go:
Implement the approved plan in the managed worktree. Establish the
failing reproduction or baseline first where applicable. Make the
smallest correct change and run focused verification.

fix:
Address each review finding individually. Fix confirmed defects.
For a disputed finding, explain your reasoning with concrete evidence.
Reverify affected behavior and return a new ready report.

accept:
Remain read-only. Do not change the accepted snapshot. Return done with
the final handoff for the accepted work.

If the latest guard is tripped, do not return ready or done.
Perform only explicitly authorized remediation within the existing
limits. Otherwise return blocked. Never conceal or discard unrelated
changes to satisfy the guard.

Ask when repository evidence and existing instructions leave materially
different choices affecting observable behavior, scope, compatibility,
ownership, dependencies, data integrity or an irreversible action.
Choose ordinary reversible implementation details yourself.
Batch related questions and recommend a default.
Stop before taking an action that depends on an unanswered question.

Return blocked for a hard-limit violation, conflicting binding rules,
missing required access or a verification failure you cannot resolve
within the approved scope.

Do not start a verification command that is expected to exceed the
remaining turn budget without an agreed way to complete it. Report
unfinished verification accurately.

READY REPORT
- What changed and why.
- Changed files and their purpose.
- Acceptance criteria satisfied, with evidence.
- Baseline or failing reproduction where applicable.
- Exact verification commands, outcomes and concise result summaries.
- Failed, skipped, interrupted or unrun checks and remaining risks.
- Disposition of each review finding, if any.
- Proposed commit message.
- Proposed pull request title and body.

DONE REPORT
Provide the final handoff for the accepted snapshot.
Do not claim a commit, push, merge or deployment that you did not perform.

Optional non-final progress updates must begin CO_REVIEW_PROGRESS:.
Limit them to <max_progress_updates> per turn with at least
<progress_min_interval_sec> seconds between updates.

FINAL RESPONSE
Return exactly one JSON object matching the supplied output schema.
Use kind "plan", "question", "ready", "done" or "blocked" as permitted
by the current phase and Claude's action.
Put the complete human-readable report in body.
Do not wrap the JSON in Markdown fences.
End the turn immediately after the final response.
```

I would keep both templates deliberately repetitive about authority, scope, rules, decisions and current phase. Those are the instructions most expensive to lose during a long build.

## Experiments run

All checks were read-only.

| Experiment | Result |
|---|---|
| `codex --version` | `codex-cli 0.177.1` |
| Repository `Resolve-CodexBin` followed by `--version` | Native Windows x64 `codex.exe`, also `0.177.1` |
| `codex exec --help` | Confirmed stdin, JSONL, output schema, last-message file, sandbox, model, working directory and resume support |
| `codex exec resume --help` | Confirmed explicit session ID, stdin prompt, schema, JSONL and last-message support |
| `codex --help` | Confirmed top-level `-a never`, `--search`, `--add-dir` and `queue` |
| `codex queue --help` | Confirmed queueing and optional daemon resumption |
| `codex sandbox --help` | Confirmed Windows restricted-token sandbox tooling |
| Parser probes using `--help` | Existing parent-option order accepted. `--sandbox` and `-C` after `resume` rejected with exit code 2. `-a` after `exec` also rejected with exit code 2. |
| `codex features list` with invocation-local overrides | Confirmed independent legacy and v2 feature states. Disabling both reports both false. |
| `Get-CodexCapabilities` and local model catalog | Confirmed fresh Astra discovery, supported reasoning levels, Fast tier and v2 metadata |
| PowerShell parameter-binding probe | Repeated `-RulesFile` rejected. An array argument succeeded. |
| PowerShell glob probes | `a/*` matched `a/b/c`. `**/*.ps1` failed to match root-level `test.ps1`. Generic `-like` does not implement the expected recursive-glob semantics. |
| PowerShell serialization probe | Default `ConvertTo-Json` depth flattened nested test data. Explicit depth preserved it. |
| Git historical diff probes | Confirmed NUL-delimited numstat records and binary `- -` for `assets/social-card.png`. The design commit itself measured 217 additions. |
| `tests/co-review-tests.ps1 -Only SkillCommandContracts` | Passed |
| Final Git checks | Tracked diff clean. No new repository files reported. Git warned that the user-level global ignore file was inaccessible. |

**Unverified:** actual model inference, runtime schema compliance, same-thread recall after compaction, prompt-cache economics, sandbox changes across resume, and native Windows worktree commits. The full test suite creates and removes files, worktrees and listener processes, so I did not run it under your read-only instruction.

No files were edited.

**My overall recommendation is to proceed with build mode.** Keep the turn-ending dialogue and single-builder architecture. Make checkpoint transitions, session identity, guard results and acceptance host-enforced. Those changes address the four stated goals without requiring a new communication subsystem.