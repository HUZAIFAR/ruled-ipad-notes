# Ruled

A lined-paper handwriting notes app for iPad mini, inspired by Colla-style note apps.

## Features

- **Lined A4 pages** sized to the iPad mini screen width. Pinch to zoom from 0.5× to 5×; the ruling stays crisp at any zoom.
- **Endless scrolling pages.** A fresh blank page is added automatically when you write on the last page (up to 500 pages). You can also add or delete pages from the toolbar.
- **Folders inside folders.** Create, rename, move (long-press a card) and delete folders and notes. Deleting a folder deletes everything inside it.
- **Pen**: 5 colours (black, blue, red, green, orange) × 3 thicknesses (fine, medium, bold).
- **Eraser**: whole-stroke or partial. Tap the eraser again to switch.
- **Apple Pencil double-tap** flips between pen and eraser.
- **Box select**: drag a box around ink, drag inside it to move, or use Duplicate / Delete. Everything is undoable.
- **Share the whole note** as one **PDF** (A4 pages) or **PNG images** (one per page) through the standard iOS share sheet: AirDrop, Files, Messages, Mail, and so on.
- Autosaves about a second after you stop writing, and whenever you leave the note or the app.

Pencil-only drawing is the default on a real iPad, so one finger scrolls and two fingers zoom. You can turn on **Draw with Finger** in the ••• menu.

## Install on your iPad

1. Open `Ruled.xcodeproj` in Xcode (16 or newer).
2. Select the **Ruled** target, then **Signing & Capabilities**, and choose your Apple ID under **Team**. If Xcode says the bundle identifier is taken, change `app.ruled.notes` to something unique.
3. Plug in the iPad, select it as the run destination, and press **Run**.
4. On the iPad, the first time only: go to **Settings › General › VPN & Device Management** and trust your developer certificate. You may also need **Settings › Privacy & Security › Developer Mode**.

It needs iPadOS 17 or later.

## Project layout

```
Ruled/
  RuledApp.swift              app entry
  Model/                      folder tree + note metadata (library.json), ink files
  Library/                    folder grid, cards, move sheet
  Editor/                     canvas, paper, toolbar, box selection
  Export/NoteExporter.swift   PDF and PNG rendering
```

Notes are stored in the app's Documents folder under `RuledLibrary/`: one `library.json` for folders and metadata, and one PencilKit `.drawing` file per note.
