# co-review: codex-listener.ps1
# Runs in a dedicated terminal window. Durable JSONL queues are awakened by
# per-pair named events. By default turns use a persistent Codex app-server
# connection, with the one-shot `codex exec` path retained as a fallback.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$PairId,
    [string]$CodexBin = "",
    [string]$CodexModel = "",
    [string]$CodexReasoning = "",
    [int]$PollIntervalSec = 2,
    [int]$CodexTimeoutSec = 0,
    [switch]$DryRun  # echo messages without invoking codex
)

$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "common.ps1")
. (Join-Path $PSScriptRoot "app-server.ps1")
$pairDir = Get-PairDir -PairId $PairId
if (-not (Test-Path $pairDir)) {
    Write-Host "[co-review] FATAL: pair dir not found: $pairDir" -ForegroundColor Red
    exit 1
}

$toCodex   = Join-Path $pairDir "to-codex.jsonl"
$toClaude  = Join-Path $pairDir "to-claude.jsonl"
$stateFile = Join-Path $pairDir "state.json"
$pairMeta  = Join-Path $pairDir "pair.json"
$logFile   = Join-Path $pairDir "listener.log"
$shutdownFile = Join-Path $pairDir "shutdown"
$pidFile   = Join-Path $pairDir "listener.pid"
$activeTurnFile = Join-Path $pairDir "active-turn.json"
$progressStateFile = Join-Path $pairDir "progress.json"
$cancelDir = Join-Path $pairDir "cancelled"
$inboxSignal = Open-CoReviewSignal -PairId $PairId -Channel "inbox"
$script:appServerClient = $null
$script:appServerLoadedThreadId = ""
$script:listenerMeta = $null
$script:listenerClosed = $false

function Close-CoReviewListenerResources {
    if ($script:listenerClosed) { return }
    $script:listenerClosed = $true
    try { Stop-CoReviewAppServerClient -Client $script:appServerClient } catch {}
    try { $inboxSignal.Dispose() } catch {}
    try {
        if ($null -ne $script:listenerMeta -and (Test-CoReviewWriter $script:listenerMeta.mode)) {
            Release-WriterLease -PairId $PairId -WorkingDirectory (Get-CoReviewLeaseDirectory $script:listenerMeta)
        }
    } catch {}
    Remove-Item -ErrorAction SilentlyContinue $pidFile
}

# Write our PID so list-pairs can verify the listener is actually alive
[System.IO.File]::WriteAllText($pidFile, $PID, [System.Text.UTF8Encoding]::new($false))
# Ensure we clean up the pid file and writer lease on exit, including Ctrl+C.
trap {
    Close-CoReviewListenerResources
    break
}

# Load metadata through the shared schema-v1 compatibility boundary.
$meta = Get-NormalizedPairMetadata -PairDir $pairDir
$script:listenerMeta = $meta
if ([string]::IsNullOrWhiteSpace($CodexBin)) { $CodexBin = $meta.codex_bin }
if ([string]::IsNullOrWhiteSpace($CodexModel)) { $CodexModel = [string]$meta.codex_model }
if ([string]::IsNullOrWhiteSpace($CodexReasoning)) { $CodexReasoning = [string]$meta.codex_reasoning }
if ($CodexTimeoutSec -le 0) {
    $CodexTimeoutSec = if ($meta.codex_timeout_sec -gt 0) { [int]$meta.codex_timeout_sec } else { 1800 }
}
$schemaVersion = [int]$meta.schema_version
$workerMode = [string]$meta.mode
$workerSandbox = [string]$meta.sandbox
$workerIsolation = [string]$meta.isolation

$metadataError = ""
if ($workerMode -eq "build") {
    . (Join-Path $PSScriptRoot "worktrees.ps1")
    . (Join-Path $PSScriptRoot "build.ps1")
    try {
        Assert-BuildMetadata $meta $PairId -Startup
        if ($DryRun -or $CodexBin -ne $meta.codex_bin -or $CodexModel -ne $meta.codex_model -or $CodexReasoning -ne $meta.codex_reasoning) {
            throw "Build listener overrides are unavailable"
        }
    } catch { $metadataError = $_.Exception.Message }
} elseif ($workerMode -notin @("review", "workhorse", "imagegen")) {
    $metadataError = "Invalid worker mode '$workerMode' in schema-v$schemaVersion pair metadata"
} elseif ($workerSandbox -notin @("read-only", "workspace-write", "danger-full-access")) {
    $metadataError = "Invalid worker sandbox '$workerSandbox' in schema-v$schemaVersion pair metadata"
} elseif ($workerMode -eq "review" -and $workerSandbox -ne "read-only") {
    $metadataError = "Review workers must use the read-only sandbox"
} elseif ($workerMode -eq "imagegen" -and $workerSandbox -eq "read-only") {
    $metadataError = "Imagegen workers require a writable sandbox"
}
if ($metadataError) {
    Write-Host "[co-review] FATAL: $metadataError" -ForegroundColor Red
    Remove-Item -ErrorAction SilentlyContinue $pidFile
    exit 1
}

$workerProfile = [string]$meta.profile
$workerAddDirs = @($meta.add_dirs | ForEach-Object { [string]$_ })
$workerSearch = ($meta.search_enabled -eq $true)
$workerConfigOverrides = @($meta.config_overrides | ForEach-Object { [string]$_ })
$requestedTransport = [string]$meta.transport
if ($requestedTransport -notin @("auto", "app-server", "legacy")) { $requestedTransport = "auto" }
$activeTransport = if ($requestedTransport -eq "legacy") { "legacy" } else { "app-server" }
if ($activeTransport -eq "app-server" -and (-not [string]::IsNullOrWhiteSpace($workerProfile) -or $workerSearch -or $workerConfigOverrides.Count -gt 0)) {
    if ($requestedTransport -eq "app-server") {
        $metadataError = "The app-server transport does not yet support Profile, Search, or ConfigOverride worker options; use transport=legacy"
    } else {
        $activeTransport = "legacy"
    }
}
if ($metadataError) {
    Write-Host "[co-review] FATAL: $metadataError" -ForegroundColor Red
    Remove-Item -ErrorAction SilentlyContinue $pidFile
    exit 1
}
try {
    Assert-ValidCodexBin -CodexBin $CodexBin
    Assert-SafeCodexConfigOverrides -Overrides $workerConfigOverrides
} catch {
    Write-Host "[co-review] FATAL: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
if ($activeTransport -eq "app-server" -and -not (Test-CoReviewAppServerSupport -CodexBin $CodexBin)) {
    if ($requestedTransport -eq "app-server") {
        Write-Host "[co-review] FATAL: Codex CLI does not expose app-server support" -ForegroundColor Red
        Remove-Item -ErrorAction SilentlyContinue $pidFile
        exit 1
    }
    $activeTransport = "legacy"
}

# Header
$ESC = [char]27
Write-Host ""
Write-Host "===================================================================" -ForegroundColor Cyan
Write-Host "  CO-REVIEW :: Codex sibling session" -ForegroundColor Cyan
Write-Host "===================================================================" -ForegroundColor Cyan
Write-Host "  Pair ID:     $PairId"
Write-Host "  Pair dir:    $pairDir"
Write-Host "  Project cwd: $($meta.project_cwd)"
Write-Host "  Task:        $($meta.task_hint)"
Write-Host "  Worker mode: $workerMode ($workerSandbox)"
Write-Host "  Codex bin:   $CodexBin"
Write-Host "  Codex model: $CodexModel ($CodexReasoning reasoning)"
Write-Host "  Transport:   $activeTransport (requested: $requestedTransport)"
Write-Host "  Created:     $($meta.created_at)"
if ($DryRun) { Write-Host "  Mode:        DRY RUN (echo only, no codex calls)" -ForegroundColor Yellow }
Write-Host ""
Write-Host "  Waiting for messages from Claude Code..." -ForegroundColor Yellow
Write-Host "  To stop: close this window OR drop a file named 'shutdown' in pair dir." -ForegroundColor DarkGray
Write-Host ""

# Working dir for codex calls - the project, not the pair dir
$workDir = $meta.project_cwd
if ([string]::IsNullOrWhiteSpace($workDir) -or -not (Test-Path $workDir)) {
    if ($workerMode -eq "build") { throw "Build working directory is missing" }
    $workDir = (Get-Location).Path
}

function Write-Log {
    param([string]$Line)
    $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Add-Content -Path $logFile -Value "[$stamp] $Line" -Encoding UTF8
}

function Get-State {
    if (Test-Path $stateFile) {
        $loaded = Get-Content $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ((Test-CoReviewWriter $workerMode) -and $schemaVersion -ge 2 -and
            (!$loaded.PSObject.Properties["last_processed"] -or $loaded.completed_turns -notmatch '^\d+$' -or $loaded.inbox_offset -notmatch '^\d+$')) { throw "Invalid writer state" }
        if ($workerMode -eq "build") {
            foreach ($field in "successful_turns","failed_requests","cancelled_requests","rejected_requests") {
                if (!$loaded.PSObject.Properties[$field]) { $loaded | Add-Member $field 0 }
            }
            if ($loaded.task_started -isnot [bool] -or $loaded.effective_rules -isnot [array] -or
                ($loaded.task_started -and !$loaded.last_build_reply_id) -or
                ($loaded.phase -eq "awaiting_review" -and !$loaded.writable_request -and (!$loaded.last_ready -or !$loaded.approved_plan)) -or
                ($loaded.phase -eq "awaiting_plan_approval" -and !$loaded.pending_plan) -or
                $loaded.phase -notin "planning","awaiting_plan_approval","implementing","awaiting_review","finalization","done","ended" -or
                ($loaded.task_started -and !$loaded.codex_thread_id) -or !$loaded.phase) { throw "Invalid build state" }
            foreach ($field in "acceptance","commit_intent","commit_sha") {
                if (!$loaded.PSObject.Properties[$field]) { $loaded | Add-Member $field $null }
            }
        }
        if ($null -eq $loaded.PSObject.Properties['completed_turns']) { $loaded | Add-Member completed_turns 0 -Force }
        if ($null -eq $loaded.PSObject.Properties['inbox_offset']) { $loaded | Add-Member inbox_offset 0 -Force }
        if ($null -eq $loaded.PSObject.Properties['codex_thread_id']) { $loaded | Add-Member codex_thread_id $null -Force }
        return $loaded
    }
    if (Test-CoReviewWriter $workerMode) { throw "Missing writer state" }
    return [PSCustomObject]@{ last_processed = $null; codex_session_id = $null; codex_thread_id = $null; inbox_offset = 0; msg_counter = 0; completed_turns = 0 }
}

function Save-State {
    param($state)
    $ErrorActionPreference = "Stop"
    Write-CoReviewJson $stateFile $state
}

function New-ReplyId {
    $cnt = Get-NextCoReviewSequence -PairId $PairId -PairDir $pairDir -Channel "outbox" -FallbackQueuePath $toClaude
    return "cdx-{0:D4}" -f $cnt
}

function New-TerminalReply {
    param([string]$InReplyTo, [string]$Content, [string]$ErrMsg = "", [string]$ReplyId, $BuildResult)
    if (!$ReplyId) { $ReplyId = New-ReplyId }
    $obj = @{
        id = $replyId
        ts = (Get-Date).ToString("o")
        from = "codex"
        in_reply_to = $InReplyTo
        type = if ($ErrMsg) { "error" } else { "response" }
        content = $Content
    }
    if ($ErrMsg) { $obj.error = $ErrMsg }
    if ($BuildResult) {
        $obj.state = $BuildResult.kind
        if ($obj.state -in @("plan","ready")) { $obj.checkpoint = $obj.state; $obj.state = "checkpoint" }
    }
    if ($workerMode -eq "build") {
        $obj.guard = $script:currentGuard
        $obj.candidate_tree = $script:currentGuard.candidate_tree
        if ($BuildResult.kind -eq "done") { $obj.commit_sha = $BuildResult.commit_sha }
    }
    return $obj
}

function Append-Reply {
    param($Record)
    $ErrorActionPreference = "Stop"
    $line = $Record | ConvertTo-Json -Compress -Depth 10
    [System.IO.File]::AppendAllText($toClaude, ($line + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    Signal-CoReviewChannel -PairId $PairId -Channel "outbox"
    return $Record.id
}

function Read-NewIncoming {
    param([string]$LastId, [long]$Offset = 0)
    $ErrorActionPreference = "Stop"
    $tail = Read-CoReviewJsonlTail -Path $toCodex -Offset $Offset
    if ((Test-CoReviewWriter $workerMode) -and ($Offset -gt $tail.file_length -or $tail.records.malformed -contains $true)) { throw "Invalid writer inbox" }
    $records = @($tail.records | Where-Object { $null -ne $_.value })
    if ($Offset -eq 0 -and -not [string]::IsNullOrWhiteSpace($LastId)) {
        $afterIdx = -1
        for ($i = 0; $i -lt $records.Count; $i++) { if ([string]$records[$i].value.id -eq $LastId) { $afterIdx = $i; break } }
        if ($afterIdx -ge 0) { $records = if ($afterIdx -lt ($records.Count - 1)) { @($records[($afterIdx + 1)..($records.Count - 1)]) } else { @() } }
    }
    foreach ($record in $records) {
        $record.value | Add-Member -NotePropertyName _queue_end_offset -NotePropertyValue ([long]$record.end_offset) -Force
    }
    return $records | ForEach-Object { $_.value }
}

function Format-CmdArg {
    # Windows command-line quoting per CommandLineToArgvW rules. Used because
    # PS5.1 / .NET Framework lacks ProcessStartInfo.ArgumentList (added in .NET Core 2.1).
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    # Escape: any backslashes immediately before a quote must be doubled,
    # then the quote itself must be escaped with a backslash.
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $backslashes = 0
        while ($i -lt $Value.Length -and $Value[$i] -eq '\') { $backslashes++; $i++ }
        if ($i -eq $Value.Length) {
            # trailing backslashes - double them so they don't escape the closing quote
            [void]$sb.Append('\' * ($backslashes * 2))
            break
        } elseif ($Value[$i] -eq '"') {
            [void]$sb.Append('\' * ($backslashes * 2 + 1))
            [void]$sb.Append('"')
        } else {
            [void]$sb.Append('\' * $backslashes)
            [void]$sb.Append($Value[$i])
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Codex {
    param(
        [string]$Prompt,
        [string]$SessionId,
        [string]$Cwd,
        [string]$Model,
        [string]$Sandbox,
        [int]$TimeoutSec,
        [string]$Reasoning,
        [string]$Profile,
        [string[]]$AddDir = @(),
        [bool]$Search = $false,
        [string[]]$ConfigOverrides = @(),
        [string]$MessageId,
        [string]$ActiveTurnFile,
        [string]$ProgressStateFile,
        [int]$MaxProgressUpdates = 0,
        [int]$ProgressMinIntervalSec = 30
    )

    $lastMsgFile = New-TemporaryFile
    $stdoutEventFile = New-TemporaryFile

    try {
        Assert-SafeCodexConfigOverrides -Overrides $ConfigOverrides
        $validatedAddDirs = @()
        foreach ($dir in $AddDir) {
            if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                throw "AddDir does not exist or is not a directory: $dir"
            }
            $validatedAddDirs += (Resolve-Path -LiteralPath $dir).Path
        }

        # All global `exec` options must come BEFORE the `resume` subcommand;
        # clap rejects `--sandbox` etc. after the subcommand name.
        # Explicit selections pin model/reasoning. Sentinel values omit those
        # flags so Codex can honor the user's own ~/.codex/config.toml defaults.
        $codexArgs = @("-a", "never") + (Get-CoReviewLeafArguments)
        if ($Search) { $codexArgs += "--search" }
        foreach ($dir in $validatedAddDirs) { $codexArgs += @("--add-dir", $dir) }
        $codexArgs += @(
            "exec",
            "--json",
            "--skip-git-repo-check",
            "--sandbox", $Sandbox
        )
        if (-not [string]::IsNullOrWhiteSpace($Profile)) { $codexArgs += @("-p", $Profile) }
        if (-not [string]::IsNullOrWhiteSpace($Model) -and $Model -notin @("auto", "configured-default")) {
            $codexArgs += @("-m", $Model)
        }
        if (-not [string]::IsNullOrWhiteSpace($Reasoning) -and $Reasoning -ne "auto") {
            $codexArgs += @("-c", "model_reasoning_effort=$Reasoning")
        }
        $codexArgs += @("-c", "features.multi_agent=false")
        foreach ($override in $ConfigOverrides) { $codexArgs += @("-c", $override) }
        $codexArgs += @(
            "-C", $Cwd,
            "-o", $lastMsgFile.FullName
        )
        if (-not [string]::IsNullOrWhiteSpace($SessionId)) {
            $codexArgs += @("resume", $SessionId)
        }
        $codexArgs += "-"  # prompt-from-stdin marker (valid for both `exec` and `exec resume`)

        $argString = ($codexArgs | ForEach-Object { Format-CmdArg $_ }) -join " "
        Write-Host "  -> codex $argString" -ForegroundColor DarkGray

        $procInfo = New-Object System.Diagnostics.ProcessStartInfo
        $procInfo.FileName = $CodexBin
        $procInfo.Arguments = $argString
        $procInfo.WorkingDirectory = $Cwd
        $procInfo.RedirectStandardInput = $true
        $procInfo.RedirectStandardOutput = $true
        $procInfo.RedirectStandardError = $true
        $procInfo.UseShellExecute = $false
        $procInfo.CreateNoWindow = $false

        $proc = Start-CoReviewRedirectedProcess $procInfo

        if (-not [string]::IsNullOrWhiteSpace($ProgressStateFile)) {
            Remove-Item -LiteralPath $ProgressStateFile -Force -ErrorAction SilentlyContinue
        }

        if (-not [string]::IsNullOrWhiteSpace($ActiveTurnFile)) {
            $active = [ordered]@{
                message_id = $MessageId
                listener_pid = $PID
                process_pid = $proc.Id
                process_started = $proc.StartTime.ToUniversalTime().ToString("o")
                started_at = (Get-Date).ToString("o")
                timeout_sec = $TimeoutSec
            }
            Write-CoReviewJson $ActiveTurnFile $active
        }

        # Drain JSONL stdout line-by-line so explicitly marked agent updates can
        # reach Claude before the turn finishes. Keep all raw events for final
        # session-id/reply processing.
        $stdoutRunspace = [runspacefactory]::CreateRunspace()
        $stdoutRunspace.Open()
        $stdoutPs = [powershell]::Create()
        $stdoutPs.Runspace = $stdoutRunspace
        [void]$stdoutPs.AddScript({
            param($p, $eventPath, $outboxPath, $progressPath, $messageId, $maxUpdates, $minIntervalSec, $outboxSignalName)
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            $count = 0
            $lastProgress = [DateTimeOffset]::MinValue
            while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
                [System.IO.File]::AppendAllText($eventPath, $line + [Environment]::NewLine, $utf8)
                if ($maxUpdates -le 0 -or $count -ge $maxUpdates) { continue }
                try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
                $text = ""
                if ($event.type -eq "item.completed" -and $event.item.type -eq "agent_message") { $text = [string]$event.item.text }
                elseif ($event.type -eq "agent_message" -and $event.message) { $text = [string]$event.message }
                $trimmed = $text.TrimStart()
                $prefix = "CO_REVIEW_PROGRESS:"
                if (-not $trimmed.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                $now = [DateTimeOffset]::Now
                if ($count -gt 0 -and ($now - $lastProgress).TotalSeconds -lt $minIntervalSec) { continue }
                $content = $trimmed.Substring($prefix.Length).Trim()
                if ([string]::IsNullOrWhiteSpace($content)) { continue }
                $count++
                $progress = [ordered]@{
                    id = "prg-$messageId-{0:D2}" -f $count
                    ts = $now.ToString("o")
                    from = "codex"
                    in_reply_to = $messageId
                    type = "progress"
                    content = $content
                }
                [System.IO.File]::AppendAllText($outboxPath, (($progress | ConvertTo-Json -Compress -Depth 10) + [Environment]::NewLine), $utf8)
                try {
                    $created = $false
                    $outboxSignal = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, $outboxSignalName, [ref]$created)
                    try { [void]$outboxSignal.Set() } finally { $outboxSignal.Dispose() }
                } catch {}
                $progressState = [ordered]@{ message_id=$messageId; count=$count; last_progress_at=$progress.ts; last_progress=$content }
                [System.IO.File]::WriteAllText($progressPath, ($progressState | ConvertTo-Json -Depth 5), $utf8)
                $lastProgress = $now
            }
        }).AddArgument($proc).AddArgument($stdoutEventFile.FullName).AddArgument($toClaude).AddArgument($ProgressStateFile).AddArgument($MessageId).AddArgument($MaxProgressUpdates).AddArgument($ProgressMinIntervalSec).AddArgument((Get-CoReviewSignalName -PairId $PairId -Channel "outbox"))
        $stdoutHandle = $stdoutPs.BeginInvoke()

        $stderrRunspace = [runspacefactory]::CreateRunspace()
        $stderrRunspace.Open()
        $stderrPs = [powershell]::Create()
        $stderrPs.Runspace = $stderrRunspace
        [void]$stderrPs.AddScript({
            param($p)
            $p.StandardError.ReadToEnd()
        }).AddArgument($proc)
        $stderrHandle = $stderrPs.BeginInvoke()

        # Write prompt as raw UTF-8 bytes through the base stream
        # (StandardInputEncoding on ProcessStartInfo is .NET Core only).
        $promptBytes = [System.Text.Encoding]::UTF8.GetBytes($Prompt)
        $proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.Close()

        $exited = $proc.WaitForExit($TimeoutSec * 1000)
        if (-not $exited) {
            Write-Log "codex exec timed out after ${TimeoutSec}s; killing pid=$($proc.Id)"
            try {
                Stop-CoReviewProcessTree -ProcessId $proc.Id
            } catch {
                if (Test-CoReviewWriter $workerMode) { $script:stopForUnconfirmedTurn = $true }
                throw
            }
        }

        # Collect stdout/stderr from the background runspaces.
        try {
            if (!$stdoutHandle.AsyncWaitHandle.WaitOne(5000)) { $stdoutPs.Stop(); throw "Incomplete legacy stdout" }
            [void]$stdoutPs.EndInvoke($stdoutHandle)
            if ($stdoutPs.HadErrors) { throw "Legacy stdout reader failed" }
        } finally {
            $stdoutPs.Dispose()
            $stdoutRunspace.Close()
            $stdoutRunspace.Dispose()
        }

        $stdoutLines = New-Object System.Collections.Generic.List[string]
        foreach ($line in @(Get-Content -LiteralPath $stdoutEventFile.FullName -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                $stdoutLines.Add($line) | Out-Null
                Write-Host "    $line" -ForegroundColor DarkGray
            }
        }

        $stderr = ""
        try {
            if (!$stderrHandle.AsyncWaitHandle.WaitOne(5000)) { $stderrPs.Stop() }
            $stderrResult = $stderrPs.EndInvoke($stderrHandle)
            if ($stderrResult) {
                $stderr = if ($stderrResult -is [string]) { $stderrResult } else { [string]$stderrResult }
            }
        } catch {
            $stderr = "[co-review: stderr drain error: $($_.Exception.Message)]"
        } finally {
            $stderrPs.Dispose()
            $stderrRunspace.Close()
            $stderrRunspace.Dispose()
        }

        # Extract session id (Codex emits `thread.started` with `thread_id`)
        $extractedSid = $null
        foreach ($l in $stdoutLines) {
            try { $obj = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            $sid = if ($obj.type -eq "thread.started") { $obj.thread_id } elseif ($obj.type -eq "session_configured") { $obj.session_id }
            if ($sid -isnot [string] -or !$sid.Trim()) { continue }
            if (($SessionId -and $SessionId -cne $sid) -or ($extractedSid -and $extractedSid -cne $sid)) { throw "Legacy thread identity mismatch" }
            $extractedSid = $sid
        }

        # Read last message file (cleanest source of Codex's reply text)
        $reply = ""
        if (Test-Path $lastMsgFile) {
            $reply = [System.IO.File]::ReadAllText($lastMsgFile.FullName)
        }

        # Fallback: if -o didn't produce content, try to extract from JSONL events
        if ([string]::IsNullOrWhiteSpace($reply)) {
            $assembled = New-Object System.Text.StringBuilder
            foreach ($l in $stdoutLines) {
                try { $obj = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
                # Look for assistant text deltas / messages
                if ($obj.type -eq "agent_message" -and $obj.msg.message) { [void]$assembled.AppendLine($obj.msg.message) }
                elseif ($obj.type -eq "agent_message" -and $obj.message) { [void]$assembled.AppendLine($obj.message) }
                elseif ($obj.delta -and $obj.delta.content) { [void]$assembled.Append($obj.delta.content) }
            }
            $reply = $assembled.ToString()
        }

        $exitCode = if ($exited) { $proc.ExitCode } else { 124 }
        if (!$exitCode -and !$extractedSid) { throw "Missing legacy thread identity" }
        $timeoutMsg = if ($exited) { "" } else { "codex exec timed out after ${TimeoutSec}s" }

        return [PSCustomObject]@{
            ExitCode    = $exitCode
            Reply       = $reply.Trim()
            Stderr      = if ($timeoutMsg) { "$timeoutMsg`n$stderr" } else { $stderr }
            SessionId   = $extractedSid
            StdoutLines = $stdoutLines
        }
    } finally {
        # The caller removes the active-turn marker only after the durable
        # completion boundary and terminal reply are committed.
        Remove-Item -ErrorAction SilentlyContinue $lastMsgFile.FullName
        Remove-Item -ErrorAction SilentlyContinue $stdoutEventFile.FullName
    }
}

function Stop-FailedBuildTurn {
    param($State, $Started)
    $client = $script:appServerClient
    $script:appServerLoadedThreadId = ""
    $script:appServerClient = $null
    $server = $client.process
    try {
        if (!$server.HasExited) { Stop-CoReviewProcessTree -ProcessId $server.Id }
        if (!$server.WaitForExit(5000)) { throw "Server did not exit" }
        # EOF can mean the server exited before teardown. Only target children
        # created during this retained process handle's lifetime, never a reused PID.
        $children = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($server.Id)" -ErrorAction Stop
        foreach ($child in $children) {
            if ($child.CreationDate -lt $Started -or $child.CreationDate -gt $server.ExitTime) { continue }
            $live = Get-Process -Id $child.ProcessId -ErrorAction SilentlyContinue
            if ($live -and $live.StartTime -le $server.ExitTime) { Stop-CoReviewProcessTree -ProcessId $live.Id }
        }
        Stop-CoReviewAppServerClient $client
        if (Test-Path $activeTurnFile) {
            $marker = Get-Content $activeTurnFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $marker.phase = "stopped"
            Write-CoReviewJson $activeTurnFile $marker
        }
    } catch {
        $script:stopForUnconfirmedTurn = $true
        $State.integrity_error = "Build termination unconfirmed: $($_.Exception.Message)"
        $script:currentGuard = $State.last_guard = @{measurement_ok=$false; passed=$false; violations=@($State.integrity_error)}
        throw $State.integrity_error
    }
}

function Update-BuildGuard {
    param($State, [string]$ExpectedHead=$meta.base_commit)
    try { $script:currentGuard = Measure-BuildCandidate $meta $pairDir $ExpectedHead }
    catch {
        $State.integrity_error = $_.Exception.Message
        $script:currentGuard = @{measurement_ok=$false; passed=$false; violations=@($State.integrity_error)}
        throw
    } finally { $State.last_guard = $script:currentGuard }
}

function Invoke-BuildDispatch {
    param($State, $Message, [int]$TimeoutSec)
    $ErrorActionPreference = "Stop"
    $fresh = Get-NormalizedPairMetadata $pairDir
    Assert-BuildMetadata $fresh $PairId
    if ((ConvertTo-Json $fresh -Depth 30) -cne (ConvertTo-Json $meta -Depth 30)) { throw "Build metadata changed during execution" }
    $phase = Get-BuildPhase $meta $State $Message
    $rules = @(Read-BuildRules $meta $State $Message)
    if (!(Test-CoReviewAppServerClientAlive $script:appServerClient)) {
        $script:appServerClient = Start-CoReviewAppServerClient -CodexBin $CodexBin -WorkingDirectory $workDir -ConnectionMode direct -BuildPairDir $pairDir
        $script:appServerLoadedThreadId = ""
    } else {
        [void](Get-CoReviewBuildServers $script:appServerClient $workDir -VerifyDisabled)
    }
    if (!$script:appServerLoadedThreadId) {
        $id = Open-CoReviewAppServerThread -Client $script:appServerClient -ExistingThreadId $State.codex_thread_id -WorkingDirectory $workDir -Sandbox read-only -Model $CodexModel -WorkspaceRoots @($meta.worktree_path)
        $State.codex_thread_id = $id
        Save-State $State
        $script:appServerLoadedThreadId = $id
    }
    if ($State.codex_thread_id -cne $script:appServerLoadedThreadId) { throw "Loaded build thread identity mismatch" }
    $prior = $State | Select-Object phase,pending_plan,approved_plan,last_ready,effective_rules,acceptance
    if (Test-Path -LiteralPath $cancelMarker) { throw "Build cancelled before dispatch" }
    if ($Message.refresh_rules -or $Message.type -eq "adjust") {
        $State.effective_rules = @($rules | Select-Object path,sha256)
        $State.pending_plan = $State.approved_plan = $State.last_ready = $null
        $State.phase = "planning"
        Save-State $State
    }
    if ($Message.type -eq "go") { $State.approved_plan = $State.pending_plan }
    if ($Message.type -eq "fix") { $State.last_ready = $null }
    $writable = $phase -eq "implementing"
    $final = $phase -eq "finalization"
    $allowed = if ($writable) { @("question","ready","blocked") } elseif ($final) { @("done","blocked") } else { @("question","plan","blocked") }
    $turn = @{
        Client=$script:appServerClient; PairId=$PairId; ThreadId=$State.codex_thread_id; MessageId=$Message.id
        WorkingDirectory=$workDir; OutboxPath=$toClaude; ActiveTurnFile=$activeTurnFile
        Model=$CodexModel; Reasoning=$CodexReasoning; TimeoutSec=$TimeoutSec; OutputSchema=Get-BuildSchema $allowed
        # Charge each flushed turn/start, even when the reply or its repair fails validation.
        OnDispatched={ $State.completed_turns++; Save-State $State }
        MaxProgressUpdates=$meta.max_progress_updates; ProgressMinIntervalSec=$meta.progress_min_interval_sec
    }
    for ($attempt = 0; $attempt -le 1; $attempt++) {
        $number = $State.completed_turns + 1
        if ($meta.max_turns -and $number -gt (Get-CoReviewTurnLimit $meta $Message.type)) { throw "Malformed build reply. No turn budget for repair." }
        if ($attempt) {
            [void](Get-CoReviewBuildServers $script:appServerClient $workDir -VerifyDisabled)
            $rules = @(Read-BuildRules $meta $State $Message)
            $turn.Repair = $true
            $turn.MaxProgressUpdates = 0
        }
        if (Test-Path -LiteralPath $cancelMarker) {
            if (!$writable) { foreach ($field in $prior.PSObject.Properties) { $State.($field.Name) = $field.Value } }
            throw "Build cancelled before dispatch"
        }
        $previous = $State.last_guard.candidate_tree
        Update-BuildGuard $State
        $before = $State.last_guard.candidate_tree
        if ($attempt -and $before -cne $previous) {
            $State.integrity_error = "Build candidate changed before format repair"
            throw $State.integrity_error
        }
        if ($final -and !$attempt) {
            if (!$State.last_guard.passed -or $before -cne $Message.candidate_tree -or $before -ceq $State.last_guard.base_tree -or
                ($State.last_ready.rule_hashes -join ',') -cne ($State.effective_rules.sha256 -join ',')) {
                return [pscustomobject]@{kind="blocked"; phase="implementing"; body="Candidate changed, empty or blocked. Request a fix and review a fresh ready."}
            }
            $State.phase = "finalization"
            $State.acceptance = @{request_id=$Message.id; ready_id=$Message.in_reply_to; tree=$before; message=$Message.commit_message
                base=$meta.base_commit; branch=$meta.worktree_branch; hashes=$State.last_ready.rule_hashes}
            Save-State $State
        }
        $turn.ChargeTo = $number
        $turn.Prompt = New-BuildEnvelope $meta $State $Message $phase $rules $number $TimeoutSec
        if ($attempt) {
            $turn.Prompt += "`nREAD-ONLY FORMAT REPAIR ONLY. Do no work or edits. Reformat your previous report as one schema object. Allowed kinds: $($allowed -join ', ')."
        }
        $readOnly = !$writable -or $attempt
        $turn.BuildPolicy = if ($readOnly) { @{type="readOnly"} } else {
            @{type="workspaceWrite"; writableRoots=@($meta.worktree_path); networkAccess=$false}
        }
        if (!$readOnly) {
            # An invalid final or interrupted turn must never make this approval reusable.
            $State.writable_request = @{id=$Message.id; action=$Message.type; in_reply_to=$Message.in_reply_to}
            Save-State $State
        }
        $failure = $null
        $finished = $false
        $started = $turn.Client.process.StartTime
        try {
            $result = Invoke-CoReviewAppServerTurn @turn
            if (Test-Path -LiteralPath $cancelMarker) { throw "Build cancelled" }
            $finished = $true
            $reply = ConvertFrom-BuildReply $result.Reply
            if ($reply -and $reply.kind -cnotin $allowed) { throw "Build protocol error. Unexpected $($reply.kind) during $phase" }
            if (!$reply -and $attempt) { throw "Malformed build reply after one read-only format repair" }
        } catch {
            $failure = $_
            if (!$finished) { $State.integrity_error = "Build execution failed. Inspect the worktree before restarting." }
            Stop-FailedBuildTurn $State $started
        }
        Update-BuildGuard $State
        if ($readOnly -and $State.last_guard.candidate_tree -cne $before) {
            $State.integrity_error = "Read-only build turn changed the candidate tree"
            $State.last_guard.passed = $false
            $State.last_guard.violations += $State.integrity_error
            throw $State.integrity_error
        }
        if ($failure) {
            if (!$writable -and !$finished -and $failure.Exception.Message -match 'timed out|cancelled') {
                # Stop and unchanged-tree verification both succeeded. Restore the original correlation.
                foreach ($field in $prior.PSObject.Properties) { $State.($field.Name) = $field.Value }
                $State.integrity_error = $null
            }
            throw $failure
        }
        if ($reply) { $State.successful_turns++ }
        if (!$State.last_guard.passed -and $reply.kind -in @("ready","done")) {
            return [pscustomobject]@{kind="blocked"; phase=$phase; body="Host guard: $($State.last_guard.violations -join ', '). $($reply.kind) $($reply.body)"}
        }
        if ($final) { [void](Read-BuildRules $meta $State $Message) }
        if (!$reply) { continue }
        return [pscustomobject]@{ kind=$reply.kind; body=$reply.body; phase=$phase }
    }
}

# The durable intent precedes any hook. Only the original dispatch can create a commit.
function Complete-BuildCommit {
    param($State, [switch]$Prepare)
    $a = $State.acceptance
    $intent = $State.commit_intent
    $root = $meta.worktree_path
    if ($intent.key -cnotmatch '^[0-9a-f]{32}$' -or $intent.reply_id -cnotmatch '^cdx-\d+$' -or
        $a.base -cne $meta.base_commit -or $a.branch -cne $meta.worktree_branch -or
        $a.request_id -cne $State.last_processed -or $a.ready_id -cne $State.last_ready.id -or
        $a.tree -cne $State.last_ready.candidate_tree -or !$State.last_guard.passed -or
        $State.last_guard.candidate_tree -cne $a.tree -or !$intent.body -or
        ($a.hashes -join ',') -cne ($State.effective_rules.sha256 -join ',')) { throw "Invalid build commit intent" }
    $prep = Join-Path $pairDir "prepare-$($intent.key)"
    $cancel = Join-Path $cancelDir "$($a.request_id).cancel"
    if ($Prepare) {
        if (Test-Path -LiteralPath $cancel) { throw "Cancelled before commit" }
        New-BuildPreparation $root $prep $a -OnStart {
            param($GitId)
            Write-CoReviewJson $activeTurnFile @{message_id=$a.request_id; build=$true; phase="committing"; commit_pid=$GitId}
        }
    }
    $sha = Get-BuildPreparedCommit $root $prep $a
    if ($State.commit_sha -and $State.commit_sha -cne $sha) { throw "Prepared SHA changed" }
    $State.commit_sha = $sha
    Save-State $State
    $head = Invoke-CoReviewGit $root @("rev-parse","HEAD")
    if ($head -ceq $a.base) {
        Update-BuildGuard $State
        if (!$State.last_guard.passed -or $State.last_guard.candidate_tree -cne $a.tree) { throw "Accepted candidate changed before publication" }
        [void](Read-BuildRules $meta $State @{})
        if (Test-Path -LiteralPath $cancel) { throw "Cancelled before branch update" }
        [void](Invoke-CoReviewGit $root @("update-ref","refs/heads/$($a.branch)",$sha,$a.base))
    } elseif ($head -cne $sha) { throw "Unexpected worker HEAD during acceptance" }

    Assert-CoReviewBuildCheckout $meta $PairId $sha
    # A crash can leave the original index at either side of the branch update.
    $indexed = Invoke-CoReviewGit $root @("write-tree")
    if ($indexed -ceq $State.last_guard.base_tree) {
        Assert-BuildIndex $meta
        [void](Invoke-CoReviewGit $root @("read-tree",$a.tree))
    } elseif ($indexed -cne $a.tree) { throw "Unexpected index during acceptance" }
    Assert-BuildCommit $root $sha $a
    Update-BuildGuard $State $sha
    if (!$State.last_guard.passed -or $State.last_guard.candidate_tree -cne $a.tree) { throw "Worktree changed during publication" }
    $State.phase = "done"
    $State.last_build_reply_id = $intent.reply_id
}

function Publish-BuildAcceptance {
    param($State, [switch]$Prepare)
    $ErrorActionPreference = "Stop"
    $a = $State.acceptance
    $intent = $State.commit_intent
    $script:currentGuard = $State.last_guard
    if (!$State.integrity_error -and $State.phase -ne "done") {
        try { Complete-BuildCommit $State -Prepare:$Prepare }
        catch {
            if ($_.Exception.Message -match "Could not stop process tree") { throw }
            $State.failed_requests++
            $State.integrity_error = "Build commit requires inspection: $($_.Exception.Message)"
        }
        Save-State $State
    }
    if (!$State.integrity_error) {
        $prep = Join-Path $pairDir "prepare-$($intent.key)"
        Assert-CoReviewBuildCheckout $meta $PairId $State.commit_sha
        Assert-BuildCommit $meta.worktree_path $State.commit_sha $a
        if ($intent.key -cmatch '^[a-f0-9]{32}$' -and (Test-Path -LiteralPath $prep)) {
            try {
                if ((Get-BuildPreparedCommit $meta.worktree_path $prep $a) -cne $State.commit_sha) { throw "Preparation changed" }
                [void](Invoke-CoReviewGit $meta.worktree_path @("worktree","remove",$prep))
            } catch { Write-Log "Retained preparation for inspection: $($_.Exception.Message)" }
        }
    }
    if (@(Get-CoReviewPendingRequestIds $toCodex $toClaude) -contains $a.request_id) {
        $result = if (!$State.integrity_error) { @{kind="done"; commit_sha=$State.commit_sha} }
        $body = if ($result) { $intent.body } else { "" }
        [void](Append-Reply (New-TerminalReply $a.request_id $body $State.integrity_error $intent.reply_id $result))
    }
    if (Test-Path $activeTurnFile) { Invoke-CoReviewFileRetry { Remove-Item -LiteralPath $activeTurnFile -Force -ErrorAction Stop } }
}

# Main loop
Write-Log "Listener started for $PairId"
$lastActivityAt = [DateTimeOffset]::Now
$retireAfterBatch = $false
$stopForUnconfirmedTurn = $false

$writer = Test-CoReviewWriter $workerMode
$saved = Get-State
$interrupted = if (Test-Path $activeTurnFile) {
    $marker = Get-Content $activeTurnFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if (!$marker.message_id) { throw "Invalid active marker" }
    $marker
}
# A clean read-only restart only needs to verify the saved terminal at its publication offset.
if (!$writer -and !$interrupted -and $saved.pending_terminal -and $null -ne $saved.terminal_offset) {
    $tail = Read-CoReviewJsonlTail $toClaude $saved.terminal_offset
    $last = $tail.records[0].value
    if ($tail.records.Count -eq 1 -and $tail.next_offset -eq $tail.file_length -and
        $last.id -ceq $saved.pending_terminal.id -and $last.in_reply_to -ceq $saved.last_processed -and
        $last.in_reply_to -ceq $saved.pending_terminal.in_reply_to -and
        $last.type -ceq $saved.pending_terminal.type -and $last.content -ceq $saved.pending_terminal.content -and
        $last.error -ceq $saved.pending_terminal.error) { $saved.pending_terminal = $null }
}
if ($writer -or $saved.pending_terminal -or $interrupted) {
    $journal = Invoke-WithCoReviewMutex "Global\co-review-$PairId-send" {
        Get-CoReviewRecovery $saved $toCodex $toClaude $interrupted -Writer:$writer
    }
    if ($journal.publish) { [void](Append-Reply $saved.pending_terminal) }
    if ($journal.advance) {
        # Outbox proves completion, but cannot reconstruct an older build's approvals.
        $saved.last_processed = $journal.advance.value.id
        $saved.inbox_offset = $journal.advance.end_offset
        $saved.completed_turns += $journal.advanced
        if ($workerMode -eq "build") { $saved.integrity_error = "Stale state requires inspection" }
        $saved | Add-Member pending_terminal $journal.terminals[$saved.last_processed] -Force
        Save-State $saved
    }
}
if ($workerMode -eq "build") {
    if ($saved.phase -eq "ended" -or $saved.pending_inspection) { throw "Build ended or inspection audit pending" }
    if ($saved.commit_intent) {
        if ($interrupted.commit_pid) {
            $gitId = [int]$interrupted.commit_pid
            if (Get-CimInstance Win32_Process -Filter "ProcessId=$gitId OR ParentProcessId=$gitId" -ErrorAction Stop) { throw "Host commit termination unconfirmed" }
        }
        Publish-BuildAcceptance $saved
        Close-CoReviewListenerResources
        exit 0
    }
    if ($saved.writable_request -and !$interrupted -and $saved.writable_request.id -ne $saved.last_processed) {
        if ($journal.next -ne $saved.writable_request.id) { throw "Unknown writable request" }
        Write-CoReviewJson $activeTurnFile @{message_id=$journal.next; phase="pre-dispatch"}
    }
    if ($saved.acceptance) {
        # No durable final handoff. Never repeat an interrupted finalization.
        $saved.integrity_error = "Interrupted finalization requires inspection"
        if (!(Test-Path $activeTurnFile)) { Write-CoReviewJson $activeTurnFile @{message_id=$saved.acceptance.request_id} }
        if ($journal.next -ne $saved.acceptance.request_id) { throw "Unknown finalization request" }
    }
}

# A hard-killed listener used to leave the current request unacknowledged. On
# restart that caused a mutating writable-worker turn to run a second time. Convert a
# stale active-turn marker into a correlated interruption error instead.
if (Test-Path -LiteralPath $activeTurnFile -PathType Leaf) {
    $preserveInterruptedMarker = $false
    $brokerStopped = $false
    try {
        $interrupted = Get-Content -LiteralPath $activeTurnFile -Raw | ConvertFrom-Json
        $interruptedId = [string]$interrupted.message_id
        if ($interruptedId -eq $saved.last_processed) { Write-Log "Recovered published $interruptedId" }
        elseif ($interruptedId -ne $journal.next) { throw "Unexpected active id" }
        elseif ([string]$interrupted.backend -eq "app-server" -and [string]$interrupted.connection_mode -eq "shared" -and [string]::IsNullOrWhiteSpace([string]$interrupted.turn_id) -and [string]$interrupted.phase -notin "shared-broker-stopped","stopped") {
            try { $brokerStopped = Stop-CoReviewAppServerBrokerSafely -CodexBin ([string]$interrupted.codex_bin) } catch {}
            if (-not $brokerStopped) {
                $preserveInterruptedMarker = $true
                throw "Could not prove termination of the ID-less shared Codex turn"
            }
        }
        if ($interruptedId -eq $journal.next) {
            if ($writer -and $interrupted.phase -notin "stopped","shared-broker-stopped","pre-dispatch" -and !$brokerStopped) {
                $serverId = [int]$interrupted.process_pid
                if (!$serverId -and !$saved.acceptance) { throw "Cannot establish termination" }
                if ($serverId -and (Get-CimInstance Win32_Process -Filter "ProcessId=$serverId OR ParentProcessId=$serverId" -ErrorAction Stop)) {
                    throw "Interrupted process or descendant may still be running"
                }
            }
            $recoveryState = $saved
            $recoveryState.last_processed = $interruptedId
            $recoveryState.inbox_offset = $journal.next_offset
            $completed = if ($null -ne $recoveryState.PSObject.Properties['completed_turns']) { [int]$recoveryState.completed_turns } else { 0 }
            if ($workerMode -eq "build") {
                if ($interrupted.charge_to) {
                    $charge = [int]$interrupted.charge_to
                    if ($charge -lt $completed -or $charge -gt $completed + 1) { throw "Inconsistent recovery charge" }
                    $recoveryState.completed_turns = $charge
                }
                try { Update-BuildGuard $recoveryState } catch {}
                $recoveryState.failed_requests++
                $recoveryState.acceptance = $null
                $recoveryState.integrity_error = "Interrupted build requires inspection"
            }
            else { $recoveryState | Add-Member -NotePropertyName completed_turns -NotePropertyValue ($completed + 1) -Force }
            # Persist the no-replay boundary before publishing a terminal
            # reply. A crash after the reply can then never re-execute the
            # interrupted request on the next restart.
            $record = New-TerminalReply $interruptedId "" "Codex turn was interrupted when the listener stopped; it was not replayed automatically."
            $recoveryState | Add-Member pending_terminal $record -Force
            Save-State $recoveryState
            [void](Append-Reply $record)
            Write-Log "Recovered interrupted $interruptedId without replaying it"
        }
    } catch {
        $preserveInterruptedMarker = $true
        Write-Log "Could not recover stale active turn: $($_.Exception.Message)"
    } finally {
        if (-not $preserveInterruptedMarker) { Invoke-CoReviewFileRetry { Remove-Item -LiteralPath $activeTurnFile -Force -ErrorAction Stop } }
    }
    if ($preserveInterruptedMarker) {
        Write-Host "[co-review] FATAL: turn recovery is unconfirmed; preserving recovery state and exiting." -ForegroundColor Red
        Close-CoReviewListenerResources
        exit 3
    }
}

$lastActivityAt = [DateTimeOffset]::Now
while ($true) {
    if (Test-Path $shutdownFile) {
        Write-Host ""
        Write-Host "[co-review] Shutdown signal received. Exiting." -ForegroundColor Yellow
        Write-Log "Shutdown signal received."
        Remove-Item $shutdownFile -ErrorAction SilentlyContinue
        break
    }

    $state = Get-State
    $newMsgs = @(Read-NewIncoming -LastId $state.last_processed -Offset ([long]$state.inbox_offset))

    if (!$newMsgs.Count -and $meta.max_turns -and $state.completed_turns -ge $meta.max_turns -and
        ($state.phase -ne "awaiting_review" -or $state.completed_turns -ge (Get-CoReviewTurnLimit $meta accept))) { break }
    if ($newMsgs.Count -eq 0 -and [int]$meta.idle_timeout_sec -gt 0) {
        $idleSeconds = ([DateTimeOffset]::Now - $lastActivityAt).TotalSeconds
        if ($idleSeconds -ge [int]$meta.idle_timeout_sec) {
            # Serialize the final recheck with request append. Closing resources
            # (including listener.pid and the writer lease) inside the send lock
            # guarantees a sender either becomes visible here or restarts us.
            $idleDecision = Invoke-WithCoReviewMutex -Name "Global\co-review-$PairId-send" -TimeoutMs 30000 -ScriptBlock {
                $freshState = Get-State
                $freshMessages = @(Read-NewIncoming -LastId $freshState.last_processed -Offset ([long]$freshState.inbox_offset))
                if ($freshMessages.Count -gt 0) {
                    return [PSCustomObject]@{ retire=$false; messages=$freshMessages }
                }
                Close-CoReviewListenerResources
                return [PSCustomObject]@{ retire=$true; messages=@() }
            }
            if ($idleDecision.retire) {
                Write-Host "[co-review] Idle timeout reached. Retiring worker." -ForegroundColor Yellow
                Write-Log "Idle timeout reached after $([int]$idleSeconds)s; listener retiring."
                break
            }
            $newMsgs = @($idleDecision.messages)
        }
    }

    foreach ($msg in $newMsgs) {
        $lastActivityAt = [DateTimeOffset]::Now
        Write-Host ""
        Write-Host ">>> Incoming from Claude: $($msg.id) ($($msg.ts))" -ForegroundColor Green
        $preview = if ($msg.content.Length -gt 200) { $msg.content.Substring(0, 200) + "... [" + ($msg.content.Length - 200) + " more chars]" } else { $msg.content }
        Write-Host $preview
        Write-Host ""
        Write-Log "Processing $($msg.id) (type=$($msg.type), $($msg.content.Length) chars)"

        $capturedSid = $null
        $capturedThreadId = $null
        $terminalContent = ""
        $terminalError = ""
        $buildResult = $null
        $script:currentGuard = $null
        $cancelMarker = Join-Path $cancelDir ([string]$msg.id + ".cancel")
        $completedTurns = if ($null -ne $state.PSObject.Properties['completed_turns']) { [int]$state.completed_turns } else { 0 }
        $maxTurns = Get-CoReviewTurnLimit $meta $msg.type
        if (Test-Path -LiteralPath $cancelMarker -PathType Leaf) {
            $terminalError = "Codex turn was cancelled before execution."
            Write-Log "Cancelled queued $($msg.id) before execution"
        } elseif ($maxTurns -gt 0 -and $completedTurns -ge $maxTurns) {
            $terminalError = "Worker turn limit reached ($maxTurns). Start a fresh worker or explicitly create one with a larger -MaxTurns value."
            Write-Log "Rejected $($msg.id): max_turns=$maxTurns"
        } elseif ($workerMode -eq "build") {
            try {
                $effectiveTimeout = if ($msg.turn_timeout_sec -gt 0) { [int]$msg.turn_timeout_sec } else { $CodexTimeoutSec }
                $buildResult = Invoke-BuildDispatch $state $msg $effectiveTimeout
                $terminalContent = $buildResult.body
            } catch {
                $terminalError = $_.Exception.Message
                if ($script:appServerClient -and $state.completed_turns -gt $completedTurns) {
                    try { Stop-FailedBuildTurn $state $script:appServerClient.process.StartTime }
                    catch { $terminalError += " $($_.Exception.Message)" }
                }
                Write-Log "Build $($msg.id) failed: $terminalError"
            }
        } elseif ($DryRun) {
            $terminalContent = "[DRY RUN] Echo of your message:`n`n$($msg.content)"
        } else {
            try {
                $effectiveModel = if ($msg.model) { [string]$msg.model } else { $CodexModel }
                $effectiveReasoning = if ($msg.reasoning) { $msg.reasoning } else { $CodexReasoning }
                $effectiveTimeout = if ($msg.turn_timeout_sec -gt 0) { [int]$msg.turn_timeout_sec } else { $CodexTimeoutSec }
                if ($msg.model -or $msg.reasoning) {
                    $capabilities = Get-CodexCapabilities -CodexBin $CodexBin
                    $selection = Resolve-CodexSelection -Capabilities $capabilities -Model $effectiveModel -Reasoning $effectiveReasoning
                    $effectiveModel = [string]$selection.model
                    $effectiveReasoning = [string]$selection.reasoning
                }
                if ($effectiveReasoning -ne $CodexReasoning) {
                    Write-Host "    [co-review] Reasoning override for $($msg.id): $effectiveReasoning (pair default: $CodexReasoning)" -ForegroundColor DarkCyan
                    Write-Log "Reasoning override on $($msg.id): $effectiveReasoning"
                }
                if ($requestedTransport -eq "auto" -and $state.codex_session_id) { $activeTransport = "legacy" }
                $envelope = New-CodexTaskEnvelope -Meta $meta -Task ([string]$msg.content)
                if ($activeTransport -eq "app-server") {
                    if (-not (Test-CoReviewAppServerClientAlive -Client $script:appServerClient)) {
                        try {
                            # Reuse a review thread's successful stdio route before probing a broker again.
                            $direct = $workerMode -eq "review" -and $state.codex_thread_id -and $state.codex_connection_mode -eq "direct"
                            $script:appServerClient = Start-CoReviewAppServerClient -CodexBin $CodexBin -WorkingDirectory $workDir -ConnectionMode "auto" -PreferDirect:$direct
                            $script:appServerLoadedThreadId = ""
                            Write-Log "Connected to Codex app-server ($($script:appServerClient.connection_mode))"
                        } catch {
                            if ($requestedTransport -eq "auto" -and !$state.codex_thread_id) {
                                Write-Log "App-server unavailable; falling back to legacy transport: $($_.Exception.Message)"
                                $activeTransport = "legacy"
                            } else { throw }
                        }
                    }
                }
                if ($activeTransport -eq "app-server") {
                    $threadId = [string]$state.codex_thread_id
                    if ([string]::IsNullOrWhiteSpace([string]$script:appServerLoadedThreadId) -or [string]$script:appServerLoadedThreadId -ne $threadId) {
                        $existingThreadId = $threadId
                        $threadId = Open-CoReviewAppServerThread -Client $script:appServerClient -ExistingThreadId $existingThreadId -WorkingDirectory $workDir -Sandbox $workerSandbox -Model $effectiveModel -WorkspaceRoots (@($workDir) + @($workerAddDirs))
                        $script:appServerLoadedThreadId = $threadId
                    }
                    if ([string]::IsNullOrWhiteSpace([string]$state.codex_thread_id)) {
                        $capturedThreadId = $threadId
                        Write-Host "    [co-review] Captured app-server thread id: $threadId" -ForegroundColor DarkCyan
                        Write-Log "Captured app-server thread_id=$threadId"
                    }
                    $result = Invoke-CoReviewAppServerTurn -Client $script:appServerClient -PairId $PairId -ThreadId $threadId -Prompt $envelope -MessageId ([string]$msg.id) -WorkingDirectory $workDir -OutboxPath $toClaude -ActiveTurnFile $activeTurnFile -Model $effectiveModel -Reasoning $effectiveReasoning -TimeoutSec $effectiveTimeout -MaxProgressUpdates ([int]$meta.max_progress_updates) -ProgressMinIntervalSec ([int]$meta.progress_min_interval_sec)
                } else {
                    if ($state.codex_thread_id) { throw "Cannot switch an established app-server thread to legacy" }
                    $sid = $state.codex_session_id
                    $result = Invoke-Codex -Prompt $envelope -SessionId $sid -Cwd $workDir -Model $effectiveModel -Reasoning $effectiveReasoning -Sandbox $workerSandbox -TimeoutSec $effectiveTimeout -Profile $workerProfile -AddDir $workerAddDirs -Search $workerSearch -ConfigOverrides $workerConfigOverrides -MessageId ([string]$msg.id) -ActiveTurnFile $activeTurnFile -ProgressStateFile $progressStateFile -MaxProgressUpdates ([int]$meta.max_progress_updates) -ProgressMinIntervalSec ([int]$meta.progress_min_interval_sec)
                }

                if ($result.ExitCode -ne 0) {
                    $stderrText = [string]$result.Stderr
                    if ($stderrText.Length -gt 8000) { $stderrText = $stderrText.Substring(0, 8000) + "`n[stderr truncated]" }
                    $partialReply = [string]$result.Reply
                    if ($partialReply.Length -gt 4000) { $partialReply = $partialReply.Substring(0, 4000) + "`n[partial output truncated]" }
                    $errText = "Codex turn exit=$($result.ExitCode). stderr:`n$stderrText"
                    if (-not [string]::IsNullOrWhiteSpace($partialReply)) { $errText += "`npartial output:`n$partialReply" }
                    Write-Host "    ERROR: $errText" -ForegroundColor Red
                    Write-Log "ERROR on $($msg.id): $errText"
                    $terminalError = $errText
                } else {
                    if ($activeTransport -eq "legacy" -and $result.SessionId -and -not $state.codex_session_id) {
                        $capturedSid = $result.SessionId
                        Write-Host "    [co-review] Captured codex session id: $capturedSid" -ForegroundColor DarkCyan
                        Write-Log "Captured session_id=$capturedSid"
                    }
                    $terminalContent = [string]$result.Reply
                }
            } catch {
                $errText = $_.Exception.Message
                Write-Host "    EXCEPTION: $errText" -ForegroundColor Red
                Write-Log "EXCEPTION on $($msg.id): $errText"
                $marker = if (Test-Path $activeTurnFile) { Get-Content $activeTurnFile -Raw -Encoding UTF8 | ConvertFrom-Json }
                if ($writer -and $marker.connection_mode -eq "direct" -and $marker.phase -ne "stopped") {
                    try {
                        $process = $script:appServerClient.process
                        if ($process -and !$process.HasExited) { Stop-CoReviewProcessTree -ProcessId $process.Id }
                        $serverId = [int]$marker.process_pid
                        if (!$serverId -or (Get-CimInstance Win32_Process -Filter "ProcessId=$serverId OR ParentProcessId=$serverId" -ErrorAction Stop)) {
                            $stopForUnconfirmedTurn = $true
                        }
                    } catch { $stopForUnconfirmedTurn = $true }
                }
                if ($errText -match '^UNCONFIRMED_SHARED_TURN:' -or ((Test-CoReviewWriter $workerMode) -and
                    $marker.connection_mode -eq "shared" -and $marker.phase -notin "stopped","shared-broker-stopped")) {
                    $stopForUnconfirmedTurn = $true
                } else {
                    $terminalError = $errText
                }
            }
        }

        if ($stopForUnconfirmedTurn) {
            Write-Log "Preserving active marker and pending request because turn termination is unconfirmed"
            break
        }

        # Commit the no-replay boundary before publishing the terminal reply or
        # clearing the recovery marker.
        $replyId = $null
        if ($workerMode -eq "build") {
            $replyId = New-ReplyId
            if ($buildResult.kind -eq "done") {
                $state.last_processed = $msg.id
                $state.inbox_offset = [long]$msg._queue_end_offset
                $state | Add-Member pending_terminal $null -Force
                $state.commit_intent = @{key=[guid]::NewGuid().ToString("N"); reply_id=$replyId; body=$buildResult.body}
                Save-State $state
                Publish-BuildAcceptance $state -Prepare
                $retireAfterBatch = $true
                break
            }
            if ($terminalError -match 'cancelled') { $state.cancelled_requests++ }
            elseif ($terminalError -and $state.completed_turns -eq $completedTurns) { $state.rejected_requests++ }
            elseif ($terminalError) { $state.failed_requests++ }
            if ($state.acceptance -and $terminalError) {
                $state.acceptance = $null
                $state.integrity_error = "Finalization failed. $terminalError"
            }
            if ($msg.type -eq "accept" -and $buildResult.kind -eq "blocked") {
                $state.acceptance = $state.last_ready = $null
                $buildResult.phase = "implementing"
            }
            if ($buildResult) { Complete-BuildReply $state $msg $buildResult $replyId }
        } else { $state = Get-State }
        $state.last_processed = $msg.id
        $state | Add-Member -NotePropertyName inbox_offset -NotePropertyValue ([long]$msg._queue_end_offset) -Force
        if ($workerMode -ne "build") { $state.completed_turns++ }
        if ($capturedSid) {
            $state | Add-Member -NotePropertyName codex_session_id -NotePropertyValue $capturedSid -Force
        }
        if ($capturedThreadId) {
            $state | Add-Member -NotePropertyName codex_thread_id -NotePropertyValue $capturedThreadId -Force
        }
        if ($workerMode -eq "review" -and !$terminalError -and $script:appServerClient -and $state.codex_thread_id) {
            $state | Add-Member codex_connection_mode $script:appServerClient.connection_mode -Force
        }
        if (!$writer) { $state | Add-Member terminal_offset (Get-Item $toClaude).Length -Force }
        $record = New-TerminalReply $msg.id $terminalContent $terminalError $replyId $buildResult
        $state | Add-Member pending_terminal $record -Force
        Save-State $state
        $rid = Append-Reply $record
        if ($DryRun) { Write-Host "<<< Replied (dry run) as $rid" -ForegroundColor Magenta }
        elseif ([string]::IsNullOrWhiteSpace($terminalError)) {
            Write-Host "<<< Replied as $rid ($($terminalContent.Length) chars)" -ForegroundColor Magenta
            Write-Log "Replied $rid for $($msg.id)"
        }
        if (Test-Path $activeTurnFile) { Invoke-CoReviewFileRetry { Remove-Item -LiteralPath $activeTurnFile -Force -ErrorAction Stop } }
        Remove-Item -LiteralPath $cancelMarker -Force -ErrorAction SilentlyContinue
        $lastActivityAt = [DateTimeOffset]::Now
        if ($maxTurns -gt 0 -and [int]$state.completed_turns -ge $maxTurns -and $state.phase -ne "awaiting_review") {
            $retireAfterBatch = $true
        }
    }

    if ($stopForUnconfirmedTurn) {
        Write-Host "[co-review] Turn termination is unconfirmed. Preserving state and exiting." -ForegroundColor Red
        break
    }

    if ($retireAfterBatch) {
        Write-Host "[co-review] Turn budget completed. Retiring worker." -ForegroundColor Yellow
        Write-Log "Turn budget completed; listener retiring."
        break
    }

    if ($newMsgs.Count -eq 0) {
        $waitMs = [Math]::Max(50, $PollIntervalSec * 1000)
        if ([int]$meta.idle_timeout_sec -gt 0) {
            $remainingIdleMs = [Math]::Max(1, ([int]$meta.idle_timeout_sec * 1000) - [int]([DateTimeOffset]::Now - $lastActivityAt).TotalMilliseconds)
            $waitMs = [Math]::Min($waitMs, $remainingIdleMs)
        }
        [void](Wait-CoReviewChannel -Signal $inboxSignal -TimeoutMilliseconds $waitMs)
    }
}

Close-CoReviewListenerResources

Write-Host ""
Write-Host "[co-review] Listener exited." -ForegroundColor DarkGray
