<#
    Sdk.Common - console output, file helpers, native process invocation.

    Targets Windows PowerShell 5.1. No ternaries, no ?? / ?., no && / ||.
#>

$script:StepIndex = 0
$script:Warnings  = New-Object System.Collections.ArrayList
$script:Failures  = New-Object System.Collections.ArrayList

function Write-Banner {
    param([string]$Title, [string]$Subtitle)
    $line = '=' * 78
    Write-Host ''
    Write-Host $line -ForegroundColor DarkCyan
    Write-Host "  $Title" -ForegroundColor Cyan
    if ($Subtitle) { Write-Host "  $Subtitle" -ForegroundColor DarkGray }
    Write-Host $line -ForegroundColor DarkCyan
    Write-Host ''
}

function Write-Step {
    param([string]$Message)
    $script:StepIndex++
    Write-Host ''
    Write-Host ("[{0}] {1}" -f $script:StepIndex, $Message) -ForegroundColor White -BackgroundColor DarkBlue
}

function Write-Info   { param([string]$Message) Write-Host "    $Message" -ForegroundColor Gray }
function Write-Ok     { param([string]$Message) Write-Host "  + $Message" -ForegroundColor Green }
function Write-Detail { param([string]$Message) Write-Host "      $Message" -ForegroundColor DarkGray }

function Write-Warn {
    param([string]$Message)
    [void]$script:Warnings.Add($Message)
    Write-Host "  ! $Message" -ForegroundColor Yellow
}

function Write-Fail {
    param([string]$Message)
    [void]$script:Failures.Add($Message)
    Write-Host "  X $Message" -ForegroundColor Red
}

function Write-Blocker {
    <#
      Something on the machine that will stop the build - a running editor, a
      half-extracted engine. Printed as loudly as a failure but deliberately NOT
      recorded in the failure list: it describes the machine's state, not something
      the installer did wrong, and it must not flip the exit code. Whether it stops
      the run is decided by the caller.
    #>
    param([string]$Message)
    Write-Host "  X $Message" -ForegroundColor Red
}

function Write-Skip { param([string]$Message) Write-Host "  - $Message (skipped)" -ForegroundColor DarkGray }

function Write-Progressive {
    <#
      A long operation reporting how far through it is.

      Part of the glyph vocabulary the window parses, like "[N] step" and "+ ok". The
      build already had this for free because UnrealBuildTool prints "[12/486]" per
      action; anything else long-running has to say so itself, or the window shows a
      step that has been "Running" for fifteen minutes with no sign of life - which
      looks exactly like a hang.

      Percent -1 means "no way to measure this", and the window shows a moving
      indeterminate bar rather than a fake number.

      Format:  % 42 | Downloading part 2 of 5 - 3.6 of 7.98 GB at 5.5 MB/s
      It stays readable in a plain console log, which is where bug reports come from.
    #>
    param(
        [Parameter(Mandatory = $true)][int]$Percent,
        [Parameter(Mandatory = $true)][string]$Text
    )
    Write-Host "    % $Percent | $Text" -ForegroundColor DarkCyan
}

function Get-InstallWarnings { return $script:Warnings }
function Get-InstallFailures { return $script:Failures }

function Confirm-Action {
    <#
      Yes/no prompt. Returns $Default unchanged when -Assume is set (unattended runs),
      so every call site stays non-blocking under -Unattended.
    #>
    param(
        [string]$Question,
        [bool]$Default = $true,
        [switch]$Assume
    )
    if ($Assume) {
        if ($Default) { $shown = 'yes' } else { $shown = 'no' }
        Write-Detail "$Question -> $shown (unattended)"
        return $Default
    }
    if ($Default) { $hint = 'Y/n' } else { $hint = 'y/N' }
    while ($true) {
        $answer = Read-Host "  ? $Question [$hint]"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        if ($answer -match '^(y|yes)$') { return $true }
        if ($answer -match '^(n|no)$')  { return $false }
    }
}

function Read-PathFromUser {
    param([string]$Question, [string]$MustContain)
    while ($true) {
        $entered = Read-Host "  ? $Question"
        if ([string]::IsNullOrWhiteSpace($entered)) { return $null }
        $entered = $entered.Trim('"').Trim()
        if (-not (Test-Path -LiteralPath $entered)) {
            Write-Warn "Path does not exist: $entered"
            continue
        }
        if ($MustContain -and -not (Test-Path -LiteralPath (Join-Path $entered $MustContain))) {
            Write-Warn "That folder does not contain '$MustContain'."
            continue
        }
        return (Resolve-Path -LiteralPath $entered).Path
    }
}

function Invoke-Native {
    <#
      Runs a command line through cmd.exe so output streams live to the console
      (and therefore into Start-Transcript). Returns the exit code.

      Passing "-Project=C:\path with spaces\x.uproject" through PowerShell's native
      argument binder mangles the quoting, which is why this goes via a command string.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$CommandLine,
        [string]$WorkingDirectory
    )
    $previous = $null
    if ($WorkingDirectory) {
        $previous = (Get-Location).Path
        Set-Location -LiteralPath $WorkingDirectory
    }
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        Write-Detail "> $CommandLine"

        # Out-Host, not a bare call. A PowerShell function returns everything written to
        # the output stream, so `& cmd.exe /c ...` on its own makes this function return
        # [every line of output] + [the exit code] as one array. Callers doing
        # `if ($exit -ne 0)` then compare an array against 0, which is always true - so a
        # successful UnrealBuildTool run was reported as a failure while the .sln sat
        # happily on disk. Out-Host still streams live (it is the same path Write-Host
        # uses, so redirected stdout and Start-Transcript both keep working) but puts
        # nothing in the return value.
        & cmd.exe /c $CommandLine | Out-Host
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 0 }
        return $code
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($previous) { Set-Location -LiteralPath $previous }
    }
}

function Invoke-Git {
    <#
      Captures git output instead of streaming it. Returns a PSCustomObject with
      ExitCode / Output so callers can branch on both.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [string]$RepoPath
    )
    $all = @()
    if ($RepoPath) { $all += @('-C', $RepoPath) }
    $all += $Arguments

    # git writes ordinary progress ("Cloning into ...", "remote: Counting objects")
    # to stderr. Merging with 2>&1 wraps each of those lines in an ErrorRecord, and
    # with the caller's $ErrorActionPreference = 'Stop' that turns a perfectly
    # successful clone into a fatal exception. Force Continue for the duration of
    # the call and judge success by the exit code, which is the only honest signal.
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & git @all 2>&1 | ForEach-Object { $_.ToString() }
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previousEap }

    return [pscustomobject]@{
        ExitCode = $code
        Output   = ($output | Out-String).TrimEnd()
    }
}

function Write-Utf8NoBom {
    <#
      UE reads .uproject / .ini / .txt as UTF-8. Set-Content -Encoding utf8 on
      PowerShell 5.1 writes a BOM, which UBT tolerates but some tools do not,
      so write the bytes explicitly.
    #>
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $encoding)
}

function Backup-File {
    <#
      Timestamped one-shot backup. Only the first backup of a given file per run is
      kept, so re-running the installer never buries the pre-install original.
    #>
    param([string]$Path, [string]$Stamp)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $backup = "$Path.pre-install-$Stamp.bak"
    if (Test-Path -LiteralPath $backup) { return $backup }
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    Write-Detail "backup -> $(Split-Path -Leaf $backup)"
    return $backup
}

function ConvertTo-PrettyJson {
    <#
      PowerShell 5.1's ConvertTo-Json escapes &, ', <, > and + as \uXXXX. That is
      valid JSON but it wrecks readability of URLs in files a human will open.
    #>
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [int]$Depth = 20)
    process {
        $json = $InputObject | ConvertTo-Json -Depth $Depth
        $json = $json -replace '\\u0026', '&'
        $json = $json -replace '\\u0027', "'"
        $json = $json -replace '\\u003c', '<'
        $json = $json -replace '\\u003e', '>'
        $json = $json -replace '\\u002b', '+'
        return $json
    }
}

function Get-InstallState {
    <#
      Answers remembered from the last run - chiefly the game path, so someone whose
      install the detector cannot find is asked once rather than every single time.

      Remembered values are always re-validated before use. A stale path is worse than
      no path, because it silently mounts nothing.
    #>
    param([Parameter(Mandatory = $true)][string]$StatePath)
    if (-not (Test-Path -LiteralPath $StatePath)) { return [pscustomobject]@{} }
    try { return (Get-Content -LiteralPath $StatePath -Raw) | ConvertFrom-Json }
    catch { return [pscustomobject]@{} }
}

function Set-InstallState {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)]$State
    )
    try { Write-Utf8NoBom -Path $StatePath -Content ($State | ConvertTo-PrettyJson) }
    catch { Write-Detail "could not save installer state: $($_.Exception.Message)" }
}

function Set-StateValue {
    param($State, [string]$Name, $Value)
    if ($State.PSObject.Properties.Name -contains $Name) { $State.$Name = $Value }
    else { $State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    return $State
}

function Get-StateValue {
    param($State, [string]$Name)
    if ($State -and $State.PSObject.Properties.Name -contains $Name) { return $State.$Name }
    return $null
}

function New-Shortcut {
    <#
      Desktop shortcut via WScript.Shell, which is present on every Windows install and
      needs no extra module.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ShortcutPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [string]$Description,
        [string]$IconPath
    )
    try {
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($ShortcutPath)
        $link.TargetPath = $TargetPath
        if ($Arguments)        { $link.Arguments = $Arguments }
        if ($WorkingDirectory) { $link.WorkingDirectory = $WorkingDirectory }
        if ($Description)      { $link.Description = $Description }
        if ($IconPath -and (Test-Path -LiteralPath $IconPath)) { $link.IconLocation = $IconPath }
        $link.Save()
        return $true
    }
    catch {
        Write-Detail "shortcut not created: $($_.Exception.Message)"
        return $false
    }
}

function Get-FolderSizeGB {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $measured = Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum
    if (-not $measured.Sum) { return 0 }
    return [Math]::Round($measured.Sum / 1GB, 2)
}

function Get-FreeSpaceGB {
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Path).Path)
        $drive = Get-PSDrive -Name $root.Substring(0, 1) -ErrorAction Stop
        return [Math]::Round($drive.Free / 1GB, 1)
    }
    catch { return -1 }
}

Export-ModuleMember -Function *
