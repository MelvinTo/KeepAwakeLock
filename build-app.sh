#!/bin/zsh
# Builds KeepAwakeLock.app, signs it, and writes the app and a zip to an output folder.
#
#   ./build-app.sh [output-dir]        default: ./dist
#
# The default is an ad-hoc signature, which changes with every build, so macOS asks
# for the Accessibility permission again after each rebuild. To keep the permission
# across rebuilds, sign with a fixed certificate from your keychain:
# SIGN_IDENTITY="<certificate name or SHA-1>" ./build-app.sh
set -euo pipefail

here=${0:A:h}
out=${1:-$here/dist}
identity=${SIGN_IDENTITY:--}

# Assemble in a temporary folder: files in synced folders such as Documents can pick up
# extended attributes that codesign rejects.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app=$stage/KeepAwakeLock.app
mkdir -p "$app/Contents/MacOS"

swiftc -O -parse-as-library -target arm64-apple-macos14 \
    -module-cache-path "$stage/module-cache" \
    "$here/Sources/KeepAwakeLock/main.swift" -o "$app/Contents/MacOS/KeepAwakeLock"
/bin/cp -X "$here/Info.plist" "$app/Contents/Info.plist"
xattr -cr "$app"

codesign --force --sign "$identity" --identifier local.codex.keepawakelock "$app"
codesign --verify --deep --strict "$app"

mkdir -p "$out"
rsync -a --checksum --delete "$app/" "$out/KeepAwakeLock.app/"
rm -f "$out/KeepAwakeLock-macOS-arm64.zip"
(cd "$stage" && ditto -c -k --norsrc --keepParent KeepAwakeLock.app "$out/KeepAwakeLock-macOS-arm64.zip")
echo "Built $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") ($(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")) -> $out/KeepAwakeLock.app"
