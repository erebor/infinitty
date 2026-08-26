#!/bin/zsh
# Build, sign, and launch the development app under Infinitty's stable TCC
# identity. Running the raw SwiftPM executable gives macOS a different ad-hoc
# identity, so existing Screen Recording and Accessibility grants do not apply.
set -euo pipefail

cd "$(dirname "$0")/.."

IDENTITY="${INFINITTY_DEV_SIGN_IDENTITY:-Developer ID Application: Jason Kneen (SW75ZJJ5R6)}"
APP_DIR="${INFINITTY_DEV_APP_DIR:-.build/dev-app}"
APP="$APP_DIR/Infinitty.app"
BIN_DIR=".build/out/Products/Debug"

if ! security find-identity -p codesigning -v | /usr/bin/grep -Fq "$IDENTITY"; then
  echo "Code-signing identity not found: $IDENTITY" >&2
  echo "Set INFINITTY_DEV_SIGN_IDENTITY to a stable identity already granted macOS permissions." >&2
  exit 1
fi

swift build -c debug
scripts/make-app.sh "$BIN_DIR" dev "$APP_DIR"

for executable in infinitty-mcp infinitty-agent infinitty; do
  codesign --force --options runtime --timestamp=none \
    --entitlements scripts/Infinitty.entitlements \
    --sign "$IDENTITY" "$APP/Contents/MacOS/$executable"
done
codesign --force --options runtime --timestamp=none \
  --entitlements scripts/Infinitty.entitlements \
  --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "Launching signed development app: $APP"
open -n "$APP"
