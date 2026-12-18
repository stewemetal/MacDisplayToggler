#!/bin/sh
# Builds build/dispctl and build/DisplayToggler.app (ad hoc signed, for this Mac).
set -eu
cd "$(dirname "$0")"
mkdir -p .build build
# For a clone inside a Dropbox folder: keep build output out of the sync.
xattr -w 'com.apple.fileprovider.ignore#P' 1 .build 2>/dev/null || true
xattr -w 'com.apple.fileprovider.ignore#P' 1 build 2>/dev/null || true

swift build -c release --product dispctl
swift build -c release --product DisplayToggler
bin=$(swift build -c release --show-bin-path)
cp "$bin/dispctl" build/dispctl
version=$("$bin/dispctl" --version)
version=${version#dispctl }

app=build/DisplayToggler.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin/DisplayToggler" "$app/Contents/MacOS/DisplayToggler"
cp Support/DisplayToggler-Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $(pwd)/build/dispctl and $(pwd)/$app ($version)"
