# WirelessDisplay (`macwin-monitor`)

[![Build & Release](https://github.com/Khalid2907/macwin-monitor/actions/workflows/build-and-release.yml/badge.svg)](https://github.com/Khalid2907/macwin-monitor/actions/workflows/build-and-release.yml)
![Platforms](https://img.shields.io/badge/platform-macOS%2014%2B%20%7C%20Windows%2010%2F11-0A84FF)
![Languages](https://img.shields.io/badge/built%20with-Swift%206%20%7C%20C%2B%2B20-orange)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](./LICENSE)

**Turn any Windows 10 or Windows 11 PC into a genuine, low-latency wireless extended monitor for your Apple Silicon MacBook over your local Wi-Fi or Ethernet network.**

Unlike basic screen-mirroring scripts, **WirelessDisplay** establishes a real secondary macOS workspace recognized in **System Settings → Displays**, so you can seamlessly drag windows, code editors, and your mouse cursor between your MacBook screen and your Windows monitor—completely offline, with **no cloud servers, no user accounts, and hardware-accelerated H.264 WebRTC streaming**.

---

## Table of Contents

1. [Key Features](#-key-features)
2. [How to Download & Install (macOS & Windows)](#-how-to-download--install)
   - [Option A: Download Prebuilt Apps (Recommended)](#option-a-download-prebuilt-apps-recommended)
   - [Option B: Build from Source](#option-b-build-from-source)
3. [Step-by-Step Tutorial: Connecting Your MacBook & Windows PC](#-step-by-step-tutorial-connecting-your-macbook--windows-pc)
4. [Keyboard Shortcuts & Controls](#-keyboard-shortcuts--controls)
5. [Troubleshooting & FAQ](#-troubleshooting--faq)
6. [System Architecture & Repository Structure](#-system-architecture--repository-structure)
7. [Verified Performance Benchmarks (Apple M5)](#-verified-performance-benchmarks-apple-m5)
8. [Documentation](#-documentation)

---

## ✨ Key Features

- **Genuine Extended Desktop (Not Mirroring):** Works natively with macOS **System Settings → Displays** (Left, Right, Above, or Below your MacBook screen).
- **Hardware-First Media Pipeline:**
  - **macOS Sender (`Swift 6` + `SwiftUI`):** `ScreenCaptureKit` (`NV12` `IOSurface`, bounded queue) → Apple Silicon `VideoToolbox` Hardware H.264 Encoder (`0` B-frames, real-time) → `libdatachannel` WebRTC RTP/DTLS-SRTP.
  - **Windows Receiver (`C++20` + `Win32`):** WebRTC UDP Receiver → Microsoft Media Foundation Hardware DXVA H.264 Decoder (`IMFDXGIDeviceManager`, `CODECAPI_AVLowLatencyMode`) → Direct3D 11 `VideoProcessor` + 2-buffer Flip-Model SwapChain (`MaximumFrameLatency = 1`).
- **Runs Great on Older / Low-End Windows PCs:** Automatically detects GPU/CPU/RAM capabilities at runtime and negotiates a smooth fallback profile if hardware DXVA decoding is unavailable.
- **Sharp Text Priority & Zero Window Rearrangement:** During Wi-Fi congestion, `AdaptiveQualityController` lowers bitrate and frame rate (`60 → 30 FPS`) *before* reducing stream resolution—and **never** shrinks your virtual desktop, so your open macOS windows never get scrambled.
- **100% Private & Encrypted on Your LAN:** Automatic Bonjour/mDNS discovery (`_wirelessdisplay._tcp.local.`) + Manual IP entry, `X25519` + `AES-256-GCM` signaling, persistent `Ed25519` identities stored in **macOS Keychain** & **Windows DPAPI**, rate-limited 6-digit PIN pairing, and `DTLS-SRTP` media encryption.

---

## 📥 How to Download & Install

### Option A: Download Prebuilt Apps (Recommended)

Go to the [**Releases Page**](https://github.com/Khalid2907/macwin-monitor/releases/latest) and download the package for each computer:

| Device | File to Download | Minimum OS |
| :--- | :--- | :--- |
| **MacBook (Sender)** | **`WirelessExtendedDisplay-macOS-arm64.zip`** | macOS 14.0+ (Apple Silicon M1 / M2 / M3 / M4 / M5) |
| **Windows PC (Receiver)** | **`WirelessDisplayReceiver-Windows-x64.zip`** | Windows 10 or Windows 11 (64-bit) |

#### 1. Install on macOS (MacBook Sender)
1. Unzip **`WirelessExtendedDisplay-macOS-arm64.zip`**.
2. Drag **`Wireless Extended Display.app`** into your **`/Applications`** folder.
3. **First-Launch Gatekeeper Note:** Because community builds use ad-hoc code signing rather than a paid Apple App Store certificate, run this one-time command in **Terminal** before opening the app for the first time:
   ```bash
   xattr -cr "/Applications/Wireless Extended Display.app"
   ```
   *(Alternatively, Right-Click the app → click **Open** → click **Open Anyway** in **System Settings → Privacy & Security**).*
4. **Set Up a Virtual Display Provider (Required for Software-Only Extended Screen):**
   Because macOS has no public Apple API to create virtual monitors on its own, choose **one** of these two clean setups:
   - **Software Method (No Hardware Needed):** Install [BetterDisplay](https://github.com/waydabber/BetterDisplay), open **BetterDisplay → Settings → Application → Integration**, and click **Install CLI Tool** (`betterdisplaycli`). *Wireless Extended Display* will automatically create and manage the virtual screen for you!
   - **Plug-and-Play Hardware Method:** Plug any inexpensive USB-C or HDMI **Dummy Display Plug (EDID emulator)** into your MacBook and select **Physical / Dummy Secondary Display (Provider C)** inside the app.

#### 2. Install on Windows 10 / 11 (Monitor Receiver)
1. Right-click **`WirelessDisplayReceiver-Windows-x64.zip`** → **Extract All…** to any folder (e.g., `C:\WirelessDisplayReceiver`).
2. Make sure your Windows Wi-Fi or Ethernet connection is set to **Private Network** (*Settings → Network & internet → Wi-Fi / Ethernet → Network profile type → **Private***) so local discovery works.
3. *(Optional Recommended)* Right-click **PowerShell** → **Run as Administrator** once to add clean Private-network firewall rules:
   ```powershell
   powershell -ExecutionPolicy Bypass -File "C:\WirelessDisplayReceiver\setup_windows_firewall.ps1" `
     -ReceiverExePath "C:\WirelessDisplayReceiver\WirelessDisplayReceiver.exe"
   ```
4. Double-click **`WirelessDisplayReceiver.exe`** to launch! *(If Windows Defender SmartScreen appears on first launch, click **More info** → **Run anyway**).*

---

### Option B: Build from Source

<details>
<summary><b>Click to expand macOS & Windows build-from-source commands</b></summary>

#### Build on macOS (Apple Silicon)
```bash
git clone https://github.com/Khalid2907/macwin-monitor.git
cd macwin-monitor

# Install CMake, Ninja & OpenSSL 3 via Homebrew
brew install cmake ninja openssl@3

# Run test suites & package the signed Release .app bundle
./scripts/run_all_tests.sh
./scripts/package_macos_app.sh

open "build/macos/Wireless Extended Display.app"
```

#### Build on Windows 10/11 (Visual Studio 2022 + CMake)
Requires Visual Studio 2022 (*Desktop development with C++* workload) and OpenSSL 3 (`vcpkg install openssl:x64-windows` or system OpenSSL):
```powershell
git clone https://github.com/Khalid2907/macwin-monitor.git
cd macwin-monitor

cmake -B build\windows-x64 -G "Visual Studio 17 2022" -A x64 -DWD_BUILD_TESTS=ON apps\windows-receiver
cmake --build build\windows-x64 --config Release --parallel

.\build\windows-x64\Release\WirelessDisplayReceiver.exe
```
See [docs/BUILD.md](./docs/BUILD.md) for full signing and toolchain details.
</details>

---

## 🚀 Step-by-Step Tutorial: Connecting Your MacBook & Windows PC

### Step 1: Connect Both Computers to the Same Local Network
- Connect both your MacBook and your Windows PC to the **same Wi-Fi router (5 GHz Wi-Fi strongly recommended)** or **Ethernet LAN**.
- **No internet access is required**—traffic stays 100% local between the two machines.

### Step 2: Start the Receiver on Windows
1. Open **`WirelessDisplayReceiver.exe`** on your Windows PC.
2. You will see a dark ready screen displaying:
   > `Ready: <Your-PC-Name> (Port 49820) — Waiting for MacBook…`

### Step 3: Start the Sender on macOS & Grant Permissions
1. Open **`Wireless Extended Display.app`** on your MacBook.
2. When macOS prompts you:
   - Click **Allow** for **Local Network** access (used to discover your Windows PC).
   - Enable **Screen & System Audio Recording** in **System Settings → Privacy & Security** (used strictly to capture the secondary extended display—never your primary MacBook screen).

### Step 4: Select Your Windows PC (Auto-Discovery or Manual IP)
- **Automatic Discovery:** Your Windows PC will appear automatically in the left sidebar under **Receivers on LAN**. Click it to select it.
- **Manual IP Fallback (if your router blocks multicast/mDNS):**
  1. On Windows, open Command Prompt (`cmd`) and run `ipconfig` to find your **IPv4 Address** (e.g., `192.168.1.50`).
  2. On the MacBook app sidebar under **Manual IP Connection**, type `192.168.1.50` (port `49820`) and click **Add Receiver**.

### Step 5: Approve & Enter the One-Time 6-Digit Pairing PIN
1. Click **Connect Extended Display** on your MacBook.
2. On your **Windows PC**, a pairing approval prompt appears displaying a **6-digit PIN** (e.g., `482910`). Click **OK** on Windows to allow pairing.
3. Type that **6-digit PIN** into the sheet on your **MacBook** and click **Verify & Pair**.
4. Both devices save each other's cryptographic `Ed25519` keys in **macOS Keychain** and **Windows DPAPI**—future connections reconnect **automatically without needing a PIN**!

### Step 6: Arrange Your Displays & Go Full-Screen!
1. Your Windows monitor immediately lights up as a **second macOS desktop**!
2. Press **`F11`** on your Windows keyboard to enter **borderless full-screen mode**.
3. On your MacBook, choose **Arrangement** (`Right`, `Left`, `Above`, or `Below`) directly in the app—or click **Open macOS Display Settings…** to fine-tune placement in native **System Settings → Displays**.
4. Move your MacBook cursor off the edge of your MacBook screen straight onto your Windows monitor and drag any app window across!

---

## ⌨️ Keyboard Shortcuts & Controls

### Windows Receiver Shortcuts
| Shortcut | Action |
| :--- | :--- |
| **`F11`** | Toggle **Borderless Full-Screen** / Windowed mode |
| **`Esc`** or **`Ctrl + Alt + F`** | Exit Full-Screen mode back to Windowed mode |
| **`F9`** | Toggle live **Diagnostics Overlay** *(FPS, Mbps, DXVA HW status, Decode/Render ms, CPU/RAM — off by default)* |
| **Menu: `Security → Revoke All Trusted MacBooks…`** | Clears saved trust records and requires fresh PIN pairing |

### macOS Menu Bar Extra
An icon (`display.2`) also lives in your macOS top menu bar for quick **1-click Connect / Disconnect**, live FPS & latency readouts, and jumping straight to **macOS Display Settings**.

---

## 🛠 Troubleshooting & FAQ

- **My Windows PC doesn't show up automatically in "Receivers on LAN":**
  - Check that Windows Network Profile is set to **Private** (Windows blocks mDNS on *Public* networks).
  - Or bypass discovery immediately by entering your Windows PC's IPv4 address (`ipconfig`) under **Manual IP Connection** on the MacBook app (`port 49820`).
- **"No secondary extended display detected" on macOS:**
  - Either install [BetterDisplay](https://github.com/waydabber/BetterDisplay) and enable `betterdisplaycli` (*Settings → Application → Integration → Install CLI Tool*) with **Provider A** selected, OR plug in an HDMI/USB-C dummy display plug and select **Provider C**.
- **What happens if Wi-Fi drops briefly?**
  - The Windows monitor holds the last crisp desktop frame with a subtle *"Reconnecting to MacBook…"* banner (no jarring black screen), while your MacBook keeps the virtual display alive so your open windows stay put. Once Wi-Fi returns, streaming resumes automatically within `1–3 seconds`. If disconnected longer than 60 seconds, macOS automatically gathers your windows back onto your built-in screen.
- **Stream feels choppy on Wi-Fi:**
  - Switch both devices from `2.4 GHz` Wi-Fi to **`5 GHz` Wi-Fi** (or Ethernet on one/both devices), and keep **Automatic Network & Hardware Quality Adaptation** enabled.

---

## 🏗 System Architecture & Repository Structure

```text
macOS Virtual Display Provider (BetterDisplay CLI / Dummy EDID / Experimental)
  → macOS WindowServer Compositor
  → ScreenCaptureKit (Secondary Display Only, NV12 IOSurface)
  → Apple Silicon VideoToolbox Hardware H.264 Encoder (0 B-frames, RealTime)
  → libdatachannel WebRTC RTP + DTLS-SRTP (UDP over Local LAN)
  → Microsoft Media Foundation H.264 MFT + IMFDXGIDeviceManager (DXVA GPU Decode)
  → Direct3D 11 VideoProcessor + Waitable Flip-Model SwapChain
  → Physical Windows Monitor
```

```text
macwin-monitor/
├── .github/workflows/
│   └── build-and-release.yml      # Automated macOS (.app) & Windows (.exe) CI + Release publisher
├── apps/
│   ├── macos-sender/              # Native Swift 6 + SwiftUI macOS Sender
│   │   ├── App/                   # App entry point & scenes
│   │   ├── CWebRTCBridge/         # C interop bridge for libdatachannel v0.25.0
│   │   ├── Capture/               # ScreenCaptureKit secondary-display engine
│   │   ├── Diagnostics/           # Allocation-free p50/p95 latency, CPU & RAM metrics
│   │   ├── Display/               # VirtualDisplayProvider + Providers A, B & C
│   │   ├── Encoding/              # VideoToolbox H.264 HW encoder & Annex-B packetizer
│   │   ├── Networking/            # Bonjour mDNS, AES-256-GCM signaling & WebRTC transport
│   │   ├── Security/              # X25519/Ed25519 pairing, rate limiter & Keychain store
│   │   ├── Session/               # State machine, AdaptiveQualityController & recovery
│   │   ├── Tests/                 # Swift Testing unit, security & 300-frame M5 benchmarks
│   │   └── UI/                    # Native SwiftUI window & MenuBarExtra views
│   └── windows-receiver/          # Native C++20 + Win32 + MF DXVA + Direct3D 11 Receiver
│       ├── Application/           # Per-Monitor DPI v2 WinMain entry point
│       ├── Decoding/              # Media Foundation H.264 DXVA MFT + SW fallback
│       ├── Diagnostics/           # Runtime GPU/DXVA capability detector & perf counters
│       ├── Networking/            # Native Win32 windns.h mDNS & libdatachannel receiver
│       ├── Rendering/             # Direct3D 11 VideoProcessor, flip swapchain & overlay
│       ├── Security/              # OpenSSL 3 X25519/Ed25519 handshake & Windows DPAPI store
│       ├── Session/               # BoundedFrameQueue & encrypted Winsock2 session controller
│       └── UI/                    # Native Win32 window, menus & fullscreen shortcuts
├── shared/
│   ├── configuration/             # Shared adaptive quality profiles & hysteresis thresholds
│   ├── protocol/                  # Cross-platform C wire constants & JSON message schema
│   └── test-vectors/              # Deterministic AES-GCM nonce & AVCC→Annex-B byte vectors
├── tests/
│   ├── integration/               # Two-machine LAN validation checklist
│   ├── network-resilience/        # C++20 BoundedFrameQueue & 1%/3%/5% loss recovery tests
│   ├── performance/               # Apple M5 1080p60 sustained benchmark script
│   └── security/                  # C++20 cryptographic nonce & rate-limit vector checks
├── scripts/
│   ├── build_libdatachannel_macos.sh
│   ├── package_macos_app.sh
│   ├── run_all_tests.sh
│   └── setup_windows_firewall.ps1
├── docs/
│   ├── ARCHITECTURE.md
│   ├── BUILD.md
│   ├── DECISIONS.md
│   ├── KNOWN_LIMITATIONS.md
│   ├── PERFORMANCE.md
│   ├── PROTOCOL.md
│   └── SECURITY.md
├── LICENSE
└── README.md
```

---

## 📊 Verified Performance Benchmarks (Apple M5)

Measured on an **Apple M5 MacBook Air (10 cores, 16 GB unified memory)** via `./scripts/run_all_tests.sh`:

| Metric | Verified Result |
| :--- | :--- |
| **1080p NV12 Hardware H.264 Encode Latency (Clean Desktop)** | `4.27 ms` avg · **`3.86 ms` median (p50)** · `6.09 ms` p95 |
| **1080p60 High-Frequency Text Stress (`300` Frames over DTLS-SRTP WebRTC)** | **`300 / 300` frames delivered** · **`4.80 ms` p50** encode latency |
| **MacBook Process CPU Utilization** *(normalized to 10-core M5 capacity)* | **`1.33%`** *(includes sender + loopback WebRTC receiver)* |
| **Sender Resident RAM Stability** | `38.7 MB` start → `71.5 MB` mid → **`67.4 MB` end** (zero memory growth) |

See [docs/PERFORMANCE.md](./docs/PERFORMANCE.md) for full methodology and Windows target budgets.

---

## 📚 Documentation

- [**System Architecture** (`docs/ARCHITECTURE.md`)](./docs/ARCHITECTURE.md)
- [**Architectural Decision Records** (`docs/DECISIONS.md`)](./docs/DECISIONS.md)
- [**Wire Protocol & Cryptographic Handshake** (`docs/PROTOCOL.md`)](./docs/PROTOCOL.md)
- [**Build, Signing & Firewall Guide** (`docs/BUILD.md`)](./docs/BUILD.md)
- [**Security & OS Compliance** (`docs/SECURITY.md`)](./docs/SECURITY.md)
- [**Performance Report** (`docs/PERFORMANCE.md`)](./docs/PERFORMANCE.md)
- [**Known Limitations** (`docs/KNOWN_LIMITATIONS.md`)](./docs/KNOWN_LIMITATIONS.md)

---

## License

Released under the [MIT License](./LICENSE).
