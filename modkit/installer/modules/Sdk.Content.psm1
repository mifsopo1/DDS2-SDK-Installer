<#
    Sdk.Content - things that come from somewhere else.

    Git-tracked plugins, the FModel viewer, the retoc asset pull, and update checks.
#>

# ---------------------------------------------------------------------------------
# Git plugins
# ---------------------------------------------------------------------------------

function ConvertTo-RepoKey {
    <#
      One spelling for one repository, so two addresses can be compared.

      https://github.com/o/r.git, https://github.com/o/r/, git@github.com:o/r.git and a URL
      carrying a token all name the same repository, and all come out as github.com/o/r.
      Only ever compared - nothing is fetched from the result.
    #>
    param([string]$Url)
    $key = "$Url".Trim().ToLowerInvariant()
    $key = $key -replace '^[a-z][a-z0-9+.-]*://', ''
    $key = $key -replace '^[^@/]+@', ''
    $key = $key -replace '^([^/:]+):', '$1/'
    $key = $key.TrimEnd('/')
    $key = $key -replace '\.git$', ''
    return $key
}

function Sync-GitPlugin {
    <#
      Clones a plugin, or fast-forwards it if it is already there.

      Nothing a modder has written is ever lost. Never force-resets, and never pulls
      anything but a fast-forward, so a diverged branch is reported rather than silently
      rewritten.

      A dirty working tree used to end the story - "47 local change(s), not updating" and
      nothing more, which leaves someone stuck on an old plugin forever with no idea
      whether they edited 47 files or a .gitattributes change re-normalised line endings
      underneath them. Now it names the files, works out which case it is, and offers:

        line-ending churn  -> discard and update (there is no work to lose)
        real edits         -> stash and update, restorable with `git stash pop`

      Both are confirmed first, and under -Unattended both default to leaving it alone.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PluginsRoot,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Branch,
        # Addresses this plugin used to be fetched from (install.config.json previousUrls).
        [string[]]$PreviousUrls,
        # Never touch a dirty working tree at all, not even to offer.
        [switch]$NoStash,
        [switch]$Assume
    )

    $target = Join-Path $PluginsRoot $Name

    if (-not (Test-Path -LiteralPath $target)) {
        Write-Info "$Name - cloning from $Url"
        $result = Invoke-Git -Arguments @('clone', '--branch', $Branch, '--recurse-submodules', $Url, $target)
        if ($result.ExitCode -ne 0) {
            Write-Fail "$Name - clone failed"
            Write-Detail $result.Output
            return [pscustomobject]@{ Name = $Name; Status = 'CloneFailed'; Detail = $result.Output }
        }

        # A clone that exits 0 proves only that git found a repository, not that it holds a
        # plugin. ElectronicNodes was fetched this way for every user and its repository has
        # never contained anything but a README, so the run printed a green tick for a plugin
        # that did not exist. Unreal only loads a folder carrying a .uplugin, so that is what
        # is checked. It is a warning, not a failure: nothing here is needed to open the project.
        $uplugin = Get-ChildItem -LiteralPath $target -Filter '*.uplugin' -File -Force -ErrorAction SilentlyContinue |
                   Select-Object -First 1
        if (-not $uplugin) {
            Write-Warn "$Name - the repository was cloned but contains no Unreal plugin"
            Write-Detail "There is no .uplugin in $target, so Unreal will not load it."
            Write-Detail "The address in install.config.json may be wrong, or the project may no longer publish its source there."
            return [pscustomobject]@{ Name = $Name; Status = 'NoPlugin'; Detail = $target }
        }

        Write-Ok "$Name - cloned ($Branch)"
        return [pscustomobject]@{ Name = $Name; Status = 'Cloned'; Detail = $null }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $target '.git'))) {
        Write-Warn "$Name - folder exists but is not a git checkout; leaving it alone"
        Write-Detail "Delete '$target' and re-run to switch it to a tracked checkout."
        return [pscustomobject]@{ Name = $Name; Status = 'NotAGitRepo'; Detail = $target }
    }

    # A plugin can move. MifBridge did: the repo this installer used to clone went private,
    # and its free DDS2 edition is published at a new address with a history of its own. A
    # checkout whose origin is a retired address can never fetch again, so every run ended in
    # "fetch failed (offline?)" - wrong about the cause, and silent about the fix. Nor is it a
    # fast-forward away, so there is nothing to update in place. Say what happened and leave
    # the copy exactly as it is: it still works, and it may hold someone's edits. Only the
    # addresses in previousUrls count, so a modder who points origin at a fork of their own
    # keeps updating as before. This runs before the dirty-tree check on purpose - offering to
    # stash someone's edits so as to update from an address that cannot answer is no offer.
    if ($PreviousUrls) {
        $origin = Invoke-Git -RepoPath $target -Arguments @('remote', 'get-url', 'origin')
        if ($origin.ExitCode -eq 0) {
            $originUrl = "$($origin.Output)".Trim()
            $originKey = ConvertTo-RepoKey $originUrl
            $retired = @($PreviousUrls | Where-Object { (ConvertTo-RepoKey $_) -eq $originKey })
            if ($retired.Count -gt 0 -and (ConvertTo-RepoKey $Url) -ne $originKey) {
                Write-Warn "$Name - it has moved, so this copy is not updated"
                Write-Detail "This copy came from: $originUrl"
                Write-Detail "$Name is now fetched from: $Url"
                Write-Detail 'Your copy is left exactly as it is, and it still works.'
                Write-Detail "To switch, move '$target' out of the Plugins folder (or delete it), then run this again."
                return [pscustomobject]@{ Name = $Name; Status = 'Moved'; Detail = $originUrl }
            }
        }
    }

    $status = Invoke-Git -RepoPath $target -Arguments @('status', '--porcelain')
    if ($status.ExitCode -ne 0) {
        Write-Fail "$Name - git status failed"
        return [pscustomobject]@{ Name = $Name; Status = 'Error'; Detail = $status.Output }
    }
    if (-not [string]::IsNullOrWhiteSpace($status.Output)) {
        $changed = @($status.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $count = $changed.Count

        # "47 local changes, not updating" and nothing else leaves someone permanently
        # stuck: they cannot tell whether they edited 47 files or whether a .gitattributes
        # change re-normalised line endings under them, and the installer whose whole job
        # is keeping things current just shrugs. Say what changed, and offer a way through
        # that does not lose anything.
        Write-Warn "$Name - $count local change(s), not updating yet"
        foreach ($c in ($changed | Select-Object -First 6)) { Write-Detail $c }
        if ($count -gt 6) { Write-Detail "... and $($count - 6) more" }

        # Looks-like-line-endings is reported, never acted on.
        #
        # An earlier version used this to offer "discard and update", on the theory that
        # line-ending churn is not work. The risk is one-sided: classify real edits as
        # churn and they are gone, and the classification rests on git's --ignore-*
        # flags behaving exactly as assumed, which testing here did not confirm. Stashing
        # costs one extra command and cannot lose anything either way, so there is one
        # path, not two.
        $substantive = Invoke-Git -RepoPath $target -Arguments @(
            'diff', '--ignore-all-space', '--ignore-blank-lines', '--ignore-cr-at-eol', '--quiet')
        $looksLikeEol = ($substantive.ExitCode -eq 0)

        if ($looksLikeEol) {
            Write-Info 'These look like line-ending changes rather than edits.'
            Write-Detail 'Usually a .gitattributes change re-normalising the working tree.'
            Write-Detail 'They are still stashed, not discarded - drop the stash later if it is noise.'
        }

        if ($NoStash) {
            Write-Detail 'Left alone (-NoStash).'
            return [pscustomobject]@{ Name = $Name; Status = 'Dirty'; Detail = $status.Output }
        }

        # One path: stash. Nothing is ever discarded, so answering yes cannot cost anyone
        # work no matter what those changes turn out to be.
        $question = "$Name - stash your $count change(s) and update? (git stash pop restores them)"
        if (-not (Confirm-Action -Question $question -Default $false -Assume:$Assume)) {
            Write-Detail 'Left alone. Stash or commit them yourself, then re-run:'
            Write-Detail "    git -C `"$target`" stash push -m ""before updating $Name"""
            return [pscustomobject]@{ Name = $Name; Status = 'Dirty'; Detail = $status.Output }
        }

        $label = "DDS2 installer - before updating $Name"
        $stash = Invoke-Git -RepoPath $target -Arguments @('stash', 'push', '--include-untracked', '-m', $label)
        if ($stash.ExitCode -ne 0) {
            Write-Warn "$Name - could not stash; leaving your changes alone"
            Write-Detail $stash.Output
            return [pscustomobject]@{ Name = $Name; Status = 'Dirty'; Detail = $stash.Output }
        }
        Write-Ok "$Name - your changes are stashed, nothing lost"
        Write-Detail "Bring them back : git -C `"$target`" stash pop"
        Write-Detail "Or drop them    : git -C `"$target`" stash drop"
    }

    $fetch = Invoke-Git -RepoPath $target -Arguments @('fetch', 'origin', $Branch, '--tags')
    if ($fetch.ExitCode -ne 0) {
        Write-Warn "$Name - fetch failed (offline?), using the local copy"
        Write-Detail $fetch.Output
        return [pscustomobject]@{ Name = $Name; Status = 'FetchFailed'; Detail = $fetch.Output }
    }

    $behind = Invoke-Git -RepoPath $target -Arguments @('rev-list', '--count', "HEAD..origin/$Branch")
    $behindCount = 0
    if ($behind.ExitCode -eq 0) { [int]::TryParse($behind.Output.Trim(), [ref]$behindCount) | Out-Null }

    if ($behindCount -eq 0) {
        Write-Ok "$Name - already up to date"
        return [pscustomobject]@{ Name = $Name; Status = 'UpToDate'; Detail = $null }
    }

    $pull = Invoke-Git -RepoPath $target -Arguments @('merge', '--ff-only', "origin/$Branch")
    if ($pull.ExitCode -ne 0) {
        Write-Warn "$Name - $behindCount commit(s) behind but cannot fast-forward (branch has diverged)"
        Write-Detail $pull.Output
        return [pscustomobject]@{ Name = $Name; Status = 'Diverged'; Detail = $pull.Output }
    }

    Invoke-Git -RepoPath $target -Arguments @('submodule', 'update', '--init', '--recursive') | Out-Null
    Write-Ok "$Name - updated ($behindCount commit(s))"
    return [pscustomobject]@{ Name = $Name; Status = 'Updated'; Detail = "$behindCount commits" }
}

function Install-BlenderAddon {
    <#
      Installs MifBridge's Blender half.

      MifBridge spans two programs: the UE plugin, and a Blender addon that talks to it
      over a local socket. Cloning the plugin only sets up one side, so the bridge sits
      there doing nothing and looks broken. This copies the addon into every compatible
      Blender on the machine.

      The addon declares its own minimum in bl_info ("blender": (4, 4, 0)), which is read
      rather than hardcoded - installing into an older Blender produces a plugin that
      fails to register with an error nobody will connect back to this installer.

      Blender still has to be told to enable it: Edit > Preferences > Add-ons > "MifBlender".
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PluginRoot,
        [Parameter(Mandatory = $true)][string]$Stamp,
        # Skips the post-install check, which launches each Blender headless for a few
        # seconds. Worth having for a scripted run; not worth defaulting to.
        [switch]$SkipVerify
    )

    # Reason, not just counts. Returning Blenders=0 for both "MifBridge has no addon" and
    # "no Blender on this PC" made the summary report "skipped (Blender not installed)" to
    # someone who had four copies of Blender installed - the detector had never run.
    $addonSource = Join-Path $PluginRoot 'tools\blender-addon\MifBlender'
    if (-not (Test-Path -LiteralPath $addonSource)) {
        Write-Info 'This MifBridge has no Blender addon - it predates the Blender half.'
        Write-Detail 'Update MifBridge (0.3.0 or newer) and re-run to set it up.'
        return [pscustomobject]@{ Installed = 0; Skipped = 0; Blenders = 0; Reason = 'NoAddonInPlugin' }
    }

    $blenders = @(Get-BlenderInstalls)
    if ($blenders.Count -eq 0) {
        Write-Info 'Blender not installed - skipping the MifBridge Blender addon.'
        Write-Detail 'Install Blender 4.4 or newer and re-run to set up that half.'
        return [pscustomobject]@{ Installed = 0; Skipped = 0; Blenders = 0; Reason = 'NoBlender' }
    }

    # Minimum version, straight from the addon.
    $minVersion = [version]'4.4'
    $init = Join-Path $addonSource '__init__.py'
    if (Test-Path -LiteralPath $init) {
        $m = [regex]::Match((Get-Content -LiteralPath $init -Raw), '"blender"\s*:\s*\(\s*(\d+)\s*,\s*(\d+)\s*,')
        if ($m.Success) { $minVersion = [version]"$($m.Groups[1].Value).$($m.Groups[2].Value)" }
    }
    Write-Detail "addon requires Blender $minVersion or newer"

    $installed = 0
    $skipped = 0
    foreach ($blender in $blenders) {
        if (-not $blender.Version -or -not $blender.AddonDir) { continue }

        if ([version]$blender.Version -lt $minVersion) {
            Write-Detail "Blender $($blender.Version) - too old for this addon, skipped"
            $skipped++
            continue
        }

        $target = Join-Path $blender.AddonDir 'MifBlender'
        try {
            if (-not (Test-Path -LiteralPath $blender.AddonDir)) {
                New-Item -ItemType Directory -Path $blender.AddonDir -Force | Out-Null
            }
            if (Test-Path -LiteralPath $target) {
                # Replace wholesale: a half-updated addon folder is worse than either version.
                $backup = "$target.pre-install-$Stamp.bak"
                if (-not (Test-Path -LiteralPath $backup)) { Move-Item -LiteralPath $target -Destination $backup -Force }
                else { Remove-Item -LiteralPath $target -Recurse -Force }
            }
            Copy-Item -LiteralPath $addonSource -Destination $target -Recurse -Force
            Write-Ok "Blender $($blender.Version) - MifBlender addon installed"
            $installed++
        }
        catch {
            Write-Warn "Blender $($blender.Version) - could not install the addon: $($_.Exception.Message)"
        }
    }

    # Ask Blender whether it can actually see the addon, rather than assuming a file copy
    # was enough.
    #
    # MifBlender is a legacy bl_info addon, so it goes in scripts/addons. Blender has been
    # moving to Extensions since 4.2 - 4.2 does not even create scripts/addons any more -
    # so legacy discovery is on borrowed time. Confirmed working on 4.4, 5.0 and 5.2 (the
    # last from a user's machine, reported by this very check). If a future Blender drops
    # legacy add-ons, copying the files still "succeeds" and the bridge silently never
    # connects: green output, dead feature. That is what this guards against.
    #
    # addon_utils.modules() is what the Add-ons preferences list is built from, so if
    # MifBlender is in it, the user can enable it.
    if ($installed -gt 0 -and -not $SkipVerify) {
        foreach ($blender in $blenders) {
            if (-not $blender.Version -or -not $blender.AddonDir) { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $blender.AddonDir 'MifBlender'))) { continue }
            try {
                $probe = "import addon_utils; print('MIFBLENDER_' + ('OK' if 'MifBlender' in [m.__name__ for m in addon_utils.modules()] else 'UNSEEN'))"
                $out = & $blender.Exe --background --factory-startup --python-expr $probe 2>&1
                if ($out -match 'MIFBLENDER_OK') {
                    Write-Detail "Blender $($blender.Version) - verified, the addon is visible"
                }
                elseif ($out -match 'MIFBLENDER_UNSEEN') {
                    Write-Warn "Blender $($blender.Version) copied the addon but does not list it"
                    Write-Detail 'This Blender has probably dropped legacy add-ons in favour of Extensions.'
                    Write-Detail 'MifBlender needs a blender_manifest.toml to install as an extension.'
                }
                # No marker at all: Blender refused to start headless. Not worth failing on.
            }
            catch { }
        }
        Write-Detail 'Enable it in Blender: Edit > Preferences > Add-ons > search "MifBlender".'
    }
    elseif ($installed -gt 0) {
        Write-Detail 'Enable it in Blender: Edit > Preferences > Add-ons > search "MifBlender".'
    }
    elseif ($skipped -gt 0) {
        Write-Warn "Blender is installed but every copy is older than $minVersion - the addon was not installed."
    }
    $reason = 'Installed'
    if ($installed -eq 0) { if ($skipped -gt 0) { $reason = 'BlenderTooOld' } else { $reason = 'NothingToDo' } }
    return [pscustomobject]@{ Installed = $installed; Skipped = $skipped; Blenders = $blenders.Count; Reason = $reason }
}

# ---------------------------------------------------------------------------------
# Update checks
# ---------------------------------------------------------------------------------

function Test-EngineRepoAccess {
    <#
      Whether this machine can reach the engine repo, and if not, why.

      Epic gates Unreal Engine source behind linking your GitHub account and accepting an
      organisation invite. It is free and takes about two minutes, and the step everyone
      misses is the last one: the invite sits unread in GitHub's notifications.

      GitHub answers 404 rather than 403 for a private repo you cannot see - deliberately,
      so you cannot probe for existence - which is why the raw failure is so unhelpful.
      Distinguishing "not in the group" from "offline" is the whole point of this.

      Costs 0.2s when access is missing, 1.1s when it is not, measured against the real
      remote. GIT_TERMINAL_PROMPT=0 matters: without it a machine with no stored
      credentials pops an interactive prompt and the installer hangs forever.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoUrl
    )

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ HasAccess = $false; Reason = 'NoGit' }
    }

    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $probe = Invoke-Git -Arguments @('ls-remote', '--heads', $RepoUrl)
    }
    finally {
        if ($null -eq $previousPrompt) { Remove-Item Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
        else { $env:GIT_TERMINAL_PROMPT = $previousPrompt }
    }

    if ($probe.ExitCode -eq 0) {
        return [pscustomobject]@{ HasAccess = $true; Reason = 'Ok' }
    }

    # Tell a missing invite apart from a dead network, because the fixes are unrelated.
    $offline = ($probe.Output -match 'Could not resolve host|unable to access|Failed to connect|timed out')
    return [pscustomobject]@{
        HasAccess = $false
        Reason    = $(if ($offline) { 'Offline' } else { 'NoGroupAccess' })
    }
}

function Show-EngineAccessGuidance {
    <#
      The two-minute fix, spelled out. Step 2 is the one people miss.
    #>
    param([string]$ReleasesUrl)

    Write-Warn 'Your GitHub account cannot see the engine repository.'
    Write-Detail 'Epic gates Unreal Engine source behind a free GitHub organisation invite:'
    Write-Detail ''
    Write-Detail '  1. Link your GitHub account:  https://www.unrealengine.com/ue-on-github'
    Write-Detail '  2. Accept the invite:         https://github.com/settings/organizations'
    Write-Detail '     ^ this is the step most people miss - it waits there unread'
    Write-Detail ''
    Write-Detail 'It takes about two minutes and costs nothing. Re-run afterwards and the'
    Write-Detail 'installer can reach the engine.'
    if ($ReleasesUrl) { Write-Detail "Releases: $ReleasesUrl" }
    Write-Detail ''
    Write-Detail 'You need this to get the ENGINE half of the SDK, and to check for newer'
    Write-Detail 'engine builds. The game-project half is a public repo, so the installer can'
    Write-Detail 'fetch that part with or without an account.'
}

function Get-EngineUpdateViaInstallerCheckout {
    <#
      Asks git about the engine repo using the installer's own checkout.

      The installer ships inside the engine repo, so if it was cloned rather than
      extracted, git already holds working credentials for a repo the REST API refuses to
      answer about anonymously. Uses them.

      Returns $null when this checkout is not the engine repo, so the caller can fall
      through to the API path.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerRoot,
        [Parameter(Mandatory = $true)][string]$Branch
    )

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $null }

    $top = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', '--show-toplevel')
    if ($top.ExitCode -ne 0) { return $null }

    $remote = Invoke-Git -RepoPath $InstallerRoot -Arguments @('remote', 'get-url', 'origin')
    if ($remote.ExitCode -ne 0 -or $remote.Output -notmatch 'UnrealEngine') { return $null }

    # ls-remote, never fetch. A `git fetch --tags` against the Unreal Engine repo pulls
    # Epic's entire tag namespace and did not finish inside seven minutes - completely
    # unacceptable in a check that runs at startup. ls-remote is one round trip, downloads
    # no objects, and measured 1.5s against the same remote.
    $remoteHead = Invoke-Git -RepoPath $InstallerRoot -Arguments @('ls-remote', 'origin', "refs/heads/$Branch")
    if ($remoteHead.ExitCode -ne 0 -or -not $remoteHead.Output) {
        return [pscustomobject]@{ Method = 'git-installer'; Known = $false; Behind = 0
            Message = 'git could not reach the engine remote (offline, or your GitHub account is not in the Unreal Engine organisation)' }
    }
    $remoteSha = ($remoteHead.Output -split '\s+')[0]

    $localHead = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-parse', 'HEAD')
    $localSha = $(if ($localHead.ExitCode -eq 0) { $localHead.Output.Trim() } else { '' })

    # Newest release tag, also without fetching.
    $tag = $null
    $tags = Invoke-Git -RepoPath $InstallerRoot -Arguments @('ls-remote', '--tags', '--refs', 'origin', 'v*')
    if ($tags.ExitCode -eq 0 -and $tags.Output) {
        $names = @($tags.Output -split "`n" |
                   ForEach-Object { if ($_ -match 'refs/tags/(\S+)$') { $Matches[1] } } |
                   Where-Object { $_ })
        # @(...) around the sort is load-bearing. Sort-Object returns a scalar when there
        # is exactly one item, and indexing [0] into a scalar STRING gives its first
        # character - so a lone "v5.3.2" tag was reported as "latest release v".
        if ($names.Count -gt 0) { $tag = @($names | Sort-Object { $_ -replace '^v','' } -Descending)[0] }
    }

    if ($remoteSha -and $localSha -and $remoteSha -eq $localSha) {
        $msg = "up to date with origin/$Branch"
        if ($tag) { $msg += " (latest release $tag)" }
        return [pscustomobject]@{ Method = 'git-installer'; Known = $true; Behind = 0; Message = $msg }
    }

    # A count needs the remote commit locally, which needs a fetch. Only offer one if the
    # object already happens to be here; otherwise report the fact without the number
    # rather than pay for a fetch nobody asked for.
    $count = 0
    $have = Invoke-Git -RepoPath $InstallerRoot -Arguments @('cat-file', '-e', "$remoteSha^{commit}")
    if ($have.ExitCode -eq 0) {
        $behind = Invoke-Git -RepoPath $InstallerRoot -Arguments @('rev-list', '--count', "HEAD..$remoteSha")
        if ($behind.ExitCode -eq 0) { [int]::TryParse($behind.Output.Trim(), [ref]$count) | Out-Null }
    }

    $msg = $(if ($count -gt 0) { "$count commit(s) behind origin/$Branch" } else { "behind origin/$Branch" })
    if ($tag) { $msg += "; latest release is $tag" }
    $msg += '. The engine itself ships as a release archive, so a newer download may be available.'
    return [pscustomobject]@{ Method = 'git-installer'; Known = $true; Behind = [Math]::Max(1, $count); Message = $msg }
}

function Get-EngineUpdateStatus {
    <#
      Two ways to answer "is my engine current", because the SDK ships both ways:

        * git checkout   -> fetch and count commits behind origin/<branch>
        * installed build -> compare the stamped version against the latest GitHub release

      The engine repo is inside the Epic GitHub organisation, so an unauthenticated
      release query can legitimately 404. That is reported as "cannot check", never as
      "up to date".
    #>
    param(
        [Parameter(Mandatory = $true)][string]$EngineRoot,
        [Parameter(Mandatory = $true)][string]$Branch,
        [Parameter(Mandatory = $true)][string]$ReleasesApi,
        [Parameter(Mandatory = $true)][string]$ReleasesUrl,
        [string]$VersionStampFile,
        # The installer's own folder. When the engine was extracted from an archive it is
        # not a git checkout, but the installer often is - and it is a checkout OF the
        # engine repo, so it already holds credentials the anonymous API does not have.
        [string]$InstallerRoot
    )

    # The installer's own checkout is the engine repo. If the engine folder itself is not
    # a git checkout - which is normal, it was extracted from an archive - fall back to
    # asking git through THAT checkout before giving up and trying the REST API.
    #
    # This matters because the engine repo is private: an unauthenticated api.github.com
    # request 404s, and the honest-but-useless "cannot reach the release feed" was being
    # shown to people whose git can reach the repo perfectly well, because they cloned
    # the installer from it minutes earlier.
    if ($InstallerRoot -and -not (Test-Path -LiteralPath (Join-Path $EngineRoot '.git'))) {
        $viaInstaller = Get-EngineUpdateViaInstallerCheckout -InstallerRoot $InstallerRoot -Branch $Branch
        if ($viaInstaller) { return $viaInstaller }
    }

    if (Test-Path -LiteralPath (Join-Path $EngineRoot '.git')) {
        $fetch = Invoke-Git -RepoPath $EngineRoot -Arguments @('fetch', 'origin', $Branch)
        if ($fetch.ExitCode -ne 0) {
            return [pscustomobject]@{ Method = 'git'; Known = $false; Behind = 0; Message = 'git fetch failed (offline, or no access to the engine remote)' }
        }
        $behind = Invoke-Git -RepoPath $EngineRoot -Arguments @('rev-list', '--count', "HEAD..origin/$Branch")
        $count = 0
        if ($behind.ExitCode -eq 0) { [int]::TryParse($behind.Output.Trim(), [ref]$count) | Out-Null }
        if ($count -eq 0) {
            return [pscustomobject]@{ Method = 'git'; Known = $true; Behind = 0; Message = "up to date with origin/$Branch" }
        }
        return [pscustomobject]@{ Method = 'git'; Known = $true; Behind = $count; Message = "$count commit(s) behind origin/$Branch - run: git -C `"$EngineRoot`" merge --ff-only origin/$Branch" }
    }

    $localVersion = $null
    if ($VersionStampFile -and (Test-Path -LiteralPath $VersionStampFile)) {
        $localVersion = (Get-Content -LiteralPath $VersionStampFile -Raw).Trim()
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $release = Invoke-RestMethod -Uri $ReleasesApi -Headers @{ 'User-Agent' = 'DDS2-SDK-Installer' } -TimeoutSec 20
        $latest = $release.tag_name
        if (-not $localVersion) {
            return [pscustomobject]@{ Method = 'release'; Known = $false; Behind = 0; Message = "latest published release is $latest; this install carries no version stamp, so it cannot be compared. Releases: $ReleasesUrl" }
        }
        if ($latest -eq $localVersion) {
            return [pscustomobject]@{ Method = 'release'; Known = $true; Behind = 0; Message = "up to date ($latest)" }
        }
        return [pscustomobject]@{ Method = 'release'; Known = $true; Behind = 1; Message = "a newer SDK is published: $latest (this install: $localVersion). Download: $ReleasesUrl" }
    }
    catch {
        return [pscustomobject]@{ Method = 'release'; Known = $false; Behind = 0; Message = "cannot reach the release feed (private repo, offline, or rate limited). Check manually: $ReleasesUrl" }
    }
}

# ---------------------------------------------------------------------------------
# FModel
# ---------------------------------------------------------------------------------

function Find-FModel {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'FModel\FModel.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\FModel\FModel.exe'),
        (Join-Path $env:APPDATA 'FModel\FModel.exe'),
        'C:\Tools\FModel\FModel.exe',
        'C:\FModel\FModel.exe'
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return [pscustomobject]@{ Found = $true; Exe = $candidate; Root = (Split-Path -Parent $candidate) }
        }
    }
    $onPath = Get-Command 'FModel.exe' -ErrorAction SilentlyContinue
    if ($onPath) {
        return [pscustomobject]@{ Found = $true; Exe = $onPath.Source; Root = (Split-Path -Parent $onPath.Source) }
    }
    return [pscustomobject]@{ Found = $false; Exe = $null; Root = $null }
}

function Get-FModelSettingsPath {
    <#
      FModel has kept its settings in both LOCALAPPDATA and APPDATA across versions.
      Prefer whichever file already exists so an existing config is edited, not shadowed.
    #>
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'FModel\AppSettings.json'),
        (Join-Path $env:APPDATA 'FModel\AppSettings.json')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $candidates[0]
}

function Set-FModelGameDirectory {
    <#
      Points FModel at the installed DDS2 paks.

      This edits a user-level config shared by every game FModel knows about, so it
      backs up first and only writes the keys it owns. UE 5.3 pak/IoStore containers
      for DDS2 are not encrypted, so no AES key is written.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PaksDir,
        [Parameter(Mandatory = $true)][string]$OutputDir,
        [Parameter(Mandatory = $true)][string]$Stamp
    )

    $settingsPath = Get-FModelSettingsPath

    $settings = $null
    if (Test-Path -LiteralPath $settingsPath) {
        Backup-File -Path $settingsPath -Stamp $Stamp | Out-Null
        try { $settings = (Get-Content -LiteralPath $settingsPath -Raw) | ConvertFrom-Json }
        catch {
            Write-Warn 'FModel AppSettings.json is not valid JSON; writing a fresh one (the original is backed up)'
            $settings = $null
        }
    }
    if (-not $settings) { $settings = [pscustomobject]@{} }

    $previous = $null
    if ($settings.PSObject.Properties.Name -contains 'GameDirectory') { $previous = $settings.GameDirectory }

    $wanted = @{
        GameDirectory   = $PaksDir
        OutputDirectory = $OutputDir
    }
    foreach ($key in $wanted.Keys) {
        if ($settings.PSObject.Properties.Name -contains $key) { $settings.$key = $wanted[$key] }
        else { $settings | Add-Member -NotePropertyName $key -NotePropertyValue $wanted[$key] }
    }

    if (-not (Test-Path -LiteralPath $OutputDir)) {
        New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    }

    Write-Utf8NoBom -Path $settingsPath -Content ($settings | ConvertTo-PrettyJson)
    if ($previous -and $previous -ne $PaksDir) {
        Write-Warn "FModel GameDirectory changed from '$previous'"
    }
    Write-Ok "FModel pointed at the DDS2 paks"
    Write-Detail $settingsPath
    return $settingsPath
}

# ---------------------------------------------------------------------------------
# Premade asset registry
# ---------------------------------------------------------------------------------

function Get-EngineVersion {
    <#
      Reads Engine\Build\Build.version. Returns "5.3" style major.minor, or $null.
    #>
    param([Parameter(Mandatory = $true)][string]$EngineRoot)
    $versionFile = Join-Path $EngineRoot 'Engine\Build\Build.version'
    if (-not (Test-Path -LiteralPath $versionFile)) { return $null }
    try {
        $v = (Get-Content -LiteralPath $versionFile -Raw) | ConvertFrom-Json
        return "$($v.MajorVersion).$($v.MinorVersion)"
    }
    catch { return $null }
}

function Find-UnrealPak {
    <#
      Locates a usable UnrealPak.exe.

      An Installed Build ships one in Engine\Binaries\Win64. A source checkout does not -
      UnrealPak is a program target that has to be compiled first, and nobody building the
      editor bothers. That made step 10 silently no-op on exactly the setup a developer
      is most likely to have, so the asset registry never got recovered and the Content
      Browser came up empty with only a warning to explain it.

      UnrealPak is a standalone pak/IoStore reader, not tied to the project, so any engine
      of a compatible version will do. Search order:

        1. the engine being installed against
        2. anything under the SDK root - the shipped Installed Build usually lives here
        3. every engine registered in HKCU (Epic's build registry)
        4. PATH

      Candidates whose engine version does not match the target's major.minor are used
      only as a last resort: a 5.1 UnrealPak reading 5.3 containers fails in ways that
      look like a corrupt install.

      Returns an object with the path and where it came from, so the log can say which
      engine's copy was borrowed.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$EngineRoot,
        [string]$SdkRoot
    )

    $wanted = Get-EngineVersion -EngineRoot $EngineRoot
    $candidates = New-Object System.Collections.ArrayList

    function Add-Candidate {
        param([string]$Exe, [string]$Source, [string]$Root)
        if (-not $Exe) { return }
        if (-not (Test-Path -LiteralPath $Exe)) { return }
        $resolved = (Resolve-Path -LiteralPath $Exe).Path
        foreach ($existing in $candidates) { if ($existing.Path -ieq $resolved) { return } }
        [void]$candidates.Add([pscustomobject]@{
            Path    = $resolved
            Source  = $Source
            Version = $(if ($Root) { Get-EngineVersion -EngineRoot $Root } else { $null })
        })
    }

    # 1. the target engine
    Add-Candidate -Exe (Join-Path $EngineRoot 'Engine\Binaries\Win64\UnrealPak.exe') `
                  -Source 'this engine' -Root $EngineRoot

    # 2. engines sitting inside the SDK root (the shipped Installed Build)
    if ($SdkRoot -and (Test-Path -LiteralPath $SdkRoot)) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $SdkRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            foreach ($probe in @($dir.FullName, (Join-Path $dir.FullName 'Windows'))) {
                Add-Candidate -Exe (Join-Path $probe 'Engine\Binaries\Win64\UnrealPak.exe') `
                              -Source "SDK folder ($($dir.Name))" -Root $probe
            }
        }
    }

    # 3. engines this machine has registered
    try {
        $builds = Get-ItemProperty -Path 'HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds' -ErrorAction Stop
        foreach ($entry in $builds.PSObject.Properties) {
            if ($entry.Name -like 'PS*') { continue }
            $root = ([string]$entry.Value) -replace '/', '\'
            if (-not (Test-Path -LiteralPath $root)) { continue }
            Add-Candidate -Exe (Join-Path $root 'Engine\Binaries\Win64\UnrealPak.exe') `
                          -Source "registered engine ($root)" -Root $root
        }
    }
    catch { }

    # 4. PATH
    $onPath = Get-Command 'UnrealPak.exe' -ErrorAction SilentlyContinue
    if ($onPath) { Add-Candidate -Exe $onPath.Source -Source 'PATH' -Root $null }

    if ($candidates.Count -eq 0) { return $null }

    # Version-matched first, then anything.
    $matched = @($candidates | Where-Object { $wanted -and $_.Version -eq $wanted })
    if ($matched.Count -gt 0) { return $matched[0] }

    $fallback = @($candidates)[0]
    return $fallback
}

function Install-PremadeAssetRegistry {
    <#
      Pulls AssetRegistry.bin out of the player's own game pak and drops it at the
      project root.

      This is the piece that makes the Content Browser show anything at all. The SDK
      cannot ship it - it is a manifest of the game's assets - but every player already
      has it inside pakchunk0-Windows.pak, so it can be recovered from files they own.

      FAssetRegistryImpl::GetPremadeAssetRegistryPaths looks for, in priority order:
        <ProjectDir>\EditorClientAssetRegistry.bin
        <ProjectDir>\AssetRegistry.bin        <- what this writes
      and the editor logs "Premade AssetRegistry loaded from ..." when it finds one.

      Without it the editor opens, mounts the paks, and shows an empty Content Browser -
      which reads as "the SDK is broken" rather than "one manifest file is missing".
    #>
    param(
        [Parameter(Mandatory = $true)][string]$UnrealPakExe,
        [Parameter(Mandatory = $true)][string]$PaksDir,
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [switch]$Force
    )

    $target = Join-Path $ProjectRoot 'AssetRegistry.bin'

    if ((Test-Path -LiteralPath $target) -and -not $Force) {
        $sizeMB = [Math]::Round((Get-Item -LiteralPath $target -Force).Length / 1MB, 1)
        Write-Ok "AssetRegistry.bin already present ($sizeMB MB)"
        Write-Detail 'Re-extract with -ForceAssetRegistry after a game update.'
        return [pscustomobject]@{ Success = $true; Path = $target; Extracted = $false }
    }

    # The registry lives in the legacy .pak next to the IoStore containers, not in the
    # .ucas, so this is UnrealPak's job rather than retoc's.
    $paks = Get-ChildItem -LiteralPath $PaksDir -Filter '*.pak' -File -Force -ErrorAction SilentlyContinue |
            Sort-Object Length -Descending
    if (-not $paks) {
        Write-Warn "No .pak files in $PaksDir - cannot recover the asset registry"
        return [pscustomobject]@{ Success = $false; Path = $null; Extracted = $false }
    }

    $scratch = Join-Path $ProjectRoot 'Intermediate\ModkitAssetRegistry'
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null

    $found = $null
    foreach ($pak in $paks) {
        Write-Detail "searching $($pak.Name)"
        $command = '"{0}" "{1}" -Extract "{2}" -Filter="*AssetRegistry.bin"' -f $UnrealPakExe, $pak.FullName, $scratch
        Invoke-Native -CommandLine $command | Out-Null

        $extracted = Get-ChildItem -LiteralPath $scratch -Recurse -File -Filter 'AssetRegistry.bin' -Force -ErrorAction SilentlyContinue |
                     Sort-Object Length -Descending | Select-Object -First 1
        if ($extracted) { $found = $extracted; break }
    }

    if (-not $found) {
        Write-Warn 'AssetRegistry.bin was not found in any game pak'
        Write-Detail 'The Content Browser will be empty. The editor still opens and the paks still mount.'
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Success = $false; Path = $null; Extracted = $false }
    }

    if (Test-Path -LiteralPath $target) { Backup-File -Path $target -Stamp $Stamp | Out-Null }
    Copy-Item -LiteralPath $found.FullName -Destination $target -Force
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue

    $sizeMB = [Math]::Round((Get-Item -LiteralPath $target -Force).Length / 1MB, 1)
    Write-Ok "AssetRegistry.bin recovered from the game paks ($sizeMB MB)"
    Write-Detail 'This is what populates the Content Browser.'
    return [pscustomobject]@{ Success = $true; Path = $target; Extracted = $true }
}

function Test-CookConfigParity {
    <#
      Compares the project's cook-critical settings against the ini the game was
      ACTUALLY cooked with, which ships inside the pak.

      A mismatch here is not cosmetic. Cooked content rendered against an editor
      configured differently from the cook is the documented cause of grey/black
      materials - a config problem that looks exactly like a renderer bug.

      The shipped ini is only ever read, and only these keys are reported. It is never
      copied into the project: the game's ini carries the developers' live BugSplat
      ClientId/ClientSecret, and those must not be propagated.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$UnrealPakExe,
        [Parameter(Mandatory = $true)][string]$PaksDir,
        [Parameter(Mandatory = $true)][string]$ProjectRoot
    )

    $keys = @('r.AllowStaticLighting', 'r.Nanite.ProjectEnabled')

    $paks = Get-ChildItem -LiteralPath $PaksDir -Filter '*.pak' -File -Force -ErrorAction SilentlyContinue |
            Sort-Object Length -Descending | Select-Object -First 1
    if (-not $paks) { return $null }

    $scratch = Join-Path $ProjectRoot 'Intermediate\ModkitCookConfig'
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null

    $command = '"{0}" "{1}" -Extract "{2}" -Filter="*/Config/DefaultEngine.ini"' -f $UnrealPakExe, $paks.FullName, $scratch
    Invoke-Native -CommandLine $command | Out-Null

    $shipped = Get-ChildItem -LiteralPath $scratch -Recurse -File -Filter 'DefaultEngine.ini' -Force -ErrorAction SilentlyContinue |
               Select-Object -First 1
    if (-not $shipped) {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    $shippedText = Get-Content -LiteralPath $shipped.FullName -Raw
    $projectIni = Join-Path $ProjectRoot 'Config\DefaultEngine.ini'
    $projectText = ''
    if (Test-Path -LiteralPath $projectIni) { $projectText = Get-Content -LiteralPath $projectIni -Raw }

    # A UE boolean cvar accepts False/True and 0/1 interchangeably. The shipped ini
    # writes "False" while the modkit overlay writes "0" - identical in effect. Comparing
    # the raw strings reports a mismatch on a perfectly correct project, and a parity
    # check that cries wolf is worse than none.
    function ConvertTo-CvarBool {
        param([string]$Value)
        if ($Value -match '^(?i:false|0|no|off)$') { return '0' }
        if ($Value -match '^(?i:true|1|yes|on)$')  { return '1' }
        return $Value
    }

    $results = New-Object System.Collections.ArrayList
    foreach ($key in $keys) {
        $pattern = [regex]::Escape($key) + '\s*=\s*(\w+)'
        $shippedMatch = [regex]::Match($shippedText, $pattern)
        $projectMatches = [regex]::Matches($projectText, $pattern)

        $shippedValue = 'not set'
        if ($shippedMatch.Success) { $shippedValue = $shippedMatch.Groups[1].Value }

        # Last assignment wins inside a UE ini, so compare against the final one.
        $projectValue = 'not set'
        if ($projectMatches.Count -gt 0) { $projectValue = $projectMatches[$projectMatches.Count - 1].Groups[1].Value }

        # "not set" on both sides means both take the engine default - still parity.
        $agree = ((ConvertTo-CvarBool $shippedValue) -ieq (ConvertTo-CvarBool $projectValue))
        [void]$results.Add([pscustomobject]@{
            Key      = $key
            Cooked   = $shippedValue
            Project  = $projectValue
            Agrees   = $agree
        })
    }

    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    return $results.ToArray()
}

# ---------------------------------------------------------------------------------
# Asset pull (retoc)
# ---------------------------------------------------------------------------------

function Find-Retoc {
    param([string]$SdkToolsDir)
    $candidates = @()
    if ($SdkToolsDir) { $candidates += (Join-Path $SdkToolsDir 'retoc.exe') }
    $candidates += @(
        (Join-Path $env:USERPROFILE '.cargo\bin\retoc.exe'),
        'C:\Tools\retoc\retoc.exe'
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    $onPath = Get-Command 'retoc.exe' -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Get-GitHubReleaseAsset {
    <#
      Resolves the download URL of a release asset without hardcoding a filename that
      upstream is free to change. Returns $null on any failure - callers treat a tool
      download as optional, never as a hard dependency.
    #>
    param([string]$ReleaseApi, [string]$Match)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $release = Invoke-RestMethod -Uri $ReleaseApi -Headers @{ 'User-Agent' = 'DDS2-SDK-Installer' } -TimeoutSec 20
        $asset = $release.assets | Where-Object { $_.name -match $Match -and $_.name -match '\.(zip|7z|exe)$' } | Select-Object -First 1
        if (-not $asset) { return $null }
        return [pscustomobject]@{ Name = $asset.name; Url = $asset.browser_download_url; Tag = $release.tag_name }
    }
    catch { return $null }
}

function Install-ToolFromGitHub {
    <#
      Downloads a release asset from a pinned official repo into <SdkRoot>\Tools.

      Only ever called when the user passed -FetchTools, and the resolved URL is printed
      before anything is fetched. The repo is fixed in install.config.json - nothing here
      follows a URL supplied by a third party.

      Returns the path to the extracted exe, or $null. Every failure is soft: these tools
      are optional, and a download problem must never take the install down with it.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseApi,
        [Parameter(Mandatory = $true)][string]$AssetMatch,
        [Parameter(Mandatory = $true)][string]$ExeName,
        [Parameter(Mandatory = $true)][string]$ToolsDir,
        [string]$DisplayName = 'tool'
    )

    $asset = Get-GitHubReleaseAsset -ReleaseApi $ReleaseApi -Match $AssetMatch
    if (-not $asset) {
        Write-Warn "Could not resolve a $DisplayName release asset (offline, or rate limited)"
        return $null
    }

    Write-Info "$DisplayName $($asset.Tag) - $($asset.Name)"
    Write-Detail $asset.Url

    $targetDir = Join-Path $ToolsDir ([System.IO.Path]::GetFileNameWithoutExtension($ExeName))
    if (-not (Test-Path -LiteralPath $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
    $download = Join-Path $targetDir $asset.Name

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $previous = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is glacial with the progress bar on
        try { Invoke-WebRequest -Uri $asset.Url -OutFile $download -UseBasicParsing -TimeoutSec 300 }
        finally { $ProgressPreference = $previous }
    }
    catch {
        Write-Warn "$DisplayName download failed: $($_.Exception.Message)"
        return $null
    }

    $hash = (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash
    Write-Detail "SHA256 $hash"

    if ($download -like '*.zip') {
        try { Expand-Archive -LiteralPath $download -DestinationPath $targetDir -Force }
        catch {
            Write-Warn "$DisplayName archive could not be extracted: $($_.Exception.Message)"
            return $null
        }
        Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
    }
    elseif ($download -like '*.7z') {
        Write-Warn "$DisplayName ships as .7z, which PowerShell cannot extract natively"
        Write-Detail "Extract it by hand into $targetDir"
        return $null
    }

    $exe = Get-ChildItem -LiteralPath $targetDir -Recurse -Filter $ExeName -Force -ErrorAction SilentlyContinue |
           Select-Object -First 1
    if (-not $exe) {
        Write-Warn "$ExeName was not found in the downloaded $DisplayName package"
        return $null
    }

    Write-Ok "$DisplayName installed to $($exe.FullName)"
    return $exe.FullName
}

function Get-SdkPresence {
    <#
      Which halves of the SDK are already on disk.

      The engine is a prebuilt Installed Build nested as <SdkRoot>\Engine\Windows\Engine,
      so the marker is Build\InstalledBuild.txt or Binaries\Win64 rather than the folder
      name - someone can call the folder anything.
    #>
    param([Parameter(Mandatory = $true)][string]$SdkRoot)

    $engine = $null
    $project = $null

    if (Test-Path -LiteralPath $SdkRoot) {
        # Depth 3 covers <Root>\Engine\Windows\Engine, which is how the archive nests it.
        $engineCandidates = @(Get-ChildItem -LiteralPath $SdkRoot -Recurse -Depth 3 -Directory -Force -ErrorAction SilentlyContinue |
                              Where-Object { $_.Name -eq 'Engine' -and
                                             ((Test-Path -LiteralPath (Join-Path $_.FullName 'Build\InstalledBuild.txt')) -or
                                              (Test-Path -LiteralPath (Join-Path $_.FullName 'Binaries\Win64'))) })
        if ($engineCandidates.Count -gt 0) { $engine = $engineCandidates[0].FullName }

        $uproj = @(Get-ChildItem -LiteralPath $SdkRoot -Recurse -Depth 2 -Filter '*.uproject' -File -Force -ErrorAction SilentlyContinue)
        if ($uproj.Count -gt 0) { $project = $uproj[0].Directory.FullName }
    }

    return [pscustomobject]@{
        EngineRoot  = $engine
        ProjectRoot = $project
        HasEngine   = [bool]$engine
        HasProject  = [bool]$project
        Complete    = ([bool]$engine -and [bool]$project)
    }
}

function Get-GitHubCredential {
    <#
      Borrows the credential git itself already uses for github.com.

      The engine has to live on a PRIVATE release - Epic's licence only allows Engine Code
      to reach other Unreal Engine licensees, and the GitHub organisation is Epic's gate
      for exactly that. Downloading from a private release therefore needs the user's own
      GitHub token, and the credential manager already holds one: the same one that let
      them clone in the first place.

      Never logged, never written to disk, never put in a URL. GIT_TERMINAL_PROMPT=0 stops
      git opening a prompt when nothing is stored, which would otherwise hang an
      unattended run forever.

      Returns $null when there is no stored credential - the caller must degrade to
      guidance rather than fail.
    #>
    param([string]$HostName = 'github.com')

    # The query goes through a temp FILE, not a pipe. Piping to `git credential fill`
    # from PowerShell fails with "refusing to work with credential missing protocol
    # field" - both the native pipe and a redirected StandardInput, regardless of
    # encoding. A redirect works. The file holds only the question (protocol and host);
    # the answer never touches disk.
    $previous = $env:GIT_TERMINAL_PROMPT
    $query = Join-Path ([System.IO.Path]::GetTempPath()) ("dds2-cred-" + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        [System.IO.File]::WriteAllText($query, "protocol=https`nhost=$HostName`n`n",
                                       (New-Object System.Text.ASCIIEncoding))

        $output = cmd /c "git credential fill < `"$query`" 2>nul"
        if ($LASTEXITCODE -ne 0 -or -not $output) { return $null }

        $line = @($output) | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
        if (-not $line) { return $null }
        $token = $line -replace '^password=', ''
        if ([string]::IsNullOrWhiteSpace($token)) { return $null }
        return $token
    }
    catch { return $null }
    finally {
        $env:GIT_TERMINAL_PROMPT = $previous
        Remove-Item -LiteralPath $query -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-GitHubAssetUrl {
    <#
      Turns a release-asset API URL into the short-lived URL that actually serves the
      bytes.

      GitHub answers an authenticated asset request with a 302 to
      release-assets.githubusercontent.com, and THAT url carries its own authorisation.
      Following the redirect by hand means the token is used once, here, and never has to
      be handed to BITS or written into a transfer job.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AssetApiUrl,
        [string]$Token
    )
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $request = [Net.HttpWebRequest]::Create($AssetApiUrl)
        $request.UserAgent = 'DDS2-SDK-Installer'
        $request.Accept = 'application/octet-stream'
        $request.AllowAutoRedirect = $false
        $request.Method = 'GET'
        if ($Token) { $request.Headers.Add('Authorization', "token $Token") }

        $response = $request.GetResponse()
        try {
            $location = $response.Headers['Location']
            if ($location) { return $location }
            # 200 rather than 302: the asset URL is directly fetchable.
            return $AssetApiUrl
        }
        finally { $response.Close() }
    }
    catch { return $null }
}

function Get-EngineDownloadPlan {
    <#
      Works out whether the packaged engine can actually be fetched, and from where.

      This is deliberately honest about the common case. The engine users need is a
      prebuilt Installed Build; sdk.engineRepo is a SOURCE fork of Unreal Engine, so
      cloning it yields ~134 GB of source and a multi-hour compile, not a usable engine.
      Unless someone has published the packaged engine as a downloadable artifact there
      is nothing to fetch, and saying so beats starting a download that cannot work.

      Returns a plan with Status:
        Direct        - a directUrl is configured
        ReleaseAssets - a release publishes matching asset(s); split parts are joined
        NotPublished  - reachable, but nothing matching is published yet
        Disabled      - turned off in config
        Unreachable   - could not ask (offline, rate limited)
    #>
    param([Parameter(Mandatory = $true)]$Config)

    $dl = $null
    if ($Config.PSObject.Properties.Name -contains 'engineDownload') { $dl = $Config.engineDownload }
    if (-not $dl -or -not $dl.enabled) {
        return [pscustomobject]@{ Status = 'Disabled'; Assets = @(); TotalBytes = 0; Tag = $null }
    }

    if ($dl.directUrl) {
        return [pscustomobject]@{
            Status = 'Direct'
            Assets = @([pscustomobject]@{ Name = [System.IO.Path]::GetFileName($dl.directUrl); Url = $dl.directUrl; Size = 0 })
            TotalBytes = 0; Tag = 'direct'
        }
    }

    if (-not $dl.releaseApi) {
        return [pscustomobject]@{ Status = 'NotPublished'; Assets = @(); TotalBytes = 0; Tag = $null }
    }

    # The engine release is private by necessity (Epic's licence), so this call is
    # authenticated when a credential exists. Anonymous still works for a public release,
    # which is what keeps this testable.
    $token = Get-GitHubCredential
    $headers = @{ 'User-Agent' = 'DDS2-SDK-Installer' }
    if ($token) { $headers['Authorization'] = "token $token" }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $release = Invoke-RestMethod -Uri $dl.releaseApi -Headers $headers -TimeoutSec 25
    }
    catch {
        # A private repo answers 404 to anyone who cannot see it, which is
        # indistinguishable from "no such repo" on purpose. Say which it probably is.
        $code = $null
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        if ($code -eq 404 -and -not $token) {
            return [pscustomobject]@{ Status = 'NeedsAccess'; Assets = @(); TotalBytes = 0; Tag = $null
                                      Detail = 'no GitHub credential, and the engine release is private' }
        }
        if ($code -eq 404) {
            return [pscustomobject]@{ Status = 'NeedsAccess'; Assets = @(); TotalBytes = 0; Tag = $null
                                      Detail = 'signed in, but this account cannot see the engine release' }
        }
        return [pscustomobject]@{ Status = 'Unreachable'; Assets = @(); TotalBytes = 0; Tag = $null
                                  Detail = $_.Exception.Message }
    }

    $pattern = $dl.assetPattern
    if (-not $pattern) { $pattern = '.' }
    # Sorted by name: split parts must be joined in order, and .001/.002 sort correctly.
    $matched = @($release.assets | Where-Object { $_.name -match $pattern } | Sort-Object name)

    if ($matched.Count -eq 0) {
        return [pscustomobject]@{ Status = 'NotPublished'; Assets = @(); TotalBytes = 0; Tag = $release.tag_name }
    }

    $total = 0
    foreach ($a in $matched) { $total += $a.size }
    return [pscustomobject]@{
        Status = 'ReleaseAssets'
        # ApiUrl is what a PRIVATE asset must be fetched through; browser_download_url
        # only works for public ones. Both are carried so the download can pick.
        Assets = @($matched | ForEach-Object {
            [pscustomobject]@{ Name = $_.name; Url = $_.browser_download_url; ApiUrl = $_.url; Size = $_.size } })
        TotalBytes = $total
        Tag = $release.tag_name
        RequiresAuth = [bool]$token
    }
}

function Invoke-EngineDownload {
    <#
      Downloads the packaged engine and extracts it into <SdkRoot>.

      BITS first, because this is tens of gigabytes over a home connection: it survives a
      dropped link and resumes rather than restarting. Invoke-WebRequest is the fallback
      when BITS is unavailable, and a part already fully downloaded is never re-fetched.

      Split parts are joined into one archive before extracting. Nothing is deleted until
      the extraction has succeeded.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Config,
        [switch]$Assume
    )

    $staging = Join-Path $SdkRoot '_enginedownload'
    if (-not (Test-Path -LiteralPath $staging)) { New-Item -ItemType Directory -Path $staging -Force | Out-Null }

    # Three things are on disk at once at the peak, not two:
    #
    #   the downloaded parts      ~8 GB
    #   the joined archive        ~8 GB   <- a SECOND full copy, made by joining
    #   the extracted engine     ~18.5 GB
    #
    # Counting only download + extracted said 27 GB when the real peak is ~34.5 GB.
    # Someone with 30 GB free would have passed the check and then run out part-way
    # through the extract - precisely the failure this check exists to prevent. Measured
    # during the first full end-to-end run, which is the only way this was ever going to
    # surface.
    # The parts are deleted once the join is verified, so the two peaks are separate:
    #   during the join     : parts + joined      = 2 x download
    #   during the extract  : joined + extracted  = download + extracted
    # The requirement is whichever is larger.
    $downloadGB = $Config.engineDownload.approxSizeGB
    if ($Plan.TotalBytes -gt 0) { $downloadGB = $Plan.TotalBytes / 1GB }

    $joinPeak = $downloadGB * 2
    if ($Plan.Assets.Count -le 1) { $joinPeak = $downloadGB }   # nothing to join
    $extractPeak = $downloadGB + $Config.engineDownload.extractsToGB

    $needGB = [math]::Round([Math]::Max($joinPeak, $extractPeak), 1)
    # -1 means the free space could not be measured, which is not the same as "no room".
    # Refusing to start an 18 GB download because a drive letter would not resolve would
    # be its own bug.
    $freeGB = Get-FreeSpaceGB -Path $SdkRoot
    if ($freeGB -lt 0) {
        Write-Warn "Could not measure free space on the drive holding $SdkRoot"
        Write-Detail "Make sure about $needGB GB is free before continuing."
    }
    else {
        Write-Info "Needs about $needGB GB free (download plus extraction); $freeGB GB available"
        if ($freeGB -lt $needGB) {
            Write-Fail "Not enough free space on the drive holding $SdkRoot"
            Write-Detail "Free up about $([math]::Round($needGB - $freeGB, 1)) GB, or choose a different drive."
            return $false
        }
    }

    # Progress is reported across ALL the parts, not per part. Five bars that each run
    # 0-100 tell you nothing about how long the whole thing has left.
    $grandTotal = $Plan.TotalBytes
    if ($grandTotal -le 0) { $grandTotal = [double]$Config.engineDownload.approxSizeGB * 1GB }
    $doneBytes = 0
    $partIndex = 0
    $startedAt = Get-Date

    $files = @()
    foreach ($asset in $Plan.Assets) {
        $partIndex++
        $dest = Join-Path $staging $asset.Name
        if ((Test-Path -LiteralPath $dest) -and $asset.Size -gt 0 -and
            ((Get-Item -LiteralPath $dest -Force).Length -eq $asset.Size)) {
            Write-Ok "$($asset.Name) - already downloaded"
            $files += $dest
            $doneBytes += $asset.Size
            continue
        }

        Write-Info "Downloading $($asset.Name)$(if ($asset.Size -gt 0) { " ($([math]::Round($asset.Size/1GB,2)) GB)" })"

        # A private release asset cannot be fetched from browser_download_url. Resolve the
        # API url once, with the token, into the short-lived URL that serves the bytes -
        # so the token is used here and never reaches BITS or a transfer job on disk.
        $source = $asset.Url
        if ($asset.PSObject.Properties.Name -contains 'ApiUrl' -and $asset.ApiUrl) {
            $token = Get-GitHubCredential
            $resolved = Resolve-GitHubAssetUrl -AssetApiUrl $asset.ApiUrl -Token $token
            if ($resolved) { $source = $resolved }
            elseif (-not $asset.Url) {
                Write-Fail "$($asset.Name) - could not resolve a download URL"
                Write-Detail 'The engine release is private; check that this account can see it.'
                return $false
            }
        }

        $ok = $false
        try {
            # Asynchronous so progress can be reported. A synchronous transfer prints
            # nothing for the four minutes a part takes, and the window cannot tell that
            # apart from a hang - the same reason the build parses UBT's [n/m] lines.
            $job = Start-BitsTransfer -Source $source -Destination $dest -Asynchronous `
                                      -Description 'DDS2 SDK engine' -ErrorAction Stop
            $lastPercent = -1
            while ($job.JobState -eq 'Connecting' -or $job.JobState -eq 'Transferring' -or
                   $job.JobState -eq 'TransientError' -or $job.JobState -eq 'Queued') {
                Start-Sleep -Milliseconds 700
                $job = Get-BitsTransfer -JobId $job.JobId -ErrorAction SilentlyContinue
                if (-not $job) { break }
                if ($job.BytesTotal -le 0) { continue }

                $partDone = $job.BytesTransferred
                $overall = ($doneBytes + $partDone) / $grandTotal
                $percent = [math]::Floor($overall * 100)
                if ($percent -eq $lastPercent) { continue }
                $lastPercent = $percent

                $elapsed = ((Get-Date) - $startedAt).TotalSeconds
                $rate = 0
                if ($elapsed -gt 0) { $rate = (($doneBytes + $partDone) / 1MB) / $elapsed }
                $etaText = ''
                if ($rate -gt 0.1) {
                    $remainMB = ($grandTotal - $doneBytes - $partDone) / 1MB
                    $etaText = ", about $([math]::Ceiling($remainMB / $rate / 60)) min left"
                }
                Write-Progressive -Percent $percent -Text ("Downloading part $partIndex of $($Plan.Assets.Count) - " +
                    "$([math]::Round(($doneBytes + $partDone)/1GB,2)) of $([math]::Round($grandTotal/1GB,2)) GB " +
                    "at $([math]::Round($rate,1)) MB/s$etaText")
            }

            if ($job -and $job.JobState -eq 'Transferred') {
                Complete-BitsTransfer -BitsJob $job   # renames the .tmp into place
                $ok = $true
            }
            else {
                $state = 'gone'
                if ($job) { $state = $job.JobState; Remove-BitsTransfer -BitsJob $job -ErrorAction SilentlyContinue }
                throw "BITS ended in state '$state'"
            }
        }
        catch {
            Write-Detail "BITS unavailable ($($_.Exception.Message)); falling back to a direct download"
            try {
                $previous = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try { Invoke-WebRequest -Uri $source -OutFile $dest -UseBasicParsing -TimeoutSec 7200 }
                finally { $ProgressPreference = $previous }
                $ok = $true
            }
            catch { Write-Fail "$($asset.Name) - download failed: $($_.Exception.Message)" }
        }
        if (-not $ok) { return $false }
        $files += $dest
        if ($asset.Size -gt 0) { $doneBytes += $asset.Size }
        else { $doneBytes = (Get-Item -LiteralPath $dest -Force).Length }
    }
    Write-Progressive -Percent 100 -Text 'Download complete'

    # Split parts arrive as several files and must be joined before anything can read them.
    $archive = $files[0]
    if ($files.Count -gt 1) {
        Write-Info "Joining $($files.Count) parts into one archive"
        $joined = Join-Path $staging 'engine-joined.zip'
        try {
            $out = [System.IO.File]::Create($joined)
            try {
                $written = 0
                $joinIndex = 0
                foreach ($f in $files) {
                    $joinIndex++
                    $in = [System.IO.File]::OpenRead($f)
                    try {
                        $in.CopyTo($out)
                        $written += $in.Length
                    }
                    finally { $in.Dispose() }
                    Write-Progressive -Percent ([math]::Floor(100 * $joinIndex / $files.Count)) `
                                      -Text "Joining part $joinIndex of $($files.Count) - $([math]::Round($written/1GB,2)) GB"
                }
            }
            finally { $out.Dispose() }
        }
        catch {
            Write-Fail "Could not join the parts: $($_.Exception.Message)"
            return $false
        }

        # The joined file now holds exactly what the parts held, so keeping both through
        # the extract wastes ~8 GB at the very moment disk pressure is highest. Verified
        # by size before anything is deleted; if the join came up short the parts stay
        # put, because re-downloading 8 GB is a far worse outcome than wasting space.
        $expected = ($files | ForEach-Object { (Get-Item -LiteralPath $_ -Force).Length } |
                     Measure-Object -Sum).Sum
        $actual = (Get-Item -LiteralPath $joined -Force).Length
        if ($actual -eq $expected) {
            foreach ($f in $files) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
            Write-Detail "Joined $([math]::Round($actual/1GB,2)) GB; parts removed to free space for extracting."
        }
        else {
            Write-Warn "Joined archive is $([math]::Round($actual/1GB,2)) GB but the parts total $([math]::Round($expected/1GB,2)) GB"
            Write-Detail 'Keeping the parts so nothing has to be downloaded again.'
        }

        $archive = $joined
    }

    # 7-Zip when it is there, for anything. Expand-Archive on an 8 GB archive holding a
    # whole engine is measured in "go and do something else", and 7-Zip is dramatically
    # faster - but it is a preference, never a requirement, unless the archive is .7z
    # which PowerShell genuinely cannot read.
    $seven = @('C:\Program Files\7-Zip\7z.exe', 'C:\Program Files (x86)\7-Zip\7z.exe') |
             Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

    if ($seven) {
        Write-Info "Extracting into $SdkRoot with 7-Zip - this takes a while for an engine"
        # -bsp1 puts 7-Zip's own percentage on stdout, which Invoke-Native streams
        # straight through to the log and the window's bar.
        Write-Progressive -Percent -1 -Text 'Extracting the engine'
        $exit = Invoke-Native -CommandLine "`"$seven`" x `"$archive`" `"-o$SdkRoot`" -y -bsp1"
        if ($exit -ne 0) { Write-Fail "7-Zip failed (exit $exit)"; return $false }
    }
    elseif ($archive -like '*.7z') {
        Write-Fail 'The engine ships as .7z and 7-Zip is not installed'
        Write-Detail "Install 7-Zip from https://www.7-zip.org, or extract $archive into $SdkRoot by hand."
        Write-Detail 'The download is kept, so installing 7-Zip and re-running costs nothing.'
        return $false
    }
    else {
        # bsdtar has shipped in Windows since 10 1803 and reads zip through libarchive,
        # including Zip64. It is dramatically faster than Expand-Archive, which walks an
        # 8 GB engine archive at a pace best described in coffee breaks - and it needs no
        # download, so it beats asking someone to go and install 7-Zip first.
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path -LiteralPath $tar) {
            Write-Info "Extracting into $SdkRoot with tar - this takes a while for an engine"
            Write-Progressive -Percent -1 -Text 'Extracting the engine'
            $exit = Invoke-Native -CommandLine "`"$tar`" -xf `"$archive`" -C `"$SdkRoot`""
            if ($exit -ne 0) {
                Write-Warn "tar failed (exit $exit); falling back to Expand-Archive"
                try { Expand-Archive -LiteralPath $archive -DestinationPath $SdkRoot -Force }
                catch {
                    Write-Fail "Extraction failed: $($_.Exception.Message)"
                    Write-Detail "The download is kept at $staging so it does not have to be fetched again."
                    return $false
                }
            }
        }
        else {
            Write-Info "Extracting into $SdkRoot - this takes a while for an engine"
            Write-Detail 'Installing 7-Zip would make this considerably faster next time.'
            # Expand-Archive reports nothing at all, so the bar goes indeterminate rather
            # than inventing a number.
            Write-Progressive -Percent -1 -Text 'Extracting the engine (no progress available)'
            try { Expand-Archive -LiteralPath $archive -DestinationPath $SdkRoot -Force }
            catch {
                Write-Fail "Extraction failed: $($_.Exception.Message)"
                Write-Detail "The download is kept at $staging so it does not have to be fetched again."
                return $false
            }
        }
    }

    $after = Get-SdkPresence -SdkRoot $SdkRoot
    if (-not $after.HasEngine) {
        Write-Fail 'The archive extracted but no engine was found afterwards'
        Write-Detail "Check $SdkRoot - the archive may nest the engine differently than expected."
        return $false
    }

    Write-Ok "Engine installed at $($after.EngineRoot)"
    if (Confirm-Action -Question "Delete the downloaded archive(s) in $staging to reclaim space?" -Default $true -Assume:$Assume) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        Write-Detail 'Download staging removed.'
    }
    return $true
}

function Invoke-SdkPull {
    <#
      Fetches whichever halves of the SDK are missing.

      The two halves come from different places and have different requirements, which is
      the whole reason this is not one operation:

        game project - PUBLIC repo, plain git clone, no GitHub account needed
        engine       - a prebuilt ~18.5 GB Installed Build that has to be published as a
                       download; the source fork cannot stand in for it

      Anything already present is updated, never replaced. The project clone goes through
      Sync-GitPlugin, which fast-forwards only and stashes rather than discards - so a
      modder who has edited the project keeps their work.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [Parameter(Mandatory = $true)]$Config,
        [switch]$Assume
    )

    if (-not (Test-Path -LiteralPath $SdkRoot)) { New-Item -ItemType Directory -Path $SdkRoot -Force | Out-Null }

    $before = Get-SdkPresence -SdkRoot $SdkRoot
    $result = [pscustomobject]@{ Project = 'Skipped'; Engine = 'Skipped' }

    # ---- the project half -------------------------------------------------------------
    if ($Config.PSObject.Properties.Name -contains 'project' -and $Config.project.repo) {
        $folder = $Config.project.folderName
        if (-not $folder) { $folder = 'Game' }
        # An existing project may sit in a differently-named folder; update that one
        # rather than cloning a second copy beside it.
        if ($before.HasProject) { $folder = Split-Path $before.ProjectRoot -Leaf }

        Write-Info "Game project -> $(Join-Path $SdkRoot $folder)"
        $sync = Sync-GitPlugin -PluginsRoot $SdkRoot -Name $folder `
                               -Url $Config.project.repo -Branch $Config.project.branch -Assume:$Assume
        $result.Project = $sync.Status
    }
    else {
        Write-Warn 'No project repo is configured; skipping the game-project half'
    }

    # ---- the engine half --------------------------------------------------------------
    if ($before.HasEngine) {
        Write-Ok "Engine already present at $($before.EngineRoot)"
        $result.Engine = 'Present'
        return $result
    }

    $plan = Get-EngineDownloadPlan -Config $Config
    switch ($plan.Status) {
        'Direct'        { }
        'ReleaseAssets' { }
        'Disabled'      {
            Write-Skip 'Engine download is turned off in install.config.json'
            $result.Engine = 'Disabled'; return $result
        }
        'Unreachable'   {
            Write-Warn 'Could not check for a published engine download (offline, or rate limited)'
            $result.Engine = 'Unreachable'; return $result
        }
        'NeedsAccess'   {
            # The engine release HAS to be private: Epic's licence only permits Engine
            # Code to reach other Unreal Engine licensees, and org membership is how that
            # is proven. So this is the expected state for anyone who has not linked yet,
            # not a fault.
            Write-Blocker 'This GitHub account cannot see the engine download yet'
            Write-Detail $plan.Detail
            Write-Detail ''
            Write-Detail 'The engine is Unreal Engine, so Epic only allows it to be shared with'
            Write-Detail 'people who have accepted their licence. Linking your GitHub account to'
            Write-Detail 'Epic is how you prove that, it is free, and it takes about two minutes:'
            Write-Detail ''
            Write-Detail '  1. Link your account:  https://www.unrealengine.com/ue-on-github'
            Write-Detail '  2. ACCEPT THE INVITE emailed to you - it expires after seven days'
            Write-Detail ''
            Write-Detail 'Then run this again. The game project half is already set up.'
            $result.Engine = 'NeedsAccess'; return $result
        }
        default {
            # The honest case, and currently the usual one.
            Write-Blocker 'The engine has to be downloaded separately - it is not published yet'
            Write-Detail 'The engine is a prebuilt 18.5 GB build. The GitHub repo behind it holds'
            Write-Detail 'Unreal Engine SOURCE, so cloning it would give ~134 GB and a multi-hour'
            Write-Detail 'compile rather than a usable editor.'
            Write-Detail ''
            Write-Detail "Get the engine from the SDK download, extract it into:  $SdkRoot"
            Write-Detail 'then run this installer again - everything else is already set up.'
            $result.Engine = 'NotPublished'; return $result
        }
    }

    $sizeText = if ($plan.TotalBytes -gt 0) { "$([math]::Round($plan.TotalBytes/1GB,1)) GB" } else { 'several GB' }
    Write-Info "Engine download available: $($plan.Tag), $($plan.Assets.Count) file(s), $sizeText"
    foreach ($a in $plan.Assets) { Write-Detail $a.Url }

    if (-not (Confirm-Action -Question "Download the engine now ($sizeText)?" -Default $true -Assume:$Assume)) {
        Write-Skip 'Engine download declined'
        $result.Engine = 'Declined'; return $result
    }

    if (Invoke-EngineDownload -SdkRoot $SdkRoot -Plan $plan -Config $Config -Assume:$Assume) {
        $result.Engine = 'Downloaded'
    }
    else { $result.Engine = 'Failed' }

    return $result
}

function Invoke-AssetPull {
    <#
      Converts the shipped IoStore containers to loose legacy .uasset/.uexp with retoc.

      Output goes to a STAGING folder, not straight into Content, and that is deliberate.
      FEditorPackageLoader checks the filesystem before IoStore, so a loose file shadows
      the cooked package of the same name. Dropping a full extraction into Content is how
      you end up loading a flattened IslaSombra.umap with zero World Partition cells and
      no landscape data instead of the real cooked map. Extract, then copy in only what
      you actually intend to edit.

      See MIF_COOKED_EDITOR_CHANGES.md section 2.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RetocExe,
        [Parameter(Mandatory = $true)][string]$PaksDir,
        [Parameter(Mandatory = $true)][string]$OutputDir,
        [string]$Filter,
        [string]$EngineVersion = 'UE5_3'
    )

    if (-not (Test-Path -LiteralPath $OutputDir)) {
        New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    }

    $command = '"{0}" to-legacy --version {1} "{2}" "{3}"' -f $RetocExe, $EngineVersion, $PaksDir.TrimEnd('\'), $OutputDir.TrimEnd('\')
    if ($Filter) { $command += ' --filter "{0}"' -f $Filter }

    Write-Info 'Running retoc - this reads ~17 GB of containers and takes a while.'
    $exit = Invoke-Native -CommandLine $command

    if ($exit -ne 0) {
        Write-Fail "retoc exited with code $exit"
        Write-Detail 'A decompression failure here usually means a missing Oodle DLL next to retoc.exe.'
        return [pscustomobject]@{ Success = $false; OutputDir = $OutputDir; SizeGB = 0 }
    }

    $size = Get-FolderSizeGB -Path $OutputDir
    Write-Ok "Assets extracted to $OutputDir ($size GB)"
    return [pscustomobject]@{ Success = $true; OutputDir = $OutputDir; SizeGB = $size }
}

function Write-AssetStagingReadme {
    param([string]$OutputDir, [string]$ProjectRoot)
    $content = @"
# Extracted game assets (staging)

Produced by Install-DDS2SDK.ps1 with ``retoc to-legacy``. These are the shipped DDS2
cooked assets converted from IoStore (.utoc/.ucas) to loose legacy .uasset/.uexp.

## Do not bulk-copy this into the project Content folder

The cooked editor loads the game's assets straight out of the mounted paks. A loose
file on disk SHADOWS the cooked IoStore package of the same name, because
``FEditorPackageLoader`` checks the filesystem first.

The one that bites hardest is the map:

    Content/Maps/IslaSombra/IslaSombra.umap

A loose copy of that is a flattened monolith with 0 World Partition cells and no
landscape data. Drop it in and the editor loads that instead of the real cooked
package (2233 cells, real landscape mips) - the island comes up empty and you spend
an afternoon blaming the streaming code.

If you ever do end up with a loose one, rename it to ``IslaSombra.umap.flatbak``.

## What this folder is for

Reference and selective copying. Find the asset you want to edit, copy that one into
``$ProjectRoot\Content``, and leave the rest here.

Full write-up: MIF_COOKED_EDITOR_CHANGES.md, section 2.
"@
    Write-Utf8NoBom -Path (Join-Path $OutputDir 'README.md') -Content $content
}

Export-ModuleMember -Function *
