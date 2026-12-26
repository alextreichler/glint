# Glint

Fast screenshots and screen recordings from your Mac's menu bar.

![Annotating a screenshot in Glint](docs/images/screenshot.png)

## Install

Needs macOS 14+ and Apple's Command Line Tools (`xcode-select --install`). From this folder, run:

```sh
./build.sh --install
```

Allow **Screen & System Audio Recording** when macOS asks, then quit and reopen Glint.

## Take a screenshot

1. Press **⌘⇧2** and drag over an area.
2. Mark it up with an arrow (`A`), text (`T`), rectangle (`R`) or pen (`P`).
3. Press **Enter** to copy it, or **⌘S** to save it. **Esc** cancels.

## Record a video

1. Press **⌥⌘⇧2** and choose an area, window or screen.
2. Pick your microphone and camera, then click **Record**.
3. Press **⌥⌘⇧2** again to stop.

![The recording bar](docs/images/record-bar.png)

You get an MP4, plus a GIF if you tick **Also save GIF**.

While recording, drag the camera to move it, scroll over it to resize it, or right-click it to change its look:

![Camera shapes, borders and backgrounds](docs/images/camera-looks.png)

## Good to know

- Files go to your Desktop. Change that in the menu bar icon → **Settings…**.
- Glint keeps asking for permission? Run `tccutil reset ScreenCapture com.alextreichler.glint`, then reopen it and allow access again.

All shortcuts and details are in the [guide](docs/GUIDE.md).

## License

[MIT](LICENSE). Fork it, change it, make it yours.
