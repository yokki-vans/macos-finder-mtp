#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

if [[ $# != 2 ]]; then
    printf 'Usage: %s /path/to/MTP\ Finder.app /absolute/release/directory\n' "$0" >&2
    exit 2
fi
app=$1
destination=$2
codesign --verify --strict --deep "$app"
arch=$(lipo -archs "$app/Contents/MacOS/MTPFinder")
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
mkdir -p "$destination"
archive="$destination/MTP-Finder-$version-$arch.zip"

# Apple accepts ZIP files for submission. Its ticket is stapled to the app before shipping it.
if [[ -n ${MTP_FINDER_NOTARY_PROFILE:-} ]]; then
    preflight=$(mktemp -d "${TMPDIR:-/tmp}/mtpfinder-notary.XXXXXX")
    trap 'rm -rf -- "$preflight"' EXIT
    ditto -c -k --sequesterRsrc --keepParent "$app" "$preflight/MTPFinder.zip"
    xcrun notarytool submit "$preflight/MTPFinder.zip" \
        --keychain-profile "$MTP_FINDER_NOTARY_PROFILE" --wait --timeout 15m
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
fi

ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
printf '%s\n' "$archive"
