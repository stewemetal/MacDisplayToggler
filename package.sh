#!/bin/sh
# Builds build/DisplayToggler-<version>.pkg, which installs Display Toggler in
# /Applications and dispctl in /usr/local/bin, both signed ad hoc by build.sh.
set -eu
cd "$(dirname "$0")"
./build.sh
version=$(build/dispctl --version | awk '{print $2}')

root=build/pkgroot
rm -rf "$root"
mkdir -p "$root/Applications" "$root/usr/local/bin"
ditto build/DisplayToggler.app "$root/Applications/DisplayToggler.app"
cp build/dispctl "$root/usr/local/bin/dispctl"

# Installer would otherwise put the app over any other copy with the same
# bundle ID it finds, such as one in a build folder.
pkgbuild --analyze --root "$root" build/components.plist
plutil -replace 0.BundleIsRelocatable -bool NO build/components.plist

pkg="build/DisplayToggler-$version.pkg"
pkgbuild --root "$root" --component-plist build/components.plist \
    --identifier local.dispctl.pkg --version "$version" --install-location / "$pkg"
echo "Built $(pwd)/$pkg"
