#!/bin/zsh
# Builds the app, signs it, and puts it on the update server. Installed copies check that
# server and update themselves to the highest build number there (Updater.swift).
#
#   ./publish.sh        raise CFBundleVersion in Info.plist first
#
# Needs the signing certificate in the keychain and ssh access to the server.
set -euo pipefail

here=${0:A:h}
export SIGN_IDENTITY=${SIGN_IDENTITY:-Apple Development: Melvin Tu (HBK6TREM5X)}
host=pi@192.168.200.32
folder=/data/tftp
# What installed copies accept. Keep in step with `requirement` in Updater.swift.
requirement='anchor apple generic and identifier "local.codex.keepawakelock" and certificate leaf[subject.OU] = "92A47M48SN"'

version=$(plutil -extract CFBundleShortVersionString raw "$here/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$here/Info.plist")
name=KeepAwakeLock-$version-$build.zip

if ssh "$host" "ls $folder" | grep -qE -- "^KeepAwakeLock-[0-9.]+-$build\.zip$"; then
    echo "Build $build is already published; raise CFBundleVersion in Info.plist." >&2
    exit 1
fi

"$here/build-app.sh"
codesign --verify --deep --strict -R="$requirement" "$here/dist/KeepAwakeLock.app"

# Upload under a hidden name, then rename, so no copy ever downloads half a file.
scp -q "$here/dist/KeepAwakeLock-macOS-arm64.zip" "$host:$folder/.$name.part"
ssh "$host" "mv -n $folder/.$name.part $folder/$name"
echo "Published http://${host#*@}:8080/$name"
