# Glint

A tiny, fast Flameshot-style screenshot tool for macOS, in Swift (AppKit + ScreenCaptureKit). Menu-bar only.

## Build & install

```sh
./build.sh            # -> build/Glint.app
./build.sh --install  # copies to /Applications and launches
```

The first capture asks for **Screen & System Audio Recording** permission (System Settings → Privacy & Security). Relaunch Glint after granting it.

## Use

Press **⌘⇧2** (or menu bar icon → Capture Area). All displays freeze; drag to select an area.

| Key | Action |
|---|---|
| drag | select area / move it (no tool) / resize via handles |
| `A` `T` `R` `P` | arrow, text, rectangle, pen (press again to deselect) |
| `1`–`6` | red, yellow, green, blue, white, black |
| scroll | stroke / text size |
| Shift while drawing | 45° arrows, square rectangles |
| arrow keys | nudge selection (Shift ×10, Option resizes) |
| ⌘Z | undo |
| Enter / ⌘C | copy to clipboard and close |
| ⌘S | save PNG to Desktop and close |
| ⌘A | select whole screen |
| Esc | cancel |

Text: click to place, type, Enter to finish (Shift+Enter for a new line).

`open -a Glint` while it's running also starts a capture, so you can bind it from Raycast, skhd, etc.

## Why it's fast

- Carbon hotkey, no polling; idle CPU is zero.
- Display list is cached at launch (and on display changes), so a capture is one ScreenCaptureKit call per display, run in parallel.
- The frozen frame is shown as layer contents; the dim mask, border and handles are shape layers. Dragging a selection never repaints the screen.
- Only the region an annotation touches is repainted.
- Unannotated shots are a zero-copy crop. PNG encoding runs on a background queue after the overlay is gone, with Retina DPI metadata so shots paste at the right size.

## Icon

The icon is drawn in code. To change it, edit `scripts/make-icon.swift`, then run:

```sh
swift scripts/make-icon.swift . && iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
```
