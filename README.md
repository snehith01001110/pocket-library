# 🎮 Pocket Library

A tiny, **single-file** macOS app for managing your [Analogue Pocket](https://www.analogue.co/pocket) SD card — browse your games by system, add ROMs, fetch missing BIOS files, back up saves, free up space, and more.

No installer. No dependencies. Just one file you double-click — it opens a clean local app in your browser and finds your card automatically.

![Pocket Library — Games](screenshots/games.png)

---

## Why

Setting up an Analogue Pocket with [openFPGA](https://www.analogue.co/developer/docs/openfpga) cores means juggling a maze of folders — `Assets/`, `Cores/`, `Platforms/`, BIOS files, saves. The excellent [Pocket Sync](https://github.com/neil-morrison44/pocket-sync) does all of this and more, but it's a full desktop install.

Pocket Library is a deliberately small alternative: **one ~1,000-line file**, nothing to install, that covers the everyday tasks in a way that's hard to get wrong.

## Quick start

1. **[Download `PocketLibrary.command`](PocketLibrary.command)** (the single file in this repo).
2. Insert your Analogue Pocket micro SD card.
3. Double-click `PocketLibrary.command`.
   - First launch: macOS Gatekeeper may block it. **Right-click → Open**, then confirm. (You only do this once.)
   - Or, in Terminal: `chmod +x PocketLibrary.command && xattr -d com.apple.quarantine PocketLibrary.command`
4. Your browser opens the app. **Keep the Terminal window open while you use it; close it (or hit Quit) to stop.**

> **macOS only.** It uses built-in macOS tools (Perl, `osascript`, `curl`, `diskutil`) — nothing to install.

## Features

| | |
|---|---|
| **Games** | Every game on your card, grouped into Handhelds / Consoles / Arcade / Computer. Search, filter, and click any game for details. |
| **Game details** | Click a game to view its info, **rename** it, see **box art** (pulled from the libretro thumbnail database), reveal it in Finder, or delete it. |
| **Add Games** | Pick one or more ROMs — Pocket Library reads each file's type and drops it into the correct system folder automatically. |
| **Missing Files** | Detects every BIOS / support file your cores require and which are missing. One click **fetches** the available ones from the community archive (size-verified before install). |
| **Saves** | One-click backup of your in-game saves to your Desktop, dated. |
| **Screenshots** | Browse photos you captured on your Pocket. |
| **Cores** | All your installed cores with author, version, and a link to each core's GitHub. |
| **Storage** | A clear breakdown of what's using space on the card. |
| **Maintenance** | Clean hidden junk files, repair the standard folder structure, or do a full reset (keeps cores). |
| **Setup** | Plug in a blank card and it offers a one-click "set up this card" to create the standard Analogue Pocket folders. |
| **Eject / Quit** | Safely eject the card or stop the app, right from the top bar. |

## Screenshots

**Add games — sorted into the right system automatically**
![Add Games](screenshots/add-games.png)

**Missing files — fetch BIOS / support files from the community archive**
![Missing Files](screenshots/missing-files.png)

**Storage — see what's using space**
![Storage](screenshots/storage.png)

**Maintenance — clean up, repair folders, or start fresh**
![Maintenance](screenshots/maintenance.png)

## How it works

Pocket Library is a single Perl script. When you run it, it:

1. Starts a tiny HTTP server bound to `127.0.0.1` on a random port, protected by a per-session token.
2. Opens your default browser to a self-contained single-page app (HTML/CSS/JS embedded in the script — no CDN, no external assets).
3. Auto-detects your Pocket card under `/Volumes` by its signature, and reads the openFPGA `Cores/`, `Platforms/`, and `Assets/` structure to build your library.

Everything is served locally. The only outbound requests are the ones **you** trigger: fetching BIOS files, loading box art, and opening GitHub links.

## Where data comes from

- **Missing files / Fetch** — pulls from the community [`openFPGA-Files`](https://archive.org/details/openFPGA-Files) archive on the Internet Archive (the same source Pocket Sync uses). Each download is verified against the size the core declares before it's installed.
- **Box art** — fetched on demand from the [libretro thumbnails](https://github.com/libretro-thumbnails) database, matched by your ROM's filename. Name your ROMs by their real titles to get matches.
- **Cores** — read from the `core.json` each core ships on your card.

## A note on BIOS files & ROMs

BIOS and game ROMs are copyrighted. Pocket Library does not bundle any. The Fetch feature is a convenience that mirrors existing community tooling; **you are responsible for ensuring you have the right to any files you download.** The safest path is to dump BIOS files and games from hardware you own.

## Credits

- [Analogue Pocket](https://www.analogue.co/pocket) & [openFPGA](https://www.analogue.co/developer/docs/openfpga)
- [Pocket Sync](https://github.com/neil-morrison44/pocket-sync) by neil-morrison44 — the gold-standard full-featured manager, and the inspiration here
- The openFPGA core authors and the [openFPGA-Files](https://archive.org/details/openFPGA-Files) archivists
- [libretro-thumbnails](https://github.com/libretro-thumbnails) for box art

## License

[MIT](LICENSE) © Snehith Nayak

---

*Not affiliated with Analogue, Inc.*
