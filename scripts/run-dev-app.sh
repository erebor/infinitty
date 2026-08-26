#!/bin/zsh
# Build, sign, and launch the development app under Infinitty's stable TCC
# identity. Running the raw SwiftPM executable gives macOS a different ad-hoc
# identity, so existing Screen Recording and Accessibility grants do not apply.
set -euo pipefail

cd "$(dirname "$0")/.."

usage() {
  cat <<'USAGE'
Usage: scripts/run-dev-app.sh [options]

  --request-permissions LIST  Prompt from the signed app for a comma-separated
                              list: screen_recording, accessibility, camera,
                              microphone, full_disk_access, or all.
  --reset-tcc LIST            Explicitly reset those grants for this bundle
                              before launch. Never done automatically.
  --no-launch                 Build, sign, and verify without launching.
  --help                      Show this help.
USAGE
}

REQUEST_PERMISSIONS=""
RESET_TCC=""
SHOULD_LAUNCH=1
while (( $# > 0 )); do
  case "$1" in
    --request-permissions)
      (( $# >= 2 )) || { echo "--request-permissions needs a list" >&2; exit 2; }
      REQUEST_PERMISSIONS="$2"
      shift 2
      ;;
    --reset-tcc)
      (( $# >= 2 )) || { echo "--reset-tcc needs a list" >&2; exit 2; }
      RESET_TCC="$2"
      shift 2
      ;;
    --no-launch)
      SHOULD_LAUNCH=0
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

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
scripts/verify-dev-app.sh "$APP"

permission_service() {
  case "$1" in
    screen|screen_capture|screen_recording) echo "ScreenCapture" ;;
    accessibility|computer_control) echo "Accessibility" ;;
    camera|video) echo "Camera" ;;
    microphone|mic|audio|audio_input) echo "Microphone" ;;
    full_disk|full_disk_access|all_files) echo "SystemPolicyAllFiles" ;;
    all) echo "All" ;;
    *) return 1 ;;
  esac
}

validate_permission_list() {
  local raw="$1"
  local item
  for item in ${(s:,:)raw}; do
    if ! permission_service "$item" >/dev/null; then
      echo "Unsupported permission name: $item" >&2
      exit 2
    fi
  done
}

if [[ -n "$RESET_TCC" ]]; then
  validate_permission_list "$RESET_TCC"
  for permission in ${(s:,:)RESET_TCC}; do
    service="$(permission_service "$permission")"
    echo "Resetting $service for com.jasonkneen.infinitty"
    /usr/bin/tccutil reset "$service" com.jasonkneen.infinitty
  done
fi

if [[ -n "$REQUEST_PERMISSIONS" ]]; then
  validate_permission_list "$REQUEST_PERMISSIONS"
fi

if (( SHOULD_LAUNCH )); then
  echo "Launching signed development app: $APP"
  if [[ -n "$REQUEST_PERMISSIONS" ]]; then
    open -n "$APP" --args --infinitty-request-permissions "$REQUEST_PERMISSIONS"
  else
    open -n "$APP"
  fi
else
  echo "Signed development app is ready: $APP"
fi
