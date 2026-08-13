<#
    Sdk.Repair - find the wreckage of an earlier manual install and clear it.

    Most people who run this installer have already tried to set the SDK up by hand and
    hit a wall. What they are left with is not a clean slate: a half-registered engine,
    a Binaries folder from a build that died halfway, a plugin they unzipped by hand
    over the top of a git checkout, a Saved config that quietly overrides every modkit
    default. Each of those makes the next attempt fail in a way that looks like a bug
    in the SDK.

    Detection is always read-only and always runs. Nothing is deleted without -Repair,
    and -Repair still asks per item unless -Unattended is also passed. Anything that
    could destroy work a modder has done - Content, Saved games, backups, plugin working
    trees with local changes - is only ever reported, never touched.
#>

function New-Finding {
    param(
        [string]$Id,
        [ValidateSet('Blocker', 'Warning', 'Info')][string]$Severity,
        [string]$Title,
        [string]$Detail,
        [string[]]$Paths = @(),
        [bool]$Cleanable = $false,
        [string]$CleanDescription,
        [scriptblock]$CleanAction
    )
    return [pscustomobject]@{
        Id               = $Id
        Severity         = $Severity
        Title            = $Title
        Detail           = $Detail
        Paths            = $Paths
        Cleanable        = $Cleanable
        CleanDescription = $CleanDescription
        CleanAction      = $CleanAction
    }
}

function Get-StaleInstallState {
    <#
      Read-only. Returns a list of findings; acts on nothing.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SdkRoot,
        [string]$EngineRoot,
        [string]$ProjectRoot,
        [string]$ProjectFile,
        [string]$ProjectName = 'DrugDealerSimulator2',
        [string[]]$OptionalPlugins = @()
    )

    $findings = New-Object System.Collections.ArrayList
    $buildsKey = 'HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds'

    # -----------------------------------------------------------------------------
    # 1. Processes holding locks
    # -----------------------------------------------------------------------------
    # A running editor keeps its own DLLs open. The build then fails on a link step
    # with an unhelpful "cannot open file" and people assume the source is broken.
    $locking = Get-Process -Name 'UnrealEditor', 'UnrealEditor-Cmd', 'UnrealBuildTool', 'MSBuild', 'FModel' -ErrorAction SilentlyContinue
    if ($locking) {
        $names = ($locking | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
        [void]$findings.Add((New-Finding -Id 'RunningProcesses' -Severity 'Blocker' `
            -Title "Processes are running that will lock build output: $names" `
            -Detail 'Close them before building. A running editor holds its own DLLs open and the link step fails with "cannot open file".' `
            -Cleanable $false))
    }

    # -----------------------------------------------------------------------------
    # 2. Engine registrations
    # -----------------------------------------------------------------------------
    $entries = @()
    try {
        $entries = (Get-ItemProperty -Path $buildsKey -ErrorAction Stop).PSObject.Properties |
                   Where-Object { $_.Name -notlike 'PS*' }
    }
    catch { }

    $dead = @($entries | Where-Object { -not (Test-Path -LiteralPath ([string]$_.Value)) })
    if ($dead.Count -gt 0) {
        $names = $dead | ForEach-Object { "$($_.Name) -> $($_.Value)" }
        [void]$findings.Add((New-Finding -Id 'DeadEngineRegistrations' -Severity 'Warning' `
            -Title "$($dead.Count) engine registration(s) point at folders that no longer exist" `
            -Detail 'Left behind by an SDK that was moved or deleted. They make the engine picker in the .uproject context menu list engines that are not there.' `
            -Paths $names -Cleanable $true `
            -CleanDescription 'Remove the dead registry entries' `
            -CleanAction {
                foreach ($entry in $dead) {
                    Remove-ItemProperty -Path 'HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds' -Name $entry.Name -ErrorAction SilentlyContinue
                    Write-Detail "removed $($entry.Name)"
                }
            }.GetNewClosure()))
    }

    if ($EngineRoot) {
        $normalized = $EngineRoot.TrimEnd('\', '/') -replace '\\', '/'
        $dupes = @($entries | Where-Object { ([string]$_.Value).TrimEnd('\', '/') -replace '\\', '/' -ieq $normalized })
        if ($dupes.Count -gt 1) {
            $extra = $dupes | Select-Object -Skip 1
            [void]$findings.Add((New-Finding -Id 'DuplicateEngineRegistrations' -Severity 'Warning' `
                -Title "$($dupes.Count) different GUIDs are registered for the same engine" `
                -Detail 'Each failed manual attempt at "Switch Unreal Engine Version" adds another. Only the one the .uproject names is used; the rest just clutter the picker.' `
                -Paths ($dupes | ForEach-Object { $_.Name }) -Cleanable $true `
                -CleanDescription 'Keep one registration, remove the duplicates' `
                -CleanAction {
                    foreach ($entry in $extra) {
                        Remove-ItemProperty -Path 'HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds' -Name $entry.Name -ErrorAction SilentlyContinue
                        Write-Detail "removed duplicate $($entry.Name)"
                    }
                }.GetNewClosure()))
        }
    }

    # The .uproject naming an engine that is not this one is the single most common
    # symptom of a failed manual setup: the editor opens against a stock engine with
    # none of the modkit changes and dies on a plugin load error.
    if ($ProjectFile -and (Test-Path -LiteralPath $ProjectFile) -and $EngineRoot) {
        $text = Get-Content -LiteralPath $ProjectFile -Raw
        $match = [regex]::Match($text, '"EngineAssociation"\s*:\s*"([^"]*)"')
        if ($match.Success) {
            $current = $match.Groups[1].Value
            $target = $entries | Where-Object { $_.Name -eq $current } | Select-Object -First 1
            if ($current -and -not $target) {
                [void]$findings.Add((New-Finding -Id 'DanglingAssociation' -Severity 'Warning' `
                    -Title "The project points at engine $current, which is not registered" `
                    -Detail 'Double-clicking the .uproject will fail. The wiring step later on repoints it at this SDK.' `
                    -Cleanable $false))
            }
            elseif ($target) {
                $targetPath = ([string]$target.Value).TrimEnd('\', '/') -replace '\\', '/'
                $normalized = $EngineRoot.TrimEnd('\', '/') -replace '\\', '/'
                if ($targetPath -ine $normalized) {
                    [void]$findings.Add((New-Finding -Id 'WrongEngineAssociation' -Severity 'Warning' `
                        -Title 'The project is bound to a different engine than this SDK' `
                        -Detail "Currently: $targetPath`nThis SDK: $normalized`nOpening it against the other engine is what produces the DLSS/DLSSBlueprint plugin load error. The wiring step repoints it." `
                        -Cleanable $false))
                }
            }
        }
    }

    # -----------------------------------------------------------------------------
    # 3. Half-finished extraction
    # -----------------------------------------------------------------------------
    $partials = @()
    foreach ($pattern in @('*.7z.0*', '*.part', '*.crdownload', '*.tmp')) {
        $partials += Get-ChildItem -LiteralPath $SdkRoot -Filter $pattern -File -Force -ErrorAction SilentlyContinue
    }
    if ($partials.Count -gt 0) {
        [void]$findings.Add((New-Finding -Id 'PartialDownloads' -Severity 'Info' `
            -Title "$($partials.Count) partial download/archive file(s) in the SDK root" `
            -Detail 'Leftovers from extracting the SDK archive. Safe to delete once the SDK works.' `
            -Paths ($partials | ForEach-Object { $_.Name }) -Cleanable $false))
    }

    if ($EngineRoot) {
        $editorExe = Join-Path $EngineRoot 'Engine\Binaries\Win64\UnrealEditor.exe'
        $engineDir = Join-Path $EngineRoot 'Engine'
        if ((Test-Path -LiteralPath $engineDir) -and -not (Test-Path -LiteralPath $editorExe)) {
            [void]$findings.Add((New-Finding -Id 'IncompleteEngine' -Severity 'Blocker' `
                -Title 'The Engine folder exists but UnrealEditor.exe is missing' `
                -Detail 'The archive was not fully extracted, or extraction hit a "path too long" error partway. Re-extract to a short path such as C:\DDS2SDK.' `
                -Cleanable $false))
        }
    }

    # -----------------------------------------------------------------------------
    # 4. Failed build leftovers
    # -----------------------------------------------------------------------------
    if ($ProjectRoot -and (Test-Path -LiteralPath $ProjectRoot)) {

        $editorDll = Join-Path $ProjectRoot "Binaries\Win64\UnrealEditor-$ProjectName.dll"
        $intermediateBuild = Join-Path $ProjectRoot 'Intermediate\Build'
        $hasIntermediate = Test-Path -LiteralPath $intermediateBuild
        $hasDll = Test-Path -LiteralPath $editorDll

        if ($hasIntermediate -and -not $hasDll) {
            $stale = @($intermediateBuild)
            $binaries = Join-Path $ProjectRoot 'Binaries'
            if (Test-Path -LiteralPath $binaries) { $stale += $binaries }
            foreach ($plugin in (Get-ChildItem -LiteralPath (Join-Path $ProjectRoot 'Plugins') -Directory -Force -ErrorAction SilentlyContinue)) {
                foreach ($sub in @('Intermediate', 'Binaries')) {
                    $path = Join-Path $plugin.FullName $sub
                    if (Test-Path -LiteralPath $path) { $stale += $path }
                }
            }

            $sizeGB = 0
            foreach ($path in $stale) { $sizeGB += Get-FolderSizeGB -Path $path }

            [void]$findings.Add((New-Finding -Id 'FailedBuildLeftovers' -Severity 'Warning' `
                -Title "Build intermediates exist but the editor DLL was never produced ($([Math]::Round($sizeGB,2)) GB)" `
                -Detail "A previous build died partway. Object files from a half-configured build get reused and produce link errors that look nothing like the real cause. Clearing them costs a full rebuild and removes a whole class of phantom failure.`nUnrealEditor-$ProjectName.dll is absent, so nothing working is being deleted." `
                -Paths $stale -Cleanable $true `
                -CleanDescription "Delete the stale Intermediate/Binaries folders ($([Math]::Round($sizeGB,2)) GB)" `
                -CleanAction {
                    foreach ($path in $stale) {
                        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
                        Write-Detail "removed $path"
                    }
                }.GetNewClosure()))
        }

        # Generated solution scaffolding. Always regenerated, never hand-edited, and a
        # stale one from a different engine version is a reliable source of confusion.
        $generated = @()
        foreach ($pattern in @('*.sln', '*.vcxproj', '*.vcxproj.filters', '*.vcxproj.user')) {
            $generated += Get-ChildItem -LiteralPath $ProjectRoot -Filter $pattern -File -Force -ErrorAction SilentlyContinue
        }
        $vsDir = Join-Path $ProjectRoot '.vs'
        if (Test-Path -LiteralPath $vsDir) { $generated += Get-Item -LiteralPath $vsDir -Force }

        if ($generated.Count -gt 0) {
            $paths = $generated | ForEach-Object { $_.FullName }
            [void]$findings.Add((New-Finding -Id 'GeneratedSolution' -Severity 'Info' `
                -Title "$($generated.Count) generated solution file(s)/folder(s) present" `
                -Detail 'Regenerated from the .uproject every time. A stale one left by a manual attempt can point Visual Studio at the wrong engine.' `
                -Paths ($generated | ForEach-Object { $_.Name }) -Cleanable $true `
                -CleanDescription 'Delete them so they are regenerated cleanly' `
                -CleanAction {
                    foreach ($path in $paths) {
                        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
                        Write-Detail "removed $(Split-Path -Leaf $path)"
                    }
                }.GetNewClosure()))
        }

        # -------------------------------------------------------------------------
        # 5. Hand-unzipped plugins over git checkouts
        # -------------------------------------------------------------------------
        $pluginsRoot = Join-Path $ProjectRoot 'Plugins'
        if (Test-Path -LiteralPath $pluginsRoot) {
            # Known-optional plugins are excluded. They are third-party Marketplace
            # products the installer deliberately does not fetch or redistribute, so
            # "you installed this by hand" is how they are SUPPOSED to arrive - flagging
            # it as a finding tells people something is wrong when nothing is.
            $manual = @()
            foreach ($zip in (Get-ChildItem -LiteralPath $pluginsRoot -Filter '*.zip' -File -Force -ErrorAction SilentlyContinue)) {
                $name = [System.IO.Path]::GetFileNameWithoutExtension($zip.Name)
                if ($OptionalPlugins -contains $name) { continue }
                $folder = Join-Path $pluginsRoot $name
                if ((Test-Path -LiteralPath $folder) -and -not (Test-Path -LiteralPath (Join-Path $folder '.git'))) {
                    $manual += $name
                }
            }
            if ($manual.Count -gt 0) {
                [void]$findings.Add((New-Finding -Id 'ManuallyUnzippedPlugins' -Severity 'Info' `
                    -Title "Plugin(s) installed by hand rather than cloned: $($manual -join ', ')" `
                    -Detail 'A folder with no .git next to a matching .zip. Nothing is wrong - the installer simply cannot update these for you. To make one updatable, delete the folder and re-run, but only if you have no local edits in it.' `
                    -Cleanable $false))
            }
        }

        # -------------------------------------------------------------------------
        # 6. Saved config overriding the modkit defaults
        # -------------------------------------------------------------------------
        # Config/Default*.ini only supplies defaults. Once the editor has written
        # Saved/Config/WindowsEditor/*.ini, that file wins - so the overlay lands
        # correctly and still appears to do nothing.
        $savedConfig = Join-Path $ProjectRoot 'Saved\Config\WindowsEditor'
        if (Test-Path -LiteralPath $savedConfig) {
            $overrides = @()
            $savedEditor = Join-Path $savedConfig 'EditorPerProjectUserSettings.ini'
            if (Test-Path -LiteralPath $savedEditor) {
                $text = Get-Content -LiteralPath $savedEditor -Raw
                if ($text -match 'bNavigationAutoUpdate\s*=\s*True') {
                    $overrides += 'bNavigationAutoUpdate=True (continuous navmesh rebuild - the single largest editor cost on IslaSombra)'
                }
            }
            if ($overrides.Count -gt 0) {
                [void]$findings.Add((New-Finding -Id 'SavedConfigOverrides' -Severity 'Warning' `
                    -Title 'Saved editor config overrides a modkit default' `
                    -Detail "Config\Default*.ini only supplies defaults. Saved\Config\WindowsEditor wins once written, so the overlay applies and still looks like it did nothing.`n$($overrides -join "`n")`nUntick Editor Preferences > Level Editor > Misc > Update Navigation Automatically once, and it persists." `
                    -Paths @($savedConfig) -Cleanable $false))
            }
        }

        # -------------------------------------------------------------------------
        # 7. Loose files shadowing cooked packages
        # -------------------------------------------------------------------------
        # FEditorPackageLoader checks the filesystem before IoStore. A loose umap wins
        # over the real cooked package, and the flattened IslaSombra has 0 WP cells and
        # no landscape data - the island comes up empty and the streaming code gets blamed.
        # REPORTED, NEVER TOUCHED. This is the only thing the repair scan finds that lives
        # inside Content, and Content is off limits: it holds the user's mods, their own
        # assets and their work. The rename is reversible and is the correct fix, but a
        # tool that reaches into somebody's asset folder to "help" is a tool nobody should
        # trust with -Repair. Tell them precisely what to do and let them decide.
        $looseMap = Join-Path $ProjectRoot 'Content\Maps\IslaSombra\IslaSombra.umap'
        if (Test-Path -LiteralPath $looseMap) {
            $sizeMB = [Math]::Round((Get-Item -LiteralPath $looseMap -Force).Length / 1MB, 1)
            [void]$findings.Add((New-Finding -Id 'LooseIslaSombra' -Severity 'Warning' `
                -Title "A loose IslaSombra.umap ($sizeMB MB) is shadowing the cooked map" `
                -Detail ("The editor loads the filesystem copy instead of the cooked IoStore package, so you get a flattened monolith with 0 World Partition cells and no landscape data. Renaming it routes the load back to the real 2233-cell package.`n" +
                         "This installer never modifies anything under Content, so do it yourself when you are ready:`n" +
                         "    Rename-Item `"$looseMap`" IslaSombra.umap.flatbak`n" +
                         "Reversible - rename it back at any time.") `
                -Paths @($looseMap) -Cleanable $false))
        }

        # -------------------------------------------------------------------------
        # 8. GameInstallDirectory pointing nowhere
        # -------------------------------------------------------------------------
        $gid = Join-Path $ProjectRoot 'GameInstallDirectory.txt'
        if (Test-Path -LiteralPath $gid) {
            $value = (Get-Content -LiteralPath $gid -Raw).Trim()
            if ($value -and -not (Test-Path -LiteralPath $value)) {
                [void]$findings.Add((New-Finding -Id 'DeadGameInstallDirectory' -Severity 'Warning' `
                    -Title 'GameInstallDirectory.txt points at a folder that does not exist' `
                    -Detail "Currently: $value`nThe editor mounts no game paks, so every asset comes up missing. The wiring step rewrites it." `
                    -Cleanable $false))
            }
        }
    }

    return $findings.ToArray()
}

function Show-InstallFindings {
    param([object[]]$Findings)

    if (-not $Findings -or $Findings.Count -eq 0) {
        Write-Ok 'No leftovers from a previous install attempt'
        return
    }

    foreach ($severity in @('Blocker', 'Warning', 'Info')) {
        foreach ($finding in ($Findings | Where-Object { $_.Severity -eq $severity })) {
            switch ($severity) {
                'Blocker' { Write-Blocker $finding.Title }
                'Warning' { Write-Warn $finding.Title }
                default   { Write-Info $finding.Title }
            }
            foreach ($line in ($finding.Detail -split "`n")) { Write-Detail $line }
            # Indented, not bulleted. A leading "- " here collides with the skip glyph
            # the window parses, and a listed path was being read as "this step was
            # skipped".
            foreach ($path in $finding.Paths) { Write-Detail "    $path" }
        }
    }
}

function Invoke-InstallCleanup {
    <#
      Acts on the cleanable findings.

      Every action is confirmed individually. Under -Unattended the answer defaults to
      NO for anything that deletes, so an automated run never destroys anything it was
      not explicitly told to.
    #>
    param(
        [object[]]$Findings,
        [switch]$Assume,
        [switch]$AutoApprove
    )

    $cleanable = @($Findings | Where-Object { $_.Cleanable })
    if ($cleanable.Count -eq 0) {
        Write-Info 'Nothing here can be cleaned automatically.'
        return 0
    }

    $done = 0
    foreach ($finding in $cleanable) {
        $approved = $AutoApprove
        if (-not $approved) {
            $approved = Confirm-Action -Question $finding.CleanDescription -Default $false -Assume:$Assume
        }
        if (-not $approved) {
            Write-Skip $finding.CleanDescription
            continue
        }
        try {
            & $finding.CleanAction
            Write-Ok $finding.CleanDescription
            $done++
        }
        catch {
            Write-Fail "Cleanup failed for $($finding.Id): $($_.Exception.Message)"
        }
    }
    return $done
}

Export-ModuleMember -Function *
