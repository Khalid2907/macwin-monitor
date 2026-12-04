# Architectural Decision Records (DECISIONS.md)

This document records the principal architectural decisions, evaluated alternatives, trade-offs, and licensing implications for `WirelessDisplay`.

---

## ADR-001: Native WebRTC Library Selection — `libdatachannel` (`v0.25.0`) vs `libwebrtc`

### Context
Section 9 requires WebRTC over UDP with RTP/RTCP, DTLS-SRTP encryption, local LAN ICE candidates (no mandatory public STUN/TURN), pinned native version, custom hardware encoder/decoder integration, and **no redundant encode/decode or unnecessary CPU frame conversion** inside the WebRTC stack. Simultaneously, Section 8 and Section 16 target low-end Windows consumer PCs with `< 200 MB` RAM footprint and `< 10%` CPU usage.

### Options Evaluated
1. **Google `libwebrtc` (M158 / `stasel/WebRTC` on macOS + source build on Windows):**
   - *Pros:* Full GCC bandwidth estimator, built-in jitter buffer.
   - *Cons:* Requires ~15 GB Chromium `depot_tools` toolchain to build C++20 MSVC bindings on Windows; binary footprint exceeds 60–100 MB; internal video pipeline expects `I420Buffer` unless complex internal `webrtc::VideoEncoderFactory` / `VideoDecoderFactory` adapters are maintained across unstable internal C++ headers; aggressive conference-oriented resolution scaling frequently blurs desktop text.
2. **`paullouisageneau/libdatachannel` (Pinned `v0.25.0`, commit `af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc`, MPL-2.0):**
   - *Pros:* Lightweight RFC-compliant WebRTC stack (`libjuice` ICE, `libsrtp2` DTLS-SRTP, `usrsctp` DataChannels, RTP/RTCP packetizers & depacketizers); exposes both a clean C API (`rtc.h` for Swift interop) and C++17/20 API (`rtc.hpp` for Windows MSVC); **contains zero internal video codecs**, accepting hardware-encoded H.264 Annex-B NALUs directly into `H264RtpPacketizer` and emitting depacketized Annex-B NALUs directly from `H264RtpDepacketizer`; includes `RtcpSrReporter`, `RtcpReceivingSession`, `RtcpNackResponder` (selective retransmission), and `PliHandler`/`RembHandler`; compiles cleanly in seconds with CMake on both macOS and Windows with `< 15 MB` runtime memory overhead.

### Decision
Adopt **`libdatachannel` pinned to `v0.25.0`** (`af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc`).
- Pair `libdatachannel`'s built-in `H264RtpPacketizer`, `RtcpNackResponder`, and `RtcpReceivingSession` with our explicit `AdaptiveQualityController` (fed by RTCP packet loss/jitter + DataChannel receiver decode/render telemetry).
- **License Note:** `libdatachannel` is licensed under **MPL-2.0** (file-level weak copyleft), permitting static or dynamic linking in proprietary or open-source distributions provided any modifications to `libdatachannel`'s own source files remain available under MPL-2.0 and license notices are preserved.

---

## ADR-002: macOS Virtual Display Strategy — Multi-Provider Abstraction

### Context
Creating a genuine extended desktop on macOS requires WindowServer to recognize a secondary display in **System Settings → Displays**. Inspection of `MacOSX27.2.sdk` confirmed:
- `ScreenCaptureKit` captures displays/windows; it cannot create virtual displays.
- `Virtualization.framework` creates virtual displays exclusively inside guest VMs.
- `DriverKit` offers no public virtual display kext replacement for general third-party apps without restricted Apple entitlements.
- `CGVirtualDisplay*` classes exist in `CoreGraphics.tbd` and the Objective-C runtime on macOS 27.2.1, but remain undocumented private APIs with no public SDK headers.

### Decision
Implement `VirtualDisplayProvider` with three concrete providers:
1. **`BetterDisplayProvider` (Default, Public-API Compliant):** Automates a user-installed BetterDisplay instance via `betterdisplaycli` (`create -devicetype=virtualscreen`, `set -connected=on`, `get -displayModeList -json`, `set -displaymodenumber=...`) or adopts an existing BetterDisplay virtual screen discovered via CoreGraphics. Zero redistribution of third-party proprietary code; documents that BetterDisplay Pro is a paid third-party dependency after its trial period.
2. **`ExperimentalCGVirtualDisplayProvider` (Compile-Gated & Runtime Disabled by Default):** Strictly isolated inside `#if ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY`. Public-API builds omit all private class lookups. Developers opting in via `-Xswiftc -DENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` and an explicit UI warning toggle can test standalone hardware-free virtual displays while understanding private-API risks.
3. **`ExistingDisplayProvider` (Hardware Fallback):** Uses public `CoreGraphics` display APIs (`CGGetOnlineDisplayList`, `CGConfigureDisplayWithDisplayMode`, `CGConfigureDisplayOrigin`) to capture any connected secondary display or inexpensive HDMI/USB-C dummy EDID plug.

---

## ADR-003: Separating Stream Resolution from Virtual Desktop Resolution

### Context
If network congestion forces quality adaptation from `1920×1080` down to `1280×720`, mutating the macOS virtual display's native mode causes WindowServer to resize and rearrange every open window across displays, disrupting user workflow.

### Decision
Decouple **Virtual Desktop Mode** (`VirtualDisplayProvider`) from **Encoded Stream Resolution** (`SCStreamConfiguration.width` / `height` + `VTCompressionSession`):
1. When the user prioritizes text readability, `AdaptiveQualityController` reduces bitrate first, then frame rate (`60 → 30 FPS`), preserving full `1920×1080` pixel sharpness.
2. Only under severe network/decoder degradation (`LowPerformance` or `Recovery` profiles) does `ScreenCaptureEngine` call `SCStream.updateConfiguration` to downscale on the Apple M5 GPU (`1280×720`) and reinitialize `VTCompressionSession` (< 20 ms), leaving the macOS virtual desktop at `1920×1080` so windows never move.

---

## ADR-004: Default Video Codec — H.264/AVC (Constrained Baseline / Main / High)

### Context
Target Windows receivers include older/low-end consumer hardware with legacy integrated GPUs (e.g., Intel HD Graphics 4000/500, older AMD/NVIDIA GPUs) where HEVC or AV1 hardware decode may be absent or require paid Microsoft Store codec extensions.

### Decision
- Standardize on **H.264/AVC** (`kCMVideoCodecType_H264` / `CLSID_CMSH264DecoderMFT`) as the mandatory baseline codec.
- Disable B-frames (`kVTCompressionPropertyKey_AllowFrameReordering = false`, `MaxFrameDelayCount = 0`) and enable `CODECAPI_AVLowLatencyMode` (`VT_UI4 = 1`) on Media Foundation so neither encoder nor decoder buffers future reference frames.
- Negotiate the highest mutually supported H.264 profile (`High` → `Main` → `ConstrainedBaseline`) and level (`3.1` / `4.0` / `4.2` / `5.1`) using the receiver's `HardwareCapabilityDetector` report prior to starting `VTCompressionSession`.

---

## ADR-005: Discovery & Authenticated Pairing Cryptography

### Context
The system must operate offline on private LANs without cloud servers, accounts, or Apple Bonjour installers on Windows, while preventing unauthorized screen snooping or signaling MITM attacks. Short user PINs alone have insufficient entropy (~20 bits) to serve as standalone encryption keys.

### Decision
1. **Zero-Dependency Discovery:** Use `Network.framework` (`NWBrowser` / `NWListener`) on macOS and native Win32 DNS-SD (`<windns.h>` `DnsServiceRegister` / `DnsServiceBrowse`, available natively in Windows 10/11) over `_wirelessdisplay._tcp.local.`, supplemented by direct IPv4/IPv6 endpoint entry.
2. **Layered Cryptographic Pairing:**
   - Transport encryption key derives from an ephemeral **X25519 ECDH** key exchange (`256-bit` security) via `HKDF-SHA256`, encrypting all control messages with `ChaCha20-Poly1305` / `AES-256-GCM`.
   - Persistent device identity uses **Ed25519** signing keypairs stored in macOS Keychain and Windows DPAPI / Credential Manager.
   - Initial pairing binds both Ed25519 public keys, both X25519 ephemeral keys, and a CSPRNG 6-digit one-time PIN (rate-limited: max 3 attempts, 60s lockout, 120s expiry, explicit receiver approval) via mutual transcript confirmation (`HMAC-SHA256` + `Ed25519` signature).
   - Authenticated SDP messages cryptographically bind the `sha-256` DTLS certificate fingerprints used by `libdatachannel`, preventing UDP media-plane MITM.

---

## ADR-006: Windows Rendering Pipeline — Direct3D 11 VideoProcessor + Waitable Flip SwapChain

### Context
Copying decoded `1920×1080@60` NV12 frames from GPU to CPU and back wastes ~180 MB/s of PCIe/memory bandwidth and adds 4–10 ms of latency and CPU load on older Windows PCs.

### Decision
- Share a single `ID3D11Device` (`D3D11_CREATE_DEVICE_VIDEO_SUPPORT`) with Media Foundation via `IMFDXGIDeviceManager`.
- Use `ID3D11VideoProcessor` (with compiled HLSL NV12→RGB shader fallback for drivers lacking video processor support) to convert decoded `ID3D11Texture2D` NV12 surfaces directly into a 2-buffer `DXGI_SWAP_EFFECT_FLIP_DISCARD` swap chain with `DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT` (`SetMaximumFrameLatency(1)`).
- On `RECONNECTING`, keep presenting the last valid decoded frame texture with a lightweight status indicator rather than clearing to black.
