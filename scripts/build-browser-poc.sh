#!/bin/sh
# Builds the browser-automation proof of concept as an ad-hoc signed app bundle in artifacts/.
# The bundle is needed for macOS Automation permission. It changes nothing on the Mac by itself.
set -eu
cd "$(dirname "$0")/.."
bundle=artifacts/ClearpathBrowserPOC.app
swift build -c release --package-path native --scratch-path artifacts/native-build --product clearpath-browser-poc
bin="$(swift build -c release --package-path native --scratch-path artifacts/native-build --show-bin-path)"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin/clearpath-browser-poc" "$bundle/Contents/MacOS/"
cp scripts/browser-poc/Info.plist "$bundle/Contents/Info.plist"
cp scripts/browser-poc/blocked.html "$bundle/Contents/Resources/"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
