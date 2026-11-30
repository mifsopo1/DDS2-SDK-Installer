# DDS2 Cooked Editor SDK — installer

Double-click **`Setup-DDS2SDK.bat`**. That is the whole instruction.

It replaces the manual setup steps from the release notes: switching the engine version,
pointing the project at your game install, generating the solution, and building the
editor target.

---

## What it does

| Step | What happens |
|---|---|
| Machine check | CPU, RAM, free disk, git, Visual Studio 2022 + C++ toolset, Windows SDK |
| Locate SDK | Finds the engine half and the project half, whether they were extracted together or separately |
| **Leftovers** | Finds the wreckage of a previous failed attempt — see below |
| Updates | Reports whether a newer engine/SDK exists |
| Plugins | Clones or fast-forwards `MifBridge` and `MifKismetReconstructor` |
| Wiring | Registers the engine, repoints the `.uproject`, writes `GameInstallDirectory.txt` |
| Overlay | Merges the modkit ini snippets and copies the Oceanology water stub |
| **Asset registry** | Recovers `AssetRegistry.bin` from **your own** game pak — this is what fills the Content Browser |
| Cook parity | Compares your editor config against the ini the game was actually cooked with |
| Solution | Runs UnrealBuildTool to generate the `.sln` |
| Build | Builds `DrugDealerSimulator2Editor` with a parallel-action count matched to your machine |
| Launcher | Writes `Launch_CookedEditor.bat` |

Every step is **idempotent** — re-running is the supported way to update.
Every file it changes is backed up first as `<name>.pre-install-<timestamp>.bak`.

---

## Requirements

- Windows 10/11 x64
- **Visual Studio 2022** with *Desktop development with C++* — Build Tools alone is fine.
  Needs MSVC v143 x64/x86, a Windows 10/11 SDK, and the .NET Framework 4.6.2 targeting pack.
- **Git** — for the plugins and update checks. `winget install --id Git.Git -e`
- Drug Dealer Simulator 2 installed — Steam, Epic and GOG are all auto-detected, and any
  other location can be given by hand (it's remembered afterwards)
- ~60 GB free on the SDK drive

Missing Visual Studio is not fatal. The installer wires everything up, tells you what is
missing, and skips the build. Install the toolchain and re-run.

**Extract to a short path.** `C:\DDS2SDK` is ideal. Unreal generates deeply nested
intermediate paths and a long root runs into Windows' 260-character limit — which shows up
as a confusing mid-build failure, not as a clear error.

---

## Cleaning up a failed manual attempt

Most people run this after already trying to set the SDK up by hand. What that leaves
behind is not a clean slate, and each leftover makes the next attempt fail in a way that
looks like an SDK bug. Detection **always runs and is always read-only**:

- Engine registrations pointing at folders that no longer exist
- Several GUIDs registered for the same engine (one per failed *Switch Unreal Engine Version*)
- A `.uproject` bound to a **different** engine — the cause of the DLSS/DLSSBlueprint load error
- Build intermediates from a build that never produced an editor DLL
- Stale generated `.sln` / `.vcxproj` / `.vs`
- Plugins unzipped by hand instead of cloned (the installer will not overwrite these)
- `Saved\Config\WindowsEditor` overriding a modkit default — the real reason a cvar "does nothing"
- A loose `IslaSombra.umap` shadowing the cooked map
- `GameInstallDirectory.txt` pointing at a path that no longer exists
- An editor or MSBuild still running and holding locks

To actually clean up, pass `-Repair`. It still asks before each individual action:

```bash
Setup-DDS2SDK.bat -Repair
```

It will never delete `Content`, `Saved`, backups, or a plugin working tree with local
changes. Under `-Unattended` every destructive action defaults to **no**.

---

## Options

> Switches only reach the installer when `-Console` comes first:
> `Setup-DDS2SDK.bat -Console -CheckOnly`. Without it the batch file opens the window and
> drops the switch. The short spellings below predate that finding.

### Steam beta branches

The SDK is built for one build of the game. If your copy of DDS2 is on a Steam beta that has
its own SDK (listed under `channels` in `install.config.json`, for example
`community_ui_overhaul`), the installer notices and fills a **new** SDK folder from that
beta's engine and game project. It never converts an SDK you already have, so put the beta
one next to it:

```bash
Setup-DDS2SDK.bat -Console -SdkRoot D:\DDS2SDK-beta -PullSdk
```

`-Channel public` forces the public SDK; `-Channel <name>` forces a listed beta. A beta the
installer has no SDK for gets a warning in step 2 telling you to switch the game back to the
public branch.

```bash
Setup-DDS2SDK.bat -CheckOnly
```
Report what would happen. Changes nothing. Run this first if you are unsure.

```bash
Setup-DDS2SDK.bat -SkipBuild
```
Wire everything up without compiling.

```bash
Setup-DDS2SDK.bat -UpdateOnly
```
Pull engine and plugin updates on an SDK that already works.

```bash
Setup-DDS2SDK.bat -Repair
```
Clean up leftovers from a previous attempt, confirming each one.

```bash
Setup-DDS2SDK.bat -Jobs 8
```
Override the parallel-action count.

```bash
Setup-DDS2SDK.bat -ConfigureFModel
```
Point an existing FModel install at the DDS2 paks. Opt-in, because it edits a config
shared with every other game FModel knows about.

```bash
Setup-DDS2SDK.bat -FetchTools
```
Download FModel and retoc from their official GitHub releases into `<SdkRoot>\Tools\`.
The resolved URL and SHA256 are printed before anything is fetched.

```bash
Setup-DDS2SDK.bat -ForceAssetRegistry
```
Re-extract `AssetRegistry.bin` after a game update. A stale one lists assets the new
build no longer has.

```bash
Setup-DDS2SDK.bat -Rebuild
```
Clean before building, forcing a full recompile. Without it UnrealBuildTool reports
"Target is up to date" and does nothing. Use it when stale object files are producing link
errors that don't match your source.

```bash
Setup-DDS2SDK.bat -PullAssets
```
Extract the shipped game assets to loose `.uasset` files with `retoc`. **Not needed to use
the editor** — see below.

Other flags: `-EngineRoot`, `-ProjectRoot`, `-PaksDirectory`, `-SkipPlugins`,
`-SkipProjectFiles`, `-NoRepair`, `-AssetFilter`, `-FetchTools`, `-Unattended`, `-Channel`.

---

## How long the build takes

**Budget an hour, and possibly a lot more on a modest machine.** This is the one step
you actually wait on.

A full build of the editor is about **2973 compile and link steps**. Measured on a
20-thread desktop with 64 GB, that took **40 minutes**. The work scales with how many
compiles run at once, so:

| Parallel compiles | Rough wall clock |
|---|---|
| 20 (fast desktop) | ~40 minutes |
| 10 (typical 16 GB PC) | ~1.5 hours |
| 4 (laptop, or RAM-limited) | ~3 hours or more |

The installer works out its own estimate from your cores and RAM and tells you **before**
it starts, so you can decide whether now is the moment.

It is safe to leave alone, and you can keep using the PC while it runs — it will just be
busy. Progress is shown as it goes. Later builds only redo what changed and are far
quicker; the long wait is a one-off.

If you would rather set everything up now and compile later, use `-SkipBuild` (or tick
"Set everything up but do not compile yet" in Options) and re-run when you have time.

---

## About the build parallelism

The installer picks `min(logical cores, RAM ÷ 1.5 GB)` rather than just using every core.

A UE C++ compile action peaks around 1.5 GB. Running 20 of them on a 16 GB machine sends
it to the page file, and the build takes several times *longer* than a correctly throttled
one. The installer prints which limit applied. Override with `-Jobs` if you know better.

---

## Where the game content comes from

The SDK ships **no game assets**, and it does not need to. Two things happen instead, both
sourced from the copy of DDS2 you already own:

1. **The paks are mounted.** `GameInstallDirectory.txt` points the editor at your Steam
   install and the cooked content mounts at startup.
2. **`AssetRegistry.bin` is recovered from your pak.** It is the manifest that makes those
   mounted assets *appear in the Content Browser*. It is Oodle-compressed inside
   `pakchunk0-Windows.pak` and is extracted with UnrealPak.

Miss step 2 and the editor opens, the paks mount, and the Content Browser is empty — which
looks like a broken SDK. The installer does it automatically.

After a game update, re-run with `-ForceAssetRegistry`: a stale registry lists assets the
new build no longer has.

---

## About the asset pull

**You do not need this to open the project.** The cooked editor mounts the shipped game
paks directly — that is what `GameInstallDirectory.txt` is for.

`-PullAssets` converts the IoStore containers to loose legacy `.uasset`/`.uexp` for
reference, into `_ExtractedAssets\` — deliberately **not** into `Content\`.

`FEditorPackageLoader` checks the filesystem before IoStore, so a loose file shadows the
cooked package of the same name. Copy a full extraction into `Content` and the editor
loads a flattened `IslaSombra.umap` with **0 World Partition cells and no landscape data**
instead of the real 2233-cell cooked map. The island comes up empty and the streaming code
takes the blame.

Copy in only the specific assets you intend to edit.

Requires [retoc](https://github.com/trumank/retoc) on `PATH` or in `<SdkRoot>\Tools`.

---

## If something goes wrong

Every run writes a full transcript to `installer\logs\install-<timestamp>.log`.

Once the editor opens, with IslaSombra loaded, check in the console:

```
wp.modkit.CookedCells.AutoLoad
```
Prints a value → the engine half is correct. `unknown command` → you are running a
different engine than you think.

```
oceanology.modkit.DrawWaterSurface
```
`unknown command` → the Oceanology stub did not get compiled in.

If a cvar prints `LastSetBy: Constructor`, the code is there but your ini is not applying —
check `Saved\Config\WindowsEditor`, which overrides `Config\Default*.ini`.

### "Illegal characters in path" at step 0 (fixed after v1.2.0)

If a run ends immediately with `Resolve-Path : Illegal characters in path` and **0 of 15 steps
completed**, the SDK folder was a **drive root** such as `D:\`.

Windows treats a backslash immediately before a closing quote as an escape character, so the GUI's
`"D:\"` arrived at the console script as `D:"`. Worse, because that quote never closed, it swallowed
the arguments that followed it - `-EngineRoot` arrived empty as well:

    SdkRoot=[D:" -EngineRoot D:\UE532]     EngineRoot=[]

Nothing is applied when this happens: the run dies before step 1, so the SDK is untouched.

Fixed by passing every path through `Get-QuotedArg`, which doubles a trailing run of backslashes -
a no-op for any path that does not end in one. `Install-DDS2SDK.ps1` additionally recovers a
mangled value rather than dying, so an older GUI keeps working against a newer console script.

To run it by hand on an unfixed copy, leave the drive root **unquoted**:

    powershell -NoProfile -ExecutionPolicy Bypass -File "<sdk>\modkit\installer\Install-DDS2SDK.ps1" -SdkRoot D:\ -EngineRoot "D:\UE532" -ProjectRoot "D:\DDS2SDK\Game" -Unattended -UpdateOnly

---

## The companion tool — DDS2 Mod Manager

The installer's header has a **Get the Mod Manager** button linking to Brando's
[DDS2 Mod Manager](https://www.nexusmods.com/drugdealersimulator2/mods/118) on Nexus.

The two are deliberately **separate programs**, not one merged app:

- this installer sets up the *authoring* side — the cooked editor SDK you build mods **in**;
- the Mod Manager handles the *playing* side — detecting and managing the mods you install.

They serve the same person at different moments, which is why they link to each other rather than
bundle. They also have no shared code to merge: this installer is PowerShell + WPF, the Mod Manager
is C# on .NET 10, so "merging" would mean a rewrite rather than a move.

The button is a link only. Nothing is downloaded, bundled, or auto-installed, and the installer does
not depend on the Mod Manager being present.

---

## Testing

`tests\Invoke-InstallerTests.ps1` builds a throwaway SDK in `%TEMP%` and asserts what the
installer did to it — 55 assertions covering wiring, ini merging, repair, and idempotency.
Safe on a working machine: it never touches the real SDK, and it removes its own registry
entries afterwards.

`tests\Start-SandboxTest.ps1` runs the same suite inside **Windows Sandbox** — a clean,
disposable Windows with no git, no Visual Studio and no Steam. That is the only honest test
of how the installer behaves for a first-time user.

Full design notes: [`docs/22_SDK_INSTALLER.md`](../../docs/22_SDK_INSTALLER.md)
