[CmdletBinding(DefaultParameterSetName="Inline")]
param(
    [Parameter(Mandatory=$true)][Alias("PairId")][string]$WorkerId,
    [Parameter(ParameterSetName="Inline")][string]$Message,
    [Parameter(ParameterSetName="Accept")][string]$CandidateTree,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessage,
    [Parameter(ParameterSetName="Accept")][string]$CommitMessageFile,
    [Parameter(Mandatory=$true, ParameterSetName="File")][string]$MessageFile,
    [string]$Type = "request", [int]$TimeoutSec = 600, [int]$PollIntervalSec = 2,
    [string]$Model = "", [string]$Reasoning = "", [int]$TurnTimeoutSec = 0, [switch]$RawJson,
    [switch]$Queue, [switch]$LeaveRunning, [switch]$AllowErrorReply,
    [string]$InReplyTo, [switch]$RefreshRules
)
$params = @{ InReplyTo=$InReplyTo; RefreshRules=$RefreshRules; PairId=$WorkerId; Type=$Type; TimeoutSec=$TimeoutSec; PollIntervalSec=$PollIntervalSec; Model=$Model; Reasoning=$Reasoning; TurnTimeoutSec=$TurnTimeoutSec; RawJson=$RawJson; Queue=$Queue; LeaveRunning=$LeaveRunning; AllowErrorReply=$AllowErrorReply }
if ($PSCmdlet.ParameterSetName -eq "Accept") {
    foreach ($key in "CandidateTree","CommitMessage","CommitMessageFile") {
        if ($PSBoundParameters.ContainsKey($key)) { $params[$key] = $PSBoundParameters[$key] }
    }
} elseif ($PSCmdlet.ParameterSetName -eq "File") { $params.MessageFile = $MessageFile } else { $params.Message = $Message }
if (!$PSBoundParameters.ContainsKey("TimeoutSec")) { $params.Remove("TimeoutSec") }
& (Join-Path $PSScriptRoot "ask.ps1") @params
