# SnapShelf

A tiny macOS menu-bar screenshot tool. Capture with a hotkey, and the shot pins as a
floating thumbnail in the bottom-left corner until you're done with it — copy it, drag
it into any window, mark it up, crop, redact secrets, extract its text, or share a link.

Single Swift file, no dependencies, no Apple Developer account needed.

## Features

- **Capture**: `⌃⌘2` area (press **Space** during selection for window capture),
  `⌃⌘1` full screen (the display under the pointer), or use the menu bar icon
- **Pinned thumbnails** (max 220×165) stack bottom-left; the copy / OCR / crop / markup /
  link / ✕ controls appear over the top of the picture when you hover it (hover an icon for
  its name). They reflow after changes and fit on screen.
  If the shelf fills up, older thumbnails close; they stay in Recent Captures and History.
  The shelf sits on the display you last captured from.
- **Right-click** a thumbnail → **Move to Trash**
- **Auto-copy** — every capture is on the clipboard immediately. Saving edits refreshes
  its clipboard image while that capture still owns the clipboard.
- **Drag** a thumbnail into any window (Slack, Finder, mail…) to drop the PNG
- **Click** a thumbnail → big centered editor: pen, highlighter, arrow, box, text,
  blur/pixelate, solid black redaction, crop — with per-stroke width (S/M/L), color picker,
  and full undo/redo (⌘Z / ⇧⌘Z). Each capture has one editor; dismissing thumbnails leaves edits open.
  **Return** is Done and **Esc** is Cancel; closing with unsaved edits (Cancel, ⌘W, Quit,
  Restart) asks before discarding them. In a text annotation, Return places the text and
  Esc drops it, without closing the editor, and ⌘X/⌘C/⌘V/⌘A work as usual.
- **OCR** icon — on-device text recognition straight to the clipboard, instant once the
  capture has been indexed for search
- **Link** icon — click once to arm it, click again within 4 seconds to upload to
  [litterbox](https://litterbox.catbox.moe) and copy a share URL (public link, 72-hour
  expiry — use **Redact**, then **Done**, for secrets; Blur is cosmetic pixelation).
  Closing the thumbnail cancels an upload in progress. If you copied something else
  meanwhile, click the icon once more to copy the finished link
- **History** window — searchable grid of every capture, including search by the
  *text inside* the screenshots (background OCR index)
- Captures persist in `~/Pictures/SnapShelf/` (auto-cleaned after 60 days, checked at
  launch and daily)
- If a shortcut is taken by another app, its menu item says "shortcut unavailable"
- Start at Login remembers your choice; the first upgrade preserves the macOS setting.
  Restart menu item.

Edits save atomically. If rendering or writing fails, the editor stays open and shows
the error. If another app changed the file while it was open, Done asks whether to save a
new capture or replace it. Saved edits keep the capture's color profile. OCR search drops old text immediately after a save; older caches are rebuilt
once so they cannot keep text from a previous version of an image.

## Build & install

Requires Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh
open ~/Applications/SnapShelf.app
```

Grant **Screen Recording** permission when prompted on first capture
(System Settings → Privacy & Security → Screen Recording). If a capture fails because
the permission is missing, SnapShelf explains this and offers to open that pane; turn
SnapShelf on there, then use Restart SnapShelf.

Note: the build is ad-hoc signed, so every rebuild invalidates that permission —
`build.sh` resets it automatically and macOS will re-prompt once.

## Installing a prebuilt zip (no Xcode)

If you downloaded `SnapShelf-x.y.z.zip` (e.g. from a GitHub release): unzip and move
`SnapShelf.app` to `~/Applications`. Releases from 1.0.3 on are universal (Apple
Silicon and Intel) and need macOS 13 or later. The app isn't notarized (no Apple Developer
account), so the first launch is blocked once:

1. Double-click the app — macOS says it can't be opened.
2. Open **System Settings → Privacy & Security**, scroll down, click **Open Anyway**,
   and confirm. (On macOS 14 and earlier, right-click → Open → Open also works.)

Terminal alternative: `xattr -dr com.apple.quarantine ~/Applications/SnapShelf.app`,
then open normally. After the first launch it behaves like any other app.

## Cutting a release

```sh
./release.sh   # builds dist/SnapShelf-<version>.zip — no install, no permission reset
```

Bump `CFBundleShortVersionString` in `Info.plist` first. `gen_icon.sh` regenerates
`AppIcon.icns` if the icon design changes.

## Regression checks

```sh
./test.sh
swiftc -typecheck -swift-version 5 main.swift
```

The tests compile the actual app types without the normal app entrypoint. They generate
synthetic Retina PNGs, use a temporary capture directory, an isolated defaults suite,
and a named pasteboard. They open temporary editor windows but do not capture the
screen, change the general clipboard, register hotkeys/login items, or touch your
installed app and captures.

For a native visual review using the same isolated fixtures:

```sh
./test.sh --review
open dist/SnapShelfReview.app
```

The separate Review app opens the real editor and narrow/tall thumbnails. Its Review
menu includes a reversible save-failure fixture, history, and dismiss/re-pin controls.
Quit the Review app before running `release.sh`, which replaces the `dist` directory.

## Configuration

Constants at the top of `main.swift` — hotkeys, thumbnail size, cleanup age.
Edit and re-run `./build.sh`.
