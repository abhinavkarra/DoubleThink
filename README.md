# DoubleThink

**Open Mac menu bar items by hovering.** DoubleThink is a lightweight macOS utility for browsing the menu bar without clicking each item.

## What it does

- Opens Apple and third-party menu bar items after a brief hover.
- Lets you move between adjacent menu items naturally.
- Works with notched and external displays, and respects full-screen menu bar behavior.
- Includes a menu bar control to pause hover detection or quit.
- Can start automatically at login.

## Requirements

- macOS 13 or later
- Accessibility permission, so DoubleThink can observe pointer movement and activate menu bar items

## Install

1. Download the latest `DoubleThink.dmg` from [GitHub Releases](https://github.com/abhinavkarra/DoubleThink/releases).
2. Open the disk image and drag DoubleThink to Applications.
3. Launch DoubleThink and allow it under **System Settings → Privacy & Security → Accessibility**.
4. Hover over a menu bar item to open it. Use the brain icon to pause or quit.

## Build from source

Requires Xcode on macOS.

```sh
git clone https://github.com/abhinavkarra/DoubleThink.git
cd DoubleThink
xcodebuild build \
  -project HoverMenu.xcodeproj \
  -scheme HoverMenu \
  -configuration Release \
  -destination "platform=macOS,arch=arm64"
```

You can also open `HoverMenu.xcodeproj` in Xcode and run the `HoverMenu` scheme.

## Troubleshooting

- **Hover does nothing:** Confirm DoubleThink is enabled in Accessibility settings, then quit and relaunch it.
- **A menu does not open or switching behaves unexpectedly:** [Open an issue](https://github.com/abhinavkarra/DoubleThink/issues/new) with your macOS version, Mac/display setup, the menu bar item involved, and a short recording if possible.

## Contributing

Bug reports, ideas, and pull requests are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md) for how to help.

## License

See [LICENSE](LICENSE) for the terms that apply to this project.
