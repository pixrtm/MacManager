#!/bin/bash
# Builds MacManager.app into ./build and optionally installs it.
#
#   ./build.sh            build only
#   ./build.sh --install  build, then copy to /Applications
#   ./build.sh --zip      build, then create dist/MacManager-<version>-<arch>.zip
set -euo pipefail

cd "$(dirname "$0")"
VERSION="1.0.0"
ARCH="$(uname -m)"
APP="build/MacManager.app"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library \
  -sdk "$SDK" \
  -target "${ARCH}-apple-macos13.0" \
  -framework SwiftUI -framework AppKit -framework Combine \
  Sources/MacManager.swift \
  -o "$APP/Contents/MacOS/MacManager"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"

# Ad-hoc signature (no developer account needed)
codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true
echo "Built: $APP"

for arg in "$@"; do
  case "$arg" in
    --install)
      pkill -x MacManager 2>/dev/null || true
      rm -rf /Applications/MacManager.app
      ditto "$APP" /Applications/MacManager.app
      echo "Installed: /Applications/MacManager.app"
      ;;
    --zip)
      mkdir -p dist
      ZIP="dist/MacManager-${VERSION}-macos-${ARCH}.zip"
      rm -f "$ZIP"
      ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
      echo "Archive: $ZIP"
      ;;
  esac
done
