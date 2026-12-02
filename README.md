# Zildo's Animal Panel

An on-screen herd dashboard for **Farming Simulator 25**. The base game makes you
walk into every barn and open its menu to find out how much feed is left. This
puts all of it on one compact panel instead.

![FS25](https://img.shields.io/badge/FS25-mod-green)
![Dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
![License](https://img.shields.io/badge/license-MIT-blue)
[![Download latest](https://img.shields.io/badge/download-latest_release-blueviolet)](https://github.com/grantdv/FS25_ZildosAnimalPanel/releases/latest)

## [**Download the latest release**](https://github.com/grantdv/FS25_ZildosAnimalPanel/releases/latest)

Direct link to the mod file: **[FS25_ZildosAnimalPanel.zip](https://github.com/grantdv/FS25_ZildosAnimalPanel/releases/latest/download/FS25_ZildosAnimalPanel.zip)**

## What it shows

One line per barn:

| Field | Detail |
|---|---|
| **Name** | Honors the names you give barns in-game |
| **Head count** | Live animal count for that barn |
| **Days of feed** | Color-coded: green > 3 days, yellow ≤ 3, red ≤ 1 |
| **Output storage** | Milk, slurry, manure — amount and percent of full |
| **Production rates** | Milk, eggs, goat milk, wool, slurry — per day |

Plus a **red banner** when any barn drops to a day of feed or less, so you stop
memorizing barn menus at 2am.

Everything is read live from the engine's own husbandry APIs — the same numbers
the game's barn info screens show. Production rates are recomputed from the
current herd, so they change the moment your animals change.

## Using it

The panel appears on the left side of the screen once you're loaded into a farm.

**Customizing position and size:**

1. Click the **`...`** button in the panel's corner to enter edit mode
2. **Drag** the panel anywhere
3. **Drag the blue corner tab** to resize (60%–160%)
4. Click the `...` button again to finish

Position and size are remembered between sessions.

## Install

Grab **[FS25_ZildosAnimalPanel.zip](https://github.com/grantdv/FS25_ZildosAnimalPanel/releases/latest/download/FS25_ZildosAnimalPanel.zip)**
(the link always points at the newest version) and drop it into your mods folder:

- **macOS:** `~/Library/Application Support/FarmingSimulator2025/mods/`
- **Windows:** `%APPDATA%\FarmingSimulator2025\mods\`

Activate it in the mod manager when starting a save. No configuration, no
dependencies, nothing to edit.

## Compatibility

Built and tested against a heavily modded save with larger barns and custom
livestock. Works with vanilla too.

If the NX Feed Calculator mod happens to be installed, its figures are used so
the two match exactly — but it is never required. The panel falls back to its own
food-recipe scan automatically.

Nothing is written to your savegame. The only file the mod creates is its panel
position/size in `modSettings/`.

## Building

The mod is a single Lua file. To package:

```sh
zip -X FS25_ZildosAnimalPanel.zip modDesc.xml animalpanel.lua icon_panel.png
```

`modDesc.xml` must sit at the root of the zip.

## License

MIT — use it, fork it, ship it in your own modpack. Attribution appreciated but
not required.

---

Made by **Zildo**
