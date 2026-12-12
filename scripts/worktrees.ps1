# Managed Git worktree helpers for isolated Codex workhorses.

function Get-CoReviewWorktreeRoot {
    if ($env:CO_REVIEW_WORKTREE_HOME) { return [IO.Path]::GetFullPath($env:CO_REVIEW_WORKTREE_HOME) }
    return (Join-Path $env:USERPROFILE ".cc-codex-worktrees")
}

function Invoke-CoReviewGit {
    param([string]$Root, [string[]]$Arguments, [string]$Index)
    $psi = [Diagnostics.ProcessStartInfo]::new("git.exe")
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.Arguments = ($Arguments | ForEach-Object { ConvertTo-CoReviewCommandLineArgument $_ }) -join " "
    if ($Index) { $psi.EnvironmentVariables["GIT_INDEX_FILE"] = $Index }
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $errors = $proc.StandardError.ReadToEndAsync()
        $output = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { throw "git $($Arguments[0]) failed in $Root ($($errors.Result.Trim()))" }
        return $output.TrimEnd([char[]]"`r`n")
    } finally { $proc.Dispose() }
}

function Assert-CoReviewBuildCheckout {
    param($Meta, [string]$PairId)
    $root = Get-CanonicalDirectory (Join-Path (Get-CoReviewWorktreeRoot) $PairId)
    $task = Get-CanonicalDirectory (Join-Path $root $Meta.task_relative_path)
    $sourceTask = [IO.Path]::GetFullPath((Join-Path $Meta.source_repo $Meta.task_relative_path)).TrimEnd('\')
    if ($root -ne $Meta.worktree_path -or $task -ne $Meta.project_cwd -or
        $sourceTask -ne $Meta.source_project_cwd -or
        ($task -ne $root -and !$task.StartsWith("$root\")) -or
        $Meta.worktree_branch -cne "codex-worker/$PairId" -or $Meta.base_commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
        throw "Build managed worktree metadata mismatch"
    }
    $identity = (Invoke-CoReviewGit $root @("rev-parse","--path-format=absolute","--show-toplevel","--git-common-dir","HEAD")) -split '\r?\n'
    $common = Invoke-CoReviewGit $Meta.source_repo @("rev-parse","--path-format=absolute","--git-common-dir")
    if ($identity.Count -ne 3 -or (Get-CanonicalDirectory $identity[0]) -ne $root -or $identity[1] -ne $common -or
        $identity[2] -cne $Meta.base_commit -or (Invoke-CoReviewGit $root @("branch","--show-current")) -cne $Meta.worktree_branch -or
        (Get-CanonicalDirectory (Invoke-CoReviewGit $task @("rev-parse","--show-toplevel"))) -ne $root) {
        throw "Build checkout repository, branch or HEAD changed"
    }
}

function Get-CoReviewCandidateTree {
    param($Meta, [string]$PairDir)
    $index = Join-Path $PairDir ("index-" + [guid]::NewGuid().ToString("N"))
    $root = $Meta.worktree_path
    try {
        [void](Invoke-CoReviewGit $root @("read-tree",$Meta.base_commit) $index)
        [void](Invoke-CoReviewGit $root @("add","-A","--",".") $index)
        $tree = Invoke-CoReviewGit $root @("write-tree") $index
        if ($tree -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw "Invalid candidate tree" }
        return $tree
    } finally { [IO.File]::Delete($index) }
}

function Get-CoReviewGitInfo {
    param([Parameter(Mandatory=$true)][string]$Path)
    $repoRoot = Invoke-CoReviewGit $Path @("rev-parse","--show-toplevel")
    $repoRoot = [System.IO.Path]::GetFullPath([string]$repoRoot)
    $head = Invoke-CoReviewGit $repoRoot @("rev-parse","--verify","HEAD")
    $branch = Invoke-CoReviewGit $repoRoot @("branch","--show-current")
    $dirtyLines = Invoke-CoReviewGit $repoRoot @("--no-optional-locks","status","--porcelain","--untracked-files=normal")
    return [PSCustomObject]@{
        repo_root = $repoRoot
        head = [string]$head
        branch = [string]$branch
        dirty = ($dirtyLines.Length -gt 0)
    }
}

function New-CoReviewManagedWorktree {
    param(
        [Parameter(Mandatory=$true)][string]$PairId,
        [Parameter(Mandatory=$true)][string]$SourcePath,
        [switch]$AllowDirtyBase
    )
    $info = Get-CoReviewGitInfo -Path $SourcePath
    if ($info.dirty -and -not $AllowDirtyBase) {
        throw "Source repository has uncommitted changes; a new worktree would contain only committed HEAD. Serialize the worker or pass -AllowDirtyBase explicitly."
    }
    $root = Get-CoReviewWorktreeRoot
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $rootFull = [System.IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
    $worktreePath = [System.IO.Path]::GetFullPath((Join-Path $root $PairId))
    if (-not $worktreePath.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) { throw "Managed worktree path escapes root" }
    if (Test-Path -LiteralPath $worktreePath) { throw "Managed worktree already exists: $worktreePath" }
    $branch = "codex-worker/$PairId"
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & git -C $info.repo_root worktree add -b $branch $worktreePath $info.head 2>&1 | Out-Null
        $gitExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previousPreference }
    if ($gitExit -ne 0) { throw "git worktree add failed for $worktreePath" }
    return [PSCustomObject]@{
        source_repo = $info.repo_root
        worktree_path = $worktreePath
        worktree_branch = $branch
        source_head = $info.head
    }
}

function Remove-CoReviewManagedWorktree {
    param([Parameter(Mandatory=$true)][string]$SourceRepo, [Parameter(Mandatory=$true)][string]$WorktreePath)
    $rootFull = [System.IO.Path]::GetFullPath((Get-CoReviewWorktreeRoot)).TrimEnd('\') + '\'
    $targetFull = [System.IO.Path]::GetFullPath($WorktreePath)
    if (-not $targetFull.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) { throw "Refusing to remove unmanaged worktree: $targetFull" }
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & git -C $SourceRepo worktree remove --force $targetFull 2>&1 | Out-Null
        $gitExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previousPreference }
    if ($gitExit -ne 0 -and (Test-Path -LiteralPath $targetFull)) { throw "git worktree remove failed for $targetFull" }
}

function Test-CoReviewWorktreeHasChanges {
    param([Parameter(Mandatory=$true)][string]$Path)
    return (@(& git -C $Path status --porcelain --untracked-files=normal 2>$null).Count -gt 0)
}
