# Cross-Device LAN Integration Test Matrix

This document defines the cross-machine hardware validation matrix required on a physical Apple Silicon MacBook + Windows 10/11 PC pair (complementing the automated macOS & C++20 suites run via `scripts/run_all_tests.sh`).

## Automated Suites (Verified on Host MacBook Air M5)
- **Cryptographic Handshake & Brute-Force Lockout:** `WirelessDisplayCoreTests.securityPairingAndRateLimiting` + `SecurityVectorTests` (C++20).
- **Deterministic Wire Framing & AVCC→Annex-B Vectors:** `WirelessDisplayCoreTests.sharedTestVectorsVerification`.
- **Connection State Machine & Exponential Backoff:** `WirelessDisplayCoreTests.stateMachineAndBackoff`.
- **Adaptive Quality Hysteresis & 1080p Text Priority:** `WirelessDisplayCoreTests.adaptiveQualityHysteresisAndTextPriority` + `PerformanceAndResilienceTests.simulatedPacketLossProfiles` (1%, 3%, 5% loss).
- **Bounded Access-Unit Queue Overflow & IDR Recovery:** `ReceiverBoundedQueueTests` (C++20).
- **Apple M5 Hardware H.264 Encode + `libdatachannel` DTLS-SRTP WebRTC Streaming (60 & 300 frames):** `WirelessDisplayCoreTests.endToEndHardwareEncodeOverWebRTCLoopback` + `PerformanceAndResilienceTests.sustained1080p60BenchmarkAndMemoryCheck`.

## Two-Machine Physical Verification Checklist (MacBook M5 ↔ Windows 10/11 Receiver)
1. **Extended Workspace & Window Movement:** Connect via BetterDisplay (`Provider A`) or HDMI/USB-C EDID plug (`Provider C`); verify secondary monitor appears in **System Settings → Displays** in Extended mode (not Mirroring); drag Xcode/VS Code windows and cursor across left/right/above/below boundaries.
2. **Text Readability & Scrolling:** Inspect 12pt monospace editor text at `1920×1080@60`; scroll rapidly and drag windows; verify BT.709 chroma clarity and absence of B-frame judder.
3. **Low-End / No-DXVA Fallback:** Launch Windows receiver on integrated GPU and with `preferHardwareDXVA = false`; verify automatic ceiling negotiation to `Balanced (1920×1080@30)` or `Recovery (1280×720@30)`.
4. **Fault Injection:**
   - Toggle Wi-Fi off for 4 seconds → verify Windows holds last valid frame with reconnection banner and resumes streaming within 1–3 seconds upon Wi-Fi restoration without rearranging macOS windows.
   - Terminate `WirelessDisplayReceiver.exe` → verify macOS enters `RECONNECTING`, preserves virtual display up to `windowRecoveryTimeoutSeconds` (default 60s), and restores windows cleanly if unrecovered.
   - Sleep/wake MacBook and Windows PC; induce `DXGI_ERROR_DEVICE_RESET` via GPU driver restart (`Win+Ctrl+Shift+B`).
   - Run 8-hour soak test logging RSS memory, CPU %, dropped frames, and p50/p95 glass-to-glass camera/LED latency.
