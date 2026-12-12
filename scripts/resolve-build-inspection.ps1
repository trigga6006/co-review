[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][Alias("PairId")][string]$WorkerId,
    [Parameter(Mandatory=$true)][ValidateSet("Replan","End")][string]$Action,
    [Parameter(Mandatory=$true)][string]$ExpectedHead, [Parameter(Mandatory=$true)][string]$CandidateTree,
    [Parameter(Mandatory=$true)][string]$Reason
)
$ErrorActionPreference = "Stop"
foreach ($name in "common","build","worktrees") { . (Join-Path $PSScriptRoot "$name.ps1") }
$dir = Get-PairDir $WorkerId -MustExist
$file = Join-Path $dir "state.json"
$log = Join-Path $dir "listener.log"
$script:inspectionHooks = Join-Path $dir ([guid]::NewGuid().ToString('N'))
Invoke-WithCoReviewMutex -Name (Get-CoReviewMutexName -Scope lifecycle -Key $WorkerId) -ScriptBlock {
    Invoke-WithCoReviewMutex -Name "Global\co-review-$WorkerId-send" -ScriptBlock {
        $meta = Get-NormalizedPairMetadata $dir
        $s = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($meta.mode -ne "build" -or $s.phase -in "done","ended" -or !($s.integrity_error -or $s.writable_request) -or !$Reason.Trim()) {
            throw "Expected a build requiring inspection and a reason"
        }
        if ((Test-Path "$dir\listener.pid") -or (Test-Path "$dir\active-turn.json") -or $s.termination_unconfirmed -or
            @(Get-CoReviewPendingRequestIds "$dir\to-codex.jsonl" "$dir\to-claude.jsonl").Count) { throw "Stop the listener and finish recovery before inspection" }
        $journal = Get-CoReviewRecovery $s "$dir\to-codex.jsonl" "$dir\to-claude.jsonl" $null -Writer
        if ($journal.next -or $journal.publish -or $journal.advance) { throw "Recover the journal before inspection" }
        $root = $meta.worktree_path
        Assert-CoReviewBuildCheckout $meta $WorkerId $ExpectedHead
        [void](Acquire-WriterLease -PairId $WorkerId -PairDir $dir -WorkingDirectory $root)
        $replan = $Action -eq "Replan"
        if ($replan) {
            Assert-BuildMetadata $meta $WorkerId
            if ($s.commit_intent -or $s.commit_sha -or $s.acceptance -or (($s.task_started -or $s.completed_turns) -and !$s.codex_thread_id) -or
                ($meta.max_turns -and $s.completed_turns + 2 -gt $meta.max_turns)) { throw "Cannot replan this build" }
            [void](Read-BuildRules $meta $s @{})
            $guard = Measure-BuildCandidate $meta $dir
            if (!$guard.passed) { throw "Replan requires a passing guard" }
        }
        if ((Get-CoReviewCandidateTree $meta $dir) -cne $CandidateTree -or ($replan -and $guard.candidate_tree -cne $CandidateTree)) {
            throw "Inspected candidate changed"
        }
        Assert-CoReviewBuildCheckout $meta $WorkerId $ExpectedHead
        $event = $s.pending_inspection
        if (!$event) {
            $event = [pscustomobject]@{id=[guid]::NewGuid().ToString('N'); at=[DateTimeOffset]::UtcNow.ToString("o")
                operator=[Security.Principal.WindowsIdentity]::GetCurrent().Name; pair_id=$WorkerId; owner=$meta.owner_id
                action=$Action; reason=$Reason; previous=$s.phase; error=$s.integrity_error; request=$s.last_processed
                head=$ExpectedHead; tree=$CandidateTree; commit=$s.commit_sha; intent=$s.commit_intent.key; guard=$s.last_guard}
            $s | Add-Member pending_inspection $event -Force
            Write-CoReviewJson $file $s
        } elseif ($event.action -ne $Action -or $event.reason -cne $Reason -or $event.head -cne $ExpectedHead -or
            $event.tree -cne $CandidateTree -or $event.operator -ne [Security.Principal.WindowsIdentity]::GetCurrent().Name) { throw "Retry the original inspection decision" }
        $line = "inspection " + ($event | ConvertTo-Json -Compress -Depth 10)
        if (!(Test-Path $log) -or !(Select-String -LiteralPath $log -SimpleMatch $line -Quiet -Encoding UTF8)) {
            [IO.File]::AppendAllText($log,($line + [Environment]::NewLine))
        }
        $s | Add-Member inspections (@($s.inspections | Where-Object { $_ }) + $event) -Force
        $s.pending_inspection = $null
        $s.phase = "ended"
        if ($replan) {
            $s.phase = "planning"
            $s.last_guard = $guard
            $s.integrity_error = $s.writable_request = $s.approved_plan = $s.pending_plan = $s.last_ready = $s.blocked = $s.outstanding_question = $null
            if ($s.task_started) {
                $s.last_build_reply_id = $journal.terminals[$s.last_processed].id
                if (!$s.last_build_reply_id) { throw "Missing inspection correlation" }
            }
        }
        Write-CoReviewJson $file $s
        if (!$replan) { Release-WriterLease -PairId $WorkerId -WorkingDirectory $root }
        $event
    }
}
