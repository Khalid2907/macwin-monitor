#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "=== [1/3] Ensuring pinned libdatachannel v0.25.0 static library ==="
"${ROOT_DIR}/scripts/build_libdatachannel_macos.sh"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    else
        export DEVELOPER_DIR="$(xcode-select -p)"
    fi
fi

echo "=== [2/3] Running macOS Swift 6 Core, Security, Encoder & WebRTC Loopback Tests ==="
cd "${ROOT_DIR}/apps/macos-sender"
swift test

echo "=== [3/3] Running Windows Receiver Portable C++20 Queue & Security Vector Tests ==="
cmake -B "${ROOT_DIR}/build/receiver-tests" -G Ninja "${ROOT_DIR}/apps/windows-receiver"
cmake --build "${ROOT_DIR}/build/receiver-tests"
ctest --test-dir "${ROOT_DIR}/build/receiver-tests" --output-on-failure -V

echo "=== ALL AUTOMATED SUITES PASSED ==="
