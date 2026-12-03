<p align="center">
  <img src="icon-preview.png" width="160" alt="Converterator icon">
  <img src="icon-preview-dark.png" width="160" alt="Converterator icon in dark mode">
</p>

# Converterator

A native macOS app that turns disc images into the compressed formats emulators prefer: **CHD** for RetroArch, DuckStation, PCSX2, PPSSPP, MAME and most others, and **RVZ** for GameCube and Wii. It can also make CSO/ZSO, PBP and Xbox XISO files for real hardware, and turn CHDs and RVZs back into BIN/CUE, GDI or ISO.

Drop files or whole folders in, click **Convert**, and you're done.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/screenshot-light.png">
    <img src="docs/screenshot-light.png" width="640" alt="Converterator window with seven games queued for conversion (a GameCube ISO, an ECM file, a RAR archive and PlayStation BIN/CUE discs, each tagged with its system and what it will become), one with a translation patch from the patches box">
  </picture>
</p>

## Download

```bash
brew install --cask thepoisonninja/tap/converterator
```

Or download `Converterator.zip` from the [latest release](https://github.com/thepoisonninja/Converterator/releases/latest) and move **Converterator.app** to Applications. It's universal (Apple Silicon and Intel), needs macOS 14 or later, and is signed and notarized by Apple. Everything it needs is built in.

## What it converts

| Input | Output |
|---|---|
| `.cue`/`.bin`, `.gdi`, `.iso` | CHD (CD or DVD type, see below) |
| `.pbp` (PlayStation games packed for a PSP) | CHD, one per disc, unpacked with PSXPackager first. Not encrypted ones, as PlayStation Store games are: PSXPackager can't read those, so they're turned down, saying so |
| `.ecm` | Expanded back to `.bin` (error-correction data recomputed and checked), then CHD |
| CloneCD `.ccd`/`.img`, Alcohol `.mds`/`.mdf`, DiscJuggler `.cdi` | CHD, rewritten as BIN/CUE first so the Redump check works. Multi-session Alcohol and DiscJuggler images keep each track at its address |
| Nero `.nrg` (5.5 and later), cdrdao `.toc` | CHD, read by chdman directly (not checked against Redump) |
| `.zip`, `.7z`, `.rar` (including split RARs) | Unpacked, then each disc image inside is converted |
| GameCube and Wii: `.iso`, `.gcm`, `.wbfs`, `.ciso`, `.gcz`, `.wia` | RVZ (zstd level 5, 128 KiB blocks, as Dolphin recommends) |
| `.chd`, `.rvz` (added one by one, never from a folder scan) | Back to BIN/CUE, GDI or ISO |

**Make:** can also be set to:
- **CSO / ZSO** for a PSP (CSO) or Open PS2 Loader (ZSO), from ISOs and DVD CHDs, with the built-in maxcso.
- **PBP** for a PSP or PS Vita, from PlayStation games. Discs of one game go into one multi-disc PBP, optionally as `Game/EBOOT.PBP`.
- **XISO** for original Xbox games, for xemu or a modded Xbox. A 7–8 GB Redump dump is rewritten with only the game's files, often a fraction of the size. An XISO can't be turned back into the Redump dump, so keep the original if you want that.

**CD or DVD CHD:** PS2 and PSP games need DVD CHDs (made with 2048-byte hunks, as PCSX2 and PPSSPP recommend) and most others need CD CHDs. **ISO images: Automatic** looks inside each ISO to choose, and the log says why.

## Features

### Converting
- **Set Up For…** next to **Make:** sets everything a device needs in one click, and can copy finished games straight to it. Choices:
  - Steam Deck (EmuDeck)
  - Batocera, Knulli, ROCKNIX or RetroBat
  - RetroArch on this Mac
  - PSP (PlayStation games, or PSP games)
  - PS2 with Open PS2 Loader
  - Xbox
  - an archive of your discs
- **Batches** of any size, with progress for each file and the whole batch, time left, the Dock icon's percentage, and a summary and notification at the end. The Mac won't idle-sleep while converting.
- **Verify** each CHD with `chdman verify` (or each CSO/ZSO/XISO against its original). A CHD that fails is deleted and the originals are kept.
- **Multi-disc games** get an `.m3u` playlist so emulators can swap discs.
- **Save to** the original's folder or one you choose, **sort into a folder per system** (`PlayStation/` or ES-DE style `psx/`), and **copy finished games** to an SD card or other device. FAT32 cards and drives can't hold a file over 4.29 GB:
  - A PS2 game that big, going to an Open PS2 Loader drive's `DVD` folder, is split into the 1 GB pieces OPL reads (`ul.<checksum>.<ID>.00`, `.01`… at the drive's top level, listed in `ul.cfg`). A ZSO is unpacked on the way, since OPL can't read a split ZSO.
  - Anything else that big isn't copied, and the log says why.
  - Saving to a FAT32 card (**Save to**, or the original's folder on the card): a game that could come out over 4.29 GB is made on this Mac first and goes to the card only if it fits; otherwise it stops, saying how big it came out. An ISO extracted from a DVD CHD or a GameCube/Wii RVZ is checked before it starts, since its size is known. When a tool runs into the limit anyway (no room on this Mac to make it first), it says so instead of a bare error.
- **Network drives:** a game on a NAS or shared folder is copied to this Mac and converted and checked here. Its CHD is copied back under a temporary name, then renamed. The game is read across the network once instead of three times (Redump check, compressing, verifying), and a dropped connection can't leave half a CHD that looks finished. The same goes for a **Save to** folder on a network drive. If this Mac hasn't the room, the game is converted where it is, as before.
- **Existing CHDs are skipped**, so re-adding a folder only converts what's new.
- **Move source files to Trash** after a successful conversion (off by default, and off again each time the app starts).
- **LibCrypt `.sbi` files:** about 230 PAL PlayStation discs have copy protection that a CHD can't hold, so emulators need a `.sbi` file next to the CHD. A game's own `.sbi` travels with it. Without one, Converterator adds Redump's (downloaded with the PlayStation DAT), or makes one from a CloneCD `.sub`.
- **Safety checks:** missing track files are caught when a file is added, free space is checked before each batch and each file, and the list survives quitting or a crash.
- **Pause** (after this file, or now), **Stop**, and **Retry** for failed files.

### Translations and patches
IPS, BPS, PPF and xdelta patches are applied to a copy of the game before it's compressed, so the CHD is the patched game and your originals aren't touched.
- Put the patch next to the game with the same name, drop it with the game, drop it on the **Translations and patches** box, or choose a **patches folder** in Settings to match patches to games automatically (by checksum for BPS and PPF, by name for xdelta and IPS).
- Patches can stay in their zip. Several patches apply in order, and a CHD you already have can be patched into a new one.
- **Find Patches on romhacking.net:** right-click a game to open the site's search for it in your browser. A patch you download in the next 20 minutes is offered for that game. (romhacking.net only answers people, not apps, so the search happens in your browser.)
- The right track is found on multi-track discs. A patch made for a different release is refused instead of making a broken disc.
- The CHD gets a readable name, such as `Racing Lagoon (Japan).cue` + `racinglagoonenglish.xdelta` → `Racing Lagoon (English).chd`.

### Redump checks
[Redump](http://redump.org) lists the checksums of known good dumps. Each BIN/CUE, GDI, ISO and GameCube/Wii disc is checked as it's converted, and shows **✓ Redump**, **partial match** or **not in Redump**.
- DATs for the systems you choose download themselves from redump.org, at most once a day. You can turn this off or add your own DATs.
- Optionally, CHDs are named after the matching Redump game, such as `Armored Core (USA).chd`.

### The Library window
**File → Library…** (⇧⌘L), or the books button in the toolbar, opens one window for your whole collection. Nothing changes until you click an action.
- **Library Report**, in four pages:
  - **Overview:** a running total of games converted and space saved, counts, damage and Redump status, plus **Sort into System Folders…** (with **Undo Last Sort…**), **Add to RetroArch Playlists** and **Download Artwork…**.
  - **Collection:** how much of each system's Redump list you have, with the covers of the games you have and the missing games (filterable, and exportable as CSV).
  - **Copies and Versions:** identical copies (with **Move Extra Copies to Trash…**), and games kept in several regions or versions.
  - **To Tidy Up:** games not converted yet, originals that already have CHDs, multi-disc games with a disc missing or without a playlist, LibCrypt games without their `.sbi` (with **Add .sbi Files**), and patches waiting in your patches folder.

  The report exports as CSV or text.
- **Check Against Redump:** checks CHDs and RVZs you already have, remembers the results, and can rename matches to their Redump names.
- **Check for Damage:** reads CHDs and GameCube/Wii discs all the way through to find damage from a failing drive or a bad copy.
- **Clean Up Originals:** lists disc images that already have their CHD and moves them to the Trash, verifying each CHD first.
- **Download Artwork:** downloads each game's cover from libretro's thumbnail collection, for ES-DE (into `downloaded_media`, including on an EmuDeck card), Batocera and RetroBat (an `images` folder and `gamelist.xml` in each system folder), or Open PS2 Loader (its `ART` folder, named by each disc's ID, like `SLUS_200.62_COV.jpg`, read from inside each ISO or ZSO, or from `ul.cfg` for split games). It keeps covers and entries you already have.

### Working with other apps
- **RetroArch playlists:** converted games can be added to their system's playlist automatically, with the `.m3u` standing in for a multi-disc game.
- **Finder:** right-click files or folders → **Convert with Converterator**.
- **Watch folder:** games that land in a folder you choose (Downloads, say) are added and converted once they've finished downloading.
- **Shortcuts:** the actions **Convert Games**, **Check Games Against Redump**, **Check Games for Damage** and **Make Library Report** run from a shortcut or on a schedule, and return what they found.
- **Covers:** turn on **Settings → Covers** to see each game's box art in the file list and the Collection page. Each picture is downloaded once from libretro's thumbnail collection.
- **Progress while you work elsewhere:** shown in the window's title and the menu bar, with Pause and Stop.

### The command-line tool (Mac and Linux)
`converterator` does the converting and checking from Terminal, a script, or a Linux machine (a Steam Deck in desktop mode, a NAS, a server over SSH). It runs the same code as the app, but only with the options you give it: the app's settings don't apply, and it never changes them. On a Mac it shares the app's Redump DATs and conversion record.

**On a Mac** it comes inside the app and uses the app's bundled tools. Installing with Homebrew (`brew install --cask thepoisonninja/tap/converterator`) puts it on your PATH; otherwise link it yourself:

```bash
sudo ln -s /Applications/Converterator.app/Contents/MacOS/converterator-cli /usr/local/bin/converterator
```

```bash
converterator convert --verify -o ~/CHD ~/Downloads/Games    # BIN/CUE, ISO, archives… → CHD (RVZ for GameCube/Wii)
converterator convert --make zso --copy-to /media/OPL/DVD ps2/   # ZSO for Open PS2 Loader, copied to its drive
converterator redump update --systems psx,ps2                  # download Redump's DATs
converterator check --rename ~/CHD                            # check CHDs and RVZs against Redump
converterator damage ~/CHD                                    # read every file through, looking for damage
converterator report --csv -o report.csv ~/CHD                # the Library Report
converterator --help
```

Other options cover everything the main window has: `--sort-by-system`, `--esde-folders`, `--redump-names`, `--no-playlists`, `--retroarch`, `--trash-originals`, `--iso cd|dvd`, `--overwrite`. It exits with 0 when everything worked, 1 when something failed (or doesn't match Redump, or is damaged), 2 for a mistake in the command, and 3 when a tool it needs is missing.

**On Linux** it needs chdman, from the `mame-tools` package. 7-Zip (`7zip`), xdelta3, maxcso, dolphin-tool and PSXPackager are used when they're installed (for .7z/.rar archives, xdelta patches, CSO/ZSO, GameCube/Wii and PBP). It uses the desktop's Trash, and RetroArch's playlists in `~/.config/retroarch` (or its Flatpak's folder, as on a Steam Deck). Download Artwork's Open PS2 Loader covers are Mac-only for now. Build it with Swift 6 or later (swift.org has it for most distributions):

```bash
sudo apt install mame-tools 7zip xdelta3 unzip     # Debian, Ubuntu; other distributions have them too
git clone https://github.com/thepoisonninja/Converterator.git
cd Converterator
swift build -c release                              # makes .build/release/converterator
```

### Updates, privacy and help
- **Updates:** Converterator checks for a newer version when it opens (turn this off in **Settings → Updates**), and when you choose **Check for Updates**. It downloads the release, checks it's signed with the same Developer ID and approved by Gatekeeper, then installs it and relaunches.
- The app connects to the internet only to:
  - download Redump DATs (and, with the PlayStation DAT, Redump's LibCrypt files), once a day at most, which you can turn off
  - check for updates when it opens (unless turned off) and when you ask
  - download covers when you click Download Artwork, or when **Show covers** is on

  Each request asks only for the file it needs; nothing about you or your files is sent.
- **Help → Report a Bug…** copies a diagnostic summary (versions, settings, the list and recent log, with your home folder shortened to `~`) and opens the bug form.
- **Keyboard shortcuts:**

  | Shortcut | Does |
  |---|---|
  | ⌘O | Add Files |
  | ⌘Return | Convert |
  | ⌘P | Pause |
  | ⌘. | Stop |
  | ⌘K | Clear Finished |
  | ⇧⌘K | Clear All |
  | ⌘R | Retry Failed |
  | ⌘L | Show or hide the log |
  | ⇧⌘L | Library |

## Building

You need Xcode (the Command Line Tools alone lack the tool that builds the Shortcuts actions).

```bash
git clone https://github.com/thepoisonninja/Converterator.git
cd Converterator
./build.sh
```

`build.sh` downloads the bundled tools into `vendor/` (each checked against its SHA-256), compiles the app for Apple Silicon and Intel, merges them with `lipo`, and signs the result ad-hoc as `Converterator.app`.

**Command-line tool:** `swift build -c release` (on a Mac or Linux) makes `.build/release/converterator`.

**Tests:** `./tests/test.sh` builds small sample discs and checks conversion (including CloneCD, Alcohol, DiscJuggler and cdrdao images), extraction, patches, Redump matching, LibCrypt files, the Library tools, XISO, artwork (including Open PS2 Loader's), OPL's split format (its file-name checksum checked against OPL's own C code), network drives, saving to FAT32 cards, covers, device profiles, the Shortcuts actions, the updater's checks, the Swift Deflate, LZ4 and SHA-1 used on Linux (against Apple's), and the `converterator` command. It takes about a minute, and `--network` adds real redump.org (a DAT and the LibCrypt files) and libretro downloads. It runs on every push, on an Apple Silicon Mac and an Intel Mac. On Linux, CI builds the command and runs its tests (`./tests/test.sh --command-only`); the full suite on Linux is on hold for now, with known failures. To see where it stands, run the Tests workflow by hand with "Run the full test suite on Linux too".

**Releasing:** `./release.sh 1.2.3 notes.md` runs the tests, then builds and notarizes, publishes the GitHub release, checks the download, and updates the Homebrew cask. `--dry-run` only runs the checks. It needs a Developer ID Application certificate and a saved notarization login:

```bash
xcrun notarytool store-credentials converterator-notary --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
```

**Icon:** `make_icon.swift` draws the light and dark icon into `AppIcon.icon`. Run `swift make_icon.swift`, then `./build.sh`.

## Project layout

| Path | Purpose |
|---|---|
| `Sources/Core/` | Everything that isn't a window, shared by the app and the command-line tool, in plain Foundation (so it builds on Linux), one file per area: `Converter.swift` (the queue and conversion), `Redump.swift`, `Patcher.swift`, `LibraryReport.swift`, `CHDCheck.swift`, `DamageCheck.swift`, `Cleanup.swift`, `Organize.swift`, `Frontends.swift` and `Artwork.swift` (artwork and game lists), `DiscImages.swift` (CloneCD, Alcohol, DiscJuggler), `LibCrypt.swift`, `OPL.swift` (Open PS2 Loader covers and split games, reading CSO/ZSO, FAT32), `NetworkDrives.swift`, `Profiles.swift` (device profiles and the running total), `Xbox.swift` (XISO), `CSO.swift`, `PBP.swift`, `ECM.swift`, `Nintendo.swift`, `Systems.swift`, `RetroArch.swift`, and `Platform.swift` and `Decompress.swift` (what differs on Linux). |
| `Sources/Mac/` | The Mac app's windows and menus, the Shortcuts actions, the updater, notifications, covers in the list, and Find Patches. |
| `Sources/CLI/` | The `converterator` command. `Package.swift` builds it (with `Sources/Core`) using SwiftPM. |
| `tests/` | `test.sh`, `Tests.swift`, and scripts that make ECM, RAR and PS1 test discs. |
| `build.sh`, `release.sh`, `notarize.sh` | Build, release, and Developer ID signing and notarization. |
| `.github/workflows/` | The tests (on two Macs and Linux), and the builds of the bundled chdman, dolphin-tool and maxcso. |
| `make_icon.swift`, `AppIcon.icon`, `icon-preview*.png` | The icon. |

## Credits and licenses

Converterator's own code is under the [MIT License](LICENSE). It runs these tools as separate, unmodified programs, bundled with their licenses in `Contents/Resources/<tool>/`:

| Tool | Used for | License |
|---|---|---|
| [chdman](https://docs.mamedev.org/tools/chdman.html) (MAME) | CHDs | GPL-2.0 (chdman's own source is BSD-3-Clause) |
| [dolphin-tool](https://dolphin-emu.org) (Dolphin) | RVZ | GPL-2.0-or-later |
| [maxcso](https://github.com/unknownbrackets/maxcso) by Unknown W. Brackets | CSO and ZSO | ISC |
| [PSXPackager](https://github.com/RupertAvery/PSXPackager) by RupertAvery | PBPs | MIT |
| [xdelta](https://github.com/jmacd/xdelta) by Joshua MacDonald | xdelta patches | Apache-2.0 |
| [7-Zip](https://www.7-zip.org) by Igor Pavlov | `.7z` and `.rar` | LGPL, with the unRAR restriction |

Converterator reads ECM (Neill Corlett's format), the Xbox's file system (XDVDFS), CloneCD, Alcohol and DiscJuggler images, CSO/ZSO images and CloneCD subchannel data (for LibCrypt) with its own code, and writes Open PS2 Loader's split games the same way. It follows the layouts documented in [psx-spx](https://problemkaputt.de/psx-spx.htm), and for split games the format in [Open PS2 Loader's source](https://github.com/ps2homebrew/Open-PS2-Loader) (`ul.cfg` and the checksum in piece names).

### How the bundled tools are built

MAME and Dolphin don't publish chdman or dolphin-tool for macOS, and maxcso only publishes for Windows. So the [Build chdman](.github/workflows/chdman.yml), [Build dolphin-tool](.github/workflows/dolphin-tool.yml) and [Build maxcso](.github/workflows/maxcso.yml) workflows each build one from its official source:
- They build on GitHub's Apple Silicon and Intel Macs.
- They check that nothing outside macOS is linked.
- They combine the two builds with `lipo`.
- They publish the result as a release of this repo, with the tool's license and a `SOURCE.txt` naming the exact source and workflow run. These releases aren't marked latest, so the update check ignores them.

`build.sh` downloads each release and checks its SHA-256. To update one, run its workflow with the new version, then change the version and SHA-256 in `build.sh`. xdelta3 and 7-Zip are the projects' own macOS builds, combined with `lipo`.
