# MacManager

A small, native macOS system monitor. Live CPU, memory and swap usage, with the apps that use the most of each, shown with plain progress bars. No dependencies, no background services.

## Features

- **CPU**: total usage out of 100%, per-core bars, short history graph, thermal state and load average
- **Memory**: used / total in GB (same definition as Activity Monitor), app / wired / compressed breakdown, memory pressure
- **Swap**: used / total, and a clear message when macOS has no swap file allocated
- **Per-app usage**: processes grouped by name (for example `Cursor x 21`), ranked by CPU and by memory
- **Terminal mode**: green-on-black view with ASCII bars and a scrolling log, one line group every 2 seconds
- Values are smoothed and refreshed every 2 seconds, so the display stays readable

## Requirements

- macOS 13 or later
- Xcode Command Line Tools (only to build from source)

## Install

### Download

Get the latest `MacManager-*.zip` from the [Releases](../../releases) page, unzip it and move `MacManager.app` to `/Applications`.

The app is ad-hoc signed, not notarized. If macOS refuses to open it, right-click the app and choose **Open**, or run:

```sh
xattr -cr /Applications/MacManager.app
```

### Build from source

```sh
git clone https://github.com/pixr44/MacManager.git
cd MacManager
./build.sh --install
```

Other options:

```sh
./build.sh          # build only, output in build/MacManager.app
./build.sh --zip    # build and create dist/MacManager-<version>-macos-<arch>.zip
```

## Notes

- **Temperature**: reading the CPU temperature in °C on Apple Silicon needs elevated privileges, so MacManager shows the macOS thermal state (nominal, fair, serious, critical) instead.
- **Swap at 0**: macOS creates swap files only when RAM runs short and removes them afterwards, so an empty swap is normal and means your RAM is sufficient.
- **Per-process numbers**: CPU is the share of the whole machine (0 to 100). Memory is the process footprint, as in Activity Monitor. Some system processes owned by other users cannot be read without root and are not listed.

## Project layout

```
Sources/MacManager.swift   the whole app (SwiftUI, Mach and sysctl APIs)
Resources/                 Info.plist and app icon
build.sh                   build, install and package script
```

## License

[MIT](LICENSE)
