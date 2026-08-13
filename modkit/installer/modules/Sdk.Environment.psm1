<#
    Sdk.Environment - what the machine has, and where the SDK / game actually live.

    Nothing in here writes to disk. It answers questions; the Setup module acts on them.
#>

function Get-BuildCapacity {
    <#
      How many compile actions this machine can run at once.

      Two ceilings, take the lower:
        * logical processors           - UBT will not usefully exceed this
        * RAM / GbPerCompileAction     - a UE C++ action peaks around 1.5 GB; oversubscribing
                                         RAM sends the machine to the page file and a 40-minute
                                         build becomes a 4-hour one

      This is the same shape as UBT's own heuristic, computed up front so the number
      can be shown to the user and overridden.
    #>
    param([double]$GbPerCompileAction = 1.5)

    $logical = [Environment]::ProcessorCount
    $physical = $logical

    try {
        $cpus = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop
        $cores = ($cpus | Measure-Object -Property NumberOfCores -Sum).Sum
        if ($cores -gt 0) { $physical = [int]$cores }
        $cpuName = ($cpus | Select-Object -First 1).Name
    }
    catch { $cpuName = 'unknown CPU' }

    $ramGB = 0
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $ramGB = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    }
    catch { }

    $ramCeiling = $logical
    if ($ramGB -gt 0) {
        $ramCeiling = [int][Math]::Floor($ramGB / $GbPerCompileAction)
    }

    $jobs = [Math]::Min($logical, $ramCeiling)
    if ($jobs -lt 1) { $jobs = 1 }

    $limitedBy = 'cores'
    if ($ramCeiling -lt $logical) { $limitedBy = 'RAM' }

    return [pscustomobject]@{
        CpuName          = ($cpuName -replace '\s+', ' ').Trim()
        PhysicalCores    = $physical
        LogicalCores     = $logical
        RamGB            = $ramGB
        RamCeiling       = $ramCeiling
        RecommendedJobs  = $jobs
        LimitedBy        = $limitedBy
    }
}

function Get-VisualStudioInfo {
    <#
      vswhere is installed by any VS 2017+ installer and lives at a fixed path.
      -products * so Build Tools (no IDE) counts, which is all UBT needs.
    #>
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) {
        return [pscustomobject]@{ Found = $false; Reason = 'vswhere.exe not present - no Visual Studio installer has ever run' }
    }

    $raw = & $vswhere -products '*' -version '[17.0,18.0)' `
                      -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' `
                      -format json 2>$null
    $joined = ($raw | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($joined) -or $joined -eq '[]') {
        return [pscustomobject]@{ Found = $false; Reason = 'No VS 2022 install with the MSVC v143 x64 toolset (VC.Tools.x86.x64)' }
    }

    try { $parsed = $joined | ConvertFrom-Json } catch {
        return [pscustomobject]@{ Found = $false; Reason = 'vswhere returned output this script could not parse' }
    }

    $first = @($parsed)[0]
    return [pscustomobject]@{
        Found       = $true
        DisplayName = $first.displayName
        Version     = $first.installationVersion
        Path        = $first.installationPath
        Reason      = $null
    }
}

function Get-WindowsSdkPresent {
    $roots = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Include'),
        (Join-Path $env:ProgramFiles 'Windows Kits\10\Include')
    )
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath $root) {
            $versions = Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match '^10\.' }
            if ($versions) {
                return [pscustomobject]@{ Found = $true; Version = ($versions | Sort-Object Name | Select-Object -Last 1).Name }
            }
        }
    }
    return [pscustomobject]@{ Found = $false; Version = $null }
}

function Get-GitInfo {
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if (-not $cmd) { return [pscustomobject]@{ Found = $false; Version = $null; Path = $null } }
    $version = (& git --version 2>$null | Out-String).Trim()
    return [pscustomobject]@{ Found = $true; Version = $version; Path = $cmd.Source }
}

function Resolve-SdkLayout {
    <#
      Finds the engine root and the game project.

      The shipped 7z puts Engine\ and Game\ side by side under one root, but people
      extract the two halves separately all the time, so this searches outward from
      the installer before giving up and asking.

      Engine root  = folder containing Engine\Binaries\Win64\UnrealEditor.exe
      Project root = folder containing <ProjectName>.uproject
    #>
    param(
        [Parameter(Mandatory = $true)][string]$StartPath,
        [Parameter(Mandatory = $true)][string]$ProjectName,
        [string]$EngineRootOverride,
        [string]$ProjectRootOverride
    )

    $engineMarker  = 'Engine\Binaries\Win64\UnrealEditor.exe'
    $projectMarker = "$ProjectName.uproject"
    $start = (Resolve-Path -LiteralPath $StartPath).Path

    # Search happens in two passes, and the difference matters.
    #
    # INSIDE  - the SDK root and its immediate subfolders. Anything found here is
    #           unambiguously part of this SDK.
    # OUTSIDE - the root's parent and that parent's other children, for people who
    #           extracted the engine and the project halves side by side rather than
    #           under one root.
    #
    # The outside pass used to walk five levels up and enumerate every sibling of
    # every ancestor. Point the installer at an empty folder in %TEMP% and it would
    # happily adopt an unrelated SDK from somewhere else in %TEMP% and start writing
    # to it. Outside matches are now reported as such, and the caller decides.
    # Two levels deep, not one. The shipped archive extracts the engine to
    # <SdkRoot>\Engine\Windows\, so the engine root is a GRANDCHILD of the SDK root and a
    # one-level search never sees it - it checks <SdkRoot>\Engine\Engine\Binaries\... and
    # gives up. This is the standard layout, not an edge case, and it shipped broken
    # because the test fixture put the engine at <root>\Engine\Binaries\ - a shape the
    # real archive never produces.
    function Get-CandidateDirs {
        param([string]$Root, [int]$Depth)
        $found = New-Object System.Collections.ArrayList
        [void]$found.Add($Root)
        $frontier = @($Root)
        for ($level = 0; $level -lt $Depth; $level++) {
            $next = New-Object System.Collections.ArrayList
            foreach ($dir in $frontier) {
                Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue |
                    ForEach-Object { [void]$found.Add($_.FullName); [void]$next.Add($_.FullName) }
            }
            if ($next.Count -eq 0) { break }
            $frontier = $next.ToArray()
        }
        return $found
    }

    $inside = Get-CandidateDirs -Root $start -Depth 2

    $outside = New-Object System.Collections.ArrayList
    $parent = Split-Path -Parent $start
    if ($parent -and (Test-Path -LiteralPath $parent)) {
        Get-ChildItem -LiteralPath $parent -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $start } |
            ForEach-Object {
                # One level down each sibling too, for the same reason.
                foreach ($c in (Get-CandidateDirs -Root $_.FullName -Depth 1)) { [void]$outside.Add($c) }
            }
    }

    function Find-Marker {
        param($Candidates, [string]$Marker, [string]$NestedMarker)
        foreach ($candidate in $Candidates) {
            if (Test-Path -LiteralPath (Join-Path $candidate $Marker)) { return $candidate }
            if ($NestedMarker -and (Test-Path -LiteralPath (Join-Path $candidate $NestedMarker))) { return $candidate }
        }
        return $null
    }

    $engineOutside = $false
    $engineRoot = $null
    if ($EngineRootOverride) {
        $engineRoot = (Resolve-Path -LiteralPath $EngineRootOverride).Path
    }
    else {
        $engineRoot = Find-Marker -Candidates $inside -Marker $engineMarker
        if (-not $engineRoot) {
            $engineRoot = Find-Marker -Candidates $outside -Marker $engineMarker
            if ($engineRoot) { $engineOutside = $true }
        }
    }

    $projectOutside = $false
    $projectFile = $null
    if ($ProjectRootOverride) {
        $probe = Join-Path $ProjectRootOverride $projectMarker
        if (Test-Path -LiteralPath $probe) { $projectFile = (Resolve-Path -LiteralPath $probe).Path }
    }
    else {
        $found = Find-Marker -Candidates $inside -Marker $projectMarker -NestedMarker "Game\$projectMarker"
        if (-not $found) {
            $found = Find-Marker -Candidates $outside -Marker $projectMarker -NestedMarker "Game\$projectMarker"
            if ($found) { $projectOutside = $true }
        }
        if ($found) {
            $probe = Join-Path $found $projectMarker
            if (-not (Test-Path -LiteralPath $probe)) { $probe = Join-Path $found "Game\$projectMarker" }
            $projectFile = (Resolve-Path -LiteralPath $probe).Path
        }
    }

    $projectRoot = $null
    if ($projectFile) { $projectRoot = Split-Path -Parent $projectFile }

    $isInstalledBuild = $false
    if ($engineRoot) {
        $isInstalledBuild = Test-Path -LiteralPath (Join-Path $engineRoot 'Engine\Build\InstalledBuild.txt')
    }

    return [pscustomobject]@{
        EngineRoot       = $engineRoot
        ProjectRoot      = $projectRoot
        ProjectFile      = $projectFile
        IsInstalledBuild = $isInstalledBuild
        EngineOutsideRoot  = $engineOutside
        ProjectOutsideRoot = $projectOutside
        SearchRoot         = $start
        EditorExe        = $(if ($engineRoot) { Join-Path $engineRoot $engineMarker } else { $null })
        BuildBat         = $(if ($engineRoot) { Join-Path $engineRoot 'Engine\Build\BatchFiles\Build.bat' } else { $null })
        UbtExe           = $(if ($engineRoot) { Join-Path $engineRoot 'Engine\Binaries\DotNET\UnrealBuildTool\UnrealBuildTool.exe' } else { $null })
    }
}

function Get-SteamLibraryPaths {
    <#
      Steam's own install path comes from the registry; the extra libraries come from
      libraryfolders.vdf. Parsed with a regex rather than a real VDF parser because the
      only thing needed is the "path" values, and the format for those is stable.
    #>
    $steamRoots = New-Object System.Collections.ArrayList

    foreach ($key in @('HKCU:\SOFTWARE\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam')) {
        try {
            $prop = Get-ItemProperty -Path $key -ErrorAction Stop
            foreach ($value in @($prop.SteamPath, $prop.InstallPath)) {
                if ($value -and (Test-Path -LiteralPath $value)) {
                    [void]$steamRoots.Add((Resolve-Path -LiteralPath $value).Path)
                }
            }
        }
        catch { }
    }

    $libraries = New-Object System.Collections.ArrayList
    foreach ($root in $steamRoots) {
        if (-not $libraries.Contains($root)) { [void]$libraries.Add($root) }
        $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (-not (Test-Path -LiteralPath $vdf)) { continue }
        $text = Get-Content -LiteralPath $vdf -Raw -ErrorAction SilentlyContinue
        foreach ($match in [regex]::Matches($text, '"path"\s*"([^"]+)"')) {
            $path = $match.Groups[1].Value -replace '\\\\', '\'
            if ((Test-Path -LiteralPath $path) -and -not $libraries.Contains($path)) {
                [void]$libraries.Add($path)
            }
        }
    }
    return $libraries.ToArray()
}

function Get-DefaultSdkRoot {
    <#
      Works out the SDK root when the user did not pass -SdkRoot.

      The installer lives at <SdkRoot>\modkit\installer, so the parent of the installer
      folder is always "modkit" - never the SDK root. Taking the parent blindly pointed
      the whole thing one level too deep and the layout search then had to find the
      engine as a "sibling", which is the ambiguous path that refuses under -Unattended.

      Walk up instead, and stop at the first folder that actually looks like an SDK:
      one holding the engine, or the project, or both.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$StartPath,
        [string]$ProjectName = 'DrugDealerSimulator2'
    )

    $current = (Resolve-Path -LiteralPath $StartPath).Path
    for ($i = 0; $i -lt 6 -and $current; $i++) {
        # The engine can sit one or two levels under the root: the shipped archive uses
        # Engine\Windows\, so <root>\Engine\Binaries\... alone misses the normal case.
        $hasEngine = (Test-Path -LiteralPath (Join-Path $current 'Engine\Binaries\Win64\UnrealEditor.exe')) -or
                     (@(Get-ChildItem -LiteralPath $current -Directory -Force -ErrorAction SilentlyContinue |
                        Where-Object {
                            (Test-Path -LiteralPath (Join-Path $_.FullName 'Engine\Binaries\Win64\UnrealEditor.exe')) -or
                            (@(Get-ChildItem -LiteralPath $_.FullName -Directory -Force -ErrorAction SilentlyContinue |
                               Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Engine\Binaries\Win64\UnrealEditor.exe') }).Count -gt 0)
                        }).Count -gt 0)

        $hasProject = (Test-Path -LiteralPath (Join-Path $current "$ProjectName.uproject")) -or
                      (Test-Path -LiteralPath (Join-Path $current "Game\$ProjectName.uproject")) -or
                      (@(Get-ChildItem -LiteralPath $current -Directory -Force -ErrorAction SilentlyContinue |
                         Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "$ProjectName.uproject") }).Count -gt 0)

        if ($hasEngine -or $hasProject) { return $current }
        $current = Split-Path -Parent $current
    }

    # Nothing recognisable overhead - fall back to the old behaviour so the caller still
    # gets a usable starting point to search from or to show in a folder picker.
    return (Split-Path -Parent (Resolve-Path -LiteralPath $StartPath).Path)
}

function Get-BlenderInstalls {
    <#
      Every Blender on this machine, newest first.

      Registry uninstall entries are the reliable source - Blender registers one per
      version and they coexist, so "the Blender install" is usually several. The
      Program Files sweep catches portable or hand-placed copies the registry missed.

      Version comes from the folder name ("Blender 4.4") rather than DisplayVersion,
      because the per-version addon directory under %APPDATA% is keyed on the major.minor
      folder name, and that is what the caller actually needs.
    #>
    $found = New-Object System.Collections.ArrayList

    function Get-BlenderVersion {
        <#
          The install folder is only sometimes named "Blender 4.4". Steam installs to
          common\Blender, portable copies to whatever the user unzipped to, and a
          version-less folder used to make the whole entry unusable - the addon
          installer skips anything with no version, so a perfectly good Blender was
          reported as "not installed".

          Every Blender ships a version-named data folder next to the exe (4.4\python,
          4.4\scripts). Read that, and only shell out to --version as a last resort.
        #>
        param([string]$Root)

        if ((Split-Path -Leaf $Root) -match '(\d+)\.(\d+)') { return "$($Matches[1]).$($Matches[2])" }

        $versioned = Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -match '^\d+\.\d+$' } |
                     Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
        if ($versioned) { return $versioned.Name }

        try {
            $out = & (Join-Path $Root 'blender.exe') '--version' 2>$null | Select-Object -First 1
            if ($out -match 'Blender\s+(\d+)\.(\d+)') { return "$($Matches[1]).$($Matches[2])" }
        }
        catch { }
        return $null
    }

    function Add-Blender {
        param([string]$Root)
        if (-not $Root) { return }
        $Root = $Root.Trim().Trim('"').TrimEnd('\')
        if (-not $Root -or -not (Test-Path -LiteralPath $Root)) { return }

        # Callers may hand over the exe itself (registry DisplayIcon, PATH lookup).
        if ((Test-Path -LiteralPath $Root -PathType Leaf)) { $Root = Split-Path -Parent $Root }

        $exe = Join-Path $Root 'blender.exe'
        if (-not (Test-Path -LiteralPath $exe)) { return }
        foreach ($existing in $found) { if ($existing.Path -ieq $Root) { return } }

        $version = Get-BlenderVersion -Root $Root
        [void]$found.Add([pscustomobject]@{
            Path    = $Root
            Exe     = $exe
            Version = $version
            AddonDir = $(if ($version) { Join-Path $env:APPDATA "Blender Foundation\Blender\$version\scripts\addons" } else { $null })
        })
    }

    # Registry uninstall entries. InstallLocation is the happy path but is routinely
    # empty, in which case DisplayIcon or UninstallString still point into the install.
    foreach ($key in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        Get-ItemProperty $key -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like 'Blender*' } |
            ForEach-Object {
                Add-Blender -Root $_.InstallLocation
                foreach ($hint in @($_.DisplayIcon, $_.UninstallString)) {
                    if (-not $hint) { continue }
                    $clean = ($hint -split ',')[0].Trim().Trim('"')
                    if ($clean) { Add-Blender -Root (Split-Path -Parent $clean) }
                }
            }
    }

    # The .blend file association - reliable even for portable copies the user registered.
    foreach ($assoc in @('Registry::HKEY_CLASSES_ROOT\blendfile\shell\open\command',
                         'Registry::HKEY_CLASSES_ROOT\Applications\blender.exe\shell\open\command')) {
        try {
            $cmd = (Get-ItemProperty -Path $assoc -ErrorAction Stop).'(default)'
            if ($cmd -match '"?([A-Za-z]:\\[^"]*?blender\.exe)"?') { Add-Blender -Root (Split-Path -Parent $Matches[1]) }
        }
        catch { }
    }

    # App Paths.
    foreach ($ap in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\blender.exe',
                      'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\blender.exe')) {
        try {
            $v = (Get-ItemProperty -Path $ap -ErrorAction Stop).'(default)'
            if ($v) { Add-Blender -Root (Split-Path -Parent ($v.Trim().Trim('"'))) }
        }
        catch { }
    }

    # Standard install roots, including the per-user one and the Steam build (appid
    # 365670), which installs to steamapps\common\Blender with no version in the name.
    $roots = New-Object System.Collections.ArrayList
    foreach ($base in @((Join-Path $env:ProgramFiles 'Blender Foundation'),
                        (Join-Path ${env:ProgramFiles(x86)} 'Blender Foundation'),
                        (Join-Path $env:LOCALAPPDATA 'Programs\Blender Foundation'),
                        (Join-Path $env:LOCALAPPDATA 'Blender Foundation'))) {
        if ($base) { [void]$roots.Add($base) }
    }
    try { foreach ($lib in (Get-SteamLibraryPaths)) { [void]$roots.Add((Join-Path $lib 'steamapps\common')) } } catch { }

    foreach ($base in $roots) {
        if (-not (Test-Path -LiteralPath $base)) { continue }
        # The root itself may be an install (per-user layouts do this).
        Add-Blender -Root $base
        Get-ChildItem -LiteralPath $base -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'Blender*' -or $_.Name -match '^\d+\.\d+$' } |
            ForEach-Object { Add-Blender -Root $_.FullName }
    }

    $onPath = Get-Command 'blender.exe' -ErrorAction SilentlyContinue
    if ($onPath) { Add-Blender -Root (Split-Path -Parent $onPath.Source) }

    return ($found | Sort-Object { if ($_.Version) { [version]$_.Version } else { [version]'0.0' } } -Descending)
}

function Get-EpicGameRoots {
    <#
      Epic writes one .item manifest per installed game, each a small JSON blob with
      InstallLocation and DisplayName.
    #>
    $manifestDir = Join-Path $env:ProgramData 'Epic\EpicGamesLauncher\Data\Manifests'
    $roots = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $manifestDir)) { return $roots.ToArray() }

    foreach ($item in (Get-ChildItem -LiteralPath $manifestDir -Filter '*.item' -File -Force -ErrorAction SilentlyContinue)) {
        try {
            $manifest = (Get-Content -LiteralPath $item.FullName -Raw) | ConvertFrom-Json
            if ($manifest.InstallLocation -and (Test-Path -LiteralPath $manifest.InstallLocation)) {
                [void]$roots.Add([pscustomobject]@{ Name = $manifest.DisplayName; Path = $manifest.InstallLocation; Store = 'Epic' })
            }
        }
        catch { }
    }
    return $roots.ToArray()
}

function Get-GogGameRoots {
    $roots = New-Object System.Collections.ArrayList
    foreach ($key in @('HKLM:\SOFTWARE\WOW6432Node\GOG.com\Games', 'HKLM:\SOFTWARE\GOG.com\Games')) {
        if (-not (Test-Path -LiteralPath $key)) { continue }
        foreach ($sub in (Get-ChildItem -LiteralPath $key -Force -ErrorAction SilentlyContinue)) {
            try {
                $props = Get-ItemProperty -Path $sub.PSPath -ErrorAction Stop
                if ($props.path -and (Test-Path -LiteralPath $props.path)) {
                    [void]$roots.Add([pscustomobject]@{ Name = $props.gameName; Path = $props.path; Store = 'GOG' })
                }
            }
            catch { }
        }
    }
    return $roots.ToArray()
}

function Find-GamePaksDirectory {
    <#
      Locates <library>\steamapps\common\<GameFolder>\<paksRelative>.

      Confirms with the sentinel .utoc rather than just the folder existing - an empty
      or half-deleted Paks folder is worse than none, because the editor mounts nothing
      and every asset silently comes up missing.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SteamFolderName,
        [Parameter(Mandatory = $true)][string]$PaksRelativePath,
        [Parameter(Mandatory = $true)][string]$SentinelPak
    )

    # Steam first - it is where the overwhelming majority of installs are.
    foreach ($library in (Get-SteamLibraryPaths)) {
        $gameRoot = Join-Path $library "steamapps\common\$SteamFolderName"
        if (-not (Test-Path -LiteralPath $gameRoot)) { continue }
        $paks = Join-Path $gameRoot $PaksRelativePath
        if (Test-Path -LiteralPath (Join-Path $paks $SentinelPak)) {
            return [pscustomobject]@{
                Found    = $true
                GameRoot = (Resolve-Path -LiteralPath $gameRoot).Path
                PaksDir  = (Resolve-Path -LiteralPath $paks).Path
                Library  = $library
                Store    = 'Steam'
            }
        }
    }

    # Then the other launchers. Matched on the folder actually containing the sentinel
    # container rather than on the store's display name, which varies between storefronts.
    $others = @()
    $others += Get-EpicGameRoots
    $others += Get-GogGameRoots
    foreach ($candidate in $others) {
        foreach ($root in @($candidate.Path, (Join-Path $candidate.Path $SteamFolderName))) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            $paks = Join-Path $root $PaksRelativePath
            if (Test-Path -LiteralPath (Join-Path $paks $SentinelPak)) {
                return [pscustomobject]@{
                    Found    = $true
                    GameRoot = (Resolve-Path -LiteralPath $root).Path
                    PaksDir  = (Resolve-Path -LiteralPath $paks).Path
                    Library  = $candidate.Path
                    Store    = $candidate.Store
                }
            }
        }
    }

    # Last resort: the same relative layout under a common games folder on any fixed
    # drive. Depth-limited to the known shape, so this stays a targeted probe rather
    # than a scan of the whole filesystem.
    $commonRoots = @('Games', 'SteamLibrary\steamapps\common', 'Program Files\Steam\steamapps\common', 'GOG Games', 'Epic Games')
    foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Free -ne $null })) {
        foreach ($common in $commonRoots) {
            $root = Join-Path (Join-Path $drive.Root $common) $SteamFolderName
            if (-not (Test-Path -LiteralPath $root)) { continue }
            $paks = Join-Path $root $PaksRelativePath
            if (Test-Path -LiteralPath (Join-Path $paks $SentinelPak)) {
                return [pscustomobject]@{
                    Found    = $true
                    GameRoot = (Resolve-Path -LiteralPath $root).Path
                    PaksDir  = (Resolve-Path -LiteralPath $paks).Path
                    Library  = $drive.Root
                    Store    = 'Manual'
                }
            }
        }
    }

    return [pscustomobject]@{ Found = $false; GameRoot = $null; PaksDir = $null; Library = $null; Store = $null }
}

function Test-PaksDirectory {
    param([string]$PaksDir, [string]$SentinelPak)
    if (-not $PaksDir) { return $false }
    return (Test-Path -LiteralPath (Join-Path $PaksDir $SentinelPak))
}

Export-ModuleMember -Function *
