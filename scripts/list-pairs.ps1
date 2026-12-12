# List legacy pairs and schema-v2 workers.
[CmdletBinding()]
param([switch]$IncludeArchived, [switch]$Json, [string]$OwnerId = "")
$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "common.ps1")
$root = Get-CoReviewRoot
if (-not (Test-Path -LiteralPath $root)) {
    if ($Json) { Write-Output "[]" } else { Write-Host "[co-review] No workers yet." }
    return
}
$results = @()
foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "pair-*" })) {
    try { $meta = Get-NormalizedPairMetadata -PairDir $dir.FullName } catch { continue }
    if (-not [string]::IsNullOrWhiteSpace($OwnerId) -and [string]$meta.owner_id -ne $OwnerId) { continue }
    try { $state = Get-Content -LiteralPath (Join-Path $dir.FullName "state.json") -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    $listenerPid = $null
    $alive = Test-CoReviewListenerAlive -PairDir $dir.FullName -ListenerPid ([ref]$listenerPid)
    $activeTurn = $null
    $activeTurnPath = Join-Path $dir.FullName "active-turn.json"
    if (Test-Path -LiteralPath $activeTurnPath -PathType Leaf) {
        try { $activeTurn = Get-Content -LiteralPath $activeTurnPath -Raw | ConvertFrom-Json } catch { $activeTurn = $null }
    }
    $pendingIds = @()
    $requestPath = Join-Path $dir.FullName "to-codex.jsonl"
    if (Test-Path -LiteralPath $requestPath -PathType Leaf) {
        $offset = if ($state -and $null -ne $state.PSObject.Properties['inbox_offset']) { [long]$state.inbox_offset } else { 0 }
        $tail = Read-CoReviewJsonlTail -Path $requestPath -Offset $offset
        $requests = @($tail.records | Where-Object { $null -ne $_.value } | ForEach-Object { $_.value })
        if ($offset -eq 0 -and $state -and -not [string]::IsNullOrWhiteSpace([string]$state.last_processed)) {
            $last = -1
            for ($i = 0; $i -lt $requests.Count; $i++) { if ([string]$requests[$i].id -eq [string]$state.last_processed) { $last = $i; break } }
            if ($last -ge 0) { $requests = if ($last -lt ($requests.Count - 1)) { @($requests[($last + 1)..($requests.Count - 1)]) } else { @() } }
        }
        $pendingIds = @($requests | ForEach-Object { [string]$_.id })
    }
    if ($meta.mode -eq "build") { $pendingIds = @(Get-CoReviewPendingRequestIds $requestPath "$($dir.FullName)\to-claude.jsonl") }
    $status = if (-not $alive) { "dead" } elseif (Test-Path -LiteralPath (Join-Path $dir.FullName "shutdown")) { "shutdown-pending" } elseif ($null -ne $activeTurn) { "busy" } else { "idle" }
    $activeElapsedSec = 0
    if ($null -ne $activeTurn) {
        try { $activeElapsedSec = [Math]::Max(0, [Math]::Round(((Get-Date) - [DateTimeOffset]::Parse([string]$activeTurn.started_at).LocalDateTime).TotalSeconds)) } catch { $activeElapsedSec = 0 }
    }
    $progress = $null
    $progressPath = Join-Path $dir.FullName "progress.json"
    if (Test-Path -LiteralPath $progressPath -PathType Leaf) {
        try { $progress = Get-Content -LiteralPath $progressPath -Raw | ConvertFrom-Json } catch { $progress = $null }
    }
    $leasePath = $null
    $hasLease = $false
    if ((Test-CoReviewWriter $meta.mode) -and (Test-Path -LiteralPath (Get-CoReviewLeaseDirectory $meta) -PathType Container)) {
        $leasePath = Get-WriterLeasePath -WorkingDirectory (Get-CoReviewLeaseDirectory $meta)
        if (Test-Path -LiteralPath $leasePath) {
            try { $lease = Get-Content -LiteralPath $leasePath -Raw -Encoding UTF8 | ConvertFrom-Json; $hasLease = ([string]$lease.pair_id -eq $dir.Name) } catch {}
        }
    }
    $lastActivity = [string]$meta.created_at
    foreach ($fileName in @("to-codex.jsonl", "to-claude.jsonl", "listener.log")) {
        $file = Get-Item -LiteralPath (Join-Path $dir.FullName $fileName) -ErrorAction SilentlyContinue
        if ($null -ne $file -and $file.LastWriteTimeUtc -gt [DateTime]::Parse($lastActivity).ToUniversalTime()) { $lastActivity = $file.LastWriteTimeUtc.ToString("o") }
    }
    $results += [PSCustomObject]@{
        pair_id=$dir.Name; pair_dir=$dir.FullName; worker_name=[string]$meta.worker_name; owner_id=[string]$meta.owner_id; schema_version=[int]$meta.schema_version
        created_at=[string]$meta.created_at; project_cwd=[string]$meta.project_cwd; source_project_cwd=[string]$meta.source_project_cwd
        task_hint=[string]$meta.task_hint; mode=[string]$meta.mode; sandbox=[string]$meta.sandbox; isolation=[string]$meta.isolation
        codex_model=[string]$meta.codex_model; codex_reasoning=[string]$meta.codex_reasoning; transport=[string]$meta.transport; listener_pid=$listenerPid; status=$status
        codex_session_id=if($state -and -not [string]::IsNullOrWhiteSpace([string]$state.codex_thread_id)){[string]$state.codex_thread_id}elseif($state){[string]$state.codex_session_id}else{""}; writer_lease=$hasLease; last_activity=$lastActivity
        active_message_id=if($activeTurn){[string]$activeTurn.message_id}else{""}; active_elapsed_sec=$activeElapsedSec
        queue_depth=$pendingIds.Count; pending_message_ids=@($pendingIds); completed_turns=if($state -and $null -ne $state.PSObject.Properties['completed_turns']){[int]$state.completed_turns}else{0}; max_turns=[int]$meta.max_turns; idle_timeout_sec=[int]$meta.idle_timeout_sec
        progress_count=if($progress){[int]$progress.count}else{0}; last_progress_at=if($progress){[string]$progress.last_progress_at}else{""}; last_progress=if($progress){[string]$progress.last_progress}else{""}
        max_progress_updates=[int]$meta.max_progress_updates
    }
    if ($meta.mode -eq "build") {
        $results[-1] | Add-Member build ([pscustomobject]@{
            pair_id=$dir.Name; phase=$state.phase; connection_mode=$meta.connection_mode
            awaiting=if ($state.phase -eq "ended") { "none" } elseif (!$state -or $state.pending_inspection -or $state.integrity_error -or
                ($state.writable_request -and !$pendingIds.Count) -or (!$alive -and (Test-Path $activeTurnPath))) { "inspection" }
                elseif ($pendingIds.Count) { "builder" } elseif ($state.phase -in "done","ended") { "none" } else { "claude" }
            turns_left=if ($meta.max_turns) { [Math]::Max(0,$meta.max_turns - $state.completed_turns) } else { "unlimited" }
            finalization_left=if ($meta.max_turns) { [Math]::Max(0,[Math]::Min(2,$meta.max_turns + 2 - $state.completed_turns)) } else { "unlimited" }
            successful_turns=[int]$state.successful_turns; failed_requests=[int]$state.failed_requests
            cancelled_requests=[int]$state.cancelled_requests; rejected_requests=[int]$state.rejected_requests
            deadline=$activeTurn.deadline; active_sandbox=$activeTurn.sandbox; repair=$activeTurn.repair
            last_guard=$state.last_guard; candidate_tree=$state.last_guard.candidate_tree; commit_sha=$state.commit_sha
            last_reply_id=$state.last_build_reply_id; integrity_error=$state.integrity_error
            inspection=$state.inspections | Select-Object -Last 1
            unpublished_reply=if ($state.last_processed -in $pendingIds) { $state.pending_terminal.id }
        })
    }
}
$results = @($results | Sort-Object created_at -Descending)
if ($Json) { ConvertTo-Json -InputObject $results -Depth 8 }
else { $results | Format-Table pair_id,worker_name,mode,isolation,codex_model,codex_reasoning,status,queue_depth -AutoSize; $results.build | Format-List }
