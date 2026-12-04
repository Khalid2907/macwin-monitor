# Wire Protocol & Security Handshake Specification (`PROTOCOL.md`)

**Protocol Version:** `1.0`  
**Discovery Service Type:** `_wirelessdisplay._tcp.local.`  
**Default Signaling TCP Port:** `49820` (dynamic port advertised in DNS-SD SRV record)  
**Media Transport:** WebRTC over UDP (`ICE` host candidates + `DTLS-SRTP` + `RTP/RTCP` + `SCTP DataChannel`)

---

## 1. Discovery Plane (`_wirelessdisplay._tcp.local.`)

The Windows Receiver registers an mDNS/DNS-SD service on private network interfaces (`DnsServiceRegister` on Windows 10/11; `NWBrowser` on macOS).

### Advertised TXT Record Keys
Only minimal discovery metadata is exposed prior to authentication:
- `v=1` — Protocol major version.
- `id=<16-hex-chars>` — Truncated SHA-256 fingerprint prefix of receiver's persistent Ed25519 public key (used to recognize remembered trusted receivers).
- `name=<UTF-8 string, max 48 bytes>` — User-configured receiver display name (e.g., `Desk-Monitor-PC`).
- `cap=h264` — Supported baseline codec family.

Manual IPv4 (`192.168.x.y:49820`) and IPv6 (`[fe80::...]:49820`) connection bypasses multicast discovery while executing the exact same cryptographic handshake below.

---

## 2. Signaling Framing & Cryptographic Channel

All signaling messages over TCP use length-prefixed binary framing:

```
┌───────────────────────────┬──────────────┬──────────────────────────────────┐
│ uint32_be payload_length  │ uint8_t type │ payload (JSON UTF-8 or AEAD box) │
│ (max 65,536 bytes)        │              │                                  │
└───────────────────────────┴──────────────┴──────────────────────────────────┘
```

- `type = 0x01` (`PLAINTEXT_HELLO`): Allowed **only** for the initial `ClientHello` and `ServerHello` ephemeral key exchange.
- `type = 0x02` (`ENCRYPTED_ENVELOPE`): Authenticated Encryption with Associated Data (`AES-256-GCM`), 12-byte deterministic directional counter nonce (`[4-byte direction prefix][8-byte monotonic uint64_be seq]`), ciphertext, and 16-byte authentication tag. Sequence numbers strictly increment per direction to prevent replay or reflection attacks.

### Key Schedule (`X25519` + `HKDF-SHA256`)

1. Sender generates ephemeral `X25519` keypair `(esk_C, epk_C)` and sends `ClientHello`:
   ```json
   {
     "type": "client_hello",
     "protocolVersion": 1,
     "senderDeviceId": "a1b2c3d4e5f60718",
     "senderName": "Khalid's MacBook Air",
     "ed25519PublicKey": "<base64-32B>",
     "x25519EphemeralPublicKey": "<base64-32B>",
     "clientNonce": "<base64-16B>",
     "trustedPairingId": "<optional-uuid-if-previously-paired>"
   }
   ```
2. Receiver generates ephemeral `X25519` keypair `(esk_S, epk_S)` and responds with `ServerHello`:
   ```json
   {
     "type": "server_hello",
     "protocolVersion": 1,
     "receiverDeviceId": "9988776655443322",
     "receiverName": "Windows-Monitor",
     "ed25519PublicKey": "<base64-32B>",
     "x25519EphemeralPublicKey": "<base64-32B>",
     "serverNonce": "<base64-16B>",
     "requiresPinPairing": true
   }
   ```
3. Both endpoints compute:
   - `shared_secret = X25519(esk, peer_epk)`
   - `transcript_hash = SHA256("WD-v1-Transcript" || raw_client_hello || raw_server_hello)`
   - `prk = HKDF-Extract(salt = transcript_hash, ikm = shared_secret)`
   - `c2s_key = HKDF-Expand(prk, info = "WD-v1-C2S-AES256GCM", len = 32)`
   - `s2c_key = HKDF-Expand(prk, info = "WD-v1-S2C-AES256GCM", len = 32)`
   - `auth_base = HKDF-Expand(prk, info = "WD-v1-AuthBinding", len = 32)`

All subsequent messages MUST use `type = 0x02` (`ENCRYPTED_ENVELOPE`). Any out-of-order or `PLAINTEXT_HELLO` frame after key derivation terminates the socket immediately.

---

## 3. Mutual Authentication & Rate-Limited PIN Pairing

A short 6-digit user PIN is **never** used as an encryption key. Instead, it serves as an out-of-band authentication factor bound to the high-entropy `X25519` `auth_base` and persistent `Ed25519` device identities:

### Case A: Initial Pairing (`requiresPinPairing == true`)
1. Receiver generates a CSPRNG 6-digit PIN (`000000`–`999999`), valid for `120` seconds, displayed on the Windows UI alongside an explicit approval prompt.
2. Failed verification attempts are rate-limited: after **3 failed attempts**, the receiver invalidates the PIN, enforces a **60-second cooldown**, and logs an unauthorized attempt event.
3. Sender transmits `PairRequest` inside the encrypted envelope:
   - `pinProof = HMAC-SHA256(key = auth_base, data = "WD-v1-PIN-C" || utf8(pin) || senderEd25519Pub || receiverEd25519Pub)`
   - `identitySignature = Ed25519.Sign(senderEd25519Priv, transcript_hash || pinProof)`
4. Receiver verifies rate limits, checks user approval, verifies `pinProof` in constant time, verifies `identitySignature`, stores `(pairingId, senderEd25519Pub)` in DPAPI storage, and replies with `PairResponse`:
   - `accepted = true`
   - `pairingId = "<uuid>"`
   - `serverPinProof = HMAC-SHA256(key = auth_base, data = "WD-v1-PIN-S" || utf8(pin) || receiverEd25519Pub || senderEd25519Pub)`
   - `identitySignature = Ed25519.Sign(receiverEd25519Priv, transcript_hash || serverPinProof)`
5. Sender verifies `serverPinProof` and `identitySignature` and persists `(pairingId, receiverEd25519Pub)` in macOS Keychain.

### Case B: Trusted Reconnection (`requiresPinPairing == false`)
1. Both peers look up `trustedPairingId` and verify the peer's `ed25519PublicKey` matches the stored Keychain/DPAPI record (and has not been revoked).
2. Both peers exchange `TrustAuth` messages containing `Ed25519.Sign(privKey, "WD-v1-Reconnect" || auth_base || transcript_hash)`.
3. Video streaming cannot start until mutual signature verification succeeds.

---

## 4. Capability Negotiation & Session Setup

Once mutually authenticated, the Receiver sends `ReceiverCapabilities`:

```json
{
  "type": "receiver_capabilities",
  "cpuCores": 4,
  "totalRamMB": 8192,
  "gpuAdapterName": "Intel(R) HD Graphics 520",
  "d3d11FeatureLevel": "11_1",
  "hardwareH264Decode": true,
  "supportedH264Profiles": ["ConstrainedBaseline", "Main", "High"],
  "maxH264Level": "4.2",
  "maxDecodeWidth": 1920,
  "maxDecodeHeight": 1080,
  "maxDecodeFps": 60,
  "monitorWidth": 1920,
  "monitorHeight": 1080,
  "monitorRefreshHz": 60
}
```

The Sender intersects receiver capabilities with user preferences and responds with `SessionConfig`:

```json
{
  "type": "session_config",
  "sessionId": "8f19c2a0-...",
  "virtualDesktopWidth": 1920,
  "virtualDesktopHeight": 1080,
  "streamWidth": 1920,
  "streamHeight": 1080,
  "targetFps": 60,
  "codec": "H264",
  "h264Profile": "High",
  "h264Level": "4.2",
  "targetBitrateBps": 15000000,
  "keyframeIntervalSec": 1.5
}
```

---

## 5. WebRTC SDP / ICE Exchange & DTLS Fingerprint Pinning

- Sender creates a `libdatachannel` `PeerConnection` (`enableIceUdpMux` optional, LAN host candidates gathered on IPv4/IPv6 interfaces with zero STUN/TURN servers), attaches:
  1. `video` RTP track (`SendOnly`, Payload Type `96`, `H264/90000`, `packetization-mode=1;profile-level-id=64002a` or negotiated profile).
  2. `telemetry-control` SCTP DataChannel (unordered, `maxRetransmits = 0` for real-time telemetry; plus reliable signaling fallback).
- `SdpOffer`, `SdpAnswer`, and `IceCandidate` messages travel exclusively over the encrypted signaling envelope, authenticating the `a=fingerprint:sha-256 ...` line used by `DTLS-SRTP`.

---

## 6. Telemetry, Heartbeat, and Control Messages

### Heartbeat (`1.0s` interval, `3.5s` timeout)
```json
{
  "type": "heartbeat",
  "seq": 1042,
  "senderTimestampUs": 1796421223000123,
  "echoReceiverTimestampUs": 1796421222500000
}
```

### Receiver Telemetry Report (`500ms` interval over DataChannel / Signaling)
```json
{
  "type": "telemetry_report",
  "seq": 208,
  "framesReceived": 30,
  "framesDecoded": 30,
  "framesDroppedQueue": 0,
  "packetsLost": 0,
  "jitterMs": 1.2,
  "rttMs": 2.8,
  "avgDecodeTimeMs": 2.4,
  "avgRenderTimeMs": 0.9,
  "queueDepth": 1,
  "cpuUsagePercent": 5.4,
  "usingHardwareDecoder": true,
  "requestKeyframe": false
}
```

### Dynamic Stream Update (`stream_reconfigure`)
Sent prior to seamless stream bitrate/FPS/resolution transitions so the receiver renderer updates expected stream geometry and stats overlays without tearing down the WebRTC session.
