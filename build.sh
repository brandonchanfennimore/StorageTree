#!/bin/sh
# Builds "~/Applications/StorageTree.app". Needs Xcode or its command line tools.
# For releases: ARCHS="arm64 x86_64" (default: this Mac's), DEST=<folder>, VERSION=<number>.
# Without a VERSION it is 0.0, which means "built from source": such a copy does not look for updates by itself.
# Not built in this folder: iCloud tags apps inside Documents, and that breaks their signature.
set -e
cd "$(dirname "$0")"
app="${DEST:-$HOME/Applications}/StorageTree.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.storagetree</string>
<key>CFBundleName</key><string>StorageTree</string>
<key>CFBundleExecutable</key><string>StorageTree</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${VERSION:-0.0}</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
bin="$app/Contents/MacOS/StorageTree"
set --
for arch in ${ARCHS:-$(uname -m)}; do
    swiftc -module-name StorageTree -swift-version 5 -O -wmo -target "$arch-apple-macos14.0" -Xlinker -dead_strip main.swift -o "$bin-$arch"
    set -- "$@" "$bin-$arch"
done
lipo -create "$@" -output "$bin"
rm "$@"
strip -x "$bin"
# A real identity keeps Full Disk Access across rebuilds; an ad-hoc signature ("-") loses it each time.
id=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID/ {print $2; exit}')
codesign --force --options runtime --sign "${id:--}" "$app"
echo "Built $app"
