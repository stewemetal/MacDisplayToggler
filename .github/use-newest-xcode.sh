#!/bin/sh
# Points later steps at the newest stable Xcode with the given major version
# on a GitHub runner, skipping betas and release candidates. Runner images
# link names such as Xcode_27.3.app to prereleases, so only real folders count.
set -eu
major=$1
xcode=$(
    find /Applications -maxdepth 1 -type d -name "Xcode_$major*.app" \
        ! -name '*beta*' ! -name '*Beta*' ! -name '*Release_Candidate*' |
    while read -r app; do
        printf '%s %s\n' "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" "$app"
    done | sort -t . -k 1,1n -k 2,2n -k 3,3n | tail -n 1 | cut -d ' ' -f 2-
)
if [ -z "$xcode" ]; then
    echo "::error::No stable Xcode $major on this runner"
    exit 1
fi
echo "Using $xcode"
echo "DEVELOPER_DIR=$xcode/Contents/Developer" >> "$GITHUB_ENV"
