# Managed Git worktree helpers for isolated Codex workhorses.

function Get-CoReviewWorktreeRoot {
    if ($env:CO_REVIEW_WORKTREE_HOME) { return [IO.Path]::GetFullPath($env:CO_REVIEW_WORKTREE_HOME) }
    return (Join-Path $env:USERPROFILE ".cc-codex-worktrees")
}

function Invoke-CoReviewGit {
    param([string]$Root, [string[]]$Arguments, [string]$Index, [switch]$Raw, [int]$TimeoutSec=0, [scriptblock]$OnStart)
    $psi = [Diagnostics.ProcessStartInfo]::new("git.exe")
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    # Inspection builds a temporary index without invoking repository hooks.
    if ($script:inspectionHooks) { $Arguments = @("-c","core.hooksPath=$script:inspectionHooks") + $Arguments }
    $psi.Arguments = ($Arguments | ForEach-Object { ConvertTo-CoReviewCommandLineArgument $_ }) -join " "
    if ($Index) { $psi.EnvironmentVariables["GIT_INDEX_FILE"] = $Index }
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $errors = $proc.StandardError.ReadToEndAsync()
        if ($TimeoutSec) {
            $stdout = $proc.StandardOutput.ReadToEndAsync()
            if ($OnStart) {
                try { & $OnStart $proc.Id } catch { Stop-CoReviewProcessTree -ProcessId $proc.Id; throw }
            }
            if (!$proc.WaitForExit($TimeoutSec * 1000)) {
                Stop-CoReviewProcessTree -ProcessId $proc.Id
                throw "git $($Arguments[0]) timed out after $TimeoutSec seconds"
            }
            if (!$stdout.Wait(2000) -or !$errors.Wait(2000)) { throw "git commit output did not close" }
            $output = $stdout.Result
        } elseif ($Raw) {
            $buffer = [IO.MemoryStream]::new()
            $proc.StandardOutput.BaseStream.CopyTo($buffer)
            $output = [Text.UTF8Encoding]::new($false,$true).GetString($buffer.ToArray())
        } else { $output = $proc.StandardOutput.ReadToEnd() }
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { throw "git $($Arguments[0]) failed in $Root ($($errors.Result.Trim()))" }
        if ($Raw) { return $output }
        return $output.TrimEnd([char[]]"`r`n")
    } finally { $proc.Dispose() }
}

function Assert-CoReviewBuildCheckout {
    param($Meta, [string]$PairId, [string]$ExpectedHead=$Meta.base_commit)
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
        $identity[2] -cne $ExpectedHead -or (Invoke-CoReviewGit $root @("branch","--show-current")) -cne $Meta.worktree_branch -or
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
        $dirty = Invoke-CoReviewGit $root @("diff-files","--raw","-z","--ignore-submodules=none","--") $index -Raw
        if ($dirty) { throw "Uncaptured worktree change or dirty submodule: $($dirty.Replace([char]0,[char]32))" }
        if ($tree -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw "Invalid candidate tree" }
        return $tree
    } finally { [IO.File]::Delete($index) }
}

function ConvertTo-BuildPathRegex {
    param([string]$Pattern)
    $path = $Pattern.Replace('\','/')
    if (!$path -or $path -match '//|:|(^|/)\.{1,2}(/|$)') { throw "Invalid forbidden path: $Pattern" }
    if ($path.EndsWith('/')) { $path += '**' }
    $parts = $path.TrimStart('/') -split '/'
    $expr = '\A'
    for ($i=0; $i -lt $parts.Count; $i++) {
        $part = $parts[$i]
        if ($part -eq '**') {
            if ($i -eq $parts.Count-1) { $expr += '.+' } else { $expr += '(?:[^/]+/)*' }
        } else {
            if ($part.Contains('**')) { throw "Use ** as a whole component in $Pattern" }
            $expr += [regex]::Escape($part).Replace('\*','[^/]*').Replace('\?','[^/]')
            if ($i -lt $parts.Count-1) { $expr += '/' }
        }
    }
    if ($parts[-1] -notmatch '[*?]') { $expr += '(?:/.+)?' }
    return [regex]::new($expr+'\z','IgnoreCase,CultureInvariant,Singleline',[TimeSpan]::FromSeconds(1))
}

function ConvertFrom-BuildDiff {
    param([string]$Stats, [string]$Raw, $Meta)
    $patterns = @($Meta.forbid_paths | ForEach-Object { ConvertTo-BuildPathRegex $_ })
    $modes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $entries = $Raw.Split([char]0)
    if ($entries[-1] -or $entries.Count % 2 -ne 1) { throw "Incomplete raw Git diff" }
    for ($i=0; $i -lt $entries.Count-1; $i+=2) {
        if ($entries[$i] -cnotmatch '^:(?<old>000000|100644|100755|120000|160000) (?<new>000000|100644|100755|120000|160000) ([0-9a-f]{40}|[0-9a-f]{64}) ([0-9a-f]{40}|[0-9a-f]{64}) [ADMT]\z' -or !$entries[$i+1]) {
            throw "Invalid raw Git diff"
        }
        $modes.Add($entries[$i+1],"$($Matches.old) $($Matches.new)")
    }
    $guard = [ordered]@{ measurement_ok=$true; passed=$false; additions=0L; deletions=0L; changed_lines=0L
        max_changed_lines=$Meta.max_changed_lines; binary_paths=@(); forbidden_paths=@(); mode_changes=@(); git_policy_paths=@(); violations=@() }
    $records = $Stats.Split([char]0)
    if ($records[-1]) { throw "Incomplete Git numstat" }
    for ($i=0; $i -lt $records.Count-1; $i++) {
        $add,$del,$path = $records[$i] -split '\t',3
        if (!$path -or !$modes.ContainsKey($path)) { throw "Unknown or duplicate Git numstat path: $path" }
        if ($path -match '(^|/)\.git(ignore|attributes)\z') { $guard.git_policy_paths += $path }
        $mode = $modes[$path]
        [void]$modes.Remove($path)
        if ($mode.Contains('160000')) { $guard.violations += "Submodule change: $path" }
        if (!$mode.Contains('000000') -and $mode.Substring(0,6) -ne $mode.Substring(7)) { $guard.mode_changes += $path }
        if ($add -eq '-' -and $del -eq '-') {
            $guard.binary_paths += $path
            if (!$Meta.allow_binary) { $guard.violations += "Binary change: $path" }
        } else {
            if ($add -notmatch '^[0-9]+\z' -or $del -notmatch '^[0-9]+\z') { throw "Invalid Git numstat for $path" }
            if ([long]$add -gt [long]::MaxValue - $guard.changed_lines -or [long]$del -gt [long]::MaxValue - $guard.changed_lines - [long]$add) {
                throw "Git numstat overflow"
            }
            $guard.additions += [long]$add
            $guard.deletions += [long]$del
            $guard.changed_lines = $guard.additions + $guard.deletions
        }
        foreach ($pattern in $patterns) {
            if ($pattern.IsMatch($path)) {
                $guard.forbidden_paths += $path
                $guard.violations += "Forbidden path: $path"
                break
            }
        }
        if ($path -match '(^|/)Microsoft/Windows/PowerShell/ModuleAnalysisCache(/|$)') { $guard.violations += "Cache artifact: $path" }
    }
    if ($modes.Count) { throw "Missing Git numstat records" }
    if ($Meta.max_changed_lines -and $guard.changed_lines -gt $Meta.max_changed_lines) {
        $guard.violations += "Changed lines $($guard.changed_lines) exceed limit $($Meta.max_changed_lines)"
    }
    $guard.passed = !$guard.violations.Count
    return $guard
}

function Assert-BuildIndex {
    param($Meta, [string]$Expected=$Meta.base_commit)
    $root = $Meta.worktree_path
    try {
        [void](Invoke-CoReviewGit $root @("diff-index","--cached","--quiet","--ignore-submodules=none",$Expected,"--"))
        $files = Invoke-CoReviewGit $root @("ls-files","-v","--stage","-z") -Raw
        if (!$files -or $files[-1] -ne [char]0 -or $files -cmatch '(?:\A|\x00)(?!H [0-7]{6} [0-9a-f]+ 0\t)(?=[^\x00])') {
            if ($files -or (Invoke-CoReviewGit $root @("ls-tree","-r","-z",$Expected) -Raw)) { throw "Incomplete or unexpected index entries" }
        }
    } catch { throw "Build real index changed or unreadable. $($_.Exception.Message)" }
}

function Measure-BuildCandidate {
    param($Meta, $PairDir, [string]$ExpectedHead=$Meta.base_commit)
    $root = $Meta.worktree_path
    Assert-CoReviewBuildCheckout $Meta $Meta.pair_id $ExpectedHead
    Assert-BuildIndex $Meta $ExpectedHead
    foreach ($dir in $root,$Meta.project_cwd) {
        $cache = Join-Path $dir 'Microsoft\Windows\PowerShell\ModuleAnalysisCache'
        if (Test-Path -LiteralPath $cache -ErrorAction Stop) { throw "Unexpected PowerShell cache: $cache" }
    }
    $tree = Get-CoReviewCandidateTree $Meta $PairDir
    $baseTree = Invoke-CoReviewGit $root @("rev-parse","--verify","$($Meta.base_commit)^{tree}")
    $options = @("-z","--no-renames","--no-ext-diff","--no-textconv","--no-color","--ignore-submodules=none",$Meta.base_commit,$tree,"--")
    $stats = Invoke-CoReviewGit $root (@("diff","--numstat")+$options) -Raw
    $raw = Invoke-CoReviewGit $root (@("diff","--raw","--no-abbrev")+$options) -Raw
    if ((!$raw) -ne ($baseTree -ceq $tree)) { throw "Incomplete Git comparison" }
    $guard = ConvertFrom-BuildDiff $stats $raw $Meta
    $guard.candidate_tree = $tree
    $guard.base_tree = $baseTree
    Assert-BuildIndex $Meta $ExpectedHead
    Assert-CoReviewBuildCheckout $Meta $Meta.pair_id $ExpectedHead
    return [pscustomobject]$guard
}

function New-BuildPreparation {
    param($Root, $Prep, $Acceptance, [int]$TimeoutSec=60, [scriptblock]$OnStart)
    [void](Invoke-CoReviewGit $Root @("worktree","add","--detach","--no-checkout",$Prep,$Acceptance.base))
    [void](Invoke-CoReviewGit $Prep @("read-tree","--reset","-u",$Acceptance.tree))
    if ((Invoke-CoReviewGit $Prep @("write-tree")) -cne $Acceptance.tree) { throw "Preparation tree mismatch" }
    $file = "$Prep.message"
    try {
        [IO.File]::WriteAllText($file,$Acceptance.message,[Text.UTF8Encoding]::new($false))
        [void](Invoke-CoReviewGit $Prep @("commit","--cleanup=verbatim","--file",$file) -TimeoutSec $TimeoutSec -OnStart $OnStart)
    } finally { [IO.File]::Delete($file) }
}

function Get-BuildPreparedCommit {
    param($Root, $Prep, $Acceptance)
    $common = @("rev-parse","--path-format=absolute","--git-common-dir")
    if (!(Test-Path -LiteralPath "$Prep\.git" -PathType Leaf) -or
        (Get-CanonicalDirectory (Invoke-CoReviewGit $Prep @("rev-parse","--show-toplevel"))) -ne $Prep -or
        (Invoke-CoReviewGit $Prep $common) -ne (Invoke-CoReviewGit $Root $common) -or
        (Invoke-CoReviewGit $Prep @("branch","--show-current"))) { throw "Invalid detached build preparation" }
    $sha = Invoke-CoReviewGit $Prep @("rev-parse","HEAD")
    if ($sha -ceq $Acceptance.base) { throw "Interrupted preparation has no commit. Inspect before retrying." }
    Assert-BuildCommit $Root $sha $Acceptance
    return $sha
}

function Assert-BuildCommit {
    param($Root, $Sha, $Acceptance)
    if ($Sha -cnotmatch '^(?:[a-f0-9]{40}|[a-f0-9]{64})$') { throw "Invalid commit SHA" }
    $commit = Invoke-CoReviewGit $Root @("--no-replace-objects","cat-file","commit",$Sha) -Raw
    $headers,$body = $commit -split '\n\n',2
    $parents = @($headers -split '\n' | Where-Object { $_ -clike 'parent *' })
    if (($headers -split '\n')[0] -cne "tree $($Acceptance.tree)" -or $parents.Count -ne 1 -or
        $parents[0] -cne "parent $($Acceptance.base)" -or ![string]::Equals($body,$Acceptance.message,[StringComparison]::Ordinal)) {
        throw "Prepared commit parent, tree or message differs from acceptance"
    }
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
