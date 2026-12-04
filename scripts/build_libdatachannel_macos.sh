#!/usr/bin/env bash
set -euo pipefail

# Builds pinned libdatachannel v0.25.0 static library + dependencies on macOS (arm64/x86_64)
# License: MPL-2.0 (https://github.com/paullouisageneau/libdatachannel)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPS_SRC_DIR="${ROOT_DIR}/.deps/src"
DEPS_INSTALL_DIR="${ROOT_DIR}/.deps/macos-install"
LIBDATACHANNEL_TAG="v0.25.0"
LIBDATACHANNEL_COMMIT="af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc"

if [[ -f "${DEPS_INSTALL_DIR}/lib/libdatachannel.a" && -f "${DEPS_INSTALL_DIR}/include/rtc/rtc.h" ]]; then
    echo "[libdatachannel] Already built at ${DEPS_INSTALL_DIR}"
    exit 0
fi

mkdir -p "${DEPS_SRC_DIR}" "${DEPS_INSTALL_DIR}"

if [[ ! -d "${DEPS_SRC_DIR}/libdatachannel" ]]; then
    echo "[libdatachannel] Cloning ${LIBDATACHANNEL_TAG}..."
    git clone --branch "${LIBDATACHANNEL_TAG}" --depth 1 --recurse-submodules --shallow-submodules \
        https://github.com/paullouisageneau/libdatachannel.git "${DEPS_SRC_DIR}/libdatachannel"
fi

cd "${DEPS_SRC_DIR}/libdatachannel"
ACTUAL_COMMIT="$(git rev-parse HEAD)"
if [[ "${ACTUAL_COMMIT}" != "${LIBDATACHANNEL_COMMIT}" ]]; then
    echo "[ERROR] Commit mismatch! Expected ${LIBDATACHANNEL_COMMIT}, got ${ACTUAL_COMMIT}" >&2
    exit 1
fi

OPENSSL_ROOT="/opt/homebrew/opt/openssl@3"
if [[ ! -d "${OPENSSL_ROOT}" ]]; then
    OPENSSL_ROOT="/usr/local/opt/openssl@3"
fi

echo "[libdatachannel] Configuring CMake static build..."
cmake -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="${DEPS_INSTALL_DIR}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DBUILD_SHARED_LIBS=OFF \
    -DNO_WEBSOCKET=ON \
    -DNO_EXAMPLES=ON \
    -DNO_TESTS=ON \
    -DOPENSSL_ROOT_DIR="${OPENSSL_ROOT}" \
    -DOPENSSL_USE_STATIC_LIBS=ON

echo "[libdatachannel] Compiling with Ninja..."
cmake --build build --config Release
cmake --install build

# Also copy static internal sub-archives if generated separately (libjuice, libsrtp2, usrsctp)
find build -name "*.a" -exec cp -f {} "${DEPS_INSTALL_DIR}/lib/" \;

echo "[libdatachannel] Installed headers and static archives to ${DEPS_INSTALL_DIR}"
ls -lh "${DEPS_INSTALL_DIR}/lib/"
