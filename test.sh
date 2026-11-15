#!/bin/sh
# Runs the unit tests. With only the Command Line Tools installed, SwiftPM does
# not find the Swift Testing macros they ship, so pass their path explicitly.
set -eu
cd "$(dirname "$0")"
mkdir -p .build
xattr -w 'com.apple.fileprovider.ignore#P' 1 .build 2>/dev/null || true
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
case "$(xcode-select -p)" in
  /Library/Developer/CommandLineTools) exec swift test -Xswiftc -plugin-path -Xswiftc "$plugins" "$@" ;;
  *) exec swift test "$@" ;;
esac
