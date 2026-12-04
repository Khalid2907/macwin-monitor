#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Wireless Extended Display"
OUT_DIR="${ROOT_DIR}/build/macos"
APP_BUNDLE="${OUT_DIR}/${APP_NAME}.app"

echo "[1/3] Ensuring libdatachannel v0.25.0 static dependency is built..."
"${ROOT_DIR}/scripts/build_libdatachannel_macos.sh"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    else
        export DEVELOPER_DIR="$(xcode-select -p)"
    fi
fi

echo "[2/3] Building Release macOS Sender executable..."
cd "${ROOT_DIR}/apps/macos-sender"
swift build -c release --product WirelessDisplaySenderApp
BIN_PATH="$(swift build -c release --show-bin-path)/WirelessDisplaySenderApp"

echo "[3/3] Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/apps/macos-sender/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

# Update CFBundleExecutable to match binary name
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string '${APP_NAME}'" "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || \
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable '${APP_NAME}'" "${APP_BUNDLE}/Contents/Info.plist"

# Sign with hardened runtime (uses CODESIGN_IDENTITY if set for Developer ID, else local ad-hoc signature)
SIGN_ID="${CODESIGN_IDENTITY:--}"
codesign --force --options runtime --sign "${SIGN_ID}" "${APP_BUNDLE}"
codesign --verify --verbose=2 "${APP_BUNDLE}"

echo "Successfully packaged and verified: ${APP_BUNDLE}"
