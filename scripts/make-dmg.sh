#!/bin/zsh
# Build a drag-to-Applications DMG from a signed Infinitty.app.
# Usage: scripts/make-dmg.sh <path-to-Infinitty.app> <version> [identity]
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:?path to Infinitty.app}"
VERSION="${2:?version}"
IDENTITY="${3:-}"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/dmg"
cp -R "$APP" "$STAGE/dmg/Infinitty.app"
ln -s /Applications "$STAGE/dmg/Applications"

DMG="Infinitty-$VERSION.dmg"
rm -f "$DMG"
if ! hdiutil create -volname "Infinitty $VERSION" \
  -srcfolder "$STAGE/dmg" \
  -ov -format UDZO \
  "$DMG" >/dev/null; then
  # Some agent sandboxes expose hdiutil but deny the device allocation used by
  # `create`. Build the same HFS payload without attaching a temporary device,
  # then compress it to the normal UDZO format.
  HYBRID="$STAGE/Infinitty-$VERSION-hybrid.dmg"
  hdiutil makehybrid \
    -o "$HYBRID" \
    -hfs \
    -hfs-volume-name "Infinitty $VERSION" \
    "$STAGE/dmg" >/dev/null
  hdiutil convert "$HYBRID" -format UDZO -o "$DMG" >/dev/null
fi

if [ -n "$IDENTITY" ]; then
  codesign --force --timestamp --sign "$IDENTITY" "$DMG" 2>&1 | tail -1
fi
shasum -a 256 "$DMG" > "$DMG.sha256"
echo "$DMG built"
