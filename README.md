# DDS2 Cooked Editor SDK — installer

[![CCgather: #9 worldwide, December 2026](https://img.shields.io/badge/CCgather-%239%20worldwide%20%C2%B7%20Dec%202026-7C4DEB?style=flat-square&labelColor=1a1038)](https://ccgather.com/leaderboard?u=mifsopo1)

The installer that sets up the modding SDK for **Drug Dealer Simulator 2**, distributed on
[Nexus Mods](https://www.nexusmods.com/drugdealersimulator2/mods).

This repository is the **complete source** of that installer. Everything here is plain-text
PowerShell and batch script — there is no compiled component, nothing packed, and nothing
obfuscated. What you read here is exactly what runs.

## Contents

| Path | What it is |
|---|---|
| `modkit/installer/Setup-DDS2SDK.bat` | Launcher — what the user double-clicks |
| `modkit/installer/gui/Show-InstallerGui.ps1` | The window the user sees |
| `modkit/installer/Install-DDS2SDK.ps1` | Console entry point |
| `modkit/installer/modules/Sdk.Content.psm1` | Downloading and verifying SDK content |
| `modkit/installer/modules/Sdk.Common.psm1` | Shared helpers, progress reporting |
| `modkit/installer/modules/Sdk.Environment.psm1` | Detecting the game, git, disk space |
| `modkit/installer/modules/Sdk.Setup.psm1` | Project configuration |
| `modkit/installer/modules/Sdk.Build.psm1` | Building the editor target |
| `modkit/installer/modules/Sdk.Repair.psm1` | Diagnosing and repairing an existing install |
| `modkit/installer/modules/Sdk.SelfUpdate.psm1` | Updating the installer itself |
| `modkit/installer/install.config.json` | Every URL and default, in one editable file |
| `modkit/sdk-overlay/` | Config snippets and a linkable water stub for the SDK project |

About 8,500 lines in total.

## What it downloads, and from where

The installer fetches SDK components at the user's request and names each one on screen as it
goes. Every address is written in the source (see `install.config.json`) rather than supplied at
runtime:

- `api.github.com` / `github.com` — the SDK engine build, the game project, retoc, FModel, and
  the optional editor plugins.

These are opened in the user's browser only, and never downloaded from:
`7-zip.org`, `blender.org`, `git-scm.com`, `fmodel.app`, `unrealengine.com`, `nexusmods.com`,
`fab.com`.

`https://example.invalid/Engine.zip` appears in the test files. It is a deliberate placeholder —
[RFC 2606](https://www.rfc-editor.org/rfc/rfc2606) reserves `.invalid` precisely so it cannot
resolve.

## Note for antivirus researchers

This package is detected by at least one engine as a heuristic PowerShell downloader
(`HEUR:TrojanDownloader/PS.NetLoader`). It is a downloader — it downloads a modding SDK from
GitHub, when the user asks it to. It is published openly here so the behaviour can be verified
directly rather than inferred.

The techniques normally associated with malicious PowerShell downloaders are absent, and you can
confirm each by searching this repository:

- no `DownloadString`, and no `Invoke-Expression` / `IEX` — nothing downloaded is ever executed
  as code; downloads are written to disk with `Invoke-WebRequest -OutFile` and `Start-BitsTransfer`
- no `FromBase64String`, no `-EncodedCommand` — nothing is encoded or obfuscated
- no `Net.WebClient`
- no `.exe`, `.dll` or other binary of any kind

The one credential the installer touches is the user's *existing* GitHub token, read from git's
own credential helper (`git credential fill`) so the engine download can be authenticated. It is
never written to disk and never logged — see `Get-GitHubCredential` in
`modkit/installer/modules/Sdk.Content.psm1`.

Questions are welcome via the issue tracker.

## Licence and scope

This repository contains the installer only. It deliberately does **not** contain Unreal Engine
code, game assets, or any paid Marketplace plugin — the installer fetches those from their own
sources, subject to their own licences. Engine access is gated behind Epic's GitHub organisation
because Epic's licence only permits Engine Code to reach people who have accepted it.
