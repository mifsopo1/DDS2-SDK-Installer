<#
.SYNOPSIS
    Sets up an extracted DDS2 Cooked Editor SDK on this machine.

.DESCRIPTION
    Wires the SDK to the local install: registers the engine, points the project at the
    engine and at the installed game's paks, applies the modkit config overlay, syncs the
    git-tracked plugins, generates the solution, and builds the editor target with a
    parallel-action count matched to this machine's cores and RAM.

    Every step is idempotent. Re-running is the supported way to update.

    Files are backed up before they are modified, as <name>.pre-install-<stamp>.bak.

.PARAMETER SdkRoot
    Root of the extracted SDK. Defaults to the folder above this script.

.PARAMETER EngineRoot
    Engine folder (the one containing Engine\Binaries\Win64\UnrealEditor.exe).
    Only needed when the engine and project halves were extracted to unrelated places.

.PARAMETER ProjectRoot
    Folder containing DrugDealerSimulator2.uproject. Same caveat as -EngineRoot.

.PARAMETER PaksDirectory
    Installed game's Paks folder. Auto-detected from Steam when omitted.

.PARAMETER Jobs
    Parallel compile actions. Defaults to min(logical cores, RAM / 1.5 GB).

.PARAMETER SkipBuild
    Do everything except compiling. This is the "pre-build" pass - useful for verifying
    the wiring on a machine without Visual Studio.

.PARAMETER SkipPlugins
    Do not clone or update the git-tracked plugins.

.PARAMETER SkipProjectFiles
    Do not run UnrealBuildTool -projectfiles. Implied when there is nothing to build;
    also what the test fixture uses, since it has no real UBT.

.PARAMETER Repair
    Clean up what a previous failed install attempt left behind - dead engine
    registrations, intermediates from a build that never produced a binary, stale
    generated solutions, a loose map shadowing the cooked one.

    Detection always runs and is always read-only. Without this switch the findings are
    only reported. With it, each cleanup is still confirmed individually, and under
    -Unattended every destructive action defaults to NO.

.PARAMETER NoRepair
    Skip leftover detection entirely.

.PARAMETER NoSelfUpdate
    Do not check whether a newer installer exists. The check only ever updates
    modkit/installer - it never moves HEAD or touches the rest of the repo - but this
    switch skips it entirely, and the relaunch after an update passes it to avoid any
    chance of a restart loop.

.PARAMETER Rebuild
    Clean before building, forcing a full recompile. Without this UnrealBuildTool reports
    "Target is up to date" and does nothing when the binaries are already current. Use it
    to prove a build works end to end, or when stale objects are producing link errors
    that do not match the source.

.PARAMETER ForceAssetRegistry
    Re-extract AssetRegistry.bin from the game paks even if the project already has one.
    Use this after the game updates - a stale registry lists assets the new build no
    longer has.

.PARAMETER PullAssets
    Run the retoc extraction of the shipped game assets into a staging folder.
    Off by default: it needs ~40 GB and 20+ minutes, and most of it is not needed.

.PARAMETER AssetFilter
    Restrict -PullAssets to matching asset names, e.g. "Landscape".

.PARAMETER ConfigureFModel
    Point an existing FModel install at the DDS2 paks. This edits a shared user-level
    config, so it is opt-in.

.PARAMETER FetchTools
    Retained for compatibility. Tool fetching is on by default now; this forces it on.

.PARAMETER NoFetchTools
    Do not download retoc or FModel. Use on a metered connection, or where outbound
    network access is not wanted. Neither tool is required to open the project or to
    mod - the editor reads game content from the mounted paks.

.PARAMETER UpdateOnly
    Check for updates and sync plugins, then stop. No config changes, no build.

.PARAMETER CheckOnly
    Report what would be done and change nothing at all.

.PARAMETER Unattended
    Never prompt; take the default answer to every question.

.PARAMETER Channel
    Which build of the game to set the SDK up for. Normally left out: the installer reads the
    Steam branch your copy of the game is on and, if install.config.json has a matching entry
    under "channels", fetches that branch's engine release and game project instead of the
    public ones. Pass 'public' to force the public SDK, or a channel name to force that one.
    A channel only changes what a FRESH SDK folder is filled with, so install a beta SDK into a
    folder of its own, e.g. -SdkRoot D:\DDS2SDK-beta, and keep the public one as it is.

.EXAMPLE
    .\Install-DDS2SDK.ps1
    Full setup with prompts.

.EXAMPLE
    .\Install-DDS2SDK.ps1 -SkipBuild
    Wire everything up but do not compile.

.EXAMPLE
    .\Install-DDS2SDK.ps1 -UpdateOnly
    Pull engine/plugin updates on an SDK that is already set up.
#>
[CmdletBinding()]
param(
    [string]$SdkRoot,
    [string]$EngineRoot,
    [string]$ProjectRoot,
    [string]$PaksDirectory,
    [int]$Jobs = 0,
    [switch]$SkipBuild,
    [switch]$SkipPlugins,
    [switch]$SkipProjectFiles,
    [switch]$Repair,
    [switch]$NoRepair,
    [switch]$NoSelfUpdate,
    [switch]$ForceAssetRegistry,
    [switch]$Rebuild,
    [switch]$PullAssets,
    [switch]$PullSdk,
    [switch]$NoPullSdk,
    [string]$AssetFilter,
    [switch]$ConfigureFModel,
    [switch]$FetchTools,
    [switch]$NoFetchTools,
    [switch]$UpdateOnly,
    [switch]$CheckOnly,
    [switch]$Unattended,
    [string]$Channel
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------------

$InstallerRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ModuleRoot = Join-Path $InstallerRoot 'modules'

foreach ($module in @('Sdk.Common', 'Sdk.Environment', 'Sdk.SelfUpdate', 'Sdk.Repair', 'Sdk.Setup', 'Sdk.Content', 'Sdk.Build')) {
    $path = Join-Path $ModuleRoot "$module.psm1"
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Host "FATAL: missing module $path" -ForegroundColor Red
        Write-Host 'The installer folder is incomplete - re-extract it from the SDK archive.' -ForegroundColor Red
        exit 2
    }
    # -Global is required, not cosmetic: functions in Sdk.Setup / Sdk.Content call the
    # logging and git helpers that live in Sdk.Common. A module resolves commands from
    # its own session state, then the global one - so anything less than a global import
    # leaves cross-module calls unresolved at runtime.
    Import-Module $path -Force -Global -DisableNameChecking
}

$ConfigPath = Join-Path $InstallerRoot 'install.config.json'
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Host "FATAL: missing $ConfigPath" -ForegroundColor Red
    exit 2
}
$Config = (Get-Content -LiteralPath $ConfigPath -Raw) | ConvertFrom-Json

# ---- game channel (Steam beta branches) -------------------------------------------
# The SDK is tied to one build of the game: cooked data is read by property position, so an
# engine and stub module made for one build crash on another. The community_ui_overhaul beta
# proved it - the public SDK cannot open its Isla Sombra. A channel in install.config.json
# names the engine release and game-project branch for one Steam branch; everything after
# this point reads $Config, so overlaying those few values here is the whole switch. Public
# users match no channel and nothing changes for them.
#
# Only what a FRESH folder gets is affected: step 2 fetches missing halves and never swaps
# ones already there. That is deliberate - a beta SDK belongs in its own folder so the public
# one keeps working - and the warnings below say so rather than half-converting an install.
function Get-Dds2SteamBranch {
    param([string]$AppId)
    if (-not $AppId) { return $null }
    if (-not (Test-Path -LiteralPath 'HKCU:\Software\Valve\Steam')) { return $null }
    $steam = Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
    if ($null -eq $steam -or -not ($steam.PSObject.Properties.Name -contains 'SteamPath')) { return $null }
    $libs = @((Join-Path $steam.SteamPath 'steamapps'))
    $vdf = Join-Path $steam.SteamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($line in (Get-Content -LiteralPath $vdf -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*"path"\s+"(.+)"\s*$') { $libs += (Join-Path ($Matches[1] -replace '\\\\', '\') 'steamapps') }
        }
    }
    foreach ($lib in ($libs | Select-Object -Unique)) {
        $acf = Join-Path $lib "appmanifest_$AppId.acf"
        if (-not (Test-Path -LiteralPath $acf)) { continue }
        $text = Get-Content -LiteralPath $acf -Raw -ErrorAction SilentlyContinue
        if (-not $text) { continue }
        $betaKey = ''
        if ($text -match '"BetaKey"\s+"([^"]*)"') { $betaKey = $Matches[1] }
        $buildId = ''
        if ($text -match '"buildid"\s+"([^"]*)"') { $buildId = $Matches[1] }
        return [pscustomobject]@{ BetaKey = $betaKey; BuildId = $buildId; Manifest = $acf }
    }
    return $null
}

$ChannelName = $null
$SteamBranch = $null
$configChannels = $null
if ($Config.PSObject.Properties.Name -contains 'channels') { $configChannels = $Config.channels }
$appId = $null
if ($Config.PSObject.Properties.Name -contains 'game' -and $Config.game.PSObject.Properties.Name -contains 'steamAppId') {
    $appId = $Config.game.steamAppId
}
$SteamBranch = Get-Dds2SteamBranch -AppId $appId
if ($Channel) {
    if ($Channel -ne 'public') { $ChannelName = $Channel }
}
elseif ($SteamBranch -and $SteamBranch.BetaKey) {
    $ChannelName = $SteamBranch.BetaKey
}
$ChannelEntry = $null
if ($ChannelName -and $configChannels -and ($configChannels.PSObject.Properties.Name -contains $ChannelName)) {
    $ChannelEntry = $configChannels.$ChannelName
    foreach ($pair in @(
            @('engineReleaseApi', 'engineDownload', 'releaseApi'),
            @('engineReleaseApi', 'sdk', 'engineRepoApi'),
            @('engineBranch', 'sdk', 'engineBranch'),
            @('projectRepo', 'project', 'repo'),
            @('projectBranch', 'project', 'branch'))) {
        if ($ChannelEntry.PSObject.Properties.Name -contains $pair[0] -and $ChannelEntry.($pair[0]) -and
            $Config.PSObject.Properties.Name -contains $pair[1]) {
            $Config.($pair[1]).($pair[2]) = $ChannelEntry.($pair[0])
        }
    }
}

if (-not $SdkRoot) { $SdkRoot = Get-DefaultSdkRoot -StartPath $InstallerRoot -ProjectName $Config.sdk.projectName }

# A caller that wrapped a trailing backslash in quotes breaks badly: Windows treats that
# backslash as escaping the closing quote, the quote never closes, and the child receives the
# REST OF THE COMMAND LINE glued on -
#     SdkRoot=[D:" -EngineRoot D:\UE532]   with EngineRoot arriving EMPTY.
# Recover instead of dying on Resolve-Path, so an OLDER GUI keeps working against a NEWER
# console script - users update the two at different times. Recovery is PARTIAL: SdkRoot can
# be salvaged, the arguments it swallowed cannot, and those get re-derived below.
# Harmless for a correctly-quoted path.
if ($SdkRoot) {
    $SdkRoot = $SdkRoot.Trim()
    if ($SdkRoot -match '^(.*?)"\s') { $SdkRoot = $Matches[1] }
    $SdkRoot = $SdkRoot.Trim('"')
    if ($SdkRoot -match '^[A-Za-z]:$') { $SdkRoot = $SdkRoot + '\' }
}

# A folder that does not exist yet is the normal case for a fresh install - including a second
# SDK for a Steam beta channel, which the channel warning tells people to put in a new folder -
# so create it rather than dying on Resolve-Path before the log even opens. A check-only run
# changes nothing, so it carries on with the unresolved path instead.
if (-not (Test-Path -LiteralPath $SdkRoot)) {
    if ($CheckOnly) {
        Write-Host "    $SdkRoot does not exist yet (a real run would create it)" -ForegroundColor Gray
    }
    else {
        New-Item -ItemType Directory -Path $SdkRoot -Force | Out-Null
    }
}
if (Test-Path -LiteralPath $SdkRoot) { $SdkRoot = (Resolve-Path -LiteralPath $SdkRoot).Path }

$Stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$LogDir = Join-Path $InstallerRoot 'logs'
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogPath = Join-Path $LogDir "install-$Stamp.log"
try { Start-Transcript -Path $LogPath -Force | Out-Null } catch { }

$Assume = $Unattended.IsPresent
$Mutating = -not ($CheckOnly.IsPresent)

$StatePath = Join-Path $InstallerRoot 'install.state.json'
$State = Get-InstallState -StatePath $StatePath

$InstallerVersion = 'dev'
if ($Config.PSObject.Properties.Name -contains 'installer' -and $Config.installer.version) { $InstallerVersion = $Config.installer.version }

# Version plus commit. Several commits ship under one version, so the SHA is what makes
# a bug report actionable; "-modified" says the running code matches no commit at all.
$InstallerRevision = Get-InstallerRevision -InstallerRoot $InstallerRoot
$VersionStamp = "v$InstallerVersion"
if ($InstallerRevision) { $VersionStamp += " ($($InstallerRevision.Display))" }

Write-Banner -Title $Config.sdk.displayName -Subtitle "Installer $VersionStamp - $Stamp"
if ($CheckOnly) { Write-Host '  CHECK ONLY - nothing on disk will be modified.' -ForegroundColor Yellow; Write-Host '' }

$Summary = New-Object System.Collections.ArrayList
function Add-Summary { param([string]$Key, [string]$Value) [void]$Summary.Add([pscustomobject]@{ Item = $Key; Result = $Value }) }

try {

# ---------------------------------------------------------------------------------
# 0. The installer itself
# ---------------------------------------------------------------------------------
# Runs before anything else. A fix that only reaches people who happen to re-pull by
# hand is not really shipped, and the installer was updating the engine, the plugins
# and the tools while never updating itself.
if (-not $NoSelfUpdate) {
    $selfUpdate = Get-InstallerUpdateStatus -InstallerRoot $InstallerRoot
    if ($selfUpdate.Available) {
        Write-Step 'A newer version of this installer is available'
        Write-Info $selfUpdate.Message
        foreach ($subject in (Get-InstallerUpdateSummary -InstallerRoot $InstallerRoot -Status $selfUpdate)) {
            Write-Detail "- $subject"
        }
        Write-Detail 'Only modkit/installer is updated. HEAD does not move and nothing else is touched.'

        if (Confirm-Action -Question 'Update the installer and restart it?' -Default $true -Assume:$Assume) {
            if (Invoke-InstallerSelfUpdate -InstallerRoot $InstallerRoot -Status $selfUpdate) {
                Write-Info 'Restarting with the updated installer...'
                try { Stop-Transcript | Out-Null } catch { }

                # Re-run with the original arguments plus -NoSelfUpdate, so a bad update
                # cannot put this into a restart loop.
                $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-NoSelfUpdate')
                foreach ($kv in $PSBoundParameters.GetEnumerator()) {
                    if ($kv.Key -eq 'NoSelfUpdate') { continue }
                    if ($kv.Value -is [switch]) { if ($kv.Value.IsPresent) { $relaunch += "-$($kv.Key)" } }
                    else { $relaunch += "-$($kv.Key)"; $relaunch += "`"$($kv.Value)`"" }
                }
                & powershell.exe @relaunch
                exit $LASTEXITCODE
            }
        }
        else { Write-Skip 'Installer update' }
    }
    elseif ($selfUpdate.Message) { Write-Detail "Installer: $($selfUpdate.Message)" }
}

# ---------------------------------------------------------------------------------
# 1. Machine
# ---------------------------------------------------------------------------------
Write-Step 'Inspecting this machine'

$Capacity = Get-BuildCapacity -GbPerCompileAction $Config.build.gbPerCompileAction
Write-Info "CPU      : $($Capacity.CpuName)"
Write-Info "Cores    : $($Capacity.PhysicalCores) physical / $($Capacity.LogicalCores) logical"
Write-Info "Memory   : $($Capacity.RamGB) GB"

if ($Jobs -gt 0) {
    $BuildJobs = $Jobs
    Write-Info "Build    : $BuildJobs parallel action(s) (forced by -Jobs)"
}
else {
    $BuildJobs = $Capacity.RecommendedJobs
    Write-Info "Build    : $BuildJobs parallel action(s), limited by $($Capacity.LimitedBy)"
    if ($Capacity.LimitedBy -eq 'RAM') {
        Write-Detail "$($Capacity.LogicalCores) threads available, but $($Capacity.RamGB) GB only supports $($Capacity.RamCeiling) concurrent compiles at $($Config.build.gbPerCompileAction) GB each."
        Write-Detail 'Running more would page to disk and finish slower, not faster.'
    }
}
Add-Summary 'Build parallelism' "$BuildJobs actions"

$PowerShellMajor = $PSVersionTable.PSVersion.Major
if ($PowerShellMajor -lt 5) {
    Write-Fail "PowerShell $($PSVersionTable.PSVersion) is too old - 5.1 or newer is required."
    throw 'Unsupported PowerShell version'
}

$GitInfo = Get-GitInfo
if ($GitInfo.Found) { Write-Ok "git present - $($GitInfo.Version)" }
else {
    Write-Warn 'git not found on PATH'
    Write-Detail 'Plugin install and update checks need it. Get it from https://git-scm.com/download/win'
    Write-Detail 'or run:  winget install --id Git.Git -e'
}

$FreeGB = Get-FreeSpaceGB -Path $SdkRoot
if ($FreeGB -ge 0) {
    if ($FreeGB -lt $Config.build.minFreeDiskGB) {
        Write-Warn "$FreeGB GB free on the SDK drive - $($Config.build.minFreeDiskGB) GB recommended"
        Write-Detail 'Build intermediates and the derived data cache both grow well past 20 GB.'
    }
    else { Write-Ok "$FreeGB GB free on the SDK drive" }
}

# ---------------------------------------------------------------------------------
# 2. Layout
# ---------------------------------------------------------------------------------
Write-Step 'Locating the SDK'

# Say which game build this run is setting up for, before anything is fetched.
if ($SteamBranch) {
    $branchLabel = 'public'
    if ($SteamBranch.BetaKey) { $branchLabel = $SteamBranch.BetaKey }
    Write-Info "Game on Steam branch: $branchLabel (build $($SteamBranch.BuildId))"
}
if ($ChannelEntry) {
    Write-Info "Setting up the SDK for the '$ChannelName' channel"
    Write-Detail "engine  : $($Config.engineDownload.releaseApi)"
    Write-Detail "project : $($Config.project.repo) ($($Config.project.branch))"
    $existing = Get-SdkPresence -SdkRoot $SdkRoot
    if ($existing.HasEngine -or $existing.HasProject) {
        Write-Warn "$SdkRoot already holds an SDK, and this run will not swap it for the '$ChannelName' one"
        Write-Detail 'Parts already there are kept as they are. To set up this channel, use a new folder:'
        Write-Detail "Setup-DDS2SDK.bat -Console -SdkRoot D:\DDS2SDK-$ChannelName"
    }
}
elseif ($ChannelName) {
    Write-Warn "Your game is on the Steam branch '$ChannelName', which this SDK has no build for"
    Write-Detail 'Cooked content from another game build can crash the editor (Isla Sombra first).'
    Write-Detail 'Switch the game to the public branch in Steam (Properties > Betas > None), or check for a newer installer.'
}

# Fetch whatever is missing BEFORE looking for it, so someone who arrived with nothing but
# the installer ends up with a working SDK instead of a prompt they cannot answer.
#
# Deliberately inside this step rather than being a step of its own: Write-Step consumes a
# number the GUI maps onto its checklist, so a sixteenth step would renumber every step
# after it and mis-label the window.
# An explicit -PullSdk always runs. The unprompted offer is suppressed when the caller
# named a path, because doing so says they already know where their SDK is - but that
# must not suppress an explicit request, which would silently do nothing when only one
# of the two halves was passed.
if (-not $NoPullSdk -and ($PullSdk -or (-not $EngineRoot -and -not $ProjectRoot))) {
    $presence = Get-SdkPresence -SdkRoot $SdkRoot
    if ($PullSdk -or -not $presence.Complete) {
        if (-not $presence.Complete) {
            $missing = @()
            if (-not $presence.HasEngine)  { $missing += 'engine' }
            if (-not $presence.HasProject) { $missing += 'game project' }
            Write-Info "Not in $SdkRoot yet: $($missing -join ' and ')"
        }

        $wantPull = [bool]$PullSdk
        if (-not $wantPull -and -not $Assume) {
            $wantPull = Confirm-Action -Question 'Download the missing part(s) of the SDK now?' -Default $true
        }

        if ($wantPull) {
            $pull = Invoke-SdkPull -SdkRoot $SdkRoot -Config $Config -Assume:$Assume
            Write-Detail "game project: $($pull.Project)    engine: $($pull.Engine)"
        }
        elseif (-not $presence.Complete) {
            Write-Detail 'Skipped. Re-run with -PullSdk to fetch it later.'
        }
    }
}

$Layout = Resolve-SdkLayout -StartPath $SdkRoot -ProjectName $Config.sdk.projectName `
                            -EngineRootOverride $EngineRoot -ProjectRootOverride $ProjectRoot

if (-not $Layout.EngineRoot) {
    # Write-Blocker, not Write-Fail. This is recoverable: the very next line asks for the
# path, and once it is answered nothing has gone wrong. Write-Fail records into the
# failure list that drives both the Summary's "Failures:" section and the exit code,
# so a successfully answered prompt was being reported as a failure of the whole run.
Write-Blocker 'Could not find the engine (no Engine\Binaries\Win64\UnrealEditor.exe nearby)'
    if ($Assume) { throw 'Engine not found' }
    $entered = Read-PathFromUser -Question 'Path to the extracted engine folder' -MustContain 'Engine\Binaries\Win64\UnrealEditor.exe'
    if (-not $entered) { throw 'Engine not found' }
    $Layout = Resolve-SdkLayout -StartPath $SdkRoot -ProjectName $Config.sdk.projectName `
                                -EngineRootOverride $entered -ProjectRootOverride $ProjectRoot
}

if (-not $Layout.ProjectFile) {
    Write-Blocker "Could not find $($Config.sdk.projectName).uproject"
    if ($Assume) { throw 'Project not found' }
    $entered = Read-PathFromUser -Question 'Path to the game project folder' -MustContain "$($Config.sdk.projectName).uproject"
    if (-not $entered) { throw 'Project not found' }
    $Layout = Resolve-SdkLayout -StartPath $SdkRoot -ProjectName $Config.sdk.projectName `
                                -EngineRootOverride $Layout.EngineRoot -ProjectRootOverride $entered
}

Write-Ok "Engine  : $($Layout.EngineRoot)"
Write-Ok "Project : $($Layout.ProjectFile)"
if ($Layout.IsInstalledBuild) { Write-Info 'Engine type: installed build' }
else { Write-Info 'Engine type: source build' }

# Anything found outside the SDK root is a guess, not a fact. Point the installer at
# the wrong folder and it could otherwise adopt an unrelated engine or project sitting
# next to it and start writing to it.
if ($Layout.EngineOutsideRoot -or $Layout.ProjectOutsideRoot) {
    Write-Warn "Part of the SDK was found OUTSIDE $($Layout.SearchRoot)"
    if ($Layout.EngineOutsideRoot)  { Write-Detail "engine  : $($Layout.EngineRoot)" }
    if ($Layout.ProjectOutsideRoot) { Write-Detail "project : $($Layout.ProjectFile)" }
    Write-Detail 'This is normal if you extracted the engine and project halves separately.'
    if ($Assume) {
        Write-Fail 'Refusing to use a path outside the SDK root in an unattended run.'
        Write-Detail 'Pass -EngineRoot and/or -ProjectRoot explicitly to confirm which SDK you mean.'
        throw 'Ambiguous SDK layout'
    }
    if (-not (Confirm-Action -Question 'Use these paths?' -Default $false)) {
        throw 'Ambiguous SDK layout - re-run with -EngineRoot / -ProjectRoot'
    }
}

# Long paths are the single most common first-run failure on Windows. UE nests
# intermediates deeply enough that a long root eats the 260-character limit.
if ($Layout.EngineRoot.Length -gt 60) {
    Write-Warn "The engine path is $($Layout.EngineRoot.Length) characters deep"
    Write-Detail 'UE generates very long intermediate paths. If the build reports "path too long",'
    Write-Detail 'move the SDK somewhere short like C:\DDS2SDK and re-run.'
}

Add-Summary 'Engine' $Layout.EngineRoot
Add-Summary 'Project' $Layout.ProjectFile

# ---------------------------------------------------------------------------------
# 3. Toolchain
# ---------------------------------------------------------------------------------
Write-Step 'Checking the build toolchain'

$Vs = Get-VisualStudioInfo
if ($Vs.Found) {
    Write-Ok "$($Vs.DisplayName) ($($Vs.Version))"
    Write-Detail $Vs.Path
}
else {
    Write-Warn "Visual Studio 2022 with the C++ toolset was not found - $($Vs.Reason)"
    Write-Detail 'Install "Desktop development with C++" plus these individual components:'
    Write-Detail '  - MSVC v143 - VS 2022 C++ x64/x86 build tools'
    Write-Detail '  - Windows 10/11 SDK'
    Write-Detail '  - .NET Framework 4.6.2 targeting pack'
    Write-Detail 'Build Tools alone is enough - the full IDE is optional.'
}

$Sdk = Get-WindowsSdkPresent
if ($Sdk.Found) { Write-Ok "Windows SDK $($Sdk.Version)" }
else { Write-Warn 'No Windows 10/11 SDK found - the compile step will fail without one' }

$CanBuild = ($Vs.Found -and $Sdk.Found)
if (-not $CanBuild -and -not $SkipBuild) {
    Write-Warn 'Toolchain incomplete: the wiring steps will still run, the build will be skipped.'
    $SkipBuild = $true
    Add-Summary 'Build' 'skipped (toolchain missing)'
}

# ---------------------------------------------------------------------------------
# 4. Game install
# ---------------------------------------------------------------------------------
Write-Step 'Locating the installed game'

$ResolvedPaks = $null
if ($PaksDirectory) {
    if (Test-PaksDirectory -PaksDir $PaksDirectory -SentinelPak $Config.game.sentinelPak) {
        $ResolvedPaks = (Resolve-Path -LiteralPath $PaksDirectory).Path
        Write-Ok "Paks (from -PaksDirectory): $ResolvedPaks"
    }
    else {
        Write-Fail "-PaksDirectory does not contain $($Config.game.sentinelPak): $PaksDirectory"
    }
}

if (-not $ResolvedPaks) {
    $Detected = Find-GamePaksDirectory -SteamFolderName $Config.game.steamFolderName `
                                       -PaksRelativePath $Config.game.paksRelativePath `
                                       -SentinelPak $Config.game.sentinelPak
    if ($Detected.Found) {
        $ResolvedPaks = $Detected.PaksDir
        Write-Ok "Found via $($Detected.Store): $($Detected.Library)"
        Write-Detail $ResolvedPaks
    }
}

# A path the user gave on a previous run. Re-validated rather than trusted: a remembered
# path that no longer exists mounts nothing and every asset silently goes missing.
if (-not $ResolvedPaks) {
    $remembered = Get-StateValue -State $State -Name 'PaksDirectory'
    if ($remembered) {
        if (Test-PaksDirectory -PaksDir $remembered -SentinelPak $Config.game.sentinelPak) {
            $ResolvedPaks = $remembered
            Write-Ok 'Using the game path you gave last time'
            Write-Detail $ResolvedPaks
        }
        else {
            Write-Warn "The remembered game path is no longer valid: $remembered"
        }
    }
}

if (-not $ResolvedPaks) {
    Write-Warn 'Could not find Drug Dealer Simulator 2 automatically'
    Write-Detail 'Checked: every Steam library, Epic and GOG manifests, and common games folders.'
    if (-not $Assume) {
        Write-Detail 'It is the folder containing pakchunk0-Windows.utoc, usually:'
        Write-Detail '  ...\Drug Dealer Simulator 2\DrugDealerSimulator2\Content\Paks'
        $entered = Read-PathFromUser -Question "Path to the game's Content\Paks folder (blank to skip)" -MustContain $Config.game.sentinelPak
        if ($entered) { $ResolvedPaks = $entered }
    }
}

if ($ResolvedPaks) {
    Add-Summary 'Game paks' $ResolvedPaks
    if ($Mutating) {
        $State = Set-StateValue -State $State -Name 'PaksDirectory' -Value $ResolvedPaks
        Set-InstallState -StatePath $StatePath -State $State
    }
}
else {
    Write-Warn 'No game paks located - the editor will open with no game content mounted.'
    Write-Detail "Set the path by hand in $($Layout.ProjectRoot)\GameInstallDirectory.txt and restart the editor."
    Add-Summary 'Game paks' 'NOT FOUND'
}

# ---------------------------------------------------------------------------------
# 4b. Leftovers from a previous attempt
# ---------------------------------------------------------------------------------
Write-Step 'Checking for leftovers from a previous install attempt'

if ($NoRepair) { Write-Skip 'Leftover detection (-NoRepair)' }
else {
    $Findings = @(Get-StaleInstallState -SdkRoot $SdkRoot -EngineRoot $Layout.EngineRoot `
                                        -ProjectRoot $Layout.ProjectRoot -ProjectFile $Layout.ProjectFile `
                                        -ProjectName $Config.sdk.projectName `
                                        -OptionalPlugins @($(if ($Config.PSObject.Properties.Name -contains 'optionalPlugins') { $Config.optionalPlugins | ForEach-Object { $_.name } })))
    Show-InstallFindings -Findings $Findings

    $blockers = @($Findings | Where-Object { $_.Severity -eq 'Blocker' })
    $cleanable = @($Findings | Where-Object { $_.Cleanable })

    if ($blockers.Count -gt 0 -and -not $SkipBuild) {
        Write-Warn 'Blocking issues found - the build will almost certainly fail until they are resolved.'
        if (-not $Assume) {
            if (-not (Confirm-Action -Question 'Continue anyway?' -Default $false)) {
                throw 'Stopped at user request - resolve the blockers above and re-run.'
            }
        }
    }

    if ($cleanable.Count -gt 0) {
        if ($CheckOnly) {
            Write-Info "$($cleanable.Count) item(s) could be cleaned. Re-run with -Repair to do it."
        }
        elseif ($Repair) {
            Write-Info 'Cleaning up (each item is confirmed separately):'
            $cleaned = Invoke-InstallCleanup -Findings $Findings -Assume:$Assume
            Add-Summary 'Repair' "$cleaned item(s) cleaned"
        }
        else {
            Write-Info "$($cleanable.Count) item(s) can be cleaned automatically - re-run with -Repair."
            Write-Detail 'Nothing is deleted without that switch, and it still confirms each item.'
            Add-Summary 'Repair' "$($cleanable.Count) item(s) available (-Repair not passed)"
        }
    }
}

# ---------------------------------------------------------------------------------
# 5. Updates
# ---------------------------------------------------------------------------------
Write-Step 'Checking for updates'

if ($GitInfo.Found) {
    $EngineUpdate = Get-EngineUpdateStatus -EngineRoot $Layout.EngineRoot `
                                           -Branch $Config.sdk.engineBranch `
                                           -ReleasesApi $Config.sdk.engineRepoApi `
                                           -ReleasesUrl $Config.sdk.engineReleasesUrl `
                                           -VersionStampFile (Join-Path $SdkRoot 'SDK_VERSION.txt') `
                                           -InstallerRoot $InstallerRoot
    if ($EngineUpdate.Known -and $EngineUpdate.Behind -eq 0) {
        Write-Ok "Engine: $($EngineUpdate.Message)"
        Add-Summary 'Engine updates' $EngineUpdate.Message
    }
    elseif ($EngineUpdate.Known) {
        Write-Warn "Engine: $($EngineUpdate.Message)"
        Add-Summary 'Engine updates' $EngineUpdate.Message
    }
    else {
        # The check failed. "private repo, offline, or rate limited" was three guesses in
        # one line, and the reader has to pick. Find out which it actually is - the fixes
        # have nothing in common.
        $access = Test-EngineRepoAccess -RepoUrl $Config.sdk.engineRepo
        switch ($access.Reason) {
            'NoGroupAccess' {
                Show-EngineAccessGuidance -ReleasesUrl $Config.sdk.engineReleasesUrl
                Add-Summary 'Engine updates' 'not in the Unreal Engine GitHub group (see above)'
            }
            'Offline' {
                Write-Info 'Engine: no network - skipping the update check.'
                Add-Summary 'Engine updates' 'skipped (offline)'
            }
            'NoGit' {
                Write-Info 'Engine: git is not installed, so updates cannot be checked.'
                Add-Summary 'Engine updates' 'skipped (no git)'
            }
            default {
                Write-Ok "Engine: reachable, but the release feed did not answer"
                Write-Detail $EngineUpdate.Message
                Add-Summary 'Engine updates' 'release feed unavailable'
            }
        }
    }
}
else {
    Write-Skip 'Engine update check (git not available)'
}

# ---------------------------------------------------------------------------------
# 6. Plugins
# ---------------------------------------------------------------------------------
Write-Step 'Syncing plugins'

if ($SkipPlugins) { Write-Skip 'Plugin sync (-SkipPlugins)' }
elseif (-not $GitInfo.Found) { Write-Skip 'Plugin sync (git not available)' }
elseif ($CheckOnly) {
    foreach ($plugin in $Config.plugins) { Write-Info "would sync $($plugin.name) <- $($plugin.url)" }
}
else {
    $PluginsRoot = Join-Path $Layout.ProjectRoot 'Plugins'
    if (-not (Test-Path -LiteralPath $PluginsRoot)) { New-Item -ItemType Directory -Path $PluginsRoot -Force | Out-Null }
    foreach ($plugin in $Config.plugins) {
        Write-Info "$($plugin.name) - $($plugin.description)"
        # previousUrls is newer than some installer folders. An older Sdk.Content.psm1 has no
        # -PreviousUrls, and handing it one would end the run, so it is passed only when the
        # function loaded here takes it - a folder can hold a newer script beside an older module.
        $syncArgs = @{ PluginsRoot = $PluginsRoot; Name = $plugin.name; Url = $plugin.url; Branch = $plugin.branch }
        if ($plugin.PSObject.Properties.Name -contains 'previousUrls' -and
            (Get-Command Sync-GitPlugin).Parameters.ContainsKey('PreviousUrls')) {
            $syncArgs.PreviousUrls = @($plugin.previousUrls)
        }
        $result = Sync-GitPlugin @syncArgs -Assume:$Assume
        Add-Summary $plugin.name $result.Status
    }
    Write-Detail 'These plugins are EnabledByDefault, so no .uproject edit is needed.'

    # MifBridge spans Unreal and Blender. Cloning the UE plugin sets up one half; without
    # the addon the bridge has nothing to talk to and looks broken.
    $mifBridgeRoot = Join-Path $PluginsRoot 'MifBridge'
    if (Test-Path -LiteralPath $mifBridgeRoot) {
        Write-Info 'MifBridge Blender addon'
        $addon = Install-BlenderAddon -PluginRoot $mifBridgeRoot -Stamp $Stamp
        # Report the actual reason. "Blender not installed" told someone with four copies
        # of Blender that they had none, when the truth was that their MifBridge predates
        # the addon and the detector never ran.
        switch ($addon.Reason) {
            'Installed'        { Add-Summary 'Blender addon' "installed for $($addon.Installed) Blender version(s)" }
            'NoAddonInPlugin'  { Add-Summary 'Blender addon' 'not in this MifBridge - update MifBridge to 0.3.0+' }
            'NoBlender'        { Add-Summary 'Blender addon' 'skipped (Blender not installed)' }
            'BlenderTooOld'    { Add-Summary 'Blender addon' "skipped (needs Blender 4.4+, found $($addon.Skipped) older)" }
            default            { Add-Summary 'Blender addon' 'nothing to do' }
        }
    }
}

# Optional editor conveniences. Reported, never required - the project builds and the
# editor opens without any of them, so their absence must not read as a problem.
if ($Config.PSObject.Properties.Name -contains 'optionalPlugins') {
    $PluginsRoot = Join-Path $Layout.ProjectRoot 'Plugins'
    $missingOptional = New-Object System.Collections.ArrayList
    foreach ($opt in $Config.optionalPlugins) {
        if (Test-Path -LiteralPath (Join-Path $PluginsRoot $opt.name)) {
            Write-Detail "$($opt.name) - present"
        }
        else {
            [void]$missingOptional.Add($opt)
        }
    }
    if ($missingOptional.Count -gt 0) {
        Write-Info "Optional plugins not installed ($($missingOptional.Count)) - none of these are required:"
        foreach ($opt in $missingOptional) {
            Write-Detail "$($opt.name) - $($opt.description)"
            if ($opt.url) { Write-Detail "    $($opt.url)" }
        }
    }
}

if ($UpdateOnly) {
    # NOT Write-Step. That prints a "[N] ..." header, and the window maps N to the Nth
    # setup step - so this consumed number 8 and left "Connect project to engine" chipped
    # Running forever, on a run that had deliberately stopped early and done nothing
    # wrong. An early exit is not a step.
    Write-Host ''
    Write-Host '  Update-only run complete' -ForegroundColor White -BackgroundColor DarkBlue
    Write-Info 'Config, project files and build were not touched (-UpdateOnly).'
    $Summary | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    $updateWarnings = @(Get-InstallWarnings)
    if ($updateWarnings.Count -gt 0) { Write-Host "  $($updateWarnings.Count) warning(s) above." -ForegroundColor Yellow }
    try { Stop-Transcript | Out-Null } catch { }
    exit 0
}

# ---------------------------------------------------------------------------------
# 7. Wiring
# ---------------------------------------------------------------------------------
Write-Step 'Wiring the project to this machine'

if ($CheckOnly) {
    Write-Info "would register engine $($Layout.EngineRoot) under a GUID in HKCU"
    Write-Info "would set EngineAssociation in $($Layout.ProjectFile)"
    if ($ResolvedPaks) { Write-Info "would write GameInstallDirectory.txt -> $ResolvedPaks" }
}
else {
    $EngineGuid = Register-UnrealEngineBuild -EngineRoot $Layout.EngineRoot
    Set-ProjectEngineAssociation -ProjectFile $Layout.ProjectFile -EngineGuid $EngineGuid -Stamp $Stamp | Out-Null
    Add-Summary 'Engine GUID' $EngineGuid

    if ($ResolvedPaks) {
        Set-GameInstallDirectory -ProjectRoot $Layout.ProjectRoot -PaksDir $ResolvedPaks -Stamp $Stamp | Out-Null
    }

    # The SDK ships no game assets, so Content can legitimately be absent. UE expects the
    # folder to exist regardless - creating it empty costs nothing and avoids a confusing
    # startup failure on a fresh extract.
    $contentDir = Join-Path $Layout.ProjectRoot 'Content'
    if (-not (Test-Path -LiteralPath $contentDir)) {
        New-Item -ItemType Directory -Path $contentDir -Force | Out-Null
        Write-Ok 'Created the empty Content folder (game content comes from the mounted paks)'
    }
}

# ---------------------------------------------------------------------------------
# 8. Modkit overlay
# ---------------------------------------------------------------------------------
Write-Step 'Applying the modkit config overlay'

$OverlayRoot = $null
foreach ($candidate in @(
    (Join-Path $SdkRoot 'modkit\sdk-overlay'),
    (Join-Path $Layout.EngineRoot 'modkit\sdk-overlay'),
    (Join-Path $InstallerRoot '..\sdk-overlay')
)) {
    if (Test-Path -LiteralPath $candidate) { $OverlayRoot = (Resolve-Path -LiteralPath $candidate).Path; break }
}

if (-not $OverlayRoot) {
    Write-Warn 'modkit/sdk-overlay not found - config overlay skipped'
    Write-Detail 'Without it the modkit cvars exist but stay at stock defaults, which is'
    Write-Detail 'the usual reason a modkit console command appears to do nothing.'
    Add-Summary 'Config overlay' 'NOT APPLIED (overlay missing)'
}
elseif ($CheckOnly) {
    Write-Info "would merge ini snippets from $OverlayRoot"
}
else {
    $Overlay = Install-OverlayConfig -OverlayRoot $OverlayRoot -ProjectRoot $Layout.ProjectRoot -Stamp $Stamp
    Add-Summary 'Config overlay' 'applied'
    if ($Overlay.StubApplied) { Add-Summary 'Oceanology stub' 'updated (rebuild required)' }
}

# ---------------------------------------------------------------------------------
# 8b. Premade asset registry (recovered from the player's own game files)
# ---------------------------------------------------------------------------------
Write-Step 'Recovering the asset registry from your game install'

if (-not $ResolvedPaks) {
    Write-Warn 'Cannot recover the asset registry - the game paks were not located'
    Add-Summary 'Asset registry' 'SKIPPED (no paks)'
}
elseif ($CheckOnly) {
    Write-Info 'would extract AssetRegistry.bin from the game pak into the project root'
}
else {
    $PakTool = Find-UnrealPak -EngineRoot $Layout.EngineRoot -SdkRoot $SdkRoot
    if (-not $PakTool) {
        Write-Warn 'No UnrealPak.exe found on this machine - cannot recover the asset registry'
        Write-Detail 'Installed builds ship one; a source checkout has to compile it first.'
        Write-Detail 'Searched: this engine, the SDK folder, and every registered engine.'
        Write-Detail ''
        Write-Detail 'Fix it either way:'
        Write-Detail "  build it   -> `"$($Layout.EngineRoot)\Engine\Build\BatchFiles\Build.bat`" UnrealPak Win64 Development"
        Write-Detail '  or borrow  -> point -EngineRoot at an installed build for one run'
        Write-Detail ''
        Write-Detail 'Without AssetRegistry.bin the editor opens and mounts the paks, but the'
        Write-Detail 'Content Browser is empty - which looks like a broken SDK and is not one.'
        Add-Summary 'Asset registry' 'SKIPPED (no UnrealPak anywhere)'
    }
    else {
        $UnrealPak = $PakTool.Path
        if ($PakTool.Source -ne 'this engine') {
            # Borrowing is fine - UnrealPak is a standalone container reader - but say so,
            # because a version mismatch is the one thing that would break it.
            Write-Info "Using UnrealPak from $($PakTool.Source)"
            Write-Detail $UnrealPak
            $wantedVersion = Get-EngineVersion -EngineRoot $Layout.EngineRoot
            if ($wantedVersion -and $PakTool.Version -and $PakTool.Version -ne $wantedVersion) {
                Write-Warn "That UnrealPak is UE $($PakTool.Version) but this SDK is UE $wantedVersion"
                Write-Detail 'Reading newer containers with an older UnrealPak can fail in ways that look like a corrupt game install.'
            }
        }

        $registry = Install-PremadeAssetRegistry -UnrealPakExe $UnrealPak -PaksDir $ResolvedPaks `
                                                 -ProjectRoot $Layout.ProjectRoot -Stamp $Stamp `
                                                 -Force:$ForceAssetRegistry
        if ($registry.Success) {
            if ($registry.Extracted) { Add-Summary 'Asset registry' 'recovered from game paks' }
            else { Add-Summary 'Asset registry' 'already present' }
        }
        else { Add-Summary 'Asset registry' 'NOT RECOVERED' }

        # Cook/editor parity. A mismatch here renders cooked content grey or black and
        # reads as a renderer bug, so it is worth stating explicitly either way.
        $parity = Test-CookConfigParity -UnrealPakExe $UnrealPak -PaksDir $ResolvedPaks -ProjectRoot $Layout.ProjectRoot
        if ($parity) {
            $disagreements = @($parity | Where-Object { -not $_.Agrees })
            if ($disagreements.Count -eq 0) {
                Write-Ok 'Editor config matches what the game was cooked with'
                foreach ($row in $parity) { Write-Detail "$($row.Key) = $($row.Project) (cooked: $($row.Cooked))" }
            }
            else {
                Write-Warn 'Editor config does NOT match the cook - this is what turns cooked content grey'
                foreach ($row in $disagreements) {
                    Write-Detail "$($row.Key): project=$($row.Project), cooked with=$($row.Cooked)"
                }
                Write-Detail 'The sdk-overlay snippet sets these. If they still disagree, something below'
                Write-Detail 'the overlay block in DefaultEngine.ini is overriding it.'
            }
        }
    }
}

# ---------------------------------------------------------------------------------
# 9. Optional tools
# ---------------------------------------------------------------------------------
Write-Step 'Optional tools'

$ToolsDir = Join-Path $SdkRoot 'Tools'

# Tools download by default now. Neither is needed to open the project or to mod - the
# editor reads game content straight from the mounted paks - but having them present is
# what makes the kit feel complete, and both come from pinned official repos with the URL
# and SHA256 printed before anything is fetched. -NoFetchTools opts out.
$ShouldFetch = (-not $NoFetchTools) -or $FetchTools

$FModel = Find-FModel
if ($FModel.Found) {
    Write-Ok "FModel found: $($FModel.Exe)"
    if ($ConfigureFModel -and $ResolvedPaks -and $Mutating) {
        $exportDir = Join-Path $SdkRoot '_FModelExports'
        Set-FModelGameDirectory -PaksDir $ResolvedPaks -OutputDir $exportDir -Stamp $Stamp | Out-Null
        Add-Summary 'FModel' 'configured for DDS2'
    }
    elseif (-not $ConfigureFModel) {
        Write-Info 'Not reconfigured. Re-run with -ConfigureFModel to point it at DDS2.'
        Write-Detail 'That edits a shared user-level config, so it is opt-in.'
    }
}
else {
    Write-Info "FModel not installed - optional. Get it at $($Config.tools.fmodel.homepage)"
    if ($ShouldFetch -and $Mutating) {
        $installed = Install-ToolFromGitHub -ReleaseApi $Config.tools.fmodel.repoApi `
                                            -AssetMatch $Config.tools.fmodel.assetMatch `
                                            -ExeName 'FModel.exe' -ToolsDir $ToolsDir -DisplayName 'FModel'
        if ($installed -and $ConfigureFModel -and $ResolvedPaks) {
            Set-FModelGameDirectory -PaksDir $ResolvedPaks -OutputDir (Join-Path $SdkRoot '_FModelExports') -Stamp $Stamp | Out-Null
        }
    }
    elseif ($NoFetchTools) { Write-Detail 'Skipped (-NoFetchTools).' }
}

$Retoc = Find-Retoc -SdkToolsDir $ToolsDir
if ($Retoc) { Write-Ok "retoc found: $Retoc" }
else {
    Write-Info "retoc not installed - only needed for -PullAssets. See $($Config.tools.retoc.homepage)"
    if ($ShouldFetch -and $Mutating) {
        $Retoc = Install-ToolFromGitHub -ReleaseApi $Config.tools.retoc.repoApi `
                                        -AssetMatch $Config.tools.retoc.assetMatch `
                                        -ExeName 'retoc.exe' -ToolsDir $ToolsDir -DisplayName 'retoc'
    }
    elseif ($NoFetchTools) { Write-Detail 'Skipped (-NoFetchTools).' }
}

# ---------------------------------------------------------------------------------
# 10. Asset pull
# ---------------------------------------------------------------------------------
Write-Step 'Game asset extraction'

if (-not $PullAssets) {
    Write-Skip 'Asset extraction (not requested)'
    Write-Info 'The editor mounts the game paks directly, so this is not needed to open the project.'
    Write-Info 'Re-run with -PullAssets to also extract loose .uasset copies for reference.'
}
elseif (-not $ResolvedPaks) { Write-Warn 'Cannot extract assets - the game paks were not located' }
elseif (-not $Retoc) {
    Write-Warn 'Cannot extract assets - retoc.exe not found'
    Write-Detail "Install it from $($Config.tools.retoc.homepage), or drop retoc.exe in $SdkRoot\Tools"
}
elseif ($CheckOnly) { Write-Info 'would run retoc to-legacy over the game paks' }
else {
    $stagingDir = Join-Path $SdkRoot '_ExtractedAssets'
    Write-Warn 'Extraction lands in a STAGING folder, not Content - this is deliberate.'
    Write-Detail 'A loose file shadows the cooked IoStore package of the same name. Copying a'
    Write-Detail 'full extraction into Content replaces the real 2233-cell IslaSombra with a'
    Write-Detail 'flattened, landscape-free monolith. Copy in only what you mean to edit.'

    $proceed = Confirm-Action -Question "Extract game assets to $stagingDir (tens of GB, 20+ minutes)?" -Default $false -Assume:$Assume
    if ($proceed) {
        $pull = Invoke-AssetPull -RetocExe $Retoc -PaksDir $ResolvedPaks -OutputDir $stagingDir -Filter $AssetFilter
        if ($pull.Success) {
            Write-AssetStagingReadme -OutputDir $stagingDir -ProjectRoot $Layout.ProjectRoot
            Add-Summary 'Assets extracted' "$($pull.SizeGB) GB -> $stagingDir"
        }
    }
    else { Write-Skip 'Asset extraction (declined)' }
}

# ---------------------------------------------------------------------------------
# 11. Project files
# ---------------------------------------------------------------------------------
Write-Step 'Generating the solution'

if ($CheckOnly) { Write-Info 'would run UnrealBuildTool -projectfiles' }
elseif ($SkipProjectFiles) {
    Write-Skip 'Solution generation (-SkipProjectFiles)'
    Add-Summary 'Solution' 'skipped'
}
else {
    $generated = New-ProjectFiles -EngineRoot $Layout.EngineRoot -ProjectFile $Layout.ProjectFile `
                                  -IsInstalledBuild $Layout.IsInstalledBuild
    if ($generated) { Add-Summary 'Solution' 'generated' }
    else { Add-Summary 'Solution' 'FAILED' }
}

# ---------------------------------------------------------------------------------
# 12. Build
# ---------------------------------------------------------------------------------
Write-Step 'Building the editor target'

if ($CheckOnly) { Write-Info "would build $($Config.sdk.editorTarget) with $BuildJobs parallel action(s)" }
elseif ($SkipBuild) {
    Write-Skip 'Build'
    Write-Info 'Everything else is wired. Run this script again without -SkipBuild to compile.'
    Add-Summary 'Build' 'skipped'
}
else {
    $built = Invoke-EditorBuild -EngineRoot $Layout.EngineRoot -ProjectFile $Layout.ProjectFile `
                                -Target $Config.sdk.editorTarget -Jobs $BuildJobs `
                                -Configuration $Config.build.configuration -Platform $Config.build.platform -Clean:$Rebuild
    if ($built) {
        if (Test-EditorBinary -ProjectRoot $Layout.ProjectRoot -ProjectName $Config.sdk.projectName) {
            Write-Ok 'Editor module binary present'
            Add-Summary 'Build' 'succeeded'
        }
        else {
            Write-Warn 'Build reported success but no UnrealEditor-<project>.dll was produced'
            Add-Summary 'Build' 'succeeded (binary not found)'
        }
    }
    else { Add-Summary 'Build' 'FAILED' }
}

# ---------------------------------------------------------------------------------
# 13. Launcher
# ---------------------------------------------------------------------------------
Write-Step 'Writing the launcher'

if ($CheckOnly) { Write-Info 'would write Launch_CookedEditor.bat and a desktop shortcut' }
else {
    $launcher = Write-LauncherScript -ProjectRoot $Layout.ProjectRoot -EditorExe $Layout.EditorExe -ProjectFile $Layout.ProjectFile
    Add-Summary 'Launcher' $launcher

    $desktop = [Environment]::GetFolderPath('Desktop')
    if ($desktop -and (Test-Path -LiteralPath $desktop)) {
        $shortcut = Join-Path $desktop 'DDS2 Cooked Editor.lnk'
        $created = New-Shortcut -ShortcutPath $shortcut -TargetPath $Layout.EditorExe `
                                -Arguments ('"{0}"' -f $Layout.ProjectFile) `
                                -WorkingDirectory $Layout.ProjectRoot `
                                -Description 'Open the DDS2 project in the cooked editor' `
                                -IconPath $Layout.EditorExe
        # Targets the editor exe directly, exactly as the .bat does, so the shortcut
        # cannot be hijacked by whichever engine happens to own the .uproject association.
        if ($created) { Write-Ok 'Desktop shortcut created: DDS2 Cooked Editor' }
    }
}

# ---------------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------------
Write-Banner -Title 'Summary'
$Summary | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

$warnings = @(Get-InstallWarnings)
$failures = @(Get-InstallFailures)

if ($failures.Count -gt 0) {
    Write-Host '  Failures:' -ForegroundColor Red
    foreach ($failure in $failures) { Write-Host "    X $failure" -ForegroundColor Red }
}
if ($warnings.Count -gt 0) {
    Write-Host '  Warnings:' -ForegroundColor Yellow
    foreach ($warning in $warnings) { Write-Host "    ! $warning" -ForegroundColor Yellow }
}

Write-Host ''
if ($failures.Count -eq 0) {
    if ($CheckOnly) { Write-Host '  Check complete - nothing was modified.' -ForegroundColor Green }
    else { Write-Host '  Setup complete.' -ForegroundColor Green }
    if (-not $CheckOnly) {
        Write-Host "  Launch with: $($Layout.ProjectRoot)\Launch_CookedEditor.bat" -ForegroundColor Green
        Write-Host ''
        Write-Host '  FIRST LAUNCH IS SLOW AND THAT IS NORMAL.' -ForegroundColor Yellow
        Write-Host '  The editor compiles shaders and builds its derived data cache the first time.' -ForegroundColor Gray
        Write-Host '  Expect a long stretch on the splash screen and a "Compiling Shaders" counter in' -ForegroundColor Gray
        Write-Host '  the corner running to five figures. It is not frozen. Later launches are quick.' -ForegroundColor Gray
        Write-Host ''
        Write-Host '  Use Unlit view mode - Lit renders black, because Lumen has no cooked data.' -ForegroundColor Gray
        Write-Host ''
        Write-Host '  Sanity check in the editor console once IslaSombra is open:' -ForegroundColor Gray
        Write-Host '    wp.modkit.CookedCells.AutoLoad     - should print a value, not "unknown command"' -ForegroundColor DarkGray
        Write-Host '    oceanology.modkit.DrawWaterSurface - unknown means the Oceanology stub did not build' -ForegroundColor DarkGray
    }
}
else {
    Write-Host '  Setup finished with failures - see above.' -ForegroundColor Red
}
Write-Host "  Log: $LogPath" -ForegroundColor DarkGray
Write-Host ''

}
catch {
    Write-Host ''
    Write-Host "FATAL: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    Write-Host "Log: $LogPath" -ForegroundColor DarkGray
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

try { Stop-Transcript | Out-Null } catch { }
if (@(Get-InstallFailures).Count -gt 0) { exit 1 }
exit 0


