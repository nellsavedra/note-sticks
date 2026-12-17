#!/bin/bash
# Builds build/NoteSticks.app (release, ad-hoc signed).
#
#   scripts/build-app.sh [options for swift build]
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release "$@"
app="build/NoteSticks.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release "$@" --show-bin-path)/NoteSticks" "$app/Contents/MacOS/NoteSticks"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - --identifier app.notesticks.NoteSticks "$app"
echo "$app"
