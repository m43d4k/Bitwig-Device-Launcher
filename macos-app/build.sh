#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"

app='build/Device Launcher.app'
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/usr/bin/xcrun swiftc -O -warnings-as-errors -target arm64-apple-macos14.0 -module-cache-path build/ModuleCache \
    Sources/*.swift -o "$app/Contents/MacOS/DeviceLauncher"
/bin/cp Info.plist "$app/Contents/Info.plist"
/bin/cp Resources/bitwig-shortcuts.png "$app/Contents/Resources/"
/usr/bin/codesign --force --sign - "$app"
printf '%s\n' "$PWD/$app"
