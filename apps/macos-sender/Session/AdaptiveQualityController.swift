import Foundation

public enum QualityProfileID: String, Codable, CaseIterable, Sendable, Identifiable {
    case maximum = "maximum"
    case recommended = "recommended"
    case balanced = "balanced"
    case lowPerformance = "low_performance"
    case recovery = "recovery"

    public var id: String { rawValue }
}

public struct QualityProfileSpec: Codable, Equatable, Sendable {
    public let id: QualityProfileID
    public let displayName: String
    public let streamWidth: Int
    public let streamHeight: Int
    public let fps: Int
    public let minBitrateBps: Int
    public let defaultBitrateBps: Int
    public let maxBitrateBps: Int
    public let keyframeIntervalSec: Double

    public static let allProfiles: [QualityProfileSpec] = [
        QualityProfileSpec(
            id: .maximum,
            displayName: "Maximum Quality (1440p60)",
            streamWidth: 2560,
            streamHeight: 1440,
            fps: 60,
            minBitrateBps: 20_000_000,
            defaultBitrateBps: 28_000_000,
            maxBitrateBps: 35_000_000,
            keyframeIntervalSec: 2.0
        ),
        QualityProfileSpec(
            id: .recommended,
            displayName: "Recommended (1080p60)",
            streamWidth: 1920,
            streamHeight: 1080,
            fps: 60,
            minBitrateBps: 10_000_000,
            defaultBitrateBps: 15_000_000,
            maxBitrateBps: 20_000_000,
            keyframeIntervalSec: 1.5
        ),
        QualityProfileSpec(
            id: .balanced,
            displayName: "Balanced (1080p30 Sharp Text)",
            streamWidth: 1920,
            streamHeight: 1080,
            fps: 30,
            minBitrateBps: 6_000_000,
            defaultBitrateBps: 8_000_000,
            maxBitrateBps: 10_000_000,
            keyframeIntervalSec: 1.5
        ),
        QualityProfileSpec(
            id: .lowPerformance,
            displayName: "Low Performance (720p60)",
            streamWidth: 1280,
            streamHeight: 720,
            fps: 60,
            minBitrateBps: 4_000_000,
            defaultBitrateBps: 6_000_000,
            maxBitrateBps: 8_000_000,
            keyframeIntervalSec: 1.5
        ),
        QualityProfileSpec(
            id: .recovery,
            displayName: "Recovery (720p30)",
            streamWidth: 1280,
            streamHeight: 720,
            fps: 30,
            minBitrateBps: 2_000_000,
            defaultBitrateBps: 3_000_000,
            maxBitrateBps: 4_000_000,
            keyframeIntervalSec: 1.0
        )
    ]

    public static func spec(for id: QualityProfileID) -> QualityProfileSpec {
        allProfiles.first(where: { $0.id == id })!
    }
}

public struct QualityTelemetrySample: Equatable, Sendable {
    public var timestampSec: Double
    public var packetLossRatio: Double
    public var rttMs: Double
    public var jitterMs: Double
    public var encodeTimeMs: Double
    public var decodeTimeMs: Double
    public var renderTimeMs: Double
    public var receiverQueueDepth: Int
    public var receiverCpuPercent: Double
    public var thermalSeriousOrCritical: Bool

    public init(
        timestampSec: Double,
        packetLossRatio: Double = 0,
        rttMs: Double = 2.0,
        jitterMs: Double = 0.5,
        encodeTimeMs: Double = 3.5,
        decodeTimeMs: Double = 2.5,
        renderTimeMs: Double = 1.0,
        receiverQueueDepth: Int = 0,
        receiverCpuPercent: Double = 5.0,
        thermalSeriousOrCritical: Bool = false
    ) {
        self.timestampSec = timestampSec
        self.packetLossRatio = packetLossRatio
        self.rttMs = rttMs
        self.jitterMs = jitterMs
        self.encodeTimeMs = encodeTimeMs
        self.decodeTimeMs = decodeTimeMs
        self.renderTimeMs = renderTimeMs
        self.receiverQueueDepth = receiverQueueDepth
        self.receiverCpuPercent = receiverCpuPercent
        self.thermalSeriousOrCritical = thermalSeriousOrCritical
    }
}

public struct QualityAdaptationDecision: Equatable, Sendable {
    public let profile: QualityProfileSpec
    public let targetBitrateBps: Int
    public let profileChanged: Bool
    public let bitrateChanged: Bool
    public let isDegradedNetwork: Bool
    public let requestKeyframe: Bool
}

/// Feedback-driven AdaptiveQualityController with asymmetric hysteresis (1.5s fast downgrade, 8.0s conservative upgrade).
///
/// Key engineering invariant:
/// - Reduces bitrate within the current profile FIRST, then reduces frame rate (e.g., 1080p60 → 1080p30 `balanced`)
///   before ever stepping down encoded stream resolution (`720p`), preserving sharp desktop text readability.
/// - Encoded stream resolution changes NEVER mutate the macOS virtual desktop resolution.
public final class AdaptiveQualityController: @unchecked Sendable {
    private let lock = NSLock()

    public var automaticMode: Bool = true
    public var prioritizeTextReadability: Bool = true

    private var ceilingProfileIndex: Int = 1 // Default ceiling = .recommended (1080p60)
    private var activeProfileIndex: Int = 1
    private var activeBitrateBps: Int = 15_000_000

    private var congestionStartSec: Double?
    private var cleanStartSec: Double?

    private let downgradeWindowSec: Double = 1.5
    private let upgradeWindowSec: Double = 8.0

    public init(initialProfile: QualityProfileID = .recommended, ceilingProfile: QualityProfileID = .recommended) {
        let profiles = QualityProfileSpec.allProfiles
        let idx = profiles.firstIndex(where: { $0.id == initialProfile }) ?? 1
        let ceilIdx = profiles.firstIndex(where: { $0.id == ceilingProfile }) ?? 1
        self.ceilingProfileIndex = ceilIdx
        self.activeProfileIndex = max(ceilIdx, idx)
        self.activeBitrateBps = profiles[self.activeProfileIndex].defaultBitrateBps
    }

    public func currentState() -> (profile: QualityProfileSpec, bitrateBps: Int) {
        lock.withLock {
            (QualityProfileSpec.allProfiles[activeProfileIndex], activeBitrateBps)
        }
    }

    /// Constrains the maximum profile according to the Windows receiver's reported hardware decode capability.
    public func applyReceiverCapabilityCeiling(
        hardwareDecodeSupported: Bool,
        maxWidth: Int,
        maxHeight: Int,
        maxFPS: Int
    ) -> QualityAdaptationDecision {
        lock.withLock {
            let profiles = QualityProfileSpec.allProfiles
            if !hardwareDecodeSupported {
                // Controlled software-decode fallback: cap at Balanced (1080p30) or Recovery (720p30)
                let fallbackID: QualityProfileID = (maxWidth >= 1920 && maxHeight >= 1080) ? .balanced : .recovery
                ceilingProfileIndex = profiles.firstIndex(where: { $0.id == fallbackID }) ?? 4
            } else {
                // Pick highest profile that fits receiver max decode geometry & FPS
                if let bestIdx = profiles.firstIndex(where: {
                    $0.streamWidth <= maxWidth && $0.streamHeight <= maxHeight && $0.fps <= maxFPS
                }) {
                    // Keep user's default at Recommended (1080p60) unless user explicitly raised ceiling
                    ceilingProfileIndex = max(ceilingProfileIndex, bestIdx)
                } else {
                    ceilingProfileIndex = profiles.count - 1
                }
            }

            let prevIdx = activeProfileIndex
            if activeProfileIndex < ceilingProfileIndex {
                activeProfileIndex = ceilingProfileIndex
            }
            let spec = profiles[activeProfileIndex]
            activeBitrateBps = min(spec.maxBitrateBps, max(spec.minBitrateBps, spec.defaultBitrateBps))
            return QualityAdaptationDecision(
                profile: spec,
                targetBitrateBps: activeBitrateBps,
                profileChanged: activeProfileIndex != prevIdx,
                bitrateChanged: true,
                isDegradedNetwork: false,
                requestKeyframe: activeProfileIndex != prevIdx
            )
        }
    }

    public func setManualProfile(_ id: QualityProfileID, customBitrateBps: Int? = nil) -> QualityAdaptationDecision {
        lock.withLock {
            automaticMode = false
            let profiles = QualityProfileSpec.allProfiles
            let prevIdx = activeProfileIndex
            let idx = profiles.firstIndex(where: { $0.id == id }) ?? 1
            activeProfileIndex = idx
            let spec = profiles[idx]
            let newBr = customBitrateBps ?? spec.defaultBitrateBps
            let prevBr = activeBitrateBps
            activeBitrateBps = min(spec.maxBitrateBps, max(spec.minBitrateBps, newBr))
            congestionStartSec = nil
            cleanStartSec = nil
            return QualityAdaptationDecision(
                profile: spec,
                targetBitrateBps: activeBitrateBps,
                profileChanged: prevIdx != idx,
                bitrateChanged: prevBr != activeBitrateBps,
                isDegradedNetwork: false,
                requestKeyframe: prevIdx != idx
            )
        }
    }

    public func evaluate(sample: QualityTelemetrySample) -> QualityAdaptationDecision {
        lock.withLock {
            let profiles = QualityProfileSpec.allProfiles
            let currentSpec = profiles[activeProfileIndex]
            let frameBudgetMs = 1000.0 / Double(currentSpec.fps)

            let congested = sample.packetLossRatio >= 0.02
                || sample.rttMs >= 28.0
                || sample.jitterMs >= 10.0
                || sample.receiverQueueDepth >= 3
                || sample.decodeTimeMs > (frameBudgetMs * 0.85)
                || sample.encodeTimeMs > (frameBudgetMs * 0.85)
                || sample.receiverCpuPercent > 85.0
                || sample.thermalSeriousOrCritical

            let severelyCongested = sample.packetLossRatio >= 0.05 || sample.receiverQueueDepth >= 4

            guard automaticMode else {
                return QualityAdaptationDecision(
                    profile: currentSpec,
                    targetBitrateBps: activeBitrateBps,
                    profileChanged: false,
                    bitrateChanged: false,
                    isDegradedNetwork: congested,
                    requestKeyframe: severelyCongested
                )
            }

            if congested {
                cleanStartSec = nil
                if congestionStartSec == nil {
                    congestionStartSec = sample.timestampSec
                }

                // Step 1: Trim bitrate by 15% immediately inside current profile before changing FPS/resolution
                if activeBitrateBps > currentSpec.minBitrateBps {
                    let prevBr = activeBitrateBps
                    let factor = severelyCongested ? 0.75 : 0.85
                    activeBitrateBps = max(currentSpec.minBitrateBps, Int(Double(activeBitrateBps) * factor))
                    return QualityAdaptationDecision(
                        profile: currentSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: false,
                        bitrateChanged: activeBitrateBps != prevBr,
                        isDegradedNetwork: true,
                        requestKeyframe: severelyCongested
                    )
                }

                // Step 2: Sustained congestion exceeding hysteresis window -> step down profile
                let elapsedCongestion = sample.timestampSec - (congestionStartSec ?? sample.timestampSec)
                if (elapsedCongestion >= downgradeWindowSec || severelyCongested),
                   activeProfileIndex < profiles.count - 1 {
                    activeProfileIndex += 1
                    // Note: profiles order is Maximum(1440p60) -> Recommended(1080p60) -> Balanced(1080p30) -> LowPerf(720p60) -> Recovery(720p30)
                    // When prioritizeTextReadability is true, Recommended(1080p60) naturally steps to Balanced(1080p30), keeping 1080p text crisp!
                    let nextSpec = profiles[activeProfileIndex]
                    activeBitrateBps = nextSpec.defaultBitrateBps
                    congestionStartSec = sample.timestampSec
                    return QualityAdaptationDecision(
                        profile: nextSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: true,
                        bitrateChanged: true,
                        isDegradedNetwork: true,
                        requestKeyframe: true
                    )
                }

                return QualityAdaptationDecision(
                    profile: currentSpec,
                    targetBitrateBps: activeBitrateBps,
                    profileChanged: false,
                    bitrateChanged: false,
                    isDegradedNetwork: true,
                    requestKeyframe: severelyCongested
                )
            } else {
                // Clean network & hardware headroom
                congestionStartSec = nil
                let veryClean = sample.packetLossRatio < 0.003
                    && sample.rttMs < 15.0
                    && sample.receiverQueueDepth <= 1
                    && !sample.thermalSeriousOrCritical

                guard veryClean else {
                    cleanStartSec = nil
                    return QualityAdaptationDecision(
                        profile: currentSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: false,
                        bitrateChanged: false,
                        isDegradedNetwork: false,
                        requestKeyframe: false
                    )
                }

                if cleanStartSec == nil {
                    cleanStartSec = sample.timestampSec
                }
                let elapsedClean = sample.timestampSec - (cleanStartSec ?? sample.timestampSec)
                guard elapsedClean >= upgradeWindowSec else {
                    return QualityAdaptationDecision(
                        profile: currentSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: false,
                        bitrateChanged: false,
                        isDegradedNetwork: false,
                        requestKeyframe: false
                    )
                }

                // Recover bitrate inside current profile first, then step up toward ceilingProfileIndex
                if activeBitrateBps < currentSpec.defaultBitrateBps {
                    let prevBr = activeBitrateBps
                    activeBitrateBps = min(currentSpec.defaultBitrateBps, Int(Double(activeBitrateBps) * 1.15))
                    cleanStartSec = sample.timestampSec
                    return QualityAdaptationDecision(
                        profile: currentSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: false,
                        bitrateChanged: prevBr != activeBitrateBps,
                        isDegradedNetwork: false,
                        requestKeyframe: false
                    )
                }

                if activeProfileIndex > ceilingProfileIndex {
                    activeProfileIndex -= 1
                    let upSpec = profiles[activeProfileIndex]
                    activeBitrateBps = upSpec.minBitrateBps
                    cleanStartSec = sample.timestampSec
                    return QualityAdaptationDecision(
                        profile: upSpec,
                        targetBitrateBps: activeBitrateBps,
                        profileChanged: true,
                        bitrateChanged: true,
                        isDegradedNetwork: false,
                        requestKeyframe: true
                    )
                }

                return QualityAdaptationDecision(
                    profile: currentSpec,
                    targetBitrateBps: activeBitrateBps,
                    profileChanged: false,
                    bitrateChanged: false,
                    isDegradedNetwork: false,
                    requestKeyframe: false
                )
            }
        }
    }
}
