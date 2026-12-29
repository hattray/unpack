#!/bin/bash
# Builds Unpack.app and installs it in /Applications.
set -euo pipefail
cd "$(dirname "$0")"
app=build/Unpack.app
rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/Unpack.iconset
swiftc -O -swift-version 5 main.swift -o "$app/Contents/MacOS/Unpack"
swift icon.swift build/Unpack.iconset
iconutil -c icns build/Unpack.iconset -o "$app/Contents/Resources/Unpack.icns"
cp Info.plist "$app/Contents/"
codesign --force --sign - "$app"
rm -rf /Applications/Unpack.app
ditto "$app" /Applications/Unpack.app
rm -rf build
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Unpack.app
/System/Library/CoreServices/pbs -update
echo "Installed /Applications/Unpack.app"
