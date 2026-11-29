#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-$PWD/build}"
architecture="${SCORE_RIBBON_ARCH:-$(uname -m)}"
app="$output/Score Ribbon.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp Resources/Ribbon.icns "$app/Contents/Resources/"
swiftc -O -swift-version 5 -target "${architecture}-apple-macos14.0" Sources/*.swift -o "$app/Contents/MacOS/ScoreRibbon"
codesign --force --sign - "$app"
printf '%s\n' "$app"
