# DoubleThink (v0.0.0)

**DoubleThink** is a lightweight, background-only macOS utility that automatically opens menu bar items when you hover over them—eliminating repetitive clicking while staying out of your Dock and menu bar.

> **Status:** Version 0 (`v0.0.0`) baseline release. Expect iterative improvements!

---

## Features

- **Hover-to-Click Menu Bar**: Monitors global cursor movement (`NSEvent.addGlobalMonitorForEvents`) and posts a synthetic CoreGraphics left click (`CGEvent`) after a **60 ms** (`0.06s`) pause over the menu bar.
- **Anti-Jitter Stability**: Micro-movements within **6 pt** do not reset the hover timer, while a **15 pt** re-trigger radius prevents repeated clicks on the same item.
- **Open-Menu Guard**: Checks `CGWindowListCopyWindowInfo` for visible, on-screen popup menus (`kCGWindowLayer == 101`) only when the hover timer fires, so macOS native hover-switching across open menus works smoothly without double-clicking.
- **Multi-Monitor & Full-Screen Aware**: Detects the display containing the cursor (`MenuBarGeometry.screenContaining`) and skips screens with `menuBarHeight == 0` (full-screen apps or hidden menu bars). Also ignores hover while mouse buttons are pressed (`NSEvent.pressedMouseButtons != 0`).
- **Background-Only Agent**: Configured with `LSUIElement = true` and `NSApplication.ActivationPolicy.accessory`—no Dock icon, no window, and no status bar icon.
- **Auto-Relaunch on Accessibility Grant**: Watches `com.apple.accessibility.api` and polls `AXIsProcessTrusted()`, then relaunches cleanly once Accessibility is granted so WindowServer/SkyLight HID event posting activates immediately.
- **Launch at Login**: Registers with `SMAppService.mainApp` on launch.

---

## Installation & Usage

### Option 1: Install from `DoubleThink.dmg`

1. Download **`DoubleThink.dmg`** from this repository.
2. Open `DoubleThink.dmg` and drag **`DoubleThink.app`** into **`Applications`**.
3. Launch **DoubleThink** from `/Applications` (it runs silently in the background).
4. When prompted, open **System Settings > Privacy & Security > Accessibility** and toggle **DoubleThink** on.
   - DoubleThink will automatically relaunch itself once permission is granted and start working immediately.
5. Hover over any macOS menu bar item for ~60 ms to open it, then slide across adjacent items normally.

> **Updating from an earlier ad-hoc build:**
> 1. Quit any running instance (`killall DoubleThink` in Terminal or quit via Activity Monitor).
> 2. Replace `DoubleThink.app` in `/Applications`.
> 3. Remove (`-`) the old **DoubleThink** entry under **System Settings > Privacy & Security > Accessibility**, then relaunch `/Applications/DoubleThink.app` and re-enable it when prompted.

### Option 2: Build & Run from Source (Xcode)

Requires **macOS 13.0+** and **Xcode** (with App Sandbox disabled for global `CGEvent` posting).

```bash
# Build Release DoubleThink.app
xcodebuild build \
  -project HoverMenu.xcodeproj \
  -scheme HoverMenu \
  -configuration Release \
  -destination "platform=macOS,arch=arm64"

# Run unit tests
xcodebuild test \
  -project HoverMenu.xcodeproj \
  -scheme HoverMenu \
  -destination "platform=macOS,arch=arm64" \
  CODE_SIGNING_ALLOWED=NO
```

Or open `HoverMenu.xcodeproj` in Xcode and press **Cmd + R**.

### Quitting / Uninstalling

- **Quit**: Run `killall DoubleThink` in Terminal or stop **DoubleThink** in Activity Monitor.
- **Disable Launch at Login**: Toggle **DoubleThink** off in **System Settings > General > Login Items & Extensions**.
- **Remove**: Delete `/Applications/DoubleThink.app` and remove its entry from **Privacy & Security > Accessibility**.

---

## Repository Structure

```text
.
├── DoubleThink.dmg                              # Prebuilt Release installer disk image
├── HoverMenu.xcodeproj/
│   ├── project.pbxproj                          # Xcode project configuration (DoubleThink target + tests)
│   └── xcshareddata/xcschemes/HoverMenu.xcscheme
├── HoverMenu/
│   ├── main.swift                               # NSApplication entry point (.accessory activation policy)
│   ├── AppDelegate.swift                        # Accessibility handling, auto-relaunch, hover timer, CGEvent click
│   ├── MenuBarGeometry.swift                    # Pure display hit-testing, coordinate conversion, jitter & popup checks
│   ├── Info.plist                               # Bundle metadata & LSUIElement = true
│   └── Assets.xcassets/                         # Brain app icon asset catalog (16x16 to 1024x1024)
├── HoverMenuTests/
│   └── MenuBarGeometryTests.swift               # XCTest suite for MenuBarGeometry
├── .gitignore
└── README.md
```

---

## Roadmap (Post-v0.0.0 Ideas)

- Optional menu bar / preferences UI to configure hover delay and toggle Launch at Login.
- Per-app or fullscreen exclusion rules.
- Apple Developer signing & notarization for seamless updates without re-granting Accessibility.
