[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][Alias("PairId")][string]$WorkerId, [string]$Since="", [switch]$Wait,
    [int]$TimeoutSec=600, [int]$PollIntervalSec=2, [string]$InReplyTo="", [switch]$IncludeProgress, [switch]$UntilFinal
)
[void]$PSBoundParameters.Remove("WorkerId")
& (Join-Path $PSScriptRoot "recv.ps1") -PairId $WorkerId @PSBoundParameters
