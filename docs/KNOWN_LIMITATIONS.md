# Known Limitations & Platform Restrictions (`KNOWN_LIMITATIONS.md`)

In accordance with Sections 4, 6, 15, and 20, this document transparently records current technical, OS-policy, and environment limitations without overclaiming capabilities.

---

## 1. macOS Independent Virtual Display Creation (Public API Limitation)

- **No Public Apple Framework for Host Virtual Displays:** Verified against `MacOSX27.2.sdk` on macOS 27.2.1 that Apple still exposes **no public user-space API** to create arbitrary host WindowServer displays (`ScreenCaptureKit` is capture-only; `Virtualization.framework` applies only inside guest VMs).
- **Provider Trade-offs:**
  1. **Provider A (`BetterDisplayProvider` — Default):** Uses only public APIs and CLI integration, but requires the user to install **BetterDisplay** separately, and creating virtual screens requires a paid **BetterDisplay Pro** license after its trial period.
  2. **Provider B (`ExperimentalCGVirtualDisplayProvider`):** Hardware-free and third-party-free, but relies on undocumented `CGVirtualDisplay*` symbols in `CoreGraphics`. It is **disabled and compiled out by default**, incompatible with Mac App Store review, and subject to breakage in future macOS releases.
  3. **Provider C (`ExistingDisplayProvider`):** 100% public-API compliant and free of third-party software, but requires an inexpensive physical HDMI/USB-C EDID dummy plug (typically \$5–\$10) or connected secondary display.

---

## 2. Out-of-Scope Initial Features (Intentional Scope Boundaries)

Per Section 14, the initial production release focuses strictly on reliable, low-latency extended video display:
- **Mouse & Keyboard Input:** Controlled directly from the MacBook (macOS natively moves the cursor onto the extended display). Touch/mouse/keyboard input injection *from* the Windows PC back to macOS is intentionally excluded from v1.0.
- **Audio & Clipboard:** Audio redirection and clipboard/file sharing are excluded to minimize attack surface, background daemons, and CPU/RAM footprint.
- **HDCP / DRM Content:** Protected FairPlay / HDCP video windows (e.g., Apple TV+ DRM streams) are blanked by macOS `WindowServer` / `ScreenCaptureKit` by design; `WirelessDisplay` strictly respects OS content protection.

---

## 3. Wireless & Hardware Constraints

- **2.4 GHz / Congested Wi-Fi:** Heavily congested 2.4 GHz Wi-Fi networks experience bursty airtime contention (20–80 ms spikes). While `RtcpNackResponder`, `BoundedFrameQueue`, and `AdaptiveQualityController` maintain session stability by stepping down bitrate/FPS (`Recommended` → `Balanced` → `Recovery`), sub-50 ms latency requires 5 GHz / 6 GHz Wi-Fi or Ethernet.
- **Windows Public Network Profile Blocks mDNS:** Windows 10/11 suppresses multicast DNS (`_wirelessdisplay._tcp.local.`) when a network interface is categorized as `Public`. Users on `Public` Wi-Fi profiles must either switch the network profile to `Private` or connect using the macOS Sender's **Manual IP Connection** field.
- **Legacy GPUs Without `ID3D11VideoProcessor`:** Extremely old Windows drivers lacking `D3D11_CREATE_DEVICE_VIDEO_SUPPORT` fall back to basic D3D11 creation; full hardware NV12→RGB `VideoProcessorBlt` requires WDDM 1.2+ (`Direct3D 11.1` video support, standard on Intel Ivy Bridge / AMD GCN / NVIDIA Kepler and newer).
- **Cross-Platform Compilation Validation:** In this macOS development environment, the macOS Sender `.app`, `libdatachannel` `v0.25.0`, Swift 6 test suites, and portable C++20 receiver queue/security tests were compiled and executed natively. Native MSVC compilation of `WirelessDisplayReceiver.exe` and physical two-machine LAN soak testing must be executed on a 64-bit Windows 10/11 PC following [BUILD.md](file:///Users/khalid/Coding/macwin%20-%20monitor/docs/BUILD.md) and [EndToEndProtocolChecklist.md](file:///Users/khalid/Coding/macwin%20-%20monitor/tests/integration/EndToEndProtocolChecklist.md).
