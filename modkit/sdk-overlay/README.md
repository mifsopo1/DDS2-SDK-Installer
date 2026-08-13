# SDK overlay — the project-side half of the modkit

**If a `modkit` console command "doesn't exist" or "does nothing" after pulling this engine, you are missing
the files in this folder.**

The modkit spans two trees:

| Tree | What lives there | How you get it |
|---|---|---|
| `UnrealEngine/` (this repo) | All `wp.modkit.*` / `r.modkit.*` cvars, WP cooked-cell streaming, the landscape fix | `git pull` |
| `<YourSDK>/Game/` | The `oceanology.modkit.*` cvars, **and the config that switches everything on** | **this folder — copy manually** |

A `git pull` gives you the *code*. It does not give you the *config*, and several features sit at stock
defaults until config turns them on — which is exactly why they look broken after a pull.

---

## 1. Config

Both files are **snippets**, not whole files. Paste the contents into the matching file in your SDK.

| Snippet | Paste into |
|---|---|
| `Config/DefaultEngine.SystemSettings.snippet.ini` | `<YourSDK>/Game/Config/DefaultEngine.ini`, under `[SystemSettings]` |
| `Config/DefaultEditorPerProjectUserSettings.snippet.ini` | `<YourSDK>/Game/Config/DefaultEditorPerProjectUserSettings.ini` |

> **Never copy a whole `DefaultEngine.ini` between machines, and never commit one.** A project ini carries
> per-project keys — the AndroidFileServer `SecurityToken`, and in the game's *shipped* ini (the one inside the
> paks) the developers' live BugSplat `ClientId`/`ClientSecret`. Those are Byte Barrel's credentials, recovered
> from decompiled content. Using them locally to run an editor is one thing; republishing them in a public
> repo is another. Take the modkit lines only.

## 2. Oceanology water stub

Copy over your SDK's existing stub:

```
Plugins/Oceanology_Plugin/Source/Oceanology_Plugin/Public/OceanologyWaterMeshComponent.h
Plugins/Oceanology_Plugin/Source/Oceanology_Plugin/Private/OceanologyWaterMeshComponent.cpp
```
→ `<YourSDK>/Game/Plugins/Oceanology_Plugin/Source/Oceanology_Plugin/...`

Then rebuild the editor target. This is what registers:

| Command | Does |
|---|---|
| `oceanology.modkit.DrawWaterSurface 1` | Draws a grid at each water body's real height |
| `oceanology.modkit.ListWaterBodies` | Logs every water body: world location, surface Z, extent |
| `oceanology.modkit.DebugSurfaceGridSpacing` | Line spacing in cm (default 5000) |
| `oceanology.modkit.DebugSurfaceExtent` | Half-extent in cm when the component carries none (default 250000) |

**This is a locator, not water.** Oceanology and Riverology are paid Marketplace plugins whose source was never
shipped with the game — the SDK's copy is a header-only stub with zero `CreateSceneProxy`. Nothing in the
cooked data is missing; there is simply no code to render it. Buying the plugins and dropping in their real
`Source/` is the only complete fix.

On IslaSombra: ocean at **Z=900**, five lakes at 1235, 1235, 1238, 1895, 3425. Rivers draw nothing at all —
their cells contain **zero** `SplineMeshComponent`s, because Riverology builds that geometry from a
construction script that isn't present.

---

## Rebuild after copying

```
Engine\Build\BatchFiles\Build.bat DrugDealerSimulator2Editor Win64 Development -Project="<YourSDK>\Game\DrugDealerSimulator2.uproject"
```

Config changes alone need no rebuild — just restart the editor. The plugin `.cpp`/`.h` do.

## Quick sanity check

In the editor console, with IslaSombra open:

```
wp.modkit.CookedCells.AutoLoad          -> should print a value, not "unknown command"
oceanology.modkit.DrawWaterSurface      -> unknown command means the plugin stub was not copied
```

If a cvar prints `LastSetBy: Constructor`, the code is present but your ini is not applying it.

## Full write-ups

- `docs/21_WORLD_PARTITION_COOKED_CELL_LOADING.md` — region loading, auto-load, camera streaming
- `docs/20_POSTMORTEM_TERRAIN_BLACK_COOKED_EDITOR.md` — the landscape material fix
- `MIF_COOKED_EDITOR_CHANGES.md` — everything, end to end
