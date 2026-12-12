# co-review: ask.ps1
# Convenience: send a message and block until Codex replies. Prints the reply.
[CmdletBinding(DefaultParameterSetName="Inline")]
param(
    [Parameter(Mandatory=$true)][string]$PairId,
    [Parameter(ParameterSetName="Inline")][string]$Message,
    [Parameter(ParameterSetName="Accept")][string]$CandidateTree,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessage,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessageFile,
    [Parameter(Mandatory=$true, ParameterSetName="File")][string]$MessageFile,
    [string]$Type = "request",
    [int]$TimeoutSec = 600,
    [int]$PollIntervalSec = 2,
    [string]$Model = "",
    # Optional per-turn overrides. TurnTimeoutSec is separate from the wait timeout above.
    [string]$Reasoning = "",
    [int]$TurnTimeoutSec = 0,
    [switch]$RawJson,
    [switch]$Queue,
    [switch]$LeaveRunning,
    [switch]$AllowErrorReply,
    [string]$InReplyTo, [switch]$RefreshRules
)

$ErrorActionPreference = "Stop"
$scriptDir = $PSScriptRoot
. (Join-Path $scriptDir "common.ps1")
$sendPath = Join-Path $scriptDir "send.ps1"
Assert-ValidPairId -PairId $PairId
$pairDir = Get-PairDir -PairId $PairId -MustExist
$toClaude = Join-Path -Path $pairDir -ChildPath "to-claude.jsonl"
[long]$outboxOffset = 0
if (Test-Path -LiteralPath $toClaude -PathType Leaf) { $outboxOffset = (Get-Item -LiteralPath $toClaude).Length }

# Invoke send.ps1 in-process via the call operator (no subshell, no exec-policy flag).
if ($PSCmdlet.ParameterSetName -eq "Accept") {
    $params = @{}
    foreach ($key in "CandidateTree","CommitMessage","CommitMessageFile") {
        if ($PSBoundParameters.ContainsKey($key)) { $params[$key] = $PSBoundParameters[$key] }
    }
    $msgId = & $sendPath -PairId $PairId -Type $Type -InReplyTo $InReplyTo -RefreshRules:$RefreshRules @params -Model $Model -Reasoning $Reasoning -TurnTimeoutSec $TurnTimeoutSec -Queue:$Queue
} elseif ($PSCmdlet.ParameterSetName -eq "File") {
    $msgId = (& $sendPath -PairId $PairId -Type $Type -InReplyTo $InReplyTo -RefreshRules:$RefreshRules -MessageFile $MessageFile -Model $Model -Reasoning $Reasoning -TurnTimeoutSec $TurnTimeoutSec -Queue:$Queue | Select-Object -Last 1).ToString().Trim()
} else {
    $msgId = (& $sendPath -PairId $PairId -Type $Type -InReplyTo $InReplyTo -RefreshRules:$RefreshRules -Message $Message -Model $Model -Reasoning $Reasoning -TurnTimeoutSec $TurnTimeoutSec -Queue:$Queue | Select-Object -Last 1).ToString().Trim()
}
if ([string]::IsNullOrWhiteSpace($msgId)) {
    Write-Error "send.ps1 did not return a message id"
    exit 1
}

$implicitWait = !$PSBoundParameters.ContainsKey("TimeoutSec")
if ($implicitWait) { $TimeoutSec = Get-CoReviewWaitSeconds $pairDir $msgId }
Write-Host "[co-review] Sent $msgId. Waiting for Codex (timeout ${TimeoutSec}s)..." -ForegroundColor Cyan

$deadline = (Get-Date).AddSeconds($TimeoutSec)
$reply = $null
$seenProgress = @{}
$signal = Open-CoReviewSignal -PairId $PairId -Channel "outbox"

try {
    while ($true) {
        $tail = Read-CoReviewJsonlTail -Path $toClaude -Offset $outboxOffset
        $outboxOffset = [long]$tail.next_offset
        foreach ($record in @($tail.records)) {
            $obj = $record.value
            if ($null -eq $obj) { continue }
            if ($obj.in_reply_to -ne $msgId) { continue }
            if ($obj.type -eq "progress" -and -not $seenProgress.ContainsKey([string]$obj.id)) {
                $seenProgress[[string]$obj.id] = $true
                Write-Host "[co-review] Codex progress: $($obj.content)" -ForegroundColor DarkCyan
            } elseif ($obj.type -in @("response", "error")) { $reply = $obj; break }
        }
        if ($reply) { break }
        if ((Get-Date) -ge $deadline) {
            if ($implicitWait) {
                $extra = Get-CoReviewWaitSeconds $pairDir $msgId -Extension
                if ($extra -gt 0) { $deadline = (Get-Date).AddSeconds($extra); continue }
            }
            $cancelResult = $null
            $cancelError = ""
            if (-not $LeaveRunning) {
                try { $cancelResult = & (Join-Path $scriptDir "cancel-worker.ps1") -WorkerId $PairId -MessageId $msgId -Json | ConvertFrom-Json }
                catch { $cancelError = $_.Exception.Message }
            }
            $suffix = if ($LeaveRunning) {
                " The Codex turn was left running."
            } elseif (-not [string]::IsNullOrWhiteSpace($cancelError) -or [string]$cancelResult.status -eq "cancellation-unconfirmed") {
                $detail = if ([string]::IsNullOrWhiteSpace($cancelError)) { "the host has not confirmed termination" } else { $cancelError }
                " Cancellation is unconfirmed ($detail). The bounded listener remains responsible for interrupting or timing out the turn; it was not killed or reported as cancelled."
            } else {
                " Cancellation was requested to prevent hidden background work (status=$([string]$cancelResult.status))."
            }
            throw "Timeout after ${TimeoutSec}s waiting for reply to $msgId.$suffix"
        }
        $remainingMs = [int][Math]::Max(1, ($deadline - (Get-Date)).TotalMilliseconds)
        $fallbackMs = [Math]::Max(50, $PollIntervalSec * 1000)
        [void](Wait-CoReviewChannel -Signal $signal -TimeoutMilliseconds ([Math]::Min($remainingMs, $fallbackMs)))
    }
} finally { $signal.Dispose() }

if ($reply.error -and -not $AllowErrorReply) {
    throw "Codex turn $msgId failed: $($reply.error)"
} elseif ($RawJson) {
    Write-Output ($reply | ConvertTo-Json -Compress -Depth 10)
} elseif ((Get-NormalizedPairMetadata $pairDir).mode -eq "build") {
    Write-Output $reply
} else {
    Write-Host ""
    Write-Host "=== Codex reply ($($reply.id), in reply to $($reply.in_reply_to)) ===" -ForegroundColor Green
    Write-Host "ts: $($reply.ts)"
    if ($reply.error) { Write-Host "ERROR: $($reply.error)" -ForegroundColor Red }
    Write-Host ""
    Write-Output $reply.content
}
