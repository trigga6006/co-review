[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact="High")]
param([Parameter(Mandatory=$true)][string]$PairId, [switch]$Force)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1")
$pairDir = Get-PairDir -PairId $PairId -MustExist
$mutexName = Get-CoReviewMutexName -Scope "lifecycle" -Key $PairId
Invoke-WithCoReviewMutex -Name $mutexName -ScriptBlock {
    $meta = Get-NormalizedPairMetadata -PairDir $pairDir
    $listenerPid = $null
    if (Test-CoReviewListenerAlive -PairDir $pairDir -ListenerPid ([ref]$listenerPid)) { throw "Worker $PairId still has a live listener. Run end-pair.ps1 first." }
    if ((Test-CoReviewWriter $meta.mode) -and (Test-Path "$pairDir\active-turn.json")) { throw "Recover active writer before purge" }
    if ($Force -or $PSCmdlet.ShouldProcess($pairDir, "Delete co-review worker directory")) {
        if ((Test-CoReviewWriter $meta.mode)) { Release-WriterLease -PairId $PairId -WorkingDirectory (Get-CoReviewLeaseDirectory $meta) }
        Remove-Item -LiteralPath $pairDir -Recurse -Force
        Write-Host "[co-review] Deleted worker $PairId"
    }
}
