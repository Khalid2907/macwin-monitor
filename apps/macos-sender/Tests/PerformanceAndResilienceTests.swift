import Testing
import Foundation
import CoreVideo
import IOSurface
@testable import WirelessDisplayCore

@Suite("Performance, Packet-Loss Resilience & Memory Stability Suite")
struct PerformanceAndResilienceTests {

    @Test("Simulated 1%, 3%, and 5% packet loss triggers AdaptiveQualityController without oscillation")
    func simulatedPacketLossProfiles() {
        for lossPct in [1.0, 3.0, 5.0] {
            let controller = AdaptiveQualityController(initialProfile: .recommended, ceilingProfile: .recommended)
            let ratio = lossPct / 100.0
            var transitions = 0
            var lastProfile = controller.currentState().profile.id

            // Feed 20 telemetry intervals (10 seconds simulated)
            for step in 0..<20 {
                let decision = controller.evaluate(sample: QualityTelemetrySample(
                    timestampSec: Double(step) * 0.5,
                    packetLossRatio: ratio,
                    rttMs: lossPct >= 3.0 ? 30.0 : 8.0,
                    jitterMs: lossPct * 1.5,
                    encodeTimeMs: 3.8,
                    decodeTimeMs: 2.5,
                    renderTimeMs: 1.0,
                    receiverQueueDepth: lossPct >= 5.0 ? 3 : 1,
                    receiverCpuPercent: 7.0
                ))
                if decision.profile.id != lastProfile {
                    transitions += 1
                    lastProfile = decision.profile.id
                }
            }

            if lossPct == 1.0 {
                // 1% transient loss stays at Recommended 1080p60 (handled by WebRTC NACK responder)
                #expect(lastProfile == .recommended)
                #expect(transitions == 0)
            } else {
                // 3% and 5% sustained loss gracefully steps down without wild oscillation
                #expect(transitions >= 1 && transitions <= 4)
            }
        }
    }

    @Test("Sustained 300-frame 1080p60 Apple M5 hardware encode + WebRTC loopback benchmark & memory stability")
    func sustained1080p60BenchmarkAndMemoryCheck() async throws {
        let baselineMemMB = PipelineDiagnosticsCollector.currentResidentMemoryMB()
        let collector = PipelineDiagnosticsCollector()

        let encoder = HardwareVideoEncoder()
        try encoder.configure(EncoderConfiguration(
            width: 1920,
            height: 1080,
            fps: 60,
            targetBitrateBps: 15_000_000,
            keyframeIntervalSeconds: 1.5,
            profile: .high
        ))
        #expect(encoder.isUsingHardwareEncoder)

        let sender = WebRTCMediaTransport()
        let receiver = WebRTCMediaTransport()
        defer {
            sender.close()
            receiver.close()
            encoder.invalidate()
        }

        final class BenchCounter: @unchecked Sendable {
            let lock = NSLock()
            var connected = 0
            var rxFrames = 0
        }
        let counter = BenchCounter()

        try sender.startSender(profileLevelID: "64002a")
        try receiver.startReceiver()

        sender.onLocalDescription = { sdp, type in
            _ = receiver.setRemoteDescription(sdp: sdp, type: type)
            _ = receiver.initiateLocalAnswer()
        }
        receiver.onLocalDescription = { sdp, type in
            _ = sender.setRemoteDescription(sdp: sdp, type: type)
        }
        sender.onLocalCandidate = { c, m in _ = receiver.addRemoteCandidate(c, mid: m) }
        receiver.onLocalCandidate = { c, m in _ = sender.addRemoteCandidate(c, mid: m) }
        sender.onStateChanged = { if $0 == .connected { counter.lock.withLock { counter.connected += 1 } } }
        receiver.onStateChanged = { if $0 == .connected { counter.lock.withLock { counter.connected += 1 } } }
        receiver.onVideoFrameReceived = { _, _ in
            counter.lock.withLock { counter.rxFrames += 1 }
        }

        encoder.onEncodedAnnexBFrame = { slice, _, ptsUs, encodeMs in
            _ = sender.sendAnnexBFrame(slice, timestampUs: ptsUs)
            collector.recordEncodedFrame(byteCount: slice.count, encodeMs: encodeMs, hwActive: true)
        }

        _ = sender.initiateLocalOffer()
        for _ in 0..<60 {
            if counter.lock.withLock({ counter.connected >= 2 }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(counter.lock.withLock { counter.connected >= 2 })

        // Create two reusable NV12 IOSurface buffers with synthetic text-like high-frequency contrast stripes
        func makeTestPatternBuffer(seed: UInt8) throws -> CVPixelBuffer {
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferWidthKey: 1920,
                kCVPixelBufferHeightKey: 1080,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            var out: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &out)
            let pb = try #require(out)
            CVPixelBufferLockBaseAddress(pb, [])
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let ptr = yBase.assumingMemoryBound(to: UInt8.self)
                for row in 0..<1080 {
                    for col in 0..<1920 {
                        ptr[row * bpr + col] = ((row + col + Int(seed)) % 16 < 8) ? 230 : 24
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return pb
        }

        let pbA = try makeTestPatternBuffer(seed: 0)
        let pbB = try makeTestPatternBuffer(seed: 4)

        var memMidMB = baselineMemMB
        for frameIdx in 0..<300 {
            let pb = (frameIdx % 2 == 0) ? pbA : pbB
            encoder.encode(pixelBuffer: pb, presentationTimeSeconds: Double(frameIdx) / 60.0)
            if frameIdx == 150 {
                memMidMB = PipelineDiagnosticsCollector.currentResidentMemoryMB()
            }
            try await Task.sleep(nanoseconds: 16_000_000) // ~60 FPS pacing
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        let snap = collector.snapshot()
        let memEndMB = PipelineDiagnosticsCollector.currentResidentMemoryMB()
        let rxTotal = counter.lock.withLock { counter.rxFrames }

        print("""
        [Verified M5 1080p60 Sustained Pipeline Report]
          Frames Transmitted/Received : \(rxTotal) / 300
          Encoded FPS                 : \(String(format: "%.1f", snap.encodedFPS)) FPS
          Stream Bitrate              : \(String(format: "%.2f", snap.currentBitrateMbps)) Mbps
          M5 HW Encode Latency        : avg=\(String(format: "%.2f", snap.encodeLatency.averageMs)) ms, median(p50)=\(String(format: "%.2f", snap.encodeLatency.medianMs)) ms, p95=\(String(format: "%.2f", snap.encodeLatency.p95Ms)) ms
          Sender Process CPU (% sys)  : \(String(format: "%.2f%%", snap.processCpuPercentOfSystem))
          Resident Memory (start/mid/end): \(String(format: "%.1f / %.1f / %.1f MB", baselineMemMB, memMidMB, memEndMB))
        """)

        #expect(rxTotal >= 285)
        #expect(snap.encodeLatency.medianMs < 12.0)
        #expect(snap.processCpuPercentOfSystem < 10.0)
        // Verify no unbounded memory growth between midpoint and end of streaming loop
        #expect((memEndMB - memMidMB) < 15.0)
    }
}
