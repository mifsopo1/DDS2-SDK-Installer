<#
    Sdk.Build - project files and the editor target.
#>

function New-ProjectFiles {
    <#
      Generates the .sln next to the .uproject.

      Two different invocations depending on how the engine was shipped:
        * installed build (Engine\Build\InstalledBuild.txt present) -> -rocket
        * source build                                              -> -engine

      Getting this wrong is not cosmetic: -engine on an installed build produces a
      solution full of engine projects that cannot compile, and -rocket on a source
      build hides the engine modules you may want to step into.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$EngineRoot,
        [Parameter(Mandatory = $true)][string]$ProjectFile,
        [Parameter(Mandatory = $true)][bool]$IsInstalledBuild
    )

    $ubt = Join-Path $EngineRoot 'Engine\Binaries\DotNET\UnrealBuildTool\UnrealBuildTool.exe'
    if (-not (Test-Path -LiteralPath $ubt)) {
        Write-Fail "UnrealBuildTool.exe not found at $ubt"
        Write-Detail 'The engine half of the SDK is missing or was extracted incompletely.'
        return $false
    }

    if ($IsInstalledBuild) { $modeFlag = '-rocket' } else { $modeFlag = '-engine' }

    $command = '"{0}" -projectfiles -project="{1}" -game {2} -progress' -f $ubt, $ProjectFile, $modeFlag
    Write-Info "Generating project files ($modeFlag)"
    $exit = Invoke-Native -CommandLine $command

    if ($exit -ne 0) {
        Write-Fail "Project file generation failed (exit $exit)"
        return $false
    }

    $sln = [System.IO.Path]::ChangeExtension($ProjectFile, 'sln')
    if (Test-Path -LiteralPath $sln) { Write-Ok "Solution generated: $(Split-Path -Leaf $sln)" }
    else { Write-Warn 'UnrealBuildTool reported success but no .sln appeared next to the .uproject' }
    return $true
}

function Invoke-EditorBuild {
    <#
      Builds the editor target with an explicit parallel-action count.

      -MaxParallelActions is passed rather than left to UBT's own default because the
      default is core-count driven and ignores RAM. On a 16-thread machine with 16 GB
      that oversubscribes memory badly, the machine starts paging, and the build takes
      several times longer than a correctly throttled one. Capacity is computed in
      Get-BuildCapacity and shown to the user before this runs.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$EngineRoot,
        [Parameter(Mandatory = $true)][string]$ProjectFile,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][int]$Jobs,
        [string]$Configuration = 'Development',
        [string]$Platform = 'Win64',
        [switch]$Clean
    )

    $buildBat = Join-Path $EngineRoot 'Engine\Build\BatchFiles\Build.bat'
    if (-not (Test-Path -LiteralPath $buildBat)) {
        Write-Fail "Build.bat not found at $buildBat"
        return $false
    }

    # A clean pass first when asked. UBT reports "Target is up to date" and does nothing
    # when the binaries are current, which is right for a normal run and useless when the
    # point is to prove the build actually works, or when stale objects from a
    # half-configured build are producing link errors that make no sense.
    if ($Clean) {
        $cleanBat = Join-Path $EngineRoot 'Engine\Build\BatchFiles\Clean.bat'
        if (Test-Path -LiteralPath $cleanBat) {
            Write-Info 'Cleaning first - this forces a full recompile.'
            $cleanCommand = '"{0}" {1} {2} {3} -Project="{4}"' -f $cleanBat, $Target, $Platform, $Configuration, $ProjectFile
            $cleanExit = Invoke-Native -CommandLine $cleanCommand
            if ($cleanExit -ne 0) { Write-Warn "Clean returned $cleanExit - continuing anyway" }
            else { Write-Ok 'Cleaned' }
        }
        else {
            Write-Warn 'Clean.bat not found - building without cleaning first'
        }
    }

    $command = '"{0}" {1} {2} {3} -Project="{4}" -WaitMutex -MaxParallelActions={5}' -f `
               $buildBat, $Target, $Platform, $Configuration, $ProjectFile, $Jobs

    Write-Info "Building $Target | $Platform | $Configuration with $Jobs parallel action(s)"

    # Anchored on a measured run: ~2973 actions took 40 minutes at 20 parallel compiles,
    # so ~800 job-minutes of work. Dividing by this machine's job count gives an estimate
    # that is honest on a laptop instead of quoting a fast desktop's number to everyone.
    $centreMinutes = 800.0 / [Math]::Max(1, $Jobs)
    $lowMinutes  = [Math]::Max(15, [Math]::Round($centreMinutes * 0.75))
    $highMinutes = [Math]::Round($centreMinutes * 1.8)
    if ($highMinutes -ge 90) {
        Write-Info ("THIS TAKES A WHILE - roughly {0} minutes to {1} hours on this machine." -f $lowMinutes, [Math]::Round($highMinutes / 60.0, 1))
    }
    else {
        Write-Info ("THIS TAKES A WHILE - roughly {0} to {1} minutes on this machine." -f $lowMinutes, $highMinutes)
    }
    Write-Detail 'A full build is ~2973 compile and link steps. It is safe to leave alone;'
    Write-Detail 'you can keep using the PC, though it will be busy. Later builds are far quicker.'

    $start = Get-Date
    $exit = Invoke-Native -CommandLine $command
    $elapsed = (Get-Date) - $start

    if ($exit -ne 0) {
        Write-Fail ("Build failed (exit {0}) after {1:hh\:mm\:ss}" -f $exit, $elapsed)
        Write-Detail "Full log: $EngineRoot\Engine\Programs\UnrealBuildTool\Log.txt"
        return $false
    }

    Write-Ok ("Build succeeded in {0:hh\:mm\:ss}" -f $elapsed)
    return $true
}

function Test-EditorBinary {
    <#
      A successful UBT exit is not proof the editor module actually landed - a target
      with nothing to do also exits 0. Confirm the project's editor DLL exists.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$ProjectName
    )
    $binaries = Join-Path $ProjectRoot 'Binaries\Win64'
    if (-not (Test-Path -LiteralPath $binaries)) { return $false }
    $dll = Get-ChildItem -LiteralPath $binaries -Filter "UnrealEditor-$ProjectName.dll" -Force -ErrorAction SilentlyContinue
    return [bool]$dll
}

Export-ModuleMember -Function *
