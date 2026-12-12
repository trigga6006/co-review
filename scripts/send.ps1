# co-review: send.ps1
# Append a message from Claude into to-codex.jsonl. Prints the new message ID.
[CmdletBinding(DefaultParameterSetName="Inline")]
param(
    [Parameter(Mandatory=$true)][string]$PairId,
    [Parameter(ParameterSetName="Inline")][string]$Message,
    [Parameter(ParameterSetName="Accept")][string]$CandidateTree,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessage,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessageFile,
    [string]$Type = "request",
    [Parameter(Mandatory=$true, ParameterSetName="File")][string]$MessageFile,
    [string]$Model = "",
    # Optional per-turn overrides. Empty strings mean "use pair default".
    [string]$Reasoning = "",
    [int]$TurnTimeoutSec = 0,
    [switch]$Queue,
    [switch]$NoEnsure,
    [string]$InReplyTo, [switch]$RefreshRules
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1")

$pairDir = Get-PairDir -PairId $PairId -MustExist

$meta = Get-NormalizedPairMetadata -PairDir $pairDir
if ($meta.mode -eq "build") {
    . (Join-Path $PSScriptRoot "build.ps1")
    if ($Type -eq "accept") {
        if (!$CandidateTree) { throw "Build acceptance requires -CandidateTree and -InReplyTo" }
        if ($PSBoundParameters.ContainsKey("CommitMessage") -eq $PSBoundParameters.ContainsKey("CommitMessageFile")) {
            throw "Supply exactly one of -CommitMessage or -CommitMessageFile"
        }
        if ($PSBoundParameters.ContainsKey("CommitMessageFile")) {
            $path = (Get-Item -LiteralPath $CommitMessageFile -ErrorAction Stop).FullName
            $CommitMessage = [Text.UTF8Encoding]::new($false,$true).GetString([IO.File]::ReadAllBytes($path)).TrimStart([char]0xfeff)
        }
        $CommitMessage = ($CommitMessage -replace '\r\n?',"`n").TrimEnd([char]10) + "`n"
        $Message = "Finalize the reviewed candidate $CandidateTree read-only."
    } elseif ($PSCmdlet.ParameterSetName -eq "Accept") { throw "Commit parameters require -Type accept" }
    if ($Queue -or $Model -or $Reasoning) { throw "Build cannot queue or override its model or reasoning" }
    if ($Type -eq "task" -and !$MessageFile -and !$Message) { $Message = $meta.original_task }
} elseif ((!$Message -and !$MessageFile) -or $InReplyTo -or $RefreshRules) {
    throw "Supply Message or MessageFile. InReplyTo and RefreshRules require build mode."
}
$statePath = Join-Path $pairDir "state.json"
$limit = Get-CoReviewTurnLimit $meta $Type
if ([int]$meta.max_turns -gt 0 -and (Test-Path -LiteralPath $statePath -PathType Leaf)) {
    try {
        $turnState = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $completedTurns = if ($null -ne $turnState.PSObject.Properties["completed_turns"]) { [int]$turnState.completed_turns } else { 0 }
        if ($completedTurns -ge $limit) {
            throw "Worker $PairId reached its turn limit ($($meta.max_turns)) and has retired. Start a fresh worker for a new responsibility."
        }
    } catch {
        if ($_.Exception.Message -match "reached its turn limit") { throw }
    }
}

if ($TurnTimeoutSec -lt 0) {
    throw "TurnTimeoutSec must be greater than zero when specified"
}

$resolvedModel = $Model
$resolvedReasoning = $Reasoning
if (-not [string]::IsNullOrWhiteSpace($Model) -or -not [string]::IsNullOrWhiteSpace($Reasoning)) {
    $meta = Get-Content -LiteralPath (Join-Path $pairDir "pair.json") -Raw | ConvertFrom-Json
    $modelToValidate = if ([string]::IsNullOrWhiteSpace($Model)) { [string]$meta.codex_model } else { $Model }
    $reasoningToValidate = if ([string]::IsNullOrWhiteSpace($Reasoning)) { [string]$meta.codex_reasoning } else { $Reasoning }
    $capabilities = Get-CodexCapabilities -CodexBin ([string]$meta.codex_bin)
    $selection = Resolve-CodexSelection -Capabilities $capabilities -Model $modelToValidate -Reasoning $reasoningToValidate
    if (-not [string]::IsNullOrWhiteSpace($Model)) { $resolvedModel = [string]$selection.model }
    if (-not [string]::IsNullOrWhiteSpace($Reasoning)) { $resolvedReasoning = [string]$selection.reasoning }
}

$toCodex = Join-Path -Path $pairDir -ChildPath "to-codex.jsonl"

# Support -MessageFile for large payloads (avoid quoting hell)
if (-not [string]::IsNullOrWhiteSpace($MessageFile)) {
    if (-not (Test-Path $MessageFile)) {
        Write-Error "MessageFile not found: $MessageFile"
        exit 1
    }
    $Message = [System.IO.File]::ReadAllText($MessageFile)
}

$mutexName = "Global\co-review-$PairId-send"
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
$locked = $false
try {
    $locked = $mutex.WaitOne(30000)
    if (-not $locked) {
        Write-Error "Timed out waiting for send lock for $PairId"
        exit 2
    }

    # The journals are authoritative. This also reconciles schema-v1 state
    # and a sender crash between reserving an id and appending its request.
    $pendingIds = @(Get-CoReviewPendingRequestIds -RequestPath $toCodex -ReplyPath (Join-Path $pairDir "to-claude.jsonl"))
    $pendingCount = $pendingIds.Count
    if ([int]$meta.max_turns -gt 0) {
        $completedTurns = 0
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            try {
                $latestState = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                if ($null -ne $latestState.PSObject.Properties["completed_turns"]) { $completedTurns = [int]$latestState.completed_turns }
            } catch {}
        }
        if (($completedTurns + $pendingCount) -ge $limit) {
            throw "Worker $PairId has no unreserved turn budget remaining ($completedTurns completed, $pendingCount active or queued, limit $($meta.max_turns)). Start a fresh worker instead of queueing work that cannot run."
        }
    }
    if (-not $Queue -and $pendingCount -gt 0) {
        throw "Worker $PairId is busy or already queued ($pendingCount pending). Wait/cancel it, or pass -Queue to enqueue intentionally."
    }

    [long]$cnt = 0
    foreach ($line in @([System.IO.File]::ReadLines($toCodex))) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $existing = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ([string]$existing.id -match '^msg-(\d+)$') { $cnt = [Math]::Max($cnt, [long]$Matches[1]) }
    }
    $cnt++
    $msgId = "msg-{0:D4}" -f $cnt

    $msgObj = @{
        id = $msgId
        ts = (Get-Date).ToString("o")
        from = "claude"
        type = $Type
        content = $Message
    }
    if (-not [string]::IsNullOrWhiteSpace($resolvedModel)) { $msgObj.model = $resolvedModel }
    if (-not [string]::IsNullOrWhiteSpace($resolvedReasoning)) { $msgObj.reasoning = $resolvedReasoning }
    if ($TurnTimeoutSec -gt 0) { $msgObj.turn_timeout_sec = $TurnTimeoutSec }
    if ($meta.mode -eq "build") {
        $latestState = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ($Type -eq "accept") {
            $msgObj.candidate_tree = $CandidateTree
            $msgObj.commit_message = $CommitMessage
        }
        $msgObj.in_reply_to = $InReplyTo
        $msgObj.refresh_rules = [bool]$RefreshRules
        [void](Get-BuildPhase $meta $latestState $msgObj)
        [void](Read-BuildRules $meta $latestState $msgObj -Sending)
    }
    $msg = $msgObj | ConvertTo-Json -Compress -Depth 10

    # Append the durable request first. If the following sequence cache write
    # fails, the next sender derives the id from this journal and self-heals.
    [System.IO.File]::AppendAllText($toCodex, ($msg + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Get-CoReviewSequencePath -PairDir $pairDir -Channel "inbox"), [string]$cnt, [System.Text.UTF8Encoding]::new($false))
    Signal-CoReviewChannel -PairId $PairId -Channel "inbox"
} finally {
    if ($locked) { $mutex.ReleaseMutex() | Out-Null }
    $mutex.Dispose()
}

if (-not $NoEnsure) {
    # Ensure after the durable append. If an idle listener retired while this
    # sender was arriving, the request is already visible when recovery starts.
    $pendingAfterAppend = @(Get-CoReviewPendingRequestIds -RequestPath $toCodex -ReplyPath (Join-Path $pairDir "to-claude.jsonl"))
    if ($pendingAfterAppend -contains $msgId) {
        try {
            & (Join-Path $PSScriptRoot "ensure-pair.ps1") -PairId $PairId -Json | Out-Null
        } catch {
            # A fast final turn can publish its reply and retire between the
            # pending check and ensure. Suppress only that proven-complete race.
            $stillPending = @(Get-CoReviewPendingRequestIds -RequestPath $toCodex -ReplyPath (Join-Path $pairDir "to-claude.jsonl")) -contains $msgId
            if ($stillPending) { throw }
        }
    }
}

Write-Output $msgId
