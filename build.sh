#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="${LUMA_APP:-build/Luma.app}"
mkdir -p "$app/Contents/"{MacOS,Resources}
cp Info.plist "$app/Contents/"
cp Luma.icns "$app/Contents/Resources/"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O -whole-module-optimization Sources/*.swift -o "$app/Contents/MacOS/Luma"
codesign --force --sign - "$app"
