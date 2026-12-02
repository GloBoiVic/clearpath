#!/bin/sh
# Builds Clearpath.app, ad-hoc signed, in artifacts/. Without --build-only it then opens the app,
# which changes this Mac: run it only where that is approved (AGENTS.md, docs/TESTING.md).
set -eu
cd "$(dirname "$0")"
bundle=artifacts/Clearpath.app
swift build -c release --package-path native --scratch-path artifacts/native-build --product Clearpath
bin="$(swift build -c release --package-path native --scratch-path artifacts/native-build --show-bin-path)"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin/Clearpath" "$bundle/Contents/MacOS/"
cp app/AppIcon.icns app/blocked.html clearpath/partner-copy.json "$bundle/Contents/Resources/"
cp app/Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict --deep "$bundle"
case "${1:-}" in
  --build-only) ;;
  "") open "$bundle" ;;
  *) echo "Usage: ./build.sh [--build-only]" >&2; exit 2 ;;
esac
