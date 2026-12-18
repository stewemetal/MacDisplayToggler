#!/bin/sh
# Installs the package package.sh built and checks what it put where and what
# else it changed. It installs into the system with sudo, so it runs only on
# a CI runner.
set -eu
if [ "${CI:-}" != true ]; then
    echo "check-install.sh installs into the system; it runs only in CI." >&2
    exit 1
fi
cd "$(dirname "$0")/.."
version=$(build/dispctl --version)
version=${version#dispctl }
pkg="build/DisplayToggler-$version.pkg"

modes() {
    for dir in / /Applications /usr /usr/local /usr/local/bin; do
        if [ -d "$dir" ]; then stat -f '%Sp %Su:%Sg %N' "$dir"; fi
    done
}
before=$(modes)
sudo installer -pkg "$pkg" -target /
after=$(modes)
echo "$after"

status=0
fail() { echo "::error::$1"; status=1; }
# A folder that existed before must keep its mode and owner.
echo "$before" | while read -r line; do
    printf '%s\n' "$after" | grep -qxF "$line" || echo "$line"
done > build/changed-modes.txt
if [ -s build/changed-modes.txt ]; then fail "the install changed: $(tr '\n' ';' < build/changed-modes.txt)"; fi
[ "$(/usr/local/bin/dispctl --version)" = "dispctl $version" ] || fail "/usr/local/bin/dispctl is not $version"
codesign -v /Applications/DisplayToggler.app || fail "/Applications/DisplayToggler.app fails codesign -v"
installed=$(plutil -extract CFBundleShortVersionString raw /Applications/DisplayToggler.app/Contents/Info.plist)
[ "$installed" = "$version" ] || fail "/Applications/DisplayToggler.app is $installed, not $version"
pkgutil --pkg-info local.dispctl.pkg
leftovers=$(find /Applications/DisplayToggler.app /usr/local/bin -name '._*' 2>/dev/null)
[ -z "$leftovers" ] || fail "AppleDouble files were installed: $leftovers"
xattr -lr /Applications/DisplayToggler.app /usr/local/bin/dispctl
exit $status
