#!/bin/sh
# Installs or updates StorageTree in ~/Applications. No Xcode or administrator rights needed.
#   curl -fsSL https://raw.githubusercontent.com/brandonchanfennimore/StorageTree/main/install.sh | sh
set -eu

main() {
    url="${STORAGETREE_URL:-https://github.com/brandonchanfennimore/StorageTree/releases/latest/download/StorageTree-mac.zip}"
    # Update the copy that is already there, if it came from the .dmg.
    if [ -z "${DEST:-}" ] && [ -d /Applications/StorageTree.app ]; then DEST=/Applications; fi
    dir="${DEST:-$HOME/Applications}"
    app="$dir/StorageTree.app"

    [ "$(uname -s)" = Darwin ] || fail "This installer is for macOS. On Windows, use install.ps1."
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "StorageTree needs macOS 14 or later."
    if pgrep -qx StorageTree; then fail "StorageTree is running. Quit it, then try again."; fi

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    echo "Downloading StorageTree..."
    curl -fL --progress-bar "$url" -o "$tmp/app.zip"
    ditto -x -k "$tmp/app.zip" "$tmp"
    # Check the new copy before touching the old one.
    codesign --verify --strict "$tmp/StorageTree.app" || fail "The download is damaged. Try again."

    mkdir -p "$dir"
    rm -rf "$app"
    ditto "$tmp/StorageTree.app" "$app"
    echo "Installed $app"
    [ -n "${STORAGETREE_NO_OPEN:-}" ] || open "$app"
}
fail() { echo "$1" >&2; exit 1; }

main  # on the last line, so a download that is cut short runs nothing
