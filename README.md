# Ruled

A lined-paper handwriting notes app for iPad mini, inspired by Colla-style note apps.

## Features

- **Three page styles**: Lined, Blank or Grid (squares for maths). Pick one in the New Note popup, or change it later in the ••• menu. Pages are A4-shaped and sized to the iPad mini's screen width. Pinch to zoom from 0.5× to 5×, and the paper stays crisp at any zoom.
- **Endless scrolling pages.** A fresh blank page is added automatically when you write on the last page (up to 500 pages). You can also add or delete pages from the toolbar.
- **Folders inside folders.** Create, rename, move (long-press a card) and delete folders and notes. Deleting a folder deletes everything inside it.
- **Pen**: 5 colours (black, blue, red, green, orange) × 4 thicknesses (fine, medium, bold, heavy).
- **Eraser**: Pixel (erases only where you rub, the default) or Object (removes whole strokes), in 4 sizes. The options appear in the toolbar when the eraser is selected.
- **Apple Pencil double-tap** flips between pen and eraser.
- **Box select**: drag a box around ink, drag inside it to move, or use Duplicate / Delete. Everything is undoable.
- **Share a note** as one **PDF** or **PNG images** (one per page) from the share button in the note, or as a PDF from the library (long-press it).
- **Share a whole folder** (share button in the folder, or long-press a folder card) as a **folder of PDFs** that keeps its subfolders, or as a single **ZIP file**. At the top level this shares all your notes.
- **Live to Mac**: share a note with one of your Claude Code sessions on your Mac as you write, or keep it offline. See below.
- Autosaves about a second after you stop writing, and whenever you leave the note or the app.

Pencil-only drawing is the default on a real iPad, so one finger scrolls and two fingers zoom. You can turn on **Draw with Finger** in the ••• menu.

## Install on your iPad

1. Open `Ruled.xcodeproj` in Xcode (16 or newer).
2. Select the **Ruled** target, then **Signing & Capabilities**, and choose your personal Apple ID under **Team**. If Xcode says the bundle identifier is taken, change `app.ruled.notes` to something unique.
3. Plug in the iPad, select it as the run destination, and press **Run**.
4. On the iPad, the first time only: go to **Settings › General › VPN & Device Management** and trust your developer certificate. You may also need **Settings › Privacy & Security › Developer Mode**.

It needs iPadOS 17 or later.

## Live to Mac (Claude Code reads your page)

Ruled can send the note you're writing to your Mac over Wi‑Fi, so a Claude Code session there (including one you drive from the Claude app with Remote Control) can read your work and help. Each note is shared with **one of your Claude sessions**, picked from the list of sessions on your Mac (your Math session, your CS session, …), or kept **offline**, which is the default.

**On the Mac, once:**

```bash
mac/install.sh
```

This copies `mac/ruled_live.py` (it uses only the Python that comes with macOS) to `~/Library/Application Support/RuledLive/` and starts it at login. `mac/uninstall.sh` removes it. To let Claude Code use it, copy `mac/claude-skill/` to `~/.claude/skills/ruled-live/` and allow `Read(~/RuledLive/**)` in `~/.claude/settings.json`.

**On the iPad:** open a note, tap the radio-waves button in the toolbar, connect your Mac (click **Allow** on the Mac the first time), then pick the Claude session that should see it. A green dot means pages are getting through. The page on screen goes first, and your last stroke goes out when you switch apps, so the copy on the Mac is current by the time you ask.

**In Claude:** in that session, ask "check my work". The skill finds the note by the session's own id in `~/RuledLive/sessions.json`; the note is in `~/RuledLive/sessions/<session title> [<id>]/`: `current-page.png`, `page-001.png`…, and `note.json` (which page is on screen, and when it last arrived).

The iPad and the Mac need to be on the same Wi‑Fi. The first connection asks for **Local Network** access on the iPad.

**Security.** An iPad can only connect with your Mac's **security code**: 6 digits that change every day and after each use. When you tap **Connect** on the iPad, the Mac shows the code; type it on the iPad once and it keeps a key of its own from then on. Five wrong codes lock connecting until the next code. Everything travels encrypted (TLS), and the iPad pins the Mac's certificate, so nothing else on the network can pose as your Mac. Keys, the code and the certificate live in `~/Library/Application Support/RuledLive/state`, outside `~/RuledLive`, the folder Claude reads.

```bash
/usr/bin/python3 ~/Library/Application\ Support/RuledLive/ruled_live.py --code
```

shows today's code. `--new-code` makes a new one now (and unlocks connecting after wrong codes), and `--forget-devices` disconnects every iPad.

## Project layout

```
Ruled/
  RuledApp.swift              app entry
  Model/                      folder tree + note metadata (library.json), ink files
  Library/                    folder grid, cards, move sheet
  Editor/                     canvas, paper, toolbar, box selection
  Export/NoteExporter.swift   PDF and PNG rendering
  Live/                       Live to Mac: discovery, pairing, page sync, panel
mac/
  ruled_live.py               the Mac receiver (system Python, no packages)
  install.sh, uninstall.sh    start/stop it at login
  claude-skill/SKILL.md       tells Claude Code where to look
```

Notes are stored in the app's Documents folder under `RuledLibrary/`: one `library.json` for folders and metadata, and one PencilKit `.drawing` file per note.
