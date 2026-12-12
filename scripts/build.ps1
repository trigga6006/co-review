# Build-only policy shared by creation, the sender and the listener.
function Assert-BuildMetadata {
    param($Meta, [string]$PairId, [switch]$Startup)
    if ($Meta.mode -ne "build" -or $Meta.pair_id -ne $PairId -or $Meta.schema_version -ne 2 -or
        !$Meta.source_repo -or !$Meta.source_project_cwd -or !$Meta.task_relative_path -or
        $Meta.transport -ne "app-server" -or $Meta.connection_mode -ne "direct" -or
        $Meta.isolation -ne "worktree" -or $Meta.sandbox -ne "workspace-write" -or
        $Meta.profile -or $Meta.search_enabled -or $Meta.add_dirs.Count -or $Meta.config_overrides.Count -or
        $Meta.dry_run_listener -or $Meta.codex_timeout_sec -le 0 -or !$Meta.original_task -or
        $Meta.rules_files -isnot [array] -or $Meta.forbid_paths -isnot [array] -or $null -eq $Meta.max_changed_lines -or
        $Meta.max_changed_lines -lt 0 -or $Meta.allow_binary -isnot [bool] -or
        $Meta.codex_model -ne "gpt-6.3-astra" -or $Meta.codex_reasoning -notin @("high","xhigh")) {
        throw "Invalid build metadata. Build requires a direct app-server and a managed worktree without permission overrides."
    }
    $expected = $Meta.base_commit
    if ($Startup) {
        $saved = Get-Content -LiteralPath (Join-Path (Get-PairDir $PairId) "state.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.commit_intent -and $saved.commit_sha -cmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$' -and
            (Invoke-CoReviewGit $Meta.worktree_path @("rev-parse","HEAD")) -ceq $saved.commit_sha) { $expected = $saved.commit_sha }
    }
    Assert-CoReviewBuildCheckout $Meta $PairId $expected
}

function Get-BuildRules {
    param($Meta, [string[]]$Paths)
    $total = 0
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($path in $Paths) {
            if (![IO.Path]::IsPathRooted($path)) { $path = Join-Path $Meta.project_cwd $path }
            $path = [IO.Path]::GetFullPath($path)
            $prefix = $Meta.source_repo + '\'
            if ($path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                $path = Join-Path $Meta.worktree_path $path.Substring($prefix.Length)
            }
            if (![IO.File]::Exists($path)) { throw "Missing build rules file $path. Restore it before refreshing rules." }
            if ($total + [IO.FileInfo]::new($path).Length -gt 65536) { throw "Build rules exceed 64 KiB. Supply a shorter checklist." }
            $bytes = [IO.File]::ReadAllBytes($path)
            $total += $bytes.Length
            if ($total -gt 65536) { throw "Build rules exceed 64 KiB. Supply a shorter checklist." }
            [pscustomobject]@{
                path=$path; sha256=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace("-","").ToLowerInvariant()
                text=[Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xfeff)
            }
        }
    } finally { $sha.Dispose() }
}

function Read-BuildRules {
    param($Meta, $State, $Message, [switch]$Sending)
    $files = @(Get-BuildRules $Meta @($Meta.rules_files | ForEach-Object { $_.path }))
    $hashes = @($files | ForEach-Object { $_.sha256 })
    $expected = @($State.effective_rules | ForEach-Object { $_.sha256 })
    if ($Message.refresh_rules) {
        if ($Sending) { $Message.rule_hashes = $hashes }
        $expected = $Message.rule_hashes
    }
    if (($hashes -join ',') -cne ($expected -join ',')) {
        throw "Build rules changed. Review them and send -RefreshRules for a new plan."
    }
    return $files
}

function Get-BuildPhase {
    param($Meta, $State, $Message)
    $action = $Message.type
    if ($State.phase -in "done","ended" -or $State.pending_inspection -or $State.commit_intent -or $State.acceptance) { throw "Build is terminal or acceptance is pending" }
    if ($action -cne "accept" -and ($Message.candidate_tree -or $Message.commit_message)) { throw "Unexpected acceptance fields" }
    if (!$State.phase -or $State.integrity_error -or $State.writable_request) {
        throw "Build requires inspection. $($State.integrity_error) Pending writable request: $($State.writable_request.id)"
    }
    if ($action -isnot [string] -or ($Message.in_reply_to -and $Message.in_reply_to -isnot [string])) { throw "Invalid build action or correlation" }
    if ($Message.queue -or $Message.model -or $Message.reasoning) { throw "Build cannot queue or override its model or reasoning" }
    if ($Message.content -isnot [string] -or [string]::IsNullOrWhiteSpace($Message.content)) { throw "Build requires a message" }
    if (!$State.task_started) {
        if ($State.phase -ne "planning" -or $action -cne "task" -or $Message.in_reply_to -or $Message.content -cne $Meta.original_task) {
            throw "Build must start with the original task"
        }
        return "planning"
    }
    if (!$State.codex_thread_id -or !$State.last_build_reply_id -or $Message.in_reply_to -cne $State.last_build_reply_id) {
        throw "Stale or missing build correlation. Specify -InReplyTo $($State.last_build_reply_id)"
    }
    if ($State.outstanding_question) {
        if ($action -ceq "answer" -and $State.outstanding_question.id -ceq $Message.in_reply_to) {
            if ($Message.refresh_rules) { return "planning" }
            if ($State.phase -eq "planning") { return "planning" }
            if ($State.phase -eq "implementing" -and $State.approved_plan) { return "implementing" }
        }
    } elseif ($Message.refresh_rules) {
        if ($action -cne "adjust") { throw "Use adjust with -RefreshRules to request a new read-only plan" }
        return "planning"
    } elseif ($State.phase -eq "planning" -and $action -ceq "adjust") {
        return "planning"
    } elseif ($State.phase -eq "awaiting_review" -and $State.last_ready.id -ceq $Message.in_reply_to -and $State.approved_plan) {
        if ($action -ceq "fix") { return "implementing" }
        if ($action -ceq "adjust") { return "planning" }
        if ($action -ceq "accept") {
            if ($Message.candidate_tree -isnot [string] -or $Message.candidate_tree -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$' -or
                !$State.last_guard.passed -or $State.last_guard.candidate_tree -cne $Message.candidate_tree -or
                $State.last_ready.candidate_tree -cne $Message.candidate_tree) { throw "Acceptance requires the latest passing CandidateTree" }
            if ($Message.commit_message -isnot [string] -or [string]::IsNullOrWhiteSpace($Message.commit_message) -or
                $Message.commit_message.Contains([char]0)) { throw "A nonempty commit message is required" }
            return "finalization"
        }
    } elseif ($State.blocked) {
        if ($action -ceq "adjust") { return "planning" }
        if ($State.phase -eq "implementing" -and $action -ceq "fix" -and $State.approved_plan) { return "implementing" }
    } elseif ($State.phase -eq "awaiting_plan_approval" -and $State.pending_plan.id -ceq $Message.in_reply_to) {
        if ($action -ceq "adjust") { return "planning" }
        if ($action -ceq "go") { return "implementing" }
    }
    throw "Build action '$action' is invalid in $($State.phase)"
}

function Get-BuildSchema {
    param([string[]]$Allowed=@("question","plan","ready","done","blocked"))
    return @{
        type="object"; required=@("kind","body"); additionalProperties=$false
        properties=@{ kind=@{ type="string"; enum=$Allowed }; body=@{ type="string" } }
    }
}

function ConvertFrom-BuildReply {
    param([string]$Text)
    # PS 5.1 unwraps arrays and loses duplicate keys. Check the two string members before deserializing.
    $value = '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
    if ($Text -cnotmatch "^\s*\{\s*$value\s*:\s*$value\s*,\s*$value\s*:\s*$value\s*\}\s*$") { return }
    try { $reply = ConvertFrom-Json -InputObject $Text -ErrorAction Stop } catch { return }
    $keys = @($reply.PSObject.Properties.Name)
    if ($keys -ccontains "kind" -and $keys -ccontains "body" -and
        $reply.kind -cin (Get-BuildSchema).properties.kind.enum -and ![string]::IsNullOrWhiteSpace($reply.body)) {
        return $reply
    }
}

function Complete-BuildReply {
    param($State, $Message, $Result, $ReplyId)
    $State.writable_request = $null
    $State.phase = $Result.phase
    $State.task_started = $true
    $State.last_build_reply_id = $ReplyId
    if ($Message.type -ne "task") {
        $State.decisions += [pscustomobject]@{
            action=$Message.type; message=$Message.content; request_id=$Message.id; in_reply_to=$Message.in_reply_to
            question=$State.outstanding_question.body
        }
    }
    $State.pending_plan = $State.blocked = $State.outstanding_question = $null
    $record = [pscustomobject]@{ id=$ReplyId; body=$Result.body; phase=$Result.phase }
    switch ($Result.kind) {
        "plan" { $State.pending_plan = $record; $State.phase = "awaiting_plan_approval" }
        "question" { $State.outstanding_question = $record }
        "blocked" { $State.blocked = $record }
        "ready" {
            $record | Add-Member candidate_tree $State.last_guard.candidate_tree
            $record | Add-Member rule_hashes @($State.effective_rules | ForEach-Object { $_.sha256 })
            $State.last_ready = $record
            $State.phase = "awaiting_review"
        }
        "done" { $State.phase = "done" }
    }
}

function New-BuildEnvelope {
    param($Meta, $State, $Message, $Phase, $Rules, $Turn, $TimeoutSec)
    $ruleText = @($Rules | ForEach-Object { "$($_.path) SHA-256 $($_.sha256)`n$($_.text)" }) -join "`n"
    $limit = if ($Meta.max_turns) { Get-CoReviewTurnLimit $Meta $Message.type } else { "unlimited" }
    $lines = if ($Meta.max_changed_lines) { $Meta.max_changed_lines } else { "disabled" }
    $paths = if ($Meta.forbid_paths.Count) { $Meta.forbid_paths -join ", " } else { "none" }
    $boundary = "The host guards Git-visible changes. Ignored files are outside the check, including read-only checks. Never edit them. Binary changes allowed: $($Meta.allow_binary). Host commit hooks run in a detached checkout."
    if ($Message.type -eq "task") {
        return @"
CODEX LEAF WORKER
WORKER: $($Meta.worker_name)
MODE: build
PHASE: planning
WORKTREE ROOT: $($Meta.worktree_path)
WORKING DIRECTORY: $($Meta.project_cwd)
BRANCH: $($Meta.worktree_branch)
BASE COMMIT: $($Meta.base_commit)
TURN: $Turn of $limit
TURN TIMEOUT: $TimeoutSec seconds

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
$ruleText
END PROJECT RULES

TASK
$($Meta.original_task)
END TASK

ACCEPTANCE CRITERIA
$($Meta.acceptance_criteria)

OUT OF SCOPE
$($Meta.out_of_scope)

LIMITS
Maximum changed lines including tests: $lines
Forbidden repository-relative paths: $paths

Count additions plus deletions against the base commit. $boundary Stay within the limit. Do not hide changes in ignored files,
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
Send at most $($Meta.max_progress_updates) such updates, separated by at least
$($Meta.progress_min_interval_sec) seconds. Progress is optional.

FINAL RESPONSE
Return exactly one JSON object matching the supplied output schema.
Use kind "plan", "question" or "blocked" for this turn.
Put the complete human-readable report in body.
Do not wrap the JSON in Markdown fences.
A question must include the decision, alternatives, consequences and
recommended default. A blocked report must identify the stop condition
and the smallest decision or action needed to resolve it.
"@
    }

    $plan = if ($State.approved_plan) { $State.approved_plan.body } else { "none" }
    $decisions = @($State.decisions | ForEach-Object { "$($_.question)`n$($_.action): $($_.message)" }) -join "`n"
    if ($State.outstanding_question) { $decisions += "`nOutstanding question: $($State.outstanding_question.body)" }
    if ($Message.refresh_rules) { $decisions += "`nRules reloaded at Claude's request. Remain read-only and produce a new plan before further implementation." }
    if ($State.blocked) { $decisions += "`nBlocked: $($State.blocked.body)" }
    if (!$decisions) { $decisions = "none" }
    return @"
CODEX LEAF WORKER
WORKER: $($Meta.worker_name)
MODE: build
PHASE: $Phase
ACTION FROM CLAUDE: $($Message.type)
WORKTREE ROOT: $($Meta.worktree_path)
WORKING DIRECTORY: $($Meta.project_cwd)
BRANCH: $($Meta.worktree_branch)
BASE COMMIT: $($Meta.base_commit)
TURN: $Turn of $limit
TURN TIMEOUT: $TimeoutSec seconds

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
$ruleText
END PROJECT RULES

ORIGINAL TASK
$($Meta.original_task)

ACCEPTANCE CRITERIA
$($Meta.acceptance_criteria)

OUT OF SCOPE
$($Meta.out_of_scope)

APPROVED PLAN
$plan

DECISIONS ALREADY MADE
$decisions

LIMITS
Maximum changed lines including tests: $lines
Forbidden repository-relative paths: $paths

LATEST HOST MEASUREMENT
$($State.last_guard | ConvertTo-Json -Compress -Depth 6)
$boundary

CLAUDE'S MESSAGE
$($Message.content)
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
Stay read-only. Verify the accepted tree and provide your final handoff as
done or blocked. Only the host commits after validation. Never run git commit.

If the guard remains tripped after remediation, do not return ready or done.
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

Optional non-final progress updates must begin CO_REVIEW_PROGRESS:.
Limit them to $($Meta.max_progress_updates) per turn with at least
$($Meta.progress_min_interval_sec) seconds between updates.

FINAL RESPONSE
Return exactly one JSON object matching the supplied output schema.
Use only the allowed kinds for this phase and action in the schema.
Put the complete human-readable report in body.
Do not wrap the JSON in Markdown fences.
End the turn immediately after the final response.
"@
}
