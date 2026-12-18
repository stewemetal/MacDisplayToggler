#!/bin/sh
# Builds build/DisplayToggler-<version>.pkg, which installs Display Toggler in
# /Applications and dispctl in /usr/local/bin. The package itself is unsigned;
# build.sh signs the app ad hoc, and the linker signs dispctl ad hoc.
set -eu
cd "$(dirname "$0")"
./build.sh
version=$(build/dispctl --version)
version=${version#dispctl }
# Three dot-separated runs of digits, such as 0.4.3.
case "$version" in
    *[!0-9.]* | .* | *. | *..* | *.*.*.*) version_ok=false ;;
    *.*.*) version_ok=true ;;
    *) version_ok=false ;;
esac
if [ "$version_ok" = false ]; then
    echo "package.sh: unexpected version '$version'" >&2
    exit 1
fi

root=build/pkgroot
rm -rf "$root"
mkdir -p "$root/Applications" "$root/usr/local/bin"
ditto build/DisplayToggler.app "$root/Applications/DisplayToggler.app"
cp build/dispctl "$root/usr/local/bin/dispctl"

# Install the app only at /Applications, which pkgbuild on macOS 27 does by
# default; older ones let Installer put it over another copy with the same
# bundle ID, such as one in a build folder. Replace a newer app too, so an
# older package does not leave a newer app beside an older dispctl.
pkgbuild --analyze --root "$root" build/components.plist
plutil -replace 0.BundleIsRelocatable -bool NO build/components.plist
plutil -replace 0.BundleIsVersionChecked -bool NO build/components.plist

pkg="build/DisplayToggler-$version.pkg"
pkgbuild --root "$root" --component-plist build/components.plist \
    --identifier local.dispctl.pkg --version "$version" --install-location / "$pkg"
echo "Built $(pwd)/$pkg"
