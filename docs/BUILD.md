# Build, Signing & Deployment Guide (`BUILD.md`)

## 1. Pinned Third-Party Dependencies & Licenses

| Component | Pinned Version / Commit | Platform | License | Role |
| :--- | :--- | :--- | :--- | :--- |
| `paullouisageneau/libdatachannel` | `v0.25.0` (`af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc`) | macOS & Windows | **MPL-2.0** | Native WebRTC (ICE, DTLS-SRTP, RTP/RTCP H.264 packetizer/depacketizer, NACK/PLI, SCTP DataChannel) |
| `OpenSSL` | `3.x` (Homebrew `openssl@3` on macOS; vcpkg `openssl:x64-windows-static` on Windows) | macOS & Windows | **Apache-2.0** | DTLS-SRTP TLS handshake & Windows X25519/Ed25519/AES-256-GCM signaling crypto |
| `nlohmann/json` | `v3.11.3` (`9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03`) | Windows | **MIT** | Control-plane JSON serialization on Windows receiver |
| BetterDisplay *(Optional runtime integration)* | User-installed (`betterdisplaycli`) | macOS | Commercial / Pro (Not redistributed) | Provider A virtual display creation without private APIs |

> **Codec Licensing Note:** Hardware H.264/AVC encoding (`VideoToolbox`) and decoding (`Microsoft Media Foundation`) delegate directly to licensed OS/hardware media engines provided by Apple macOS and Microsoft Windows 10/11. No software H.264 encoder/decoder binaries (such as GPL `x264`) are linked or distributed.

---

## 2. Building the macOS Sender Application

### Prerequisites (Verified on Host Machine)
- Apple Silicon Mac (optimized & verified on **Apple M5**).
- **Xcode 16+ / 27.2** (`Swift 6.0+`) and Command Line Tools.
- **CMake 3.24+**, **Ninja**, and **OpenSSL 3** (`brew install cmake ninja openssl@3`).

### Step-by-Step Build & Packaging
```bash
# 1. Build pinned libdatachannel v0.25.0 static archives (.deps/macos-install)
./scripts/build_libdatachannel_macos.sh

# 2. Run Swift 6 unit, security, hardware encoder & WebRTC loopback tests
cd apps/macos-sender
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
cd ../..

# 3. Package signed Release application bundle (build/macos/Wireless Extended Display.app)
./scripts/package_macos_app.sh
```

### Developer ID Signing & Notarization (External Distribution)
- **Notarization vs. Mac App Store:** Direct distribution outside the Mac App Store uses **Developer ID Application** signing with Hardened Runtime (`--options runtime`) plus `xcrun notarytool submit`. Public-API builds (`ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` unset, which is the default) contain zero private API calls and pass Apple notarization checks.
- To sign with a Developer ID identity:
  ```bash
  CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/package_macos_app.sh
  ditto -c -k --keepParent "build/macos/Wireless Extended Display.app" build/macos/WirelessExtendedDisplay.zip
  xcrun notarytool submit build/macos/WirelessExtendedDisplay.zip --keychain-profile "AC_NOTARY_PROFILE" --wait
  xcrun stapler staple "build/macos/Wireless Extended Display.app"
  ```
- *(Optional Experimental Developer Build Only)* To compile Provider B (`ExperimentalCGVirtualDisplayProvider`), pass `-Xswiftc -DENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` to `swift build`. Do **not** enable this flag for App Store or compliance-restricted builds.

---

## 3. Building the Windows Receiver Application (`C++20 / Win32 / MSVC`)

> **Verification Transparency Note:** Because the current build host is macOS (`arm64-apple-macosx27.2.0`), the portable C++20 receiver tests (`BoundedFrameQueueTests` and `CryptoTestVectorsCheck`) were compiled and executed natively via Clang++/CTest on macOS, whereas the Win32/Direct3D 11/Media Foundation executable (`WirelessDisplayReceiver.exe`) must be compiled and verified on a 64-bit Windows 10/11 machine using the exact commands below.

### Prerequisites on Windows 10 / 11 (x64)
1. **Visual Studio 2022** (v17.8+) with the **Desktop development with C++** workload (MSVC C++20 compiler & Windows 10/11 SDK `10.0.22621.0` or newer).
2. **CMake 3.24+** and **Git** (bundled with Visual Studio or installed standalone).
3. **vcpkg** for static OpenSSL 3 (`x64-windows-static` or `x64-windows`):
   ```powershell
   git clone https://github.com/microsoft/vcpkg.git C:\vcpkg
   C:\vcpkg\bootstrap-vcpkg.bat
   C:\vcpkg\vcpkg.exe install openssl:x64-windows
   ```

### Configure, Compile & Test (`PowerShell`)
```powershell
cd apps\windows-receiver

cmake -B ..\..\build\windows-x64 `
  -G "Visual Studio 17 2022" -A x64 `
  -DCMAKE_TOOLCHAIN_FILE="C:/vcpkg/scripts/buildsystems/vcpkg.cmake" `
  -DWD_BUILD_TESTS=ON

cmake --build ..\..\build\windows-x64 --config Release --parallel

# Run CTest verification suite
ctest --test-dir ..\..\build\windows-x64 -C Release --output-on-failure -V
```

The resulting standalone native Win32 binary is emitted at:
`build\windows-x64\Release\WirelessDisplayReceiver.exe`

### Private-Network Windows Firewall Rule Setup
Ensure your Windows Wi-Fi/Ethernet profile is set to **Private** (required by Windows for native mDNS discovery). To add narrowly scoped inbound rules restricted to `LocalSubnet` and `Private` networks:
```powershell
powershell -ExecutionPolicy Bypass -File scripts\setup_windows_firewall.ps1 `
  -ReceiverExePath "$PWD\build\windows-x64\Release\WirelessDisplayReceiver.exe"
```
