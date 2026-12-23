#!/bin/sh
# Makes the Mac downloads in dist/: StorageTree.dmg for people, StorageTree-mac.zip for install.sh and in-app updates.
#   VERSION=1.1 ./package.sh
set -e
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ARCHS="arm64 x86_64" DEST="$tmp" ./build.sh
mkdir -p dist
rm -f dist/StorageTree.dmg dist/StorageTree-mac.zip
ditto -c -k --keepParent "$tmp/StorageTree.app" dist/StorageTree-mac.zip
ln -s /Applications "$tmp/Applications"  # so the app can be dragged onto it
# macOS sometimes reports the new disk image as busy; a second try works.
for try in 1 2 3; do
    hdiutil create -quiet -ov -volname StorageTree -srcfolder "$tmp" -format UDZO dist/StorageTree.dmg && break
    [ $try -lt 3 ] && sleep 3
done
ls -l dist/StorageTree.dmg dist/StorageTree-mac.zip  # fails if either is missing
