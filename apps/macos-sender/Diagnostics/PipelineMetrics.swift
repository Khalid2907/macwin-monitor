import Foundation
import Darwin

public struct LatencySummary: Codable, Equatable, Sendable {
    public let averageMs: Double
    public let medianMs: Double
    public let p95Ms: Double
    public let sampleCount: Int

    public static let zero = LatencySummary(averageMs: 0, medianMs: 0, p95Ms: 0, sampleCount: 0)
}

/// Fixed-capacity ring buffer for allocation-free steady-state latency recording and p50/p95 computation.
public struct RollingMetricWindow: Sendable {
    private var storage: ContiguousArray<Double>
    private let capacity: Int
    private var writeIndex: Int = 0
    private var count: Int = 0

    public init(capacity: Int = 240) {
        self.capacity = max(8, capacity)
        self.storage = ContiguousArray<Double>(repeating: 0.0, count: max(8, capacity))
    }

    public mutating func record(_ value: Double) {
        storage[writeIndex] = value
        writeIndex = (writeIndex + 1) % capacity
        if count < capacity { count += 1 }
    }

    public mutating func reset() {
        writeIndex = 0
        count = 0
    }

    public func summary() -> LatencySummary {
        guard count > 0 else { return .zero }
        var active = Array(storage.prefix(count))
        active.sort()
        let sum = active.reduce(0.0, +)
        let median: Double
        if count % 2 == 1 {
            median = active[count / 2]
        } else {
            median = 0.5 * (active[(count / 2) - 1] + active[count / 2])
        }
        let p95Index = min(count - 1, Int(Double(count - 1) * 0.95))
        return LatencySummary(
            averageMs: sum / Double(count),
            medianMs: median,
            p95Ms: active[p95Index],
            sampleCount: count
        )
    }
}

public struct LiveDiagnosticsSnapshot: Codable, Equatable, Sendable {
    public var encodedFPS: Double
    public var currentBitrateMbps: Double
    public var encodeLatency: LatencySummary
    public var rttLatency: LatencySummary
    public var estimatedEndToEndLatency: LatencySummary
    public var receiverDecodeMs: Double
    public var receiverRenderMs: Double
    public var packetLossRatio: Double
    public var jitterMs: Double
    public var droppedFrames: UInt64
    public var stationaryFramesSkipped: UInt64
    public var processCpuPercentOfSystem: Double
    public var residentMemoryMB: Double
    public var hardwareEncoderActive: Bool
    public var receiverHardwareDecoderActive: Bool

    public static let empty = LiveDiagnosticsSnapshot(
        encodedFPS: 0,
        currentBitrateMbps: 0,
        encodeLatency: .zero,
        rttLatency: .zero,
        estimatedEndToEndLatency: .zero,
        receiverDecodeMs: 0,
        receiverRenderMs: 0,
        packetLossRatio: 0,
        jitterMs: 0,
        droppedFrames: 0,
        stationaryFramesSkipped: 0,
        processCpuPercentOfSystem: 0,
        residentMemoryMB: 0,
        hardwareEncoderActive: false,
        receiverHardwareDecoderActive: false
    )
}

/// Collects per-stage media pipeline latency, process CPU utilization (normalized to total logical CPU cores),
/// and resident memory footprint without allocating inside the real-time frame path.
public final class PipelineDiagnosticsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var encodeWindow = RollingMetricWindow(capacity: 300)
    private var rttWindow = RollingMetricWindow(capacity: 120)
    private var endToEndWindow = RollingMetricWindow(capacity: 240)

    private var bytesEncodedInInterval: UInt64 = 0
    private var framesEncodedInInterval: UInt64 = 0
    private var intervalStartNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    private var lastFPS: Double = 0
    private var lastBitrateMbps: Double = 0
    private var receiverDecodeMs: Double = 0
    private var receiverRenderMs: Double = 0
    private var packetLossRatio: Double = 0
    private var jitterMs: Double = 0
    private var droppedFrames: UInt64 = 0
    private var stationarySkipped: UInt64 = 0
    private var hwEncoder: Bool = false
    private var hwDecoder: Bool = false

    private var prevProcessCpuSec: Double = 0
    private var prevWallSec: Double = CFAbsoluteTimeGetCurrent()
    private let logicalCoreCount: Int = max(1, ProcessInfo.processInfo.processorCount)

    public init() {}

    public func recordEncodedFrame(byteCount: Int, encodeMs: Double, hwActive: Bool) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            encodeWindow.record(encodeMs)
            bytesEncodedInInterval &+= UInt64(max(0, byteCount))
            framesEncodedInInterval &+= 1
            hwEncoder = hwActive

            let elapsedNs = nowNs &- intervalStartNs
            if elapsedNs >= 1_000_000_000 {
                let sec = Double(elapsedNs) * 1e-9
                lastFPS = Double(framesEncodedInInterval) / sec
                lastBitrateMbps = (Double(bytesEncodedInInterval) * 8.0) / (sec * 1_000_000.0)
                bytesEncodedInInterval = 0
                framesEncodedInInterval = 0
                intervalStartNs = nowNs
            }
        }
    }

    public func recordReceiverTelemetry(
        rttMs: Double,
        jitterMs: Double,
        packetLossRatio: Double,
        decodeMs: Double,
        renderMs: Double,
        droppedQueueFrames: UInt64,
        hwDecoderActive: Bool,
        stationarySkippedFrames: UInt64
    ) {
        lock.withLock {
            if rttMs > 0 { rttWindow.record(rttMs) }
            self.jitterMs = jitterMs
            self.packetLossRatio = packetLossRatio
            self.receiverDecodeMs = decodeMs
            self.receiverRenderMs = renderMs
            self.droppedFrames = droppedQueueFrames
            self.hwDecoder = hwDecoderActive
            self.stationarySkipped = stationarySkippedFrames

            let latestEncode = encodeWindow.summary().medianMs
            // One-way network transit (~0.5 * RTT) + encode + decode + render + ~2ms compositor/capture overhead
            let estimatedE2E = 2.0 + latestEncode + (0.5 * max(0, rttMs)) + decodeMs + renderMs
            endToEndWindow.record(estimatedE2E)
        }
    }

    public func snapshot() -> LiveDiagnosticsSnapshot {
        let cpuPct = sampleProcessCpuPercentOfSystem()
        let memMB = Self.currentResidentMemoryMB()
        return lock.withLock {
            LiveDiagnosticsSnapshot(
                encodedFPS: lastFPS,
                currentBitrateMbps: lastBitrateMbps,
                encodeLatency: encodeWindow.summary(),
                rttLatency: rttWindow.summary(),
                estimatedEndToEndLatency: endToEndWindow.summary(),
                receiverDecodeMs: receiverDecodeMs,
                receiverRenderMs: receiverRenderMs,
                packetLossRatio: packetLossRatio,
                jitterMs: jitterMs,
                droppedFrames: droppedFrames,
                stationaryFramesSkipped: stationarySkipped,
                processCpuPercentOfSystem: cpuPct,
                residentMemoryMB: memMB,
                hardwareEncoderActive: hwEncoder,
                receiverHardwareDecoderActive: hwDecoder
            )
        }
    }

    private func sampleProcessCpuPercentOfSystem() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let userSec = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) * 1e-6
        let sysSec = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) * 1e-6
        let totalCpuSec = userSec + sysSec
        let nowWall = CFAbsoluteTimeGetCurrent()

        return lock.withLock {
            let wallDelta = nowWall - prevWallSec
            guard wallDelta > 0.05 else { return 0 }
            let cpuDelta = max(0, totalCpuSec - prevProcessCpuSec)
            prevProcessCpuSec = totalCpuSec
            prevWallSec = nowWall
            // Normalized relative to total system capacity (100% = all logical cores saturated)
            return min(100.0, (cpuDelta / (wallDelta * Double(logicalCoreCount))) * 100.0)
        }
    }

    public static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
