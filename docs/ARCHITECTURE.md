# System Architecture — WirelessDisplay

## 1. Overview & Feasibility Findings (Phase 0 Baseline)

`WirelessDisplay` is a production-grade, local-network extended desktop system pairing a native **macOS Sender** (Swift 6 / SwiftUI + C/Objective-C interop) with a lightweight native **Windows Receiver** (C++20 / Win32 / Media Foundation / Direct3D 11).

### Verified Host Environment Baseline
Empirical inspection performed on the primary development machine established:
- **Hardware:** MacBook Air (Apple M5, 10 CPU cores, 16 GB unified memory, Apple M5 media engine).
- **Operating System & SDK:** macOS 27.2.1 (Build `26B131`, Darwin `27.2.0`), Xcode `27.2` (`MacOSX27.2.sdk`), Apple Swift `6.4.2`.
- **Hardware H.264 Encoding Verification:** Verified `VTCompressionSessionCreate` with `kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder = true` and confirmed `kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder == true`. On 1920×1080 NV12 `IOSurface`-backed pixel buffers (`RealTime = true`, `AllowFrameReordering = false`), steady-state hardware frame encoding measured **3.81 ms median** latency.
- **macOS Virtual Display API Inspection:** Verified against `MacOSX27.2.sdk` that Apple still provides **no public, documented framework header** for creating arbitrary host WindowServer virtual displays (`ScreenCaptureKit` only captures existing displays; `Virtualization.framework` only creates displays inside guest VMs; `DriverKit` has no public virtual framebuffer family). While `CGVirtualDisplay*` symbols remain exported in `CoreGraphics.tbd`, they are undocumented private APIs. Consequently, virtual display creation is isolated behind `VirtualDisplayProvider` with three explicit strategies (BetterDisplay CLI/HTTP integration by default, opt-in compile-gated experimental `CGVirtualDisplay`, and physical/dummy secondary display capture).

---

## 2. End-to-End Pipeline & Three-Plane Separation

```
┌──────────────────────────────────────────────────────────────────────────────┐
│                              CONTROL PLANE                                   │
│  Bonjour/DNS-SD (_wirelessdisplay._tcp.local.) + Manual IP Fallback          │
│  Ed25519 Identity + X25519/HKDF-SHA256 + Rate-Limited PIN Pairing            │
│  Capability Negotiation · State Machine · Heartbeats · AdaptiveQualityCtrl   │
└───────────────┬──────────────────────────────────────────────┬───────────────┘
                │                                              │
                ▼                                              ▼
┌───────────────────────────────┐              ┌───────────────────────────────┐
│     macOS SENDER (M5)         │              │    WINDOWS RECEIVER (x64)     │
│                               │              │                               │
│ [DISPLAY PLANE]               │              │ [MEDIA PLANE - RX]            │
│ VirtualDisplayProvider (A/B/C)│              │ libdatachannel WebRTC RX      │
│   ↓                           │              │ (DTLS-SRTP + H264Depacketizer │
│ macOS WindowServer Compositor │              │  + RTCP RR / NACK / PLI)      │
│                               │              │   ↓                           │
│ [MEDIA PLANE - TX]            │              │ Bounded Access-Unit Queue     │
│ ScreenCaptureKit (SCStream)   │              │   ↓                           │
│ (Secondary DisplayID Only,    │              │ Media Foundation H.264 MFT    │
│  NV12 IOSurface, Queue=3)     │              │ + IMFDXGIDeviceManager (DXVA) │
│   ↓                           │              │ (Fallback: Controlled SW MFT) │
│ VideoToolbox H.264 HW Encoder │              │   ↓                           │
│ (RealTime, 0 B-frames, AVCC→  │              │ Direct3D 11 VideoProcessor /  │
│  Annex-B Zero-Alloc Reuse)    │              │ Flip-Model DXGI SwapChain     │
│   ↓                           │              │ (Waitable Latency=1, NV12→RGB)│
│ libdatachannel WebRTC TX      │  UDP / LAN   │   ↓                           │
│ (H264RtpPacketizer + SR +     │─────────────▶│ Physical Windows Monitor      │
│  NACK Responder + DTLS-SRTP)  │◀─────────────│ (Last-Frame Hold on Reconnect)│
└───────────────────────────────┘  RTCP + DC   └───────────────────────────────┘
```

### Plane Boundaries & Ownership

1. **Display Plane (`apps/macos-sender/Sources/WirelessDisplayCore/Display/`)**
   - Owns virtual/secondary display creation, enumeration, `CGDirectDisplayID` tracking, display origin arrangement (left, right, above, below main display), resolution/refresh mode switching, reconfiguration observation (`CGDisplayRegisterReconfigurationCallback`), and window recovery (`restoreDisplayConfiguration`) upon extended disconnect timeout.
   - Completely decoupled from encoding and networking: emits `DisplayPlaneEvent` updates to `SenderSessionManager`.

2. **Media Plane (`Capture/`, `Encoding/`, `Decoding/`, `Rendering/`, `Networking/WebRTC*`)**
   - **Sender:** `ScreenCaptureEngine` → `HardwareVideoEncoder` → `WebRTCMediaTransport`.
   - **Receiver:** `WebRTCReceiver` → `BoundedFrameQueue` → `HardwareVideoDecoder` → `DisplayRenderer`.
   - Operates strictly on bounded queues (`SCStream` queue depth `3`; sender packetizer ring; receiver access-unit queue depth `4`; DXGI flip swap-chain `BufferCount = 2`, `MaximumFrameLatency = 1`).
   - Distinguishes **virtual desktop resolution** (managed by the Display Plane so macOS windows never rearrange during network dips) from **encoded stream resolution** (`SCStreamConfiguration.width/height` GPU-scaled by WindowServer prior to H.264 compression).

3. **Control Plane (`Session/`, `Security/`, `Diagnostics/`, `shared/protocol/`)**
   - Owns `_wirelessdisplay._tcp.local.` discovery, authenticated X25519 + Ed25519 + PIN pairing, persistent trust store (macOS Keychain / Windows DPAPI + Credential Manager), capability intersection (`HardwareCapabilityDetector` report vs sender profiles), SDP/ICE exchange with DTLS fingerprint pinning, explicit connection state machine, heartbeat monitoring, and `AdaptiveQualityController`.

---

## 3. Display Provider Architecture (macOS)

All display backends conform to `VirtualDisplayProvider`:

```swift
public protocol VirtualDisplayProvider: AnyObject, Sendable {
    var providerKind: DisplayProviderKind { get }
    var isAvailable: Bool { get }
    func createDisplay(descriptor: VirtualDisplayConfig) async throws -> CGDirectDisplayID
    func destroyDisplay() async throws
    func getDisplayID() -> CGDirectDisplayID?
    func getAvailableModes() -> [DisplayModeSpec]
    func updateDisplayMode(_ mode: DisplayModeSpec) async throws
    func getDisplayState() -> VirtualDisplayState
    func observeDisplayChanges(_ handler: @escaping @Sendable (DisplayChangeEvent) -> Void) -> UUID
    func removeObserver(_ id: UUID)
    func restoreDisplayConfiguration() async
}
```

| Provider | Strategy | Default Enabled | Public-API Compliant | Hardware-Free |
| :--- | :--- | :---: | :---: | :---: |
| **Provider A: `BetterDisplayProvider`** | Integrates with user-installed BetterDisplay via `betterdisplaycli` or local HTTP API (`127.0.0.1:55777`), or adopts an already-active user-created virtual screen. | Yes (Primary) | Yes | Yes (requires user-installed BetterDisplay Pro) |
| **Provider B: `ExperimentalCGVirtualDisplayProvider`** | Isolated behind `#if ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` compile flag and runtime opt-in toggle. Uses Objective-C dynamic invocation against `CGVirtualDisplay*` in `CoreGraphics`. | **No (Disabled)** | No (Undocumented API) | Yes |
| **Provider C: `ExistingDisplayProvider`** | Enumerates and configures any non-primary online `CGDirectDisplayID` (external monitor or HDMI/USB-C dummy plug) via public CoreGraphics APIs. | Yes (Fallback) | Yes | No (requires physical/dummy adapter) |

---

## 4. Zero-Copy / Minimal-Copy Media Dataflow

### macOS Sender Path
1. **WindowServer → `ScreenCaptureKit`:** `SCStream` renders only the target `CGDirectDisplayID` directly into an `IOSurface`-backed `CVPixelBuffer` formatted as `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12) on the Apple M5 GPU.
2. **Stationary-Content Suppression:** `ScreenCaptureEngine` inspects `SCStreamFrameInfo.status` and `SCStreamFrameInfo.dirtyRects`. Stationary `idle`/`blank` callbacks do not trigger redundant full-bitrate encodes; a low-rate refresh frame is emitted only when required to keep receiver decoder state warm or after cursor updates.
3. **`CVPixelBuffer` → `VideoToolbox`:** Passed directly to `VTCompressionSessionEncodeFrame` without locking base addresses on the CPU. Hardware media engine reads the `IOSurface` directly.
4. **AVCC → Annex-B Packetization:** `VTCompressionSession` emits `CMBlockBuffer` NAL units in 4-byte length-prefixed AVCC format. The encoder extracts SPS/PPS parameter sets on IDR frames and writes `0x00 0x00 0x00 0x01` start codes + NALU payloads into a single pre-allocated reusable `ContiguousArray<UInt8>` buffer on the encode queue, handing a pointer slice directly to `libdatachannel`'s `rtcSendMessage` (`H264RtpPacketizer`).

### Windows Receiver Path
1. **`libdatachannel` UDP RX → `H264RtpDepacketizer`:** Reconstructs complete Annex-B access units over DTLS-SRTP. Missing packets trigger immediate RTCP NACKs via `RtcpReceivingSession`; unrecoverable reference loss triggers RTCP PLI and sets `awaitingKeyframe = true`.
2. **Bounded Access-Unit Queue:** Capacity capped at `4` access units. If decoder backpressure fills the queue, stale non-reference / older P-frames are dropped and a fresh IDR is requested rather than allowing latency to accumulate.
3. **Media Foundation H.264 MFT + DXVA (`IMFDXGIDeviceManager`):** `CLSID_CMSH264DecoderMFT` is initialized with `MFT_MESSAGE_SET_D3D_MANAGER` sharing the renderer's `ID3D11Device` (`D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT`), and `CODECAPI_AVLowLatencyMode` (`VT_UI4 = 1`) disables decoder frame buffering. Output `IMFSample` objects wrap `IMFDXGIBuffer` → `ID3D11Texture2D` NV12 array slices directly in VRAM.
4. **Direct3D 11 Presentation:** `ID3D11VideoContext::VideoProcessorBlt` converts the GPU-resident NV12 texture slice to BT.709 RGB and scales (preserving aspect ratio) directly into a 2-buffer `DXGI_SWAP_EFFECT_FLIP_DISCARD` swap chain configured with `DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT` (`MaximumFrameLatency = 1`). Zero GPU→CPU frame copies occur on hardware-accelerated systems.

---

## 5. Connection State Machine & Fault Recovery

```
               ┌──────────────┐
               │     IDLE     │
               └──────┬───────┘
                      │ startDiscovery() / manualTarget()
                      ▼
               ┌──────────────┐
        ┌─────▶│ DISCOVERING  │
        │      └──────┬───────┘
        │             │ selectDevice()
        │             ▼
        │      ┌──────────────┐
        │      │   PAIRING    │ (Skipped if mutual Ed25519 trust already stored)
        │      └──────┬───────┘
        │             │ pairingVerified()
        │             ▼
        │      ┌──────────────┐
        │      │  CONNECTING  │ (Capability exchange + SDP/ICE + DTLS-SRTP)
        │      └──────┬───────┘
        │             │ mediaTrackOpen && firstKeyframeSent
        │             ▼
        │      ┌──────────────┐      loss > 2% or RTT spike      ┌──────────────┐
        │      │  STREAMING   │─────────────────────────────────▶│   DEGRADED   │
        │      └──────┬───────┘◀─────────────────────────────────┴──────┬───────┘
        │             │         hysteresis recovery (8s clean)          │
        │             │ heartbeat timeout / ICE failed / wake / IP chg  │
        │             ▼                                                 │
        │      ┌──────────────┐◀────────────────────────────────────────┘
        │      │ RECONNECTING │ (Virtual display preserved; Windows holds last frame
        │      └──────┬───────┘  with overlay; bounded backoff 0.25s → 5.0s)
        │             │
        │   ┌─────────┴──────────────────────────┐
        │   │ sessionRestored (< recoveryTimeout) │ userDisconnect() or timeout expired
        │   ▼                                    ▼
   (back to STREAMING)                    ┌──────────────┐
                                          │ DISCONNECTED │──▶ restoreDisplayConfiguration()
                                          └──────────────┘
```

---

## 6. Threading & Concurrency Model

### macOS Sender
- **Main Actor (`@MainActor`):** SwiftUI views, menu bar status item, user actions, and `CGDisplayRegisterReconfigurationCallback` UI state projection. Never performs synchronous network I/O or media processing.
- **Capture Queue (`com.wirelessdisplay.capture`, `.userInteractive`):** Dedicated serial `DispatchQueue` receiving `SCStreamOutput` sample buffers.
- **Encode Queue (`com.wirelessdisplay.encode`, `.userInteractive`):** Serial queue owning `VTCompressionSession`, reusable Annex-B scratch buffer, and calls into `libdatachannel` RTP packetizer.
- **Transport Worker Pool (`libdatachannel` internal I/O threads):** Asynchronous non-blocking UDP/DTLS-SRTP socket pool.
- **Session Actor (`SenderSessionManager`):** Swift concurrency actor managing signaling state machine, heartbeats, reconnection timers, and `AdaptiveQualityController`.

### Windows Receiver
- **Win32 UI Thread:** Message pump (`GetMessageW`), window resize, borderless fullscreen toggle (`F11` / `Ctrl+Alt+F` / `Esc`), pairing dialog, and device-lost window events.
- **Signaling & Discovery Thread:** Async Win32 DNS-SD callbacks + Winsock2 encrypted signaling session & heartbeat state machine.
- **WebRTC I/O Threads (`libdatachannel`):** Receives DTLS-SRTP UDP packets, depacketizes Annex-B access units, pushes into `BoundedFrameQueue`, and dispatches RTCP NACK/PLI.
- **Decode & Render Thread (`MMCSS "Pro Audio" / "Games"` priority):** Waits on DXGI waitable swap-chain handle + `BoundedFrameQueue` condition variable (zero busy-waiting), feeds access units into Media Foundation MFT, blits decoded D3D11 NV12 surface to swap-chain backbuffer, and calls `Present(1, 0)` (or `Present(0, DXGI_PRESENT_ALLOW_TEARING)` when refresh rates mismatch).
