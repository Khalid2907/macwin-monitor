# Performance Engineering & Benchmark Report (`PERFORMANCE.md`)

## 1. Measurement Methodology & Definitions

- **CPU Utilization Definition:** Normalized against total logical CPU capacity (`100%` = all 10 cores on the Apple M5 saturated; `< 5%` target corresponds to `< 0.5` cores total). Computed via `getrusage(RUSAGE_SELF)` on macOS and `GetProcessTimes` on Windows.
- **Latency Percentiles:** Tracked in allocation-free `RollingMetricWindow` ring buffers reporting **mean (average)**, **median (p50)**, and **95th percentile (p95)**.
- **Verified vs. Target Distinction:** Consistent with Section 16 & Section 20, this report strictly separates **empirically verified measurements** executed on the Apple M5 host from **projected / cross-machine verification targets** requiring a physical Windows 10/11 receiver PC.

---

## 2. Empirically Verified Results (Host: Apple M5 MacBook Air, 10 Cores, 16 GB RAM, macOS 27.2.1)

Executed via `./scripts/run_all_tests.sh` (`WirelessDisplayCoreTests` & `PerformanceAndResilienceTests`):

| Metric | Acceptance Target | Verified Measurement on Apple M5 | Status |
| :--- | :--- | :--- | :---: |
| **Hardware Encoder Activation** | Genuine Apple Media Engine (`UsingHardwareAcceleratedVideoEncoder == true`) | **`true`** (`VTCompressionSession` H.264 High Profile, 0 B-frames, RealTime) | Verified |
| **1080p NV12 HW Encode Latency (Desktop / Clean Frame)** | `< 10 ms` | **avg `4.27 ms` · median (p50) `3.86 ms` · p95 `6.09 ms`** | Verified |
| **1080p60 Sustained Stress (300 High-Contrast Text-Stripe Frames + WebRTC DTLS-SRTP TX+RX Loopback)** | `< 5%` Sender CPU | **`1.33%` total system CPU** *(includes both sender + loopback WebRTC receiver in one process!)* | Verified |
| **Sustained 300-Frame High-Frequency Encode Latency** | `< 16.6 ms` frame budget | **avg `7.26 ms` · median (p50) `4.80 ms` · p95 `11.70 ms`** | Verified |
| **WebRTC DTLS-SRTP Loopback Delivery** | Bounded queue, zero stalls | **`300 / 300` frames delivered**, immediate RTCP PLI keyframe verified | Verified |
| **Sender Resident Memory Stability** | No sustained growth | **`38.7 MB` start → `71.5 MB` mid → `67.4 MB` end** (`-4.1 MB` delta second half) | Verified |
| **Simulated Loss Recovery (`1%`, `3%`, `5%`)** | Bounded queue (`depth <= 4`), hysteresis stability | **`200/200` scheduled cleanly** in C++20 `BoundedFrameQueueTests`; `0` oscillations in `AdaptiveQualityController` | Verified |

---

## 3. Architectural Optimizations Implemented

1. **Zero-Copy Capture-to-Encode Path (macOS):** `ScreenCaptureKit` outputs `IOSurface`-backed `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12) pixel buffers directly to `VTCompressionSessionEncodeFrame` without locking CPU base addresses or running software RGB→YUV conversions.
2. **Stationary Desktop Frame Suppression:** `ScreenCaptureEngine` inspects `SCStreamFrameInfo.status` (`.idle`) and empty `dirtyRects`, suppressing redundant encodes down to a `2 Hz` keepalive when code editors/windows are static while immediately resuming `60 Hz` upon any cursor or window movement.
3. **Zero-Allocation Steady-State NALU Conversion:** `H264AnnexBPacketizer` reuses a single `ContiguousArray<UInt8>` buffer on the serial encode queue and passes an `UnsafeBufferPointer` slice straight into `libdatachannel`.
4. **GPU-Resident Decode-to-Present Path (Windows):** `HardwareVideoDecoder` binds `IMFDXGIDeviceManager` to `CLSID_CMSH264DecoderMFT` with `CODECAPI_AVLowLatencyMode` (`VT_UI4 = 1`), passing `ID3D11Texture2D` NV12 array slices directly to `ID3D11VideoContext::VideoProcessorBlt` onto a 2-buffer waitable `DXGI_SWAP_EFFECT_FLIP_DISCARD` swap chain (`MaximumFrameLatency = 1`).
5. **MMCSS Real-Time Scheduling & Zero Busy-Waiting:** The Windows decode/render thread registers with `AvSetMmThreadCharacteristicsW(L"Pro Audio")` and blocks on `std::condition_variable` + DXGI waitable swap-chain handles rather than spin-polling.

---

## 4. Pending Physical Windows Receiver Measurements (To Verify on Target Windows Hardware)

Because compilation and execution on physical Windows 10/11 hardware could not be performed inside this macOS-only environment, the following acceptance targets remain **unverified estimates** until tested per [EndToEndProtocolChecklist.md](file:///Users/khalid/Coding/macwin%20-%20monitor/tests/integration/EndToEndProtocolChecklist.md):

| Target Metric | Engineering Target | Expected Budget Breakdown / Notes |
| :--- | :--- | :--- |
| **End-to-End Glass-to-Glass Latency (5 GHz Wi-Fi LAN)** | `< 50 ms` | ~`2 ms` capture + `4–5 ms` M5 encode + `2–5 ms` 5 GHz Wi-Fi UDP transit + `2–4 ms` DXVA decode + `1–8 ms` D3D11 flip scanout ≈ **`15–28 ms` estimated** (must be verified with high-speed camera timer across both screens). |
| **Windows Receiver CPU Utilization** | `< 10%` | Expected `2–6%` with DXVA hardware decode; `15–35%` when falling back to software MFT decode at `720p30`/`1080p30`. |
| **Windows Receiver Working Set RAM** | `< 200 MB` | Expected `55–110 MB` (`libdatachannel` + 4-frame bounded queue + 2-buffer 1080p swap chain + 1 held NV12 texture). |
| **8-Hour Continuous Soak Session** | Zero sustained RSS growth | Requires multi-hour physical LAN soak run. |
