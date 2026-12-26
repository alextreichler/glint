# Glint guide

Everything beyond the [README](../README.md).

## Screenshots

Press **⌘⇧2** (or menu bar icon → Capture Area). All displays freeze; drag to select an area.

| Key | Action |
|---|---|
| drag | select area / move it (no tool) / resize via handles |
| `A` `T` `R` `P` `B` | arrow, text, rectangle, pen, pixelate (press again to deselect) |
| `1`–`6` | red, yellow, green, blue, white, black |
| scroll | stroke / text size |
| Shift while drawing | 45° arrows, square rectangles |
| arrow keys | nudge selection (Shift ×10, Option resizes) |
| ⌘Z / ⇧⌘Z | undo / redo |
| Delete | clear all drawings (can be undone) |
| Enter / ⌘C | copy to clipboard and close |
| ⌘S | save PNG and close |
| ⌘A | select whole screen |
| Esc | cancel |

Text: click to place, type, Enter to finish (Shift+Enter for a new line).

Pixelate is for tidying up. Pixelated text can sometimes be worked out, so for passwords and keys, leave them out of the shot.

A short message confirms each copy or save. Click a "Saved" message to show the file in Finder.

`open -a Glint` while it's running also starts a capture, so you can bind it from Raycast, skhd, etc.

## Recordings

Press **⌥⌘⇧2** (or menu bar icon → Record Screen…), pick what to record, then press Enter. After a 3-second countdown, recording starts. Click ▶ to start right away, or turn the countdown off under **Options** or in Settings. Press **⌥⌘⇧2** again to stop. The MP4 (H.264, 60 fps, up to 4K) is saved and shown in Finder.

| Key | Records |
|---|---|
| `1` | an area: drag to select, then move or resize it |
| `2` | a window: click it; it's recorded even when covered or moved |
| `3` | a whole screen |

- **Microphone** and **camera** are chosen in the bar, and **system audio** under **Options**. All are remembered. The default microphone is on at first; camera and system audio are off.
- The camera is a bubble you can drag while recording. Scroll or pinch over it to resize it, and Option-scroll to zoom in on yourself (up to 3×). Its **shape** (circle, square, pentagon, hexagon), **border** (white, black or double line, brushed steel, wood, neon, wreath, black hole, cardboard box, gilded mirror) and **background** (real, blurred, a colour or your own image) can be set from **Look** in the bar, in Settings, or by right-clicking the bubble, even mid-recording. You're separated from the background on your Mac; nothing is uploaded. In a window recording it stays within the window's frame.
- If a recorded window is resized (by a tiling window manager, say), it's scaled to fit the original video size, with black around it.
- A red border marks the recorded area or window. It follows the window and stays visible when another one has focus.
- The floating control has elapsed time, stop and discard. Neither it nor the border is in the video.
- **Also save GIF** also makes a silent GIF (15 fps, up to 1200 px). It's best for short clips; the control shows its progress, and its ✕ or the shortcut cancels it. The video is kept.
- The floating control shows the microphone's level, and warns if it's sending no sound. A MacBook's own microphone is off while its lid is closed, so Glint uses another one then.
- Microphone and system audio are mixed into one track, so both play in browsers and chat apps.
- macOS asks for microphone and camera access the first time you record with them.

## Shortcuts

To change the screenshot, recording or drawing shortcut, open menu bar icon → Settings…, click it and type a new one. It needs ⌘, ⌥ or ⌃, or a function key. Delete restores the default and Esc cancels. If another app already uses a shortcut, Settings says so.

## Drawing while recording

Press **⌃⌘⇧2**, or click the pencil in the floating control, to draw on what's being recorded. The tools are pen (`P`), arrow (`A`), rectangle (`R`) and text (`T`), with the same colours, scrolling, undo and redo as screenshots.

- While you're drawing, clicks and typing go to the drawing, not to the app underneath. Press Esc or ⌃⌘⇧2 to use the app again.
- Drawings stay on screen, and in the video, until you clear them with Delete or the bin in the toolbar. The toolbar itself isn't recorded.
- In a window recording, drawings move along with the window.

## Where files go

Everything is saved to the Desktop unless you pick other folders in menu bar icon → Settings…. Screenshots, recordings and GIFs each have their own; GIFs go with recordings by default. If a chosen folder isn't available (an unplugged drive, say), the default is used.

## Signing and permissions

`build.sh` signs with the first code-signing identity in your keychain (or `GLINT_SIGN_IDENTITY`), so permissions survive rebuilds. Without one it signs ad-hoc, and macOS asks again after every build. If Glint keeps asking although it's switched on in Settings, clear the stale entry and grant it once more:

```sh
tccutil reset ScreenCapture com.alextreichler.glint
```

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
