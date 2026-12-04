# Security & OS Compliance Architecture (`SECURITY.md`)

## 1. Threat Model & Security Goals

`WirelessDisplay` streams live desktop content across a shared Wi-Fi or Ethernet LAN. Without rigorous authentication and transport encryption, any host on the same subnet could eavesdrop on desktop pixels, spoof a receiver to capture sensitive windows, or inject forged frames onto a user's Windows monitor.

### Security Guarantees
1. **No Unauthenticated Video Exposure:** Media tracks are never created, offered, or transmitted until mutual cryptographic authentication (`PairRequest`/`PairResponse` or `TrustAuth`) succeeds over the encrypted control channel.
2. **High-Entropy Key Agreement (Never Raw PIN Keys):** Short 6-digit user PINs (~20 bits entropy) are **never** used as encryption keys. Signaling traffic is encrypted with `AES-256-GCM` keyed via `X25519` ephemeral Diffie-Hellman + `HKDF-SHA256` (`256-bit` key strength).
3. **Brute-Force & Replay Resistance:**
   - One-time CSPRNG 6-digit PINs expire after `120` seconds.
   - `PairingRateLimiter` / `ReceiverPinLimiter` enforces a strict cap of **3 failed attempts**, immediately invalidating the active PIN and imposing a **60-second lockout**.
   - Every encrypted signaling frame carries an explicit monotonic 64-bit sequence counter authenticated as GCM Additional Authenticated Data (AAD) with directional nonce prefixes (`C2S\0` vs `S2C\0`), preventing replay and reflection attacks.
4. **End-to-End Media Encryption with DTLS Fingerprint Pinning:**
   - All RTP/RTCP media packets and SCTP DataChannel messages are encrypted with **DTLS-SRTP** inside `libdatachannel`.
   - `SignalingSDPMessage` binds the peer's exact `a=fingerprint:sha-256 ...` certificate digest inside the `AES-256-GCM` authenticated signaling channel, thwarting LAN ARP-spoofing or UDP MITM attacks.
5. **Protected Persistent Credentials:**
   - **macOS Sender:** Stores persistent `Ed25519` private key and trusted receiver public keys in the **macOS Keychain** (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
   - **Windows Receiver:** Encrypts persistent `Ed25519` identity and trusted sender records on disk using **Windows DPAPI** (`CryptProtectData` bound to the logged-in Windows user credentials) and wipes plaintext buffers with `SecureZeroMemory`.
   - Both applications expose one-click **Revoke Trusted Device** controls.

---

## 2. Operating System Compliance

### macOS Compliance
- Uses official TCC permission mechanisms (`CGPreflightScreenCaptureAccess()` / `CGRequestScreenCaptureAccess()`) and declares `NSScreenCaptureUsageDescription`, `NSLocalNetworkUsageDescription`, and `NSBonjourServices` (`_wirelessdisplay._tcp`) in [Info.plist](file:///Users/khalid/Coding/macwin%20-%20monitor/apps/macos-sender/Info.plist).
- Does **not** require root/administrator privileges, kernel extensions (`kext`), SIP modifications, or Gatekeeper bypasses.
- Public-API builds omit all private `CGVirtualDisplay` calls (`ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` is disabled by default).
- Captures **only** the designated secondary extended `CGDirectDisplayID` (explicitly rejecting primary screen capture in `ScreenCaptureEngine.startCapture` unless diagnostic override is set).

### Windows Compliance
- Runs as a standard unprivileged user-space Win32 desktop process (`wWinMain`).
- Uses native Windows 10/11 `dnsapi.lib` (`DnsServiceRegister`), Media Foundation, and Direct3D 11 without installing unsigned kernel drivers or third-party services.
- Firewall helper script ([setup_windows_firewall.ps1](file:///Users/khalid/Coding/macwin%20-%20monitor/scripts/setup_windows_firewall.ps1)) scopes inbound TCP `49820` and UDP media strictly to `-Profile Private` and `-RemoteAddress LocalSubnet` for the specific `WirelessDisplayReceiver.exe` binary path.
