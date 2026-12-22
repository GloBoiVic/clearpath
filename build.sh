#!/bin/sh
# Builds Clearpath.app, ad-hoc signed, in artifacts/. Without --build-only it then opens the app,
# which changes this Mac: run it only where that is approved (AGENTS.md, docs/TESTING.md).
set -eu
cd "$(dirname "$0")"
bundle=artifacts/Clearpath.app
swift build -c release --package-path native --scratch-path artifacts/native-build --product Clearpath
bin="$(swift build -c release --package-path native --scratch-path artifacts/native-build --show-bin-path)"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$bundle/Contents/Library/LaunchAgents"
cp "$bin/Clearpath" "$bundle/Contents/MacOS/"
cp app/AppIcon.icns app/blocked.html clearpath/partner-copy.json "$bundle/Contents/Resources/"
cp app/Info.plist "$bundle/Contents/Info.plist"
cp app/io.clearpath.Clearpath.keep-running.plist "$bundle/Contents/Library/LaunchAgents/"
# Each build gets its own version: the base in app/Info.plist, then a build number that grows
# with every commit (scripts/build-version.sh). ClearpathCommit names the exact commit.
plist="$bundle/Contents/Info.plist"
version="$(scripts/build-version.sh)"
build="${version%% *}"
commit="${version#* }"
base="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $base.$build" -c "Set :CFBundleVersion $build" \
  -c "Add :ClearpathCommit string $commit" "$plist"
echo "Clearpath $base.$build ($commit)"
codesign --force --sign - "$bundle"
codesign --verify --strict --deep "$bundle"
case "${1:-}" in
  --build-only) ;;
  "") open "$bundle" ;;
  *) echo "Usage: ./build.sh [--build-only]" >&2; exit 2 ;;
esac
