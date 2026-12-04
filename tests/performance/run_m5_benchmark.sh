#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}/apps/macos-sender"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter sustained1080p60BenchmarkAndMemoryCheck
