#!/bin/zsh
# Verify the properties that make screen/camera development reproducible:
# stable TCC identity, hardened signing, usage strings, device entitlements,
# and deliberate absence of the App Sandbox entitlement.
set -euo pipefail

cd "$(dirname "$0")/.."
APP="${1:-${INFINITTY_DEV_APP_DIR:-.build/dev-app}/Infinitty.app}"
PLIST="$APP/Contents/Info.plist"

[[ -d "$APP" ]] || { echo "Development app not found: $APP" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

SIGNING="$(codesign -d --verbose=4 "$APP" 2>&1)"
echo "$SIGNING" | /usr/bin/grep -Fq "Identifier=com.jasonkneen.infinitty" || {
  echo "Unexpected signing identifier" >&2
  exit 1
}
echo "$SIGNING" | /usr/bin/grep -Eq "TeamIdentifier=.+" || {
  echo "The development app has no stable signing team" >&2
  exit 1
}
echo "$SIGNING" | /usr/bin/grep -Eq "flags=.*runtime" || {
  echo "The hardened runtime is missing" >&2
  exit 1
}

[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" == \
    "com.jasonkneen.infinitty" ]] || {
  echo "Unexpected bundle identifier" >&2
  exit 1
}
for key in NSCameraUsageDescription NSMicrophoneUsageDescription; do
  value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" 2>/dev/null || true)"
  [[ -n "$value" ]] || { echo "$key is missing" >&2; exit 1; }
done

ENTITLEMENTS="$(mktemp -t infinitty-entitlements).plist"
trap 'rm -f "$ENTITLEMENTS"' EXIT
codesign -d --entitlements :- "$APP" > "$ENTITLEMENTS" 2>/dev/null

if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' \
    "$ENTITLEMENTS" 2>/dev/null || true)" == "true" ]]; then
  echo "App Sandbox is enabled; dev screen/camera and child tooling would be constrained" >&2
  exit 1
fi
for entitlement in \
  com.apple.security.device.camera \
  com.apple.security.device.audio-input; do
  [[ "$(/usr/libexec/PlistBuddy -c "Print :$entitlement" \
      "$ENTITLEMENTS" 2>/dev/null || true)" == "true" ]] || {
    echo "Required entitlement is missing: $entitlement" >&2
    exit 1
  }
done

echo "Dev bundle verified: stable signed identity, hardened runtime, camera/mic enabled, App Sandbox disabled"
