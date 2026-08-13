<#
    Sdk.Setup - wiring the extracted SDK to this machine.

    Engine registration, .uproject association, GameInstallDirectory.txt,
    the modkit config overlay, the Oceanology stub, and the launcher.
#>

function Register-UnrealEngineBuild {
    <#
      A .uproject binds to an engine through a GUID in HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds.
      Epic writes the path with forward slashes, so match that - a backslash path in there
      works but shows up as a duplicate entry next to any Epic-written one.

      Reuses an existing GUID that already points at this engine, so re-running the
      installer does not litter the registry with a new GUID every time.

      HKCU only. Nothing here touches HKLM or any machine-wide setting.
    #>
    param([Parameter(Mandatory = $true)][string]$EngineRoot)

    $key = 'HKCU:\SOFTWARE\Epic Games\Unreal Engine\Builds'
    if (-not (Test-Path -LiteralPath $key)) {
        New-Item -Path $key -Force | Out-Null
        Write-Detail 'created HKCU Builds key'
    }

    $normalized = $EngineRoot.TrimEnd('\', '/') -replace '\\', '/'

    $existing = $null
    try {
        $props = Get-ItemProperty -Path $key -ErrorAction Stop
        foreach ($entry in $props.PSObject.Properties) {
            if ($entry.Name -like 'PS*') { continue }
            $value = [string]$entry.Value
            if (($value.TrimEnd('\', '/') -replace '\\', '/') -ieq $normalized) {
                $existing = $entry.Name
                break
            }
        }
    }
    catch { }

    if ($existing) {
        Write-Ok "Engine already registered as $existing"
        # Rewrite anyway: normalises a backslash path left by an older run.
        Set-ItemProperty -Path $key -Name $existing -Value $normalized
        return $existing
    }

    $guid = '{' + ([guid]::NewGuid().ToString().ToUpper()) + '}'
    Set-ItemProperty -Path $key -Name $guid -Value $normalized
    Write-Ok "Registered engine as $guid"
    Write-Detail $normalized
    return $guid
}

function Set-ProjectEngineAssociation {
    <#
      Rewrites only the EngineAssociation value, with a regex rather than a JSON
      round-trip. The .uproject carries plugin entries and marketplace URLs that
      PowerShell 5.1's ConvertTo-Json reorders and unicode-escapes; a targeted
      replace leaves every other byte of the file alone.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProjectFile,
        [Parameter(Mandatory = $true)][string]$EngineGuid,
        [Parameter(Mandatory = $true)][string]$Stamp
    )

    $text = Get-Content -LiteralPath $ProjectFile -Raw
    $current = $null
    $match = [regex]::Match($text, '"EngineAssociation"\s*:\s*"([^"]*)"')
    if ($match.Success) { $current = $match.Groups[1].Value }

    if ($current -eq $EngineGuid) {
        Write-Ok 'EngineAssociation already points at this engine'
        return $false
    }

    Backup-File -Path $ProjectFile -Stamp $Stamp | Out-Null

    # In a Regex replacement string '$' introduces a group reference, so it has to be
    # doubled. Only the *instance* Replace() takes a count, hence New-Object rather
    # than the [regex]::Replace() static.
    $replacement = '"EngineAssociation": "' + $EngineGuid + '"'
    $escaped = $replacement -replace '\$', '$$$$'

    if ($match.Success) {
        $rx = New-Object System.Text.RegularExpressions.Regex '"EngineAssociation"\s*:\s*"[^"]*"'
        $updated = $rx.Replace($text, $escaped, 1)
    }
    else {
        # No key at all - insert one directly after the opening brace.
        $rx = New-Object System.Text.RegularExpressions.Regex '\{'
        $updated = $rx.Replace($text, ("{`r`n`t" + $escaped + ','), 1)
    }

    Write-Utf8NoBom -Path $ProjectFile -Content $updated
    if ($current) { Write-Ok "EngineAssociation $current -> $EngineGuid" }
    else { Write-Ok "EngineAssociation set to $EngineGuid" }
    return $true
}

function Set-GameInstallDirectory {
    <#
      The modkit pak mounter reads this file at startup and mounts the shipped game
      paks from it - see the "[ModKit] Game install path ... (from GameInstallDirectory.txt)"
      log line. Forward slashes, no trailing separator, no BOM.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$PaksDir,
        [Parameter(Mandatory = $true)][string]$Stamp
    )

    $target = Join-Path $ProjectRoot 'GameInstallDirectory.txt'
    $value = $PaksDir.TrimEnd('\', '/')

    if (Test-Path -LiteralPath $target) {
        $current = (Get-Content -LiteralPath $target -Raw).Trim()
        if (($current -replace '/', '\') -ieq ($value -replace '/', '\')) {
            Write-Ok 'GameInstallDirectory.txt already correct'
            return $false
        }
        Backup-File -Path $target -Stamp $Stamp | Out-Null
    }

    Write-Utf8NoBom -Path $target -Content $value
    Write-Ok "GameInstallDirectory.txt -> $value"
    return $true
}

function Merge-IniSnippet {
    <#
      Applies a modkit .ini snippet into a project .ini without ever replacing the
      whole file.

      Why not just copy the file: a project DefaultEngine.ini carries per-project keys -
      the AndroidFileServer SecurityToken, and in the game's shipped ini the developers'
      live BugSplat credentials. Those must not travel between machines. See
      modkit/sdk-overlay/README.md.

      The snippet's lines land in a marker-delimited block at the END of their section,
      because within a UE ini section the last assignment of a key wins. Putting the
      block at the end means the modkit values beat anything already set above it, and
      re-running replaces the block in place instead of stacking duplicates.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SnippetPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][string]$Stamp
    )

    $beginMarker = '; >>> MODKIT OVERLAY BEGIN - managed by Install-DDS2SDK.ps1, edits here are overwritten'
    $endMarker   = '; <<< MODKIT OVERLAY END'

    if (-not (Test-Path -LiteralPath $SnippetPath)) {
        Write-Warn "Snippet not found: $SnippetPath"
        return $false
    }

    # --- parse the snippet into section -> body lines --------------------------------
    $sections = New-Object System.Collections.Specialized.OrderedDictionary
    $currentSection = $null
    foreach ($line in (Get-Content -LiteralPath $SnippetPath)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[(.+)\]$') {
            $currentSection = $trimmed
            if (-not $sections.Contains($currentSection)) {
                $sections[$currentSection] = New-Object System.Collections.ArrayList
            }
            continue
        }
        if (-not $currentSection) { continue }   # header comments above the first section
        [void]$sections[$currentSection].Add($line)
    }

    if ($sections.Count -eq 0) {
        Write-Warn "Snippet has no [Section] headers: $SnippetPath"
        return $false
    }

    # --- load target ------------------------------------------------------------------
    $lines = New-Object System.Collections.ArrayList
    if (Test-Path -LiteralPath $TargetPath) {
        Backup-File -Path $TargetPath -Stamp $Stamp | Out-Null
        foreach ($line in (Get-Content -LiteralPath $TargetPath)) { [void]$lines.Add($line) }
    }

    # Strip any managed block left by a previous run, anywhere in the file, before
    # re-inserting. Done once for the whole file rather than per section.
    $cleaned = New-Object System.Collections.ArrayList
    $inBlock = $false
    foreach ($line in $lines) {
        if ($line -eq $beginMarker) { $inBlock = $true; continue }
        if ($inBlock) {
            if ($line -eq $endMarker) { $inBlock = $false }
            continue
        }
        [void]$cleaned.Add($line)
    }
    $lines = $cleaned

    foreach ($sectionName in $sections.Keys) {
        # drop leading/trailing blank lines from the snippet body
        $body = New-Object System.Collections.ArrayList
        foreach ($line in $sections[$sectionName]) { [void]$body.Add($line) }
        while ($body.Count -gt 0 -and [string]::IsNullOrWhiteSpace($body[0])) { $body.RemoveAt(0) }
        while ($body.Count -gt 0 -and [string]::IsNullOrWhiteSpace($body[$body.Count - 1])) { $body.RemoveAt($body.Count - 1) }
        if ($body.Count -eq 0) { continue }

        $block = New-Object System.Collections.ArrayList
        [void]$block.Add($beginMarker)
        foreach ($line in $body) { [void]$block.Add($line) }
        [void]$block.Add($endMarker)

        # find the section header
        $headerIndex = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i].Trim() -ieq $sectionName) { $headerIndex = $i; break }
        }

        if ($headerIndex -lt 0) {
            if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { [void]$lines.Add('') }
            [void]$lines.Add($sectionName)
            foreach ($line in $block) { [void]$lines.Add($line) }
            Write-Detail "$sectionName (new section) -> $(Split-Path -Leaf $TargetPath)"
            continue
        }

        # end of section = next line that is a [Section] header, else EOF
        $endIndex = $lines.Count
        for ($i = $headerIndex + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i].Trim() -match '^\[.+\]$') { $endIndex = $i; break }
        }
        # back off trailing blank lines so the block sits snug against the last key
        $insertAt = $endIndex
        while ($insertAt - 1 -gt $headerIndex -and [string]::IsNullOrWhiteSpace($lines[$insertAt - 1])) { $insertAt-- }

        $lines.InsertRange($insertAt, [string[]]$block)
        Write-Detail "$sectionName -> $(Split-Path -Leaf $TargetPath)"
    }

    Write-Utf8NoBom -Path $TargetPath -Content (($lines -join "`r`n") + "`r`n")
    Write-Ok "Merged $(Split-Path -Leaf $SnippetPath)"
    return $true
}

function Install-OverlayConfig {
    <#
      Applies modkit/sdk-overlay: the two ini snippets plus the Oceanology water stub.
      Without these the engine cvars exist but sit at stock defaults, which is the usual
      reason a modkit command "does nothing" after an update.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OverlayRoot,
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Stamp
    )

    if (-not (Test-Path -LiteralPath $OverlayRoot)) {
        Write-Warn "sdk-overlay not found at $OverlayRoot - skipping config overlay"
        return [pscustomobject]@{ ConfigApplied = $false; StubApplied = $false }
    }

    $pairs = @(
        @{ Snippet = 'Config\DefaultEngine.SystemSettings.snippet.ini';        Target = 'Config\DefaultEngine.ini' },
        @{ Snippet = 'Config\DefaultEditorPerProjectUserSettings.snippet.ini'; Target = 'Config\DefaultEditorPerProjectUserSettings.ini' }
    )

    $configApplied = $false
    foreach ($pair in $pairs) {
        $snippet = Join-Path $OverlayRoot $pair.Snippet
        $target  = Join-Path $ProjectRoot $pair.Target
        if (Merge-IniSnippet -SnippetPath $snippet -TargetPath $target -Stamp $Stamp) { $configApplied = $true }
    }

    # --- Oceanology stub -------------------------------------------------------------
    # Header-only locator, not water. The real Oceanology/Riverology source was never
    # shipped with the game; this registers the oceanology.modkit.* cvars so water
    # bodies can at least be found. Needs a rebuild, which the build step does after.
    $stubApplied = $false
    $stubSource = Join-Path $OverlayRoot 'Plugins'
    if (Test-Path -LiteralPath $stubSource) {
        $files = Get-ChildItem -LiteralPath $stubSource -Recurse -File -Force -ErrorAction SilentlyContinue
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($stubSource.Length).TrimStart('\')
            $target = Join-Path (Join-Path $ProjectRoot 'Plugins') $relative
            $targetDir = Split-Path -Parent $target

            if (-not (Test-Path -LiteralPath $targetDir)) {
                Write-Warn "Plugin folder missing, stub not applied: $relative"
                continue
            }
            if (Test-Path -LiteralPath $target) {
                $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
                $targetHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
                if ($sourceHash -eq $targetHash) {
                    Write-Detail "unchanged: $relative"
                    continue
                }
                Backup-File -Path $target -Stamp $Stamp | Out-Null
            }
            Copy-Item -LiteralPath $file.FullName -Destination $target -Force
            Write-Detail "copied: $relative"
            $stubApplied = $true
        }
        if ($stubApplied) { Write-Ok 'Oceanology water stub applied (rebuild required)' }
        else { Write-Ok 'Oceanology water stub already up to date' }
    }

    return [pscustomobject]@{ ConfigApplied = $configApplied; StubApplied = $stubApplied }
}

function Write-LauncherScript {
    <#
      Launches UnrealEditor.exe against the project directly rather than going through
      the .uproject file association. If the machine has more than one engine registered,
      double-clicking the .uproject can land on the wrong one and fail with a plugin
      load error; this bypasses the association entirely.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$EditorExe,
        [Parameter(Mandatory = $true)][string]$ProjectFile
    )

    $target = Join-Path $ProjectRoot 'Launch_CookedEditor.bat'
    $content = @"
@echo off
REM ============================================================================
REM  Generated by Install-DDS2SDK.ps1 - re-run the installer to regenerate.
REM
REM  Opens this project against the cooked-editor engine directly, bypassing the
REM  .uproject file association. If more than one Unreal Engine build is
REM  registered on this machine, double-clicking the .uproject can pick the wrong
REM  engine and fail on plugin load; running the editor exe cannot.
REM ============================================================================
start "" "$EditorExe" "$ProjectFile"
"@

    Write-Utf8NoBom -Path $target -Content $content
    Write-Ok "Launcher written: $(Split-Path -Leaf $target)"
    return $target
}

Export-ModuleMember -Function *
