#!/bin/sh
# Builds build/dispctl from dispctl.swift with the system Swift compiler.
set -eu
cd "$(dirname "$0")"
mkdir -p build
# For a clone inside a Dropbox folder: keep build output out of the sync.
xattr -w 'com.apple.fileprovider.ignore#P' 1 build 2>/dev/null || true
swiftc -O -swift-version 6 -parse-as-library dispctl.swift -o build/dispctl
echo "Built $(pwd)/build/dispctl"
