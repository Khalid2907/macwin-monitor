import Testing
import Foundation
import CoreVideo
import CryptoKit
@testable import WirelessDisplayCore

@Suite("WirelessDisplay Core, Security, Encoder & WebRTC Suite")
struct WirelessDisplayCoreTests {

    @Test("Shared deterministic nonce & AVCC-to-Annex-B test vectors match byte-for-byte")
    func sharedTestVectorsVerification() throws {
        // 1. Directional AES-GCM nonce vectors
        let n0 = SignalingAEADSession.makeNonceData(prefix: SignalingAEADSession.clientToServerPrefix, sequence: 0)
        #expect(n0.map { String(format: "%02x", $0) }.joined() == "433253000000000000000000")

        let n258 = SignalingAEADSession.makeNonceData(prefix: SignalingAEADSession.clientToServerPrefix, sequence: 258)
        #expect(n258.map { String(format: "%02x", $0) }.joined() == "433253000000000000000102")

        let s1 = SignalingAEADSession.makeNonceData(prefix: SignalingAEADSession.serverToClientPrefix, sequence: 1)
        #expect(s1.map { String(format: "%02x", $0) }.joined() == "533243000000000000000001")

        // 2. AVCC -> Annex-B IDR + SPS + PPS vector
        let sps = try #require(Data(hexString: "6764002aacd940780227e5c044000003000400000300f03c60c658"))
        let pps = try #require(Data(hexString: "68ebe3cb22c0"))
        let avcc = try #require(Data(hexString: "000000056588840033000000030605ff"))
        let annexB = try #require(H264AnnexBPacketizer.convertAVCCToAnnexB(
            avccData: avcc,
            isKeyframe: true,
            sps: sps,
            pps: pps
        ))
        let expectedHex = "000000016764002aacd940780227e5c044000003000400000300f03c60c6580000000168ebe3cb22c0000000016588840033000000010605ff"
        #expect(annexB.map { String(format: "%02x", $0) }.joined() == expectedHex)
    }

    @Test("Mutual X25519 + Ed25519 + PIN pairing, replay rejection, and brute-force lockout")
    func securityPairingAndRateLimiting() throws {
        let clientSign = Curve25519.Signing.PrivateKey()
        let serverSign = Curve25519.Signing.PrivateKey()
        let clientEph = Curve25519.KeyAgreement.PrivateKey()
        let serverEph = Curve25519.KeyAgreement.PrivateKey()

        let rawCH = Data("{\"type\":\"client_hello\"}".utf8)
        let rawSH = Data("{\"type\":\"server_hello\"}".utf8)

        let clientAEAD = try SignalingAEADSession(
            isClient: true,
            localX25519PrivateKey: clientEph,
            peerX25519PublicKeyRaw: Data(serverEph.publicKey.rawRepresentation),
            rawClientHello: rawCH,
            rawServerHello: rawSH
        )
        let serverAEAD = try SignalingAEADSession(
            isClient: false,
            localX25519PrivateKey: serverEph,
            peerX25519PublicKeyRaw: Data(clientEph.publicKey.rawRepresentation),
            rawClientHello: rawCH,
            rawServerHello: rawSH
        )

        // AEAD seal/open + replay protection
        let encrypted0 = try clientAEAD.seal(Data("hello-secure".utf8))
        let opened0 = try serverAEAD.open(encrypted0)
        #expect(String(data: opened0, encoding: .utf8) == "hello-secure")

        // Replaying packet 0 must fail with invalidNonceSequence
        #expect(throws: PairingCryptoError.self) {
            _ = try serverAEAD.open(encrypted0)
        }

        // Mutual PIN proof & Ed25519 transcript signature verification
        let limiter = PairingRateLimiter(maxAttempts: 3, lockoutDurationSec: 60, pinTTLSec: 120)
        let validPin = limiter.issueNewPin(nowSec: 1000)

        let cPub = Data(clientSign.publicKey.rawRepresentation)
        let sPub = Data(serverSign.publicKey.rawRepresentation)
        let cProof = clientAEAD.computePinProof(isClientProof: true, pin: validPin, senderEd25519Public: cPub, receiverEd25519Public: sPub)
        let cSig = try clientAEAD.signPairingTranscript(signingKey: clientSign, pinProof: cProof)

        let expectedCProof = serverAEAD.computePinProof(isClientProof: true, pin: validPin, senderEd25519Public: cPub, receiverEd25519Public: sPub)
        try serverAEAD.verifyPairingTranscript(peerEd25519PublicRaw: cPub, expectedPinProof: expectedCProof, receivedPinProof: cProof, signature: cSig)

        // Verify brute-force lockout after 3 wrong PIN attempts
        _ = limiter.issueNewPin(nowSec: 2000)
        #expect(throws: PairingCryptoError.self) { try limiter.validateAttempt(candidatePin: "999999", nowSec: 2001) }
        #expect(throws: PairingCryptoError.self) { try limiter.validateAttempt(candidatePin: "888888", nowSec: 2002) }
        #expect(throws: PairingCryptoError.self) { try limiter.validateAttempt(candidatePin: "777777", nowSec: 2003) }
        // 4th attempt within 60s window must remain rate-limited even with any input
        do {
            try limiter.validateAttempt(candidatePin: "000000", nowSec: 2010)
            Issue.record("Expected rate limit error")
        } catch let PairingCryptoError.rateLimited(retryAfterSeconds) {
            #expect(retryAfterSeconds >= 50)
        }
    }

    @Test("Connection state machine enforces valid transitions and bounded backoff")
    func stateMachineAndBackoff() throws {
        var sm = ConnectionStateMachine()
        #expect(sm.state == .idle)
        try sm.transition(to: .discovering)
        try sm.transition(to: .pairing)
        try sm.transition(to: .connecting)
        try sm.transition(to: .streaming)
        try sm.transition(to: .degraded)
        try sm.transition(to: .reconnecting)
        #expect(sm.reconnectAttempt == 1)
        try sm.transition(to: .streaming)
        #expect(sm.reconnectAttempt == 0)

        // Illegal direct jump IDLE -> DEGRADED must throw
        var fresh = ConnectionStateMachine()
        #expect(throws: StateMachineError.self) {
            try fresh.transition(to: .degraded)
        }

        // Bounded backoff caps at 5.0 seconds
        #expect(ConnectionStateMachine.backoffDelaySeconds(forAttempt: 1) == 0.25)
        #expect(ConnectionStateMachine.backoffDelaySeconds(forAttempt: 2) == 0.50)
        #expect(ConnectionStateMachine.backoffDelaySeconds(forAttempt: 3) == 1.00)
        #expect(ConnectionStateMachine.backoffDelaySeconds(forAttempt: 10) == 5.00)
    }

    @Test("AdaptiveQualityController preserves 1080p text sharpness before dropping resolution and obeys hysteresis")
    func adaptiveQualityHysteresisAndTextPriority() {
        let ctrl = AdaptiveQualityController(initialProfile: .recommended, ceilingProfile: .recommended)

        // Initial congestion trims bitrate inside 1080p60 BEFORE reducing FPS or resolution
        let d1 = ctrl.evaluate(sample: QualityTelemetrySample(timestampSec: 10.0, packetLossRatio: 0.03, rttMs: 32.0))
        #expect(d1.profile.id == .recommended)
        #expect(d1.profile.streamWidth == 1920)
        #expect(d1.targetBitrateBps < 15_000_000)

        // Continued congestion drains bitrate to minBitrate (10 Mbps), then after >=1.5s steps to Balanced (1080p30), NOT 720p!
        _ = ctrl.evaluate(sample: QualityTelemetrySample(timestampSec: 10.5, packetLossRatio: 0.04, rttMs: 35.0))
        _ = ctrl.evaluate(sample: QualityTelemetrySample(timestampSec: 11.0, packetLossRatio: 0.04, rttMs: 35.0))
        let dStep = ctrl.evaluate(sample: QualityTelemetrySample(timestampSec: 12.0, packetLossRatio: 0.04, rttMs: 35.0))
        #expect(dStep.profile.id == .balanced)
        #expect(dStep.profile.streamWidth == 1920)
        #expect(dStep.profile.fps == 30)

        // Software-only Windows receiver capability ceiling restricts stream to Balanced (1080p30)
        let swCap = ctrl.applyReceiverCapabilityCeiling(
            hardwareDecodeSupported: false,
            maxWidth: 1920,
            maxHeight: 1080,
            maxFPS: 30
        )
        #expect(swCap.profile.id == .balanced)
    }

    @Test("Experimental CGVirtualDisplay provider is disabled by default in public-API builds")
    func experimentalDisplayProviderSafety() async {
        let provider = ExperimentalCGVirtualDisplayProvider()
        #expect(!provider.isAvailable)
        await #expect(throws: VirtualDisplayError.self) {
            _ = try await provider.createDisplay(config: VirtualDisplayConfig())
        }
    }

    @Test("Apple M5 HardwareVideoEncoder + libdatachannel WebRTC DTLS-SRTP loopback streams 60 frames")
    func endToEndHardwareEncodeOverWebRTCLoopback() async throws {
        let encoder = HardwareVideoEncoder()
        try encoder.configure(EncoderConfiguration(
            width: 1920,
            height: 1080,
            fps: 60,
            targetBitrateBps: 12_000_000,
            keyframeIntervalSeconds: 1.0,
            profile: .high
        ))
        #expect(encoder.isUsingHardwareEncoder)

        let senderRTC = WebRTCMediaTransport()
        let receiverRTC = WebRTCMediaTransport()
        defer {
            senderRTC.close()
            receiverRTC.close()
            encoder.invalidate()
        }

        final class LoopbackState: @unchecked Sendable {
            let lock = NSLock()
            var connectedCount = 0
            var receivedAnnexBFrames = 0
            var receivedBytes = 0
            var pliTriggered = false
            var encodeTimesMs = RollingMetricWindow(capacity: 120)
        }
        let state = LoopbackState()

        try senderRTC.startSender(profileLevelID: "64002a")
        try receiverRTC.startReceiver()

        senderRTC.onLocalDescription = { sdp, type in
            _ = receiverRTC.setRemoteDescription(sdp: sdp, type: type)
            _ = receiverRTC.initiateLocalAnswer()
        }
        receiverRTC.onLocalDescription = { sdp, type in
            _ = senderRTC.setRemoteDescription(sdp: sdp, type: type)
        }
        senderRTC.onLocalCandidate = { cand, mid in
            _ = receiverRTC.addRemoteCandidate(cand, mid: mid)
        }
        receiverRTC.onLocalCandidate = { cand, mid in
            _ = senderRTC.addRemoteCandidate(cand, mid: mid)
        }
        senderRTC.onStateChanged = { st in
            if st == .connected { state.lock.withLock { state.connectedCount += 1 } }
        }
        receiverRTC.onStateChanged = { st in
            if st == .connected { state.lock.withLock { state.connectedCount += 1 } }
        }
        senderRTC.onKeyframeRequestedPLI = {
            state.lock.withLock { state.pliTriggered = true }
            encoder.requestImmediateKeyframe()
        }
        receiverRTC.onVideoFrameReceived = { data, _ in
            state.lock.withLock {
                state.receivedAnnexBFrames += 1
                state.receivedBytes += data.count
            }
        }

        encoder.onEncodedAnnexBFrame = { buf, _, ptsUs, encodeMs in
            state.lock.withLock { state.encodeTimesMs.record(encodeMs) }
            _ = senderRTC.sendAnnexBFrame(buf, timestampUs: ptsUs)
        }

        _ = senderRTC.initiateLocalOffer()

        // Wait up to 3 seconds for local LAN ICE + DTLS-SRTP handshake completion
        for _ in 0..<60 {
            if state.lock.withLock({ state.connectedCount >= 2 }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(state.lock.withLock { state.connectedCount >= 2 })

        // Allocate an IOSurface-backed 1920x1080 NV12 pixel buffer and stream 60 frames
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferWidthKey: 1920,
            kCVPixelBufferHeightKey: 1080,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        var pb: CVPixelBuffer?
        let cvStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            1920,
            1080,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        #expect(cvStatus == kCVReturnSuccess)
        let pixelBuffer = try #require(pb)

        for i in 0..<60 {
            encoder.encode(pixelBuffer: pixelBuffer, presentationTimeSeconds: Double(i) / 60.0)
            if i == 20 {
                _ = receiverRTC.requestKeyframePLI()
            }
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        let (rxFrames, rxBytes, pliSeen, latSummary) = state.lock.withLock {
            (state.receivedAnnexBFrames, state.receivedBytes, state.pliTriggered, state.encodeTimesMs.summary())
        }
        print("[Verified Benchmark] WebRTC Loopback RX frames=\(rxFrames)/60, bytes=\(rxBytes), PLI=\(pliSeen), M5 HW Encode avg=\(String(format: "%.2f", latSummary.averageMs))ms p50=\(String(format: "%.2f", latSummary.medianMs))ms p95=\(String(format: "%.2f", latSummary.p95Ms))ms")
        #expect(rxFrames >= 50)
        #expect(rxBytes > 1000)
        #expect(pliSeen)
    }
}

extension Data {
    init?(hexString: String) {
        let len = hexString.count
        guard len % 2 == 0 else { return nil }
        var data = Data(capacity: len / 2)
        var index = hexString.startIndex
        for _ in 0..<(len / 2) {
            let nextIndex = hexString.index(index, offsetBy: 2)
            guard let b = UInt8(hexString[index..<nextIndex], radix: 16) else { return nil }
            data.append(b)
            index = nextIndex
        }
        self = data
    }
}
