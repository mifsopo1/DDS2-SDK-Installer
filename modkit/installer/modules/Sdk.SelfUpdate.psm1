<#
    Sdk.SelfUpdate - keeps the installer itself current.

    The installer updated the engine, the plugins and the tools, and never itself. So a
    fixed bug stayed broken on every machine that had already downloaded it, and the only
    way out was telling people to go and re-pull by hand.

    The obvious implementation is wrong. The installer lives at modkit/installer inside
    the ENGINE repo, so `git pull` would drag in engine changes and move HEAD because
    somebody opened a window. On a developer's working checkout that is destructive
    surprise, not an update.

    So: fetch, then check out ONLY the installer path from the fetched ref.

        git fetch <remote> <branch>
        git checkout FETCH_HEAD -- modkit/installer

    HEAD does not move. Nothing outside modkit/installer is touched. It works on a sparse
    checkout, which is how people who only want the installer actually get it.

    Every failure is soft. Offline, no credentials for a private remote, not a git
    checkout at all - none of those are reasons to stop someone installing an SDK.
#>

function Get-InstallerGitContext {
    <#
      Everything needed to decide whether a self-update is even possible.
    #>
    param([Parameter(Mandatory = $true)][string]$InstallerRoot)

    $result = [pscustomobject]@{
        IsGit        = $false
        RepoRoot     = $null
        RelativePath = $null
        Remote       = $null
        Branch       = $null
        IsClean      = $false
        Reason       = $null
    }

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        $result.Reason = 'git is not installed'
        return $result
    }

    $top = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', '--show-toplevel')
    if ($top.ExitCode -ne 0 -or -not $top.Output) {
        $result.Reason = 'not a git checkout - the installer was extracted from an archive'
        return $result
    }

    $result.IsGit = $true
    $result.RepoRoot = ($top.Output.Trim() -replace '/', '\')

    # Path of the installer relative to the repo root, in git's forward-slash form.
    $full = (Resolve-Path -LiteralPath $InstallerRoot).Path
    $rel = $full.Substring($result.RepoRoot.Length).Trim('\') -replace '\\', '/'
    if (-not $rel) { $rel = '.' }
    $result.RelativePath = $rel

    $branch = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', '--abbrev-ref', 'HEAD')
    if ($branch.ExitCode -eq 0) { $result.Branch = $branch.Output.Trim() }

    $remote = Invoke-Git -RepoPath $InstallerRoot -Arguments @('remote')
    if ($remote.ExitCode -eq 0 -and $remote.Output) {
        $names = @($remote.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($names -contains 'origin') { $result.Remote = 'origin' } else { $result.Remote = $names[0] }
    }

    # Only the installer's own files matter. Someone mid-edit elsewhere in the engine repo
    # must still be able to self-update the installer.
    $status = Invoke-Git -RepoPath $InstallerRoot -Arguments @('status', '--porcelain', '--', $rel)
    $result.IsClean = ($status.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace($status.Output))
    if (-not $result.IsClean) { $result.Reason = 'you have local changes to the installer' }

    return $result
}

function Invoke-InstallerBootstrap {
    <#
      Turns a downloaded copy into a self-updating one.

      Someone who got the installer from a mod site has files, not a checkout, so
      self-update has nothing to fetch through and they are stuck re-downloading forever.
      Once they have Unreal Engine group access there is no reason for that: this clones
      the installer out of the engine repo and hands back the path to the git-backed copy,
      after which updates arrive on their own and they never need to visit GitHub again
      except to sign in.

      Cheap, despite the repo being enormous. Measured against the real remote:

          --filter=blob:none --depth 1 --no-checkout   3.3s
          + sparse-checkout of modkit/installer        4.9s total, 31.5 MB on disk

      blob:none fetches file contents on demand rather than all of history, and depth 1
      skips the history entirely. A plain clone of this repo is 42 GB of .git alone.

      Deliberately clones to its own folder rather than converting the SDK root into a
      work tree: a UnrealEngine checkout rooted at the SDK folder would report every
      unlisted engine file as deleted, which is alarming and useless.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [Parameter(Mandatory = $true)][string]$RepoUrl,
        [Parameter(Mandatory = $true)][string]$Branch,
        [string]$FolderName = 'dds2installer'
    )

    $target = Join-Path $SdkRoot $FolderName

    if (Test-Path -LiteralPath (Join-Path $target '.git')) {
        Write-Ok "Git-backed installer already present at $target"
        return (Join-Path $target 'modkit\installer')
    }
    if (Test-Path -LiteralPath $target) {
        Write-Warn "$target already exists but is not a git checkout - leaving it alone."
        return $null
    }

    Write-Info 'Fetching a git-backed copy of the installer...'
    Write-Detail 'About 30 MB. Only the installer is checked out, not the engine.'

    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $clone = Invoke-Git -Arguments @(
            'clone', '--filter=blob:none', '--no-checkout', '--depth', '1',
            '--branch', $Branch, $RepoUrl, $target)
        if ($clone.ExitCode -ne 0) {
            Write-Warn 'Could not clone the installer.'
            Write-Detail $clone.Output
            return $null
        }

        # Both halves. Checking out the installer alone leaves the config overlay missing,
        # and then every modkit cvar silently stays at its stock default.
        $sparse = Invoke-Git -RepoPath $target -Arguments @(
            'sparse-checkout', 'set', 'modkit/installer', 'modkit/sdk-overlay')
        if ($sparse.ExitCode -ne 0) {
            Write-Warn 'Could not narrow the checkout.'
            Write-Detail $sparse.Output
            return $null
        }

        $checkout = Invoke-Git -RepoPath $target -Arguments @('checkout')
        if ($checkout.ExitCode -ne 0) {
            Write-Warn 'Could not check out the installer files.'
            Write-Detail $checkout.Output
            return $null
        }
    }
    finally {
        if ($null -eq $previousPrompt) { Remove-Item Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
        else { $env:GIT_TERMINAL_PROMPT = $previousPrompt }
    }

    $installerPath = Join-Path $target 'modkit\installer'
    if (-not (Test-Path -LiteralPath (Join-Path $installerPath 'Install-DDS2SDK.ps1'))) {
        Write-Warn 'The clone finished but the installer is not where expected.'
        return $null
    }

    Write-Ok "Installer is now git-backed: $installerPath"
    Write-Detail 'From here it updates itself on launch - no more manual downloads.'
    return $installerPath
}

function Get-InstallerRevision {
    <#
      The exact commit the installer is running from.

      A version number alone is not enough to act on a bug report: several commits ship
      under one version, and "v1.1.0" does not say which. The short SHA does, and the
      dirty flag says whether what ran matches the commit at all.

      Returns $null when this is not a git checkout, which is the normal case for someone
      who extracted the SDK from an archive.
    #>
    param([Parameter(Mandatory = $true)][string]$InstallerRoot)

    # An extracted copy has no git, so fall back to the stamp New-InstallerPackage.ps1
    # writes. Without it the window shows a bare version and a bug report cannot be tied
    # to a commit - which is exactly the situation for everyone who did not clone.
    function Read-Stamp {
        $stampPath = Join-Path $InstallerRoot 'installer.stamp.json'
        if (-not (Test-Path -LiteralPath $stampPath)) { return $null }
        try {
            $s = (Get-Content -LiteralPath $stampPath -Raw) | ConvertFrom-Json
            if (-not $s.commit) { return $null }
            return [pscustomobject]@{
                Sha     = $s.commit
                Dirty   = $false
                Date    = $s.packaged
                Subject = 'packaged release'
                Display = $s.commit
            }
        }
        catch { return $null }
    }

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return (Read-Stamp) }

    $sha = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', '--short', 'HEAD')
    if ($sha.ExitCode -ne 0 -or -not $sha.Output) { return (Read-Stamp) }

    # Dirty is scoped to the installer, not the whole repo: someone mid-edit elsewhere in
    # the engine tree is still running a clean installer.
    $rel = '.'
    $top = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', '--show-toplevel')
    if ($top.ExitCode -eq 0 -and $top.Output) {
        $repoRoot = ($top.Output.Trim() -replace '/', '\')
        $full = (Resolve-Path -LiteralPath $InstallerRoot).Path
        $candidate = $full.Substring($repoRoot.Length).Trim('\') -replace '\\', '/'
        if ($candidate) { $rel = $candidate }
    }

    $status = Invoke-Git -RepoPath $InstallerRoot -Arguments @('status', '--porcelain', '--', $rel)
    $dirty = ($status.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($status.Output))

    $when = Invoke-Git -RepoPath $InstallerRoot -Arguments @('log', '-1', '--date=short', '--pretty=format:%ad')
    $subject = Invoke-Git -RepoPath $InstallerRoot -Arguments @('log', '-1', '--pretty=format:%s', '--', $rel)

    return [pscustomobject]@{
        Sha     = $sha.Output.Trim()
        Dirty   = $dirty
        Date    = $(if ($when.ExitCode -eq 0) { $when.Output.Trim() } else { $null })
        Subject = $(if ($subject.ExitCode -eq 0) { $subject.Output.Trim() } else { $null })
        Display = $(if ($dirty) { "$($sha.Output.Trim())-modified" } else { $sha.Output.Trim() })
    }
}

function Get-InstallerUpdateStatus {
    <#
      Fetches and reports how far behind the installer is. Read-only.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerRoot,
        [int]$TimeoutSeconds = 25
    )

    $ctx = Get-InstallerGitContext -InstallerRoot $InstallerRoot
    $status = [pscustomobject]@{
        Available   = $false
        Behind      = 0
        Context     = $ctx
        FetchRef    = $null
        ChangedFiles = @()
        Message     = $null
    }

    if (-not $ctx.IsGit)   { $status.Message = $ctx.Reason; return $status }
    if (-not $ctx.Remote)  { $status.Message = 'no git remote configured'; return $status }
    if (-not $ctx.Branch -or $ctx.Branch -eq 'HEAD') { $status.Message = 'detached HEAD - not tracking a branch'; return $status }

    $fetch = Invoke-Git -RepoPath $InstallerRoot -Arguments @('fetch', $ctx.Remote, $ctx.Branch)
    if ($fetch.ExitCode -ne 0) {
        # Offline, or a private remote with no credentials. Neither is an error worth
        # stopping for - the installer on disk still works.
        $status.Message = 'could not reach the remote (offline, or no access)'
        return $status
    }

    $ref = "$($ctx.Remote)/$($ctx.Branch)"
    $status.FetchRef = $ref

    # Commits on the remote that actually touch the installer. A hundred engine commits
    # are not an installer update, and offering one would be noise.
    $log = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-list', '--count', "HEAD..$ref", '--', $ctx.RelativePath)
    $behind = 0
    if ($log.ExitCode -eq 0) { [int]::TryParse($log.Output.Trim(), [ref]$behind) | Out-Null }
    $status.Behind = $behind

    if ($behind -le 0) { $status.Message = 'the installer is up to date'; return $status }

    $diff = Invoke-Git -RepoPath $InstallerRoot -Arguments @('diff', '--name-only', "HEAD..$ref", '--', $ctx.RelativePath)
    if ($diff.ExitCode -eq 0 -and $diff.Output) {
        $status.ChangedFiles = @($diff.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }

    $status.Available = $true
    $status.Message = "$behind newer commit(s) to the installer"
    return $status
}

function Get-InstallerUpdateSummary {
    <#
      The subject lines of what is being offered, so nobody is asked to accept an
      update described only as "there is an update".
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerRoot,
        [Parameter(Mandatory = $true)]$Status,
        [int]$Max = 5
    )
    if (-not $Status.Available) { return @() }
    $log = Invoke-Git -RepoPath $InstallerRoot -Arguments @(
        'log', '--no-merges', "--max-count=$Max", '--pretty=format:%s',
        "HEAD..$($Status.FetchRef)", '--', $Status.Context.RelativePath)
    if ($log.ExitCode -ne 0 -or -not $log.Output) { return @() }
    return @($log.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Invoke-InstallerSelfUpdate {
    <#
      Applies the update to the installer path only.

      git checkout <ref> -- <path> updates the working tree AND stages the change. That
      staging is deliberate here: it leaves an obvious record in `git status` of what
      moved, rather than silently rewriting files under someone. On a checkout kept only
      to run the installer it is invisible; on a working repo it is exactly what you would
      want to see.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerRoot,
        [Parameter(Mandatory = $true)]$Status
    )

    if (-not $Status.Available) { return $false }
    $ctx = $Status.Context

    if (-not $ctx.IsClean) {
        Write-Warn 'Not updating the installer - you have local changes to it.'
        Write-Detail 'Commit or stash them, then relaunch.'
        return $false
    }

    $checkout = Invoke-Git -RepoPath $InstallerRoot -Arguments @('checkout', $Status.FetchRef, '--', $ctx.RelativePath)
    if ($checkout.ExitCode -ne 0) {
        Write-Warn 'Installer update failed.'
        Write-Detail $checkout.Output
        return $false
    }

    Write-Ok "Installer updated ($($Status.Behind) commit(s))"
    foreach ($f in ($Status.ChangedFiles | Select-Object -First 8)) { Write-Detail $f }
    if ($Status.ChangedFiles.Count -gt 8) { Write-Detail "... and $($Status.ChangedFiles.Count - 8) more" }
    return $true
}

Export-ModuleMember -Function *
