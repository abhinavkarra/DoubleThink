# DoubleThink

A lightweight macOS utility that opens menu bar items automatically when you hover over them.

---

## Features

- **Hover to Open**: Move your cursor over any Apple or third-party menu bar item to open it without clicking.
- **Smooth Menu Browsing**: Slide naturally across adjacent menu items once a menu is open.
- **Menu Bar Controls**: Click or hover the brain icon in the menu bar to pause/resume hover detection or quit DoubleThink cleanly.
- **Multi-Monitor & Full-Screen Aware**: Adapts to notched displays, multiple monitors, and full-screen apps.
- **Launch at Login**: Automatically starts when you sign in to your Mac (manageable in macOS Login Items).

---

## Download & Install

1. Download **`DoubleThink.dmg`** from the [Releases](https://github.com/abhinavkarra/DoubleThink/releases) page (or directly from the repository).
2. Open `DoubleThink.dmg` and drag **DoubleThink** into **Applications**.
3. Launch **DoubleThink** from `/Applications`.
4. When prompted, grant permission under **System Settings > Privacy & Security > Accessibility** so DoubleThink can respond to cursor movement in the menu bar.

> **Updating from a previous build:** Quit DoubleThink from its menu bar icon, replace the app in `/Applications`, remove the previous DoubleThink entry under **System Settings > Privacy & Security > Accessibility**, and relaunch.

---

## Usage

- **Open menus**: Rest your cursor briefly over any menu bar item.
- **Pause / Resume**: Open the **DoubleThink** brain icon in the menu bar and toggle **Hover Enabled**.
- **Quit**: Select **Quit DoubleThink** (`⌘Q`) from the brain menu bar icon.

---

## Building from Source

Requires **macOS 13.0+** and **Xcode**.

```bash
git clone https://github.com/abhinavkarra/DoubleThink.git
cd DoubleThink

xcodebuild build \
  -project HoverMenu.xcodeproj \
  -scheme HoverMenu \
  -configuration Release \
  -destination "platform=macOS,arch=arm64"
```

Or open `HoverMenu.xcodeproj` in Xcode and run (`⌘R`).

---

## Contributing

Issues, bug reports, and pull requests are welcome! Feel free to open an issue on GitHub to suggest improvements.
