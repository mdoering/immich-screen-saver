#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

SRC="build/Build/Products/Release/ImmichScreenSaver.saver"
DEST="$HOME/Library/Screen Savers"

if [ ! -d "$SRC" ]; then
    echo "error: $SRC not found; run 'make saver' first" >&2
    exit 1
fi

mkdir -p "$DEST"
rm -rf "$DEST/ImmichScreenSaver.saver"
cp -R "$SRC" "$DEST/"

# Make the screen saver host reload the bundle.
killall legacyScreenSaver 2>/dev/null || true
echo "Installed to $DEST/ImmichScreenSaver.saver"
