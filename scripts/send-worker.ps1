[CmdletBinding(DefaultParameterSetName="Inline")]
param(
    [Parameter(Mandatory=$true)][Alias("PairId")][string]$WorkerId,
    [Parameter(ParameterSetName="Inline")][string]$Message,
    [Parameter(Mandatory=$true, ParameterSetName="File")][string]$MessageFile,
    [string]$Type = "request", [string]$Model = "", [string]$Reasoning = "", [int]$TurnTimeoutSec = 0, [switch]$Queue,
    [string]$InReplyTo, [switch]$RefreshRules
)
$params = @{ InReplyTo=$InReplyTo; RefreshRules=$RefreshRules; PairId=$WorkerId; Type=$Type; Model=$Model; Reasoning=$Reasoning; TurnTimeoutSec=$TurnTimeoutSec; Queue=$Queue }
if ($PSCmdlet.ParameterSetName -eq "File") { $params.MessageFile = $MessageFile } else { $params.Message = $Message }
& (Join-Path $PSScriptRoot "send.ps1") @params
