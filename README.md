# QuickMarkup: screenshot to clipboard *with* markup for macOS

**Take a Cmd+Shift+4-style area screenshot, draw on it, and have the annotated image on your clipboard in one flow.**
Hotkey, drag a region, draw, press Return, paste anywhere.

macOS can copy a screenshot to the clipboard (`⌃⌘⇧4`) and it can annotate a screenshot (Markup, the thumbnail editor), but it can't do both in one step.
To annotate you have to save a file, open it, draw, then export or copy again.
QuickMarkup closes that gap. It's a tiny menu-bar app: one Swift file, no dependencies, no subscription, no account.

![Select a region, draw on it, press Return](docs/select-and-draw.png)

## What it does

1. Press **⌘⇧2** (configurable, see [Use ⌘⇧3 or ⌘⇧4](#use-3-or-4-as-the-hotkey)). The screen freezes.
2. Drag the area you want, exactly like ⌘⇧4. The area stays where you drew it, outlined, with the rest dimmed.
3. Draw on it: pen, arrow, rectangle, circle. Switch colors and pen size with single keys.
4. Press **Return**. The cropped, annotated image, at full Retina resolution, is on your clipboard. **Esc** cancels.

Nothing is written to disk.

### Zoom and pan the whole area with the trackpad

Pinch to scale the selected area up to fill your display, and two-finger scroll to move it around, so you can draw precisely on small details.
Two-finger double-tap fits it to the screen. The copied image is always the area you originally selected, at full resolution, regardless of how far you zoomed.

![Zoomed to fill the display](docs/zoom-and-pan.png)

### Colors, shapes and sizes

![Rectangle, circle, arrow and pen in different colors](docs/shapes-and-colors.png)

## Keys

| Key | Action |
|---|---|
| `1` … `9`, `0` | Color: red, orange, yellow, green, cyan, blue, purple, pink, black, white |
| `P` or `Q`, `A`, `R`, `C`, `T` | Tool: pen, arrow, rectangle, circle, text |
| `F` | Fill bucket: fills the area of similar colour you click |
| `I` | Eyedropper: click to take a colour from the picture, then the previous tool is back |
| `E` | Eraser: removes every whole line or shape you touch |
| `W` / `S` | Pen bigger / smaller: from 1 px with no practical upper limit (hold to repeat) |
| Hold `Shift` | Perfectly straight line (pen and arrow), square (rectangle), perfect circle (circle) |
| Pinch / two-finger scroll | Zoom / move the selected area |
| Two-finger double-tap | Fit to screen, and back |
| `⌘Z` | Undo last mark |
| `Tab` | Park the screenshot: it glides into the bottom right corner (always on top) so you can keep using your Mac. Click it to continue editing. Park as many as you like: each new one appears in the bottom right corner and the others glide aside, always keeping a 20 pt gap to each other and to the screen edge. Drag them anywhere (they snap to corners and step aside when the Dock comes up). Hover for ✕ (discard), right-click for copy |
| `Return` / `Esc` | Copy to clipboard / cancel |

Every tool, color and size is also clickable in the toolbar next to the selection.
Each capture starts with the red pen at 10 px.

## Cut and paste files in Finder

Select files in Finder, press **⌘X**, open another folder and press **⌘V**: the files are moved, not copied, like on Windows. A cut pastes once; **⌘C** cancels it. Text fields such as renaming and search behave as usual.

This needs one permission: *System Settings → Privacy & Security → Accessibility → QuickMarkup*. Turn the feature off with **Cut Files with ⌘X in Finder** in the menu-bar menu.

Cut files are not dimmed, and it does not work in the Open and Save dialogs of other apps.

## Download

Grab **QuickMarkup.zip** from the [latest release](https://github.com/21Suspect/QuickMarkup/releases/latest). It's a universal app for Apple Silicon and Intel Macs on macOS 14 or later.

1. Unzip it and drag **QuickMarkup.app** into your Applications folder.
2. The app isn't notarized (no paid Apple developer account), so macOS blocks the first launch. Remove the download flag once and it opens normally:
   ```bash
   xattr -dr com.apple.quarantine /Applications/QuickMarkup.app
   open /Applications/QuickMarkup.app
   ```
   Or open it once, then go to *System Settings → Privacy & Security* and click **Open Anyway**.
3. Allow **Screen Recording** when asked (see [first run](#install)), then press **⌘⇧2**.

**Quickest way:** paste this into Terminal. It downloads the latest release, installs it, removes the download flag and launches it:

```bash
cd /tmp && curl -sLO https://github.com/21Suspect/QuickMarkup/releases/latest/download/QuickMarkup.zip && unzip -qo QuickMarkup.zip && rm -rf /Applications/QuickMarkup.app && mv QuickMarkup.app /Applications/ && xattr -dr com.apple.quarantine /Applications/QuickMarkup.app && open /Applications/QuickMarkup.app
```

The same command is in [Install-QuickMarkup.command](Install-QuickMarkup.command), a file you can send to a friend. After downloading it, right-click it and choose **Open** (macOS blocks a plain double-click the first time).

If you'd rather not run a binary you didn't compile, build it yourself below. It's one source file.

## Install (build from source)

Requires the Xcode Command Line Tools (`xcode-select --install`). Tested on macOS 26.

```bash
git clone https://github.com/21Suspect/QuickMarkup.git
cd QuickMarkup
./build.sh --install
```

That compiles the app, copies it to `~/Applications` and launches it. A pencil icon appears in the menu bar.

**First run:** macOS asks for Screen Recording permission. Allow it under *System Settings → Privacy & Security → Screen & System Audio Recording*, then press the hotkey again. If the shortcut just shows a blank screen, quit QuickMarkup from its menu-bar icon and start it again.

**Start at login:** *System Settings → General → Login Items → +* and add `~/Applications/QuickMarkup.app`.

## Use ⌘⇧3 or ⌘⇧4 as the hotkey

The default is **⌘⇧2** because ⌘⇧3, ⌘⇧4 and ⌘⇧5 belong to macOS. To take one over:

1. Turn off the system shortcut: *System Settings → Keyboard → Keyboard Shortcuts → Screenshots*, untick the one you want (for example "Save picture of screen as a file", which is ⌘⇧3).
2. Tell QuickMarkup which number key to use, then restart it:

```bash
defaults write com.local.quickmarkup hotkeyKey -int 20   # 19 = key 2 (default), 20 = key 3, 21 = key 4, 23 = key 5, 22 = key 6
pkill -x QuickMarkup; open ~/Applications/QuickMarkup.app
```

The modifiers are always ⌘⇧. To use another key, change the key code in `QuickMarkup.swift` (search for `hotkeyKey`) and rebuild.

## Limits

- No blur or numbered steps. It does quick markup, not full image editing.
- Captures the display the mouse is on when you press the hotkey.
- The app is ad-hoc signed, not notarized. That's why you build it yourself, which takes a few seconds.
- Not an App Store app. It needs Screen Recording permission (and Accessibility for ⌘X in Finder), and your screen content never leaves your Mac.

## Troubleshooting

- **The permission toggle is on, but macOS keeps asking:** reset the entry and allow it again:
  ```bash
  tccutil reset ScreenCapture com.local.quickmarkup
  ```
- **Hotkey does nothing:** another app or a system shortcut owns that key combination. Use a different `hotkeyKey`, or disable the other shortcut.
- **Uninstall:** quit from the menu-bar icon, delete `~/Applications/QuickMarkup.app`, and remove it from Login Items if you added it.

## Development

Everything is in [`QuickMarkup.swift`](QuickMarkup.swift). The screenshots above are rendered by the app itself onto a fake desktop (no real screen content, no permissions needed):

```bash
swiftc -O -swift-version 5 QuickMarkup.swift -o /tmp/qm && /tmp/qm --render-demo docs
```

## License

MIT, see [LICENSE](LICENSE).

<sub>Keywords: macOS screenshot annotate before copy, screenshot to clipboard with markup, Cmd+Shift+4 with annotation, Cmd+Shift+3 markup, draw on screenshot before saving, copy annotated screenshot to clipboard Mac, screenshot arrow rectangle circle pen tool, Swift menu bar app.</sub>
