Reply from GPT-6.3-Astra (high) via Codex CLI 0.177.1, read-only, at base 1fe0d58, 2026-12-11 6:58 PM ET. Unedited.

## 1. Findings on this base

**Verdict: proceed with build mode, but revise Revision 2 before implementation.** The merge substantially reduces the recovery work, introduces a better transport for the builder, and creates several integration requirements that neither my earlier review nor Revision 2 anticipated.

I verified that HEAD is `1fe0d58`, and that its only differences from `53a5f57` are the two design documents. The scripts and tests reviewed below are exactly those of the merged lifecycle branch.

All file and line references below refer to the current checkout. Script filenames are relative to `scripts/`.

### Creation, isolation and invocation

| Earlier finding | Revision 2 | Status on this base |
|---|---|---|
| Build rejected at multiple validation boundaries | 7, 8, 11, 12 | **Still stands.** `new-worker.ps1:4–5`, `new-pair.ps1:17`, `common.ps1:381,468`, `codex-listener.ps1:77`. The lifecycle example still needs `-Name`. |
| Unknown mode receives the review envelope | 6 | **Still stands.** `common.ps1:538–573`. I reproduced a synthetic build envelope containing `You MUST NOT edit files.` |
| Build requires a managed worktree and writer lease | 8, 11 | **Still stands.** `new-pair.ps1:80–105` restricts writer handling to workhorse and imagegen. Automatic isolation still prefers the shared checkout. |
| Defaults are bound and forwarded before mode-specific selection | 10, 12 | **Still stands.** `new-worker.ps1:9–20,42–52`. The new idle timeout is another default to account for. Preserve explicit zero values where supported. |
| Profiles, additional directories, search, overrides and full access can defeat the build contract | 7 | **Still stands.** `new-pair.ps1:46–56`, `codex-listener.ps1:76–125`. Some options now automatically select legacy execution, which is an additional reason to reject them for build. |
| Missing working directory falls back to an unrelated checkout | 7 | **Partly fixed.** `common.ps1:851–854` rejects a missing directory during normal listener startup. `codex-listener.ps1:148–152` still falls back to the current directory. Neither verifies the recorded Git checkout identity. |
| Worktree created from moving HEAD, insufficient Git error checking | 8 | **Still stands.** `worktrees.ps1:7–24,47–55` is unchanged. |
| Captured source SHA discarded | 8 | **Still stands.** `worktrees.ps1:55` returns `source_head`. `new-pair.ps1:144–146` omits it. |
| Only one multi-agent feature is disabled | 7 | **Still stands, with a new transport-specific problem.** Detailed below. |
| Build role selection and capability discovery missing | 11, 12 | **Still stands.** `common.ps1:381,465–514`, `get-capabilities.ps1:38–43`. |
| Repository subdirectory becomes repository-root worktree | 6, 8 | **Still stands.** `new-pair.ps1:40–41,82–84`, `worktrees.ps1:9–13,37–55`. Preserve the intended relative task directory and resolve applicable rules accordingly. |

The new fan-out capacity reservations in `new-worker.ps1:53–72` are useful existing infrastructure. A builder should participate in that mechanism like any other worker. There is no reason to create a separate capacity system.

### Session identity

**Revision 2 decision 9 is partly fixed. The remaining identity defect is serious enough to block shipping.**

The two transport implementations now have different session semantics.

| Property | App-server | Legacy exec |
|---|---|---|
| Initial identity | `thread/start` returns `result.thread.id`. Empty IDs throw at `app-server.ps1:371–372`. | Extracted from JSONL at `codex-listener.ps1:445–454`. Empty IDs can still result in success. |
| Persisted identity | `state.codex_thread_id` | `state.codex_session_id` |
| Subsequent turn | Reuses the loaded thread or calls `thread/resume` | Executes `resume <session-id> -` |
| Resume mismatch | **Unchecked** | **Unchecked** |
| Event correlation | Thread and turn IDs checked on principal completion events | Broad event-shape fallbacks, with a potentially incomplete stdout stream |

The app-server transport introduced by `3b9166b` solves the need to scrape stdout for the initial thread identity. It also explicitly sets `ephemeral=false` when creating a thread.

However, `Open-CoReviewAppServerThread` accepts any nonempty returned ID. At `codex-listener.ps1:646–657`, the listener uses that returned ID for execution without comparing it to the requested ID.

I reproduced this with an in-memory stub. I requested `expected-thread`, returned `wrong-thread`, and the helper accepted `wrong-thread`.

There is a particularly bad consequence. When a saved thread already exists, the listener does not replace its saved identity with the mismatching returned ID. It can execute against the wrong thread while continuing to report the original identity.

Legacy execution retains both defects from my earlier review:

- `codex-listener.ps1:411–420` stops the stdout reader if it has not completed when the process exits.
- Lines 445–454 accept unrelated objects containing `thread_id` or `session_id`.
- Lines 674–679 capture an ID only when no ID is saved. They neither require an initial ID nor compare a resumed ID.

There is also a **new cross-transport identity problem**. `auto` can fall back to legacy after an app-server connection fails, including when reconnecting. The two transports consult different state fields. Nothing migrates or reconciles them. A subsequent invocation can therefore start a fresh conversation.

`list-pairs.ps1:64` hides this distinction by preferentially displaying `codex_thread_id`.

My earlier statement that the listener already had the right transport is obsolete. The design now needs an explicit transport choice and a single verified identity for each builder.

The turn-ending question recommendation still stands. Same-thread continuation is the appropriate guarantee. Full uncompacted context, cache reuse and persistent shell state remain unproven.

### Replay, crash windows and atomic state

This is where the merge makes the largest difference.

| Earlier finding | Status |
|---|---|
| Active marker removed before completion | **Fixed in the normal execution path** by `bb07112`. `codex-listener.ps1:485–490,698–719`. |
| Terminal reply published before state advancement | **Fixed in the normal execution path** by `bb07112`. State is saved at line 711, reply published at 712, marker removed at 718. |
| App-server execution can begin before an active marker exists | **Fixed** by `0a78821`. `app-server.ps1:425–433` establishes the marker before `turn/start`. |
| Interrupted later request can replay because only `last_processed` advances | **Substantially fixed** by `bb07112`. Recovery advances the byte offset when it locates the interrupted record, `codex-listener.ps1:523–536`. |
| Duplicate interruption reply when a terminal reply already exists | **Fixed for the ordinary stale-marker case.** Lines 515–540 check the correlated terminal outbox record. |
| State writes are atomic | **Still stands.** `Save-State` at lines 171–175 directly overwrites the file. |
| Nested state serialization is safe | **Still stands.** `ConvertTo-Json` has no explicit depth in `Save-State`. |
| Missing or inconsistent cursor can replay completed requests | **Partly fixed.** Byte offsets improve normal operation. General reconciliation remains absent. |
| Sender sequence and pending-request recovery | **Fixed substantially** by `69cc6ab`. `send.ps1:73–118` derives IDs from the journal, counts pending requests and appends before updating its sequence cache. |

**My earlier recommendation to move marker removal after publication and state saving has already been implemented. Do not implement it again.**

There are five remaining recovery issues.

**1. State saved, reply missing.** A crash after line 711 and before line 712 leaves an advanced cursor and an active marker. Recovery normally emits an interruption error instead of replaying the request. This is acceptable for ordinary workhorse execution.

For build, the state could already say `awaiting_review` or `done` while Claude receives an interruption error. Persist the intended terminal record with the state transition so recovery can publish it exactly once.

**2. Final-turn retirement can prevent recovery.** `ensure-pair.ps1:14–19` refuses to restart a worker whose completed count reached the maximum. That includes a worker that saved its final state and crashed before publishing its final reply.

Allow recovery of an outstanding completion even at the turn limit. Do not authorize another inference.

**3. Cursor reconciliation is conditional.** `Read-NewIncoming` at lines 196–209 trusts a nonzero offset. If `Read-CoReviewJsonlTail` resets an invalid offset to zero internally, the caller still sees its original nonzero offset and skips the `last_processed` fallback.

An unknown `last_processed` at offset zero also returns all records. I reproduced both behaviors in memory.

The sender's journal reconciliation in `common.ps1:98–123` does not protect the listener's dispatch loop.

**4. Recovery can discard its evidence.** `codex-listener.ps1:543–546` logs recovery failures and ordinarily removes the active marker in `finally`. Only the specially recognized unconfirmed shared-turn case preserves it. A malformed marker or unsuccessful recovery save must also fail closed for writable work.

**5. Active-marker updates themselves are non-atomic.** `app-server.ps1:432,448,454,458,474` overwrites the marker as its phase and turn ID change. A crash during an overwrite can destroy the evidence recovery needs.

Use a shared atomic UTF-8 JSON writer for state and recovery records, with sufficient depth and terminating errors. Retain the existing save → publish → clear ordering.

### Cancellation, timeouts and turn accounting

Revision 2 decision 10 remains necessary.

| Setting | Current behavior |
|---|---|
| `new-worker` turn timeout | 300 seconds |
| `new-worker` idle timeout | 900 seconds |
| `new-worker` turn budget | Two |
| `new-worker` progress ceiling | Two |
| Low-level `new-pair` turn timeout | 1,800 seconds |
| `ask-worker` wait | 600 seconds |
| `recv-worker` wait | 600 seconds |
| Per-request `-TurnTimeoutSec` | Supported independently |

References are `new-worker.ps1:16–20`, `new-pair.ps1:9–13`, `ask-worker.ps1:6–10`, `recv-worker.ps1:4–6` and `codex-listener.ps1:619`.

The new **900-second idle timeout is not a 900-second turn timeout**.

`ask.ps1:63–78` still requests cancellation when its own wait expires unless `-LeaveRunning` is supplied. `recv.ps1:55–59` times out without cancelling the work.

Consequently, a 900-second builder with the unchanged wrappers still risks cancellation five minutes early.

The changes in `4ef3d1b` and `44bd704` improve cancellation reporting and handling of shared turns without a turn ID. They do not align caller waits with execution timeouts.

There are additional considerations.

- `app-server.ps1:366–369` permits up to 60 seconds for thread creation or resumption, before the execution deadline at line 435 begins. Client initialization can add more time.
- `codex-listener.ps1:592` records activity at the beginning of a turn. A long-running turn can consume the whole idle allowance and cause retirement immediately after its reply.
- `send.ps1:73–91` now reserves pending turn capacity correctly. Preserve that behavior.
- `codex-listener.ps1:603–614,703–704` still increments `completed_turns` for requests rejected or cancelled inside the listener, as well as failed executions. Recovery also increments it at lines 531–532.

The earlier turn-accounting finding **still stands**. Build needs its own successful-turn accounting policy without changing existing modes.

There is also a cancellation gap relevant to the guard. On a WebSocket receive timeout, `app-server.ps1:214–218` closes the client. The known-ID interrupt branch at lines 459–462 requires a live client. It may therefore never issue the interrupt. Closing a WebSocket does not establish that the server-side work has stopped.

`44bd704` handles the specific ID-less shared timeout and recovery cases. It does not establish termination for every disconnect, malformed response, timeout or known-ID interruption.

A guard measurement taken while the writer may still be running cannot be trusted.

### Writer leases and worker lifecycle

Revision 2 decision 11 is **partly fixed as infrastructure and entirely outstanding for build**.

The merge adds automatic retirement, owner filtering, coordinated shutdown and better restart behavior. In particular, `69cc6ab` serializes the idle retirement recheck with send at `codex-listener.ps1:567–587`.

The writer-mode checks still explicitly enumerate two modes.

| File | Current restriction |
|---|---|
| `new-pair.ps1:80` | Acquires leases only for workhorse/imagegen |
| `ensure-pair.ps1:23` | Reacquires only those leases |
| `end-pair.ps1:57` | Releases only those leases |
| `purge-pair.ps1:12` | Releases only those leases |
| `list-pairs.ps1:48` | Reports only those leases |
| `codex-listener.ps1:47–49` | Releases only those leases during listener cleanup |

The last entry was missing from Revision 2's file list.

Centralize the writer-mode predicate and reuse it at all six sites.

There is a further issue. The listener currently releases its lease during cleanup even when preserving an unconfirmed shared turn. `common.ps1:928–938` also considers a dead listener's lease reclaimable after a short grace period. Outstanding writable execution must prevent both release and reclamation until termination is established.

`end-owner.ps1` already delegates to `end-pair.ps1`. It does not need a new build-specific implementation.

### Multi-agent flags

**My earlier finding stands. Revision 2 decision 7 needs transport-specific implementation.**

The installed CLI reports:

```text
multi_agent       deprecated    true
multi_agent_v2    stable        false
```

With the legacy feature disabled and v2 explicitly enabled, it reports:

```text
multi_agent       deprecated    false
multi_agent_v2    stable        true
```

Disabling both produces two false values.

Current enforcement is incomplete:

- `common.ps1:518` reserves only `features.multi_agent`.
- `codex-listener.ps1:294` passes only `-c features.multi_agent=false`.
- `app-server.ps1:117,175` launches the broker and stdio server without either disabling flag.
- `app-server.ps1:358–359` supplies leaf-worker instructions and `multiAgentMode="explicitRequestOnly"`. Explicit-request-only is weaker than disabling delegation.

An existing broker can also be reused at `app-server.ps1:104–108`. Changing only its launch arguments would leave previously started brokers operating under their old configuration.

Apply both disabling flags to server startup and legacy execution, reserve both feature keys and account for existing broker configuration when deciding whether to reuse it.

The current tests at `tests/co-review-tests.ps1:384,415,433` explicitly require the literal `features.multi_agent=false` argument. Replacing it outright breaks those tests. Keep the existing argument alongside the dedicated flags for compatibility, or update the assertions to verify equivalent effective enforcement while retaining their original coverage. I prefer the former for this change.

`53a5f57` correctly preserves Claude's native Opus and Sonnet fan-out. Disabling Codex delegation must leave that behavior intact.

### Dialogue, envelopes and results

| Earlier finding | Revision 2 | Status |
|---|---|---|
| Voluntary planning checkpoint under a writable sandbox | 2 | **Still stands.** App-server sets sandbox when opening a thread at `app-server.ps1:354–369`. Subsequent `turn/start` calls contain no sandbox override. Legacy uses the same stored sandbox at `codex-listener.ps1:660`. |
| No enforced lifecycle or stale-action protection | 1 | **Still stands.** `send.ps1:102–112` accepts arbitrary message types. The listener does not validate phase transitions. Busy and budget enforcement is already present. |
| Stopping a worker cannot produce a subsequent builder `done` | 1, 5 | **Still stands.** `end-worker.ps1` delegates to shutdown. An explicit acceptance action is required. |
| Structured final output missing | 3 | **Still stands.** Neither transport requests a schema. |
| Legacy final-message fallback is unreliable | 3, 9 | **Still stands.** `codex-listener.ps1:462–473` still concatenates broad event shapes and omits the completed agent-message shape handled by the progress reader. |
| Progress and final output need separation | 3, 10 | **Partly fixed.** Both transports filter progress. App-server's final fallback at `app-server.ps1:512–515` can still select an arbitrary agent message. Validate the actual final structured object. |
| Ordinary ask drops structured fields | 10 | **Still stands.** `ask.ps1:86–96` throws errors by default and otherwise ordinarily emits only `content`. |
| Bare receive can return historical replies | 10 | **Still stands.** `recv.ps1:24–50` initially reads from offset zero. Unknown `-Since` still returns everything. Correlated `-InReplyTo` and `-UntilFinal` already work. |
| Status cannot distinguish awaiting approval from idle | 11 | **Still stands.** `list-pairs.ps1:36,59–69`, `list-workers.ps1:10–22`. Owner, transport and activity information have improved, but neither projects build state. |
| Full task, criteria, exclusions, decisions and rules are absent from resumed envelopes | 6 | **Still stands.** `new-pair.ps1:114–149`, `common.ps1:526–600`, `codex-listener.ps1:630`. |

The existing transport convention of `type=response|error`, with `progress` as a separate nonterminal message, remains correct. Preserve it.

My earlier recommendations on question thresholds, baselines, verification evidence, disputed findings and instruction hierarchy also stand. The new lifecycle work does not implement them.

### Guard, commits and rules

All of the following implementation findings **still stand**.

| Finding | Revision 2 | Current evidence |
|---|---|---|
| Measurement must avoid modifying the real index | 4 | No candidate measurement exists. `worktrees.ps1:73–76` only examines status. |
| Guard must block the current reply | 4 | `codex-listener.ps1:698–718` publishes without measurement. |
| Git failure must block acceptance | 4, 8 | `worktrees.ps1:14–23,73–76` still treats several command outputs without checking exit status. |
| Binary, rename, deletion, new-file, Unicode, mode and submodule cases require explicit policies | 4 | No implementation exists. |
| Host commit must be tied to one accepted snapshot | 5 | No build commit mechanism exists. |
| Rules must accept an array and have defined resolution, hashing and refresh semantics | 6 | Neither creation script exposes the parameters. |
| BOM-less UTF-8 metadata can be misread on Windows PowerShell 5.1 | 6, 9 | `common.ps1:609`, `codex-listener.ps1:162`, and multiple other JSON readers omit explicit encoding. |
| Progress is a ceiling, not a heartbeat | 10 | `codex-listener.ps1:349–360`, `app-server.ps1:493–503`. |

Revision 2 supplies useful new experimental evidence about Windows linked-worktree commits, recall and network restrictions. I accept those as reported measurements. I did not repeat them under the read-only instruction.

The guard's limitation remains important. It measures the surviving Git candidate against the base. It cannot establish that ignored files or temporary forbidden-path edits never existed.

### Model selection, documentation and tests

- **Decision 12 — still stands.** The current cache is fresh. Astra is visible, and both `high` and `xhigh` passed the existing validator. Its advertised default is `medium`, so the build role must explicitly select `high`. The general role fallback in `common.ps1:481–491` is inappropriate for build. A missing or unparseable cache timestamp also needs explicit treatment when freshness is mandatory.
- **Decision 13 — still stands.** `SKILL.md:277–279` addresses disagreement without defining build's proportionate evidence rule. The one-follow-up, two-turn and generic reuse policies at lines 40, 126, 160 and 252 need build-specific exceptions.
- **Decision 14 — partly fixed.** The fake now supports app-server at `tests/co-review-tests.ps1:57–90`. It still emits fixed thread IDs and responses, and deliberately rejects `--listen`. The existing transport integration test exercises stdio fallback, not a working shared WebSocket broker.
- The new interruption tests at lines 1161–1234 cover a later interrupted request and preservation of an unconfirmed shared turn. They do not exercise every persistence boundary.
- Both state roots still use `USERPROFILE` directly. `tests/co-review-tests.ps1:1297` also hardcodes the legacy pair root. Changing the two production helpers alone would leave that test outside the isolated test environment.

## 2. Transports

`SKILL.md:96` accurately describes the normal fallback preference, with a qualification.

`Start-CoReviewAppServerClient` tries shared and then direct connections at `app-server.ps1:286–317`. The listener selects legacy when an app-server capability check or client startup fails under `auto`, `codex-listener.ps1:96–125,631–644`.

A failed `turn/start` or failed running turn does not generally trigger automatic re-execution on legacy. Preserve that distinction.

The shared broker is a locally launched WebSocket server at `app-server.ps1:112–119`. It is not the CLI's separately managed `app-server daemon` service.

The installed CLI help identifies launch options and schema-generation commands. It does not enumerate protocol request fields. I checked the [official Codex app-server protocol documentation](https://developers.openai.com/codex/app-server/) for those fields. The distinction between documented capability and behavior verified against the installed executable matters here.

| Capability | Shared broker | Stdio app-server | Legacy exec |
|---|---|---|---|
| **a. Different sandbox per turn of one thread** | Supported by documented `turn/start.sandboxPolicy`. Currently unwired. | Same protocol and same missing implementation. | `exec --sandbox … resume <id> -` parses successfully. Actual policy switching across resume needs a real test. |
| **b. JSON schema for final reply** | Documented `turn/start.outputSchema`. Currently unwired. | Same. | Both `exec --help` and `exec resume --help` advertise `--output-schema <FILE>`. Currently unwired. |
| **c. Resume by ID** | Implemented through `thread/resume`, `app-server.ps1:368–372`. Missing mismatch validation. | Same. | Implemented at `codex-listener.ps1:300–303`. Missing reliable capture and mismatch validation. |
| **d. Host guard before publishing** | Possible after confirmed completion and before terminal publication. | Same. | Same, after confirmed process-tree termination. |
| **e. Send input into an active turn** | Documented `turn/steer` can append input using the active thread and expected turn ID. No current co-review implementation. | Same protocol. Requires a listener capable of handling additional input during its running-turn loop. | No supported mechanism established by the installed execution help. Current implementation closes stdin at `codex-listener.ps1:398`. |

### a. Sandbox switching

The important correction to my earlier review is that app-server has a per-turn mechanism.

The current implementation sends:

```powershell
sandbox = $Sandbox
```

when opening or resuming the thread. `Invoke-CoReviewAppServerTurn` at lines 412–420 does not send a sandbox policy.

The documented per-turn representation is an object, for example:

```json
{"sandboxPolicy":{"type":"readOnly"}}
```

or:

```json
{
  "sandboxPolicy": {
    "type": "workspaceWrite",
    "writableRoots": ["<managed-worktree>"],
    "networkAccess": false
  }
}
```

The [protocol documentation](https://developers.openai.com/codex/app-server/) says configuration overrides can become subsequent defaults. Therefore explicitly send the intended sandbox on **every** builder turn, including questions, adjustments, repairs and finalization.

For legacy, the installed parser accepted the sandbox before `resume`. Putting it after `resume` failed with exit code 2. The parser result does not establish runtime enforcement.

### b. Structured output

Both app-server connection modes use the same `turn/start` method. Supply the schema object directly in `outputSchema` on each turn. The [documented schema override](https://developers.openai.com/codex/app-server/) applies only to the current turn.

Legacy execution can use a schema file and the existing `-o` last-message file.

My earlier prescription to use `--output-schema` everywhere was too CLI-specific. It is the appropriate legacy implementation. It is not how the app-server client should request structured output.

Neither mechanism replaces host-side validation of the response or lifecycle.

### c. Thread identity

App-server has a material advantage. The host receives a thread ID before submitting model work.

For build, persist the verified thread ID before the first `turn/start`. Reuse the loaded thread while connected. After a reconnect, require `thread/resume` to return the recorded identity before sending any new turn.

Legacy receives its identity as part of the execution event stream. Consequently, enforcing identity before the first writable inference requires additional care.

### d. Guard placement

This is transport-independent host logic.

All successful paths converge at `codex-listener.ps1:663–680`, and most failures converge through lines 681–690 before the completion block at 698–718.

Run measurement before applying the build transition and saving its terminal record. Apply the same measurement on confirmed failure, timeout and interrupted-turn recovery.

If termination is unconfirmed, preserve the marker and lease and refuse another writable turn. A provisional measurement can be diagnostic, but cannot authorize acceptance.

Progress may continue to stream separately. It must never carry an authoritative checkpoint.

### e. In-turn answers

My earlier conclusion needs qualification.

The app-server protocol explicitly supports [steering an active turn](https://developers.openai.com/codex/app-server/) using `turn/steer`, `threadId`, `expectedTurnId` and additional input.

That is a real capability. It does not provide a durable, guaranteed question-and-wait protocol by itself. The active turn can complete before the answer arrives. Steering also cannot change the current sandbox or output schema.

The existing client rejects unsupported server requests at `app-server.ps1:240–247,477–479`, and its running-turn loop does not process a second mailbox action.

**My judgment remains to use turn-ending questions.** The next `answer` is a new turn on the same thread. It consumes no active-turn timeout while Claude decides, fits the existing durable journal and gives the host a clear checkpoint at which to enforce rules.

### Recommended transport

**Pin the first implementation of build to the dedicated stdio app-server.**

This is an engineering recommendation, conditional on the real-CLI smoke test.

| Consideration | Judgment |
|---|---|
| Thread identity before inference | App-server is preferable. |
| Per-turn sandbox and schema | App-server has explicit protocol fields for both. |
| Cancellation isolation | Dedicated stdio is preferable because the worker owns its server process. |
| Shared-broker performance | Valuable for high fan-out. Less important for one long-lived builder. |
| Implementation size | One supported build transport is substantially smaller than three. |
| Existing modes | Keep their current `auto` behavior. |

There is no need for a fourth transport implementation.

Use the existing `-ConnectionMode direct` at `app-server.ps1:290–305`. Persist the effective choice in build metadata and enforce it on restart.

**`-Transport app-server` alone does not pin stdio.** The listener currently passes `-ConnectionMode auto` at line 634 even when app-server is explicitly requested.

If direct app-server cannot provide the required behavior on the installed version, fail build creation or dispatch with a specific error. Do not silently fall back to a different session implementation.

Legacy is a reasonable alternative if the real app-server experiment fails and legacy passes the equivalent experiment. Supporting both from day one would enlarge the implementation and recovery surface without advancing the four goals.

## 3. Changes

### Corrections to Revision 2

| Decision | Recommended change |
|---|---|
| **1. Lifecycle** | Keep the phases. Require correlation to the outstanding question or latest applicable checkpoint. Define the blocked/remediation transitions explicitly. Validate actions under the existing send mutex and again immediately before dispatch. |
| **2. Sandbox** | Use `turn/start.sandboxPolicy` on every build turn. Require the real smoke test to demonstrate read-only → write → read-only. A post-turn tree check alone cannot enforce the requirement that planning happens before edits. Fail closed if the sandbox transition cannot be established. |
| **3. Structured reply** | Use `turn/start.outputSchema` for the selected transport. Keep the exact schema and host validation. A format repair must be read-only, limited to one attempt, use the same thread and preserve the original phase and candidate. |
| **4. Guard** | Keep the temporary-index design. Distinguish allowed binaries from failed or incomplete measurement. `-AllowBinary` must never excuse a Git error, malformed record or unknown path. Measure only after confirmed termination. |
| **5. Commit** | Move the actual host commit until after successful read-only finalization and its guard. Persist acceptance and commit intent. Recover an existing matching commit idempotently. |
| **6. Context** | Keep full reinjection. Define task-relative versus repository-relative paths. Record immutable original rule hashes in metadata and approved refreshed hashes in evolving state. A refresh invalidates any approval that depended on the previous rules. |
| **7. Leaf worker** | Enforce both flags on legacy and app-server startup, account for existing brokers, and reserve both configuration keys. Restrict build at creation, startup and dispatch. |
| **8. Pinned base** | Keep. Add verification of repository identity, managed checkout, branch and task-relative directory. Recheck before each writable turn. |
| **9. Identity and recovery** | Remove the already implemented save/publish/clear reorder from the work list. Add mismatch rejection, atomic records, recovery of unpublished results, cursor reconciliation, recovery at the turn limit and protection against transport switching. |
| **10. Turns and waits** | Keep 12/900/6. Derive waits from the effective request timeout, including overrides. Account for startup time separately. Reset idle activity at completion. Define accounting for questions, repairs and finalization. |
| **11. Status and leases** | Include listener cleanup and stale-lease reclamation. Show effective transport and sandbox, pending reply, remaining turns, deadline, guard, candidate and any unconfirmed execution. |
| **12. Role** | Keep Astra/high and explicit xhigh, with no tier override. Require a demonstrably fresh visible model and supported reasoning at both creation entry points. |
| **13. Evidence** | Keep. Scope the existing short-workhorse policies to their existing workflow. Preserve independent review and Claude's native fan-out. |
| **14. Tests** | Keep hermetic roots and real-CLI smoke. Extend the existing fake instead of replacing it. Run the real transport experiment early enough to influence implementation. |

Three changes deserve emphasis.

**Acceptance must be recoverable.** Revision 2 currently commits before the model's finalization turn. That conflicts with its rule that malformed output or a tripped guard must never trigger a commit.

I would use this order:

1. Claude accepts a specific ready reply and candidate tree, with a nonempty commit message.
2. The host remeasures and validates the candidate and records the acceptance.
3. The builder produces its read-only final handoff.
4. The host verifies the final schema, phase, unchanged tree, rules and guard.
5. The host records commit intent, creates one commit, verifies its parent and tree, and records its SHA.
6. The host publishes `done` with the SHA.

A crash after the commit but before saving the SHA must cause recovery to inspect the branch and recognize the verified commit. It must never blindly repeat the commit. Preserve normal repository attribution and hooks.

**A phase alone is insufficient to authorize an action.** For example, `implementing` with an outstanding question permits only the corresponding answer. It must not permit a second `go` simply because Revision 2's table lists it in that phase.

**The example acceptance command cannot currently bind.** `send-worker.ps1:4–6` and `send.ps1:6–8` require either `-Message` or `-MessageFile`, and neither accepts candidate or commit parameters. Add the acceptance parameters to the public wrappers and either require an explicit message in the example or define an acceptance parameter set.

### Corrected slice A — Persistent builder and enforced dialogue

**Goal:** A builder can plan, ask, receive an answer and implement on one verified thread. It can reach ready, with acceptance withheld until slice B.

**Files**

- `scripts/common.ps1`
- `scripts/worktrees.ps1`
- `scripts/new-worker.ps1`
- `scripts/new-pair.ps1`
- `scripts/app-server.ps1`
- `scripts/codex-listener.ps1`
- `scripts/send.ps1`, `scripts/send-worker.ps1`
- `scripts/ask.ps1`, `scripts/ask-worker.ps1`
- `scripts/ensure-pair.ps1`, `scripts/end-pair.ps1`, `scripts/purge-pair.ps1`
- `tests/co-review-tests.ps1`

A small `scripts/build.ps1` helper is justified if it keeps the transition, envelope and schema functions out of the already 1,027-line `common.ps1`.

**Implementation**

- Introduce hermetic state-root overrides first, including the legacy test's direct path construction.
- Add build validation, explicit defaults, strict Astra selection, forced worktree isolation, verified base SHA and writer-lease integration.
- Preserve existing role defaults, owner IDs, concurrency reservations and automatic isolation for existing modes.
- Pin build to direct app-server. Reject incompatible options and transport changes.
- Enforce the leaf configuration across launch paths.
- Validate and persist app-server identity before dispatch. Reject mismatched resume results before `turn/start`.
- Add atomic UTF-8 state serialization with explicit depth now. Nested lifecycle state cannot safely wait until slice C.
- Implement the structured schema, phase-specific sandbox, full task and rules envelopes, question suspension and correlated actions.
- Pass lifecycle parameters through the ask/send wrappers. Refuse build queueing.
- Return the full structured build record.
- Keep final acceptance unavailable until the guard exists.

For the real-CLI smoke test, implement the minimal direct-server experiment here. Its success determines whether this transport choice is viable.

**Tests added**

- Hermetic pair/worktree roots, including schema-v1 compatibility.
- Strict model selection and missing, stale, hidden or invalid cache cases.
- Build defaults, explicit zero values, dirty base, pinned SHA and subdirectory scope.
- Rejected creation options and tampered listener metadata.
- Both multi-agent flags, override rejection and broker reuse policy.
- Captured app-server requests checking sandbox and schema on every turn.
- Initial missing ID, resume mismatch, reconnect and prohibited fallback.
- Question → answer → plan → adjust → plan → go → question → answer → ready.
- Premature ready/done, stale approval, unsolicited answer, duplicate task and queue rejection.
- Missing, changed, oversized and Unicode rules files.
- Read-only repair and invalid-protocol outcomes.
- Opt-in real direct-server schema, recall and sandbox-transition experiment.

Do not expose build as a finished public mode until B and C are complete.

### Corrected slice B — Candidate guard and acceptance

**Goal:** The current reply is mechanically gated, and only the reviewed snapshot can be committed.

**Files**

- `scripts/worktrees.ps1`
- `scripts/build.ps1` if introduced
- `scripts/codex-listener.ps1`
- `scripts/send.ps1`, `scripts/send-worker.ps1`
- `scripts/ask.ps1`, `scripts/ask-worker.ps1`
- `tests/co-review-tests.ps1`

**Implementation**

- Implement checked Git invocation with a process-scoped temporary index.
- Build the complete candidate from the immutable base using the Revision 2 Git sequence.
- Parse NUL-delimited numstat without losing filenames through PowerShell string or line conversion.
- Count additions and deletions, including tests. Keep zero as disabling only the size limit.
- Check all changed paths, including deleted and renamed paths. Specify slash, case, root matching and recursive-glob behavior.
- Block binary changes unless explicitly permitted. Define mode-only and submodule handling. Fail closed on measurement errors.
- Compare candidate trees before and after planning, repair and finalization.
- Detect unauthorized changes to the real index, HEAD and branch.
- Attach guard and candidate data to the current response or error before publication.
- Support explicit remediation after a tripped guard without silently expanding limits.
- Implement correlated ready → fix → ready → accept → finalization → done.
- Perform the single verified, recoverable host commit after finalization.

The guard should operate from the worktree's repository root even when the builder's task directory is a subdirectory.

**Tests added**

- Exact size limit, one line over, zero limit and tests included.
- New file, deletion, rename, binary, Unicode, mode-only and submodule cases.
- Root-level and recursive forbidden globs, Windows case handling and deleted forbidden paths.
- Failed Git command, incomplete output and unavailable base.
- Real index unchanged by measurement.
- Planning and finalization mutations rejected.
- Guard failure overrides an otherwise valid ready/done on the same reply.
- Guard measurement after confirmed error, timeout and cancellation.
- Candidate changed between ready, acceptance and finalization.
- Multiple fix cycles without intermediate commits.
- Exactly one accepted commit, missing message, hook failure, unexpected HEAD and recovery after commit creation.

### Corrected slice C — Remaining recovery, waits and observability

**Goal:** Close the residual failure cases without rebuilding the lifecycle machinery already present.

**Files**

- `scripts/common.ps1`
- `scripts/codex-listener.ps1`
- `scripts/app-server.ps1`
- `scripts/cancel-worker.ps1`
- `scripts/ensure-pair.ps1`, `scripts/end-pair.ps1`, `scripts/purge-pair.ps1`
- `scripts/send.ps1`
- `scripts/ask.ps1`, `scripts/ask-worker.ps1`
- `scripts/recv.ps1`, `scripts/recv-worker.ps1`
- `scripts/list-pairs.ps1`, `scripts/list-workers.ps1`
- `scripts/get-capabilities.ps1`
- `tests/co-review-tests.ps1`

**Implementation**

- Preserve the existing marker → execution → state save → terminal publication → marker removal sequence.
- Atomically update recovery markers and persist pending terminal records alongside state.
- Reconcile the inbox cursor, active record and terminal outbox before dispatching recovered writable work.
- Recover unpublished results even when the turn budget is exhausted.
- Preserve evidence and prevent dispatch when recovery or termination cannot be established.
- Finish the legacy stdout drain and identity validation. Keep the established schema-v1 compatibility contract.
- Resolve cancellation and timeout paths before considering a worktree stable. Preserve the lease while execution remains uncertain.
- Count successful builder turns separately from rejected, cancelled and failed requests. Successful questions count. A successful format repair consumes its own inference budget. Reserve capacity for required finalization.
- Derive build waits from the effective turn timeout plus at least 60 seconds, allowing for connection setup. Preserve explicit caller waits.
- For asynchronous receive, obtain the override from the correlated request or active record.
- Preserve the distinction between ask cancellation and receive timeout.
- Reset the idle clock after completion and allow a retired builder to resume its recorded phase and thread.
- Expose build status through both listing layers and capability discovery.

There is an important compatibility trap in `tests/co-review-tests.ps1:1308–1321`. The legacy fixture stores `legacy-thread`, while the fake executable always emits `fake-thread` at line 115. Strict mismatch validation will break that test.

Correct the fake to echo the supplied resume identity by default and provide a separate deliberate mismatch scenario. Preserve the existing assertion that the historical identity survives recovery.

**Tests added**

- Crash before execution, during execution, after inference, after state save, after terminal publication and before marker cleanup.
- Last-budget-turn crash before publication.
- Missing, truncated and inconsistent state, bad marker, unknown cursor and invalid byte offset.
- Existing terminal outbox record with stale cursor and no active marker.
- No duplicate writable execution, terminal reply or accepted commit.
- Late stdout thread event and resumed mismatch on legacy.
- Direct-server timeout with descendants, uncertain shared cancellation and lease retention.
- Wait defaults for 900-second and overridden turns, explicit short waits, `-LeaveRunning` and non-cancelling receive timeout.
- Cancelled, rejected, failed and successfully completed turn accounting.
- Long turn followed by idle retirement, restart while awaiting approval and lease restoration.
- Both human and JSON status projections.

Keep the existing named events, journal tailing, pending-budget reservations, owner filtering, idle-boundary locking and PR gate unchanged.

### Corrected slice D — Integration, documentation and release verification

**Goal:** Document the actual supported workflow and establish that all existing behavior survives.

**Files**

- `SKILL.md`
- `README.md`
- `tests/co-review-tests.ps1`
- Additional test fixtures only if needed

**Implementation**

- Document explicit build selection, the pinned transport and its requirements.
- Provide a complete PowerShell example with `-Name`, owner ID, rules array, correlation and acceptance.
- Document the question threshold, review evidence standard, independent reviewer role, baseline failures, verification reporting and guard limitations.
- Distinguish builder lifecycle and turn limits from ordinary Luna/Sol workflows.
- Preserve native Claude fan-out, imagegen routing, existing worker counts and the foreground PR gate.
- Document recovery and how to interpret blocked, interrupted and unconfirmed execution.
- Complete the opt-in real-CLI experiment with reconnect, schema validation, actual sandbox transitions and a disposable accepted snapshot.

**Tests added and release requirements**

- End-to-end scripted dialogue including adjustment, questions, fixes, acceptance and final handoff.
- Rules reinjection verified across reconnect and every phase.
- End-to-end rejection of a violating reply without a commit.
- Documentation contract assertions for build while retaining existing assertions.
- Existing review, workhorse, imagegen, owner cleanup, concurrency, legacy compatibility, transport, interruption and PR-gate contracts.
- All 18 existing test groups passing, followed by the opt-in real-CLI smoke test.

I would make no changes to `wait-pr-review.ps1`. Build acceptance is a local snapshot decision. The existing PR gate independently checks current-head Codex review, checks, unresolved threads and final head stability.

## 4. Experiments run

All deliberate experiments were read-only.

| Experiment | Result |
|---|---|
| `git rev-parse HEAD` | `1fe0d581a863ba2e1e0cc00cb911abdaab820fd9` |
| `git log 778f84c..53a5f57` | Ten commits, from `3b9166b` through `53a5f57`. |
| `git diff 778f84c 53a5f57 -- <file>` and diff statistics | 19 changed files, 1,878 insertions, 236 deletions. Reviewed the changes against current source. |
| `git diff 53a5f57 HEAD` | Only the two build-mode design documents differ. |
| `git blame` on completion, cancellation, marker creation and budget handling | Confirmed the relevant changes in `bb07112`, `0a78821`, `44bd704`, `69cc6ab` and `b1592cb`. |
| `codex --version` and repository `Resolve-CodexBin` | Both reported `codex-cli 0.177.1`. |
| `codex --help` | Confirmed approval, sandbox, profile, search, feature flags, app-server and queue commands. |
| `codex exec --help` | Confirmed sandbox, JSONL, schema, last-message file, stdin, resume and ephemeral options. |
| `codex exec resume --help` | Confirmed explicit session ID, stdin, schema, JSONL and last-message file. No dedicated sandbox option on the resume subcommand. |
| `codex app-server --help` | Confirmed stdio, WebSocket and other listen endpoints, feature flags and protocol generators. |
| `codex app-server daemon`, `proxy`, `generate-ts`, `generate-json-schema` and their help commands | Inspected all advertised subcommands, including the eight daemon operations. Both protocol generators require an output directory, so I did not run generation. |
| Native CLI parser probes with `--help` | Sandbox before resume accepted, exit 0. Sandbox after resume rejected, exit 2. Both app-server launch forms accepted both disabling flags. |
| `codex queue --help` | Confirmed queueing and optional daemon resumption. No synchronous active-turn delivery guarantee. |
| `codex features list` with invocation-local overrides | Independently selectable legacy and v2 flags. Both disabling flags produced false/false. |
| `Get-CodexCapabilities` and selection validation | Fresh cache, visible `gpt-6.3-astra`, default medium, high and xhigh accepted. |
| In-memory envelope probe | Synthetic build received the review prohibition on editing. |
| In-memory override probe | `features.multi_agent_v2=true` passed the current generic override validator. |
| In-memory app-server resume stub | Requested `expected-thread`, received and accepted `wrong-thread`. |
| In-memory listener cursor probe | Unknown cursor returned both sample requests. Known cursor returned only the second. Simulated invalid-offset reset returned both. |
| Windows PowerShell 5.1 serialization probe | Default JSON depth flattened nested guard data. Explicit depth preserved it. |
| `tests/co-review-tests.ps1 -Only SkillCommandContracts` | Passed. |
| `tests/co-review-tests.ps1 -Only PathSafety` | Passed. |
| Final Git inspection | No tracked changes. Git reported an untracked PowerShell `Microsoft/Windows/PowerShell/ModuleAnalysisCache` and warned about an inaccessible global ignore file. I left the cache untouched. |

I did not run real inference, launch a server, generate protocol files, create worktrees, perform commits or execute the full test suite. Those operations would violate the read-only scope. Runtime sandbox transitions, schema compliance and the proposed recovery behavior therefore remain unverified.

**The largest correction to Revision 2 is to make direct app-server the first build transport, retain the merged completion ordering, and concentrate recovery work on the remaining identity, durability and termination gaps.** That keeps the implementation focused on the four requested goals.