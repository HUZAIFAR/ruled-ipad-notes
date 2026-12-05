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
- Autosaves about a second after you stop writing, and whenever you leave the note or the app.

Pencil-only drawing is the default on a real iPad, so one finger scrolls and two fingers zoom. You can turn on **Draw with Finger** in the ••• menu.

## Install on your iPad

1. Open `Ruled.xcodeproj` in Xcode (16 or newer).
2. Select the **Ruled** target, then **Signing & Capabilities**, and choose your personal Apple ID under **Team**. If Xcode says the bundle identifier is taken, change `app.ruled.notes` to something unique.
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
