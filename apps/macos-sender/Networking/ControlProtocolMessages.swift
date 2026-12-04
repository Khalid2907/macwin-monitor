import Foundation

public struct ClientHelloMessage: Codable, Equatable, Sendable {
    public var type: String = "client_hello"
    public let protocolVersion: Int
    public let senderDeviceId: String
    public let senderName: String
    public let ed25519PublicKey: String
    public let x25519EphemeralPublicKey: String
    public let clientNonce: String
    public let trustedPairingId: String?

    public init(
        protocolVersion: Int = 1,
        senderDeviceId: String,
        senderName: String,
        ed25519PublicKey: String,
        x25519EphemeralPublicKey: String,
        clientNonce: String,
        trustedPairingId: String?
    ) {
        self.protocolVersion = protocolVersion
        self.senderDeviceId = senderDeviceId
        self.senderName = senderName
        self.ed25519PublicKey = ed25519PublicKey
        self.x25519EphemeralPublicKey = x25519EphemeralPublicKey
        self.clientNonce = clientNonce
        self.trustedPairingId = trustedPairingId
    }
}

public struct ServerHelloMessage: Codable, Equatable, Sendable {
    public var type: String = "server_hello"
    public let protocolVersion: Int
    public let receiverDeviceId: String
    public let receiverName: String
    public let ed25519PublicKey: String
    public let x25519EphemeralPublicKey: String
    public let serverNonce: String
    public let requiresPinPairing: Bool

    public init(
        protocolVersion: Int = 1,
        receiverDeviceId: String,
        receiverName: String,
        ed25519PublicKey: String,
        x25519EphemeralPublicKey: String,
        serverNonce: String,
        requiresPinPairing: Bool
    ) {
        self.protocolVersion = protocolVersion
        self.receiverDeviceId = receiverDeviceId
        self.receiverName = receiverName
        self.ed25519PublicKey = ed25519PublicKey
        self.x25519EphemeralPublicKey = x25519EphemeralPublicKey
        self.serverNonce = serverNonce
        self.requiresPinPairing = requiresPinPairing
    }
}

public struct PairRequestMessage: Codable, Equatable, Sendable {
    public var type: String = "pair_request"
    public let pinProofBase64: String
    public let identitySignatureBase64: String

    public init(pinProofBase64: String, identitySignatureBase64: String) {
        self.pinProofBase64 = pinProofBase64
        self.identitySignatureBase64 = identitySignatureBase64
    }
}

public struct PairResponseMessage: Codable, Equatable, Sendable {
    public var type: String = "pair_response"
    public let accepted: Bool
    public let pairingId: String?
    public let serverPinProofBase64: String?
    public let identitySignatureBase64: String?
    public let errorReason: String?
    public let retryAfterSeconds: Int?

    public init(
        accepted: Bool,
        pairingId: String? = nil,
        serverPinProofBase64: String? = nil,
        identitySignatureBase64: String? = nil,
        errorReason: String? = nil,
        retryAfterSeconds: Int? = nil
    ) {
        self.accepted = accepted
        self.pairingId = pairingId
        self.serverPinProofBase64 = serverPinProofBase64
        self.identitySignatureBase64 = identitySignatureBase64
        self.errorReason = errorReason
        self.retryAfterSeconds = retryAfterSeconds
    }
}

public struct TrustAuthMessage: Codable, Equatable, Sendable {
    public var type: String = "trust_auth"
    public let signatureBase64: String

    public init(signatureBase64: String) {
        self.signatureBase64 = signatureBase64
    }
}

public struct ReceiverCapabilitiesMessage: Codable, Equatable, Sendable {
    public var type: String = "receiver_capabilities"
    public let cpuCores: Int
    public let totalRamMB: Int
    public let gpuAdapterName: String
    public let d3d11FeatureLevel: String
    public let hardwareH264Decode: Bool
    public let supportedH264Profiles: [String]
    public let maxH264Level: String
    public let maxDecodeWidth: Int
    public let maxDecodeHeight: Int
    public let maxDecodeFps: Int
    public let monitorWidth: Int
    public let monitorHeight: Int
    public let monitorRefreshHz: Int

    public init(
        cpuCores: Int,
        totalRamMB: Int,
        gpuAdapterName: String,
        d3d11FeatureLevel: String,
        hardwareH264Decode: Bool,
        supportedH264Profiles: [String],
        maxH264Level: String,
        maxDecodeWidth: Int,
        maxDecodeHeight: Int,
        maxDecodeFps: Int,
        monitorWidth: Int,
        monitorHeight: Int,
        monitorRefreshHz: Int
    ) {
        self.cpuCores = cpuCores
        self.totalRamMB = totalRamMB
        self.gpuAdapterName = gpuAdapterName
        self.d3d11FeatureLevel = d3d11FeatureLevel
        self.hardwareH264Decode = hardwareH264Decode
        self.supportedH264Profiles = supportedH264Profiles
        self.maxH264Level = maxH264Level
        self.maxDecodeWidth = maxDecodeWidth
        self.maxDecodeHeight = maxDecodeHeight
        self.maxDecodeFps = maxDecodeFps
        self.monitorWidth = monitorWidth
        self.monitorHeight = monitorHeight
        self.monitorRefreshHz = monitorRefreshHz
    }
}

public struct SessionConfigMessage: Codable, Equatable, Sendable {
    public var type: String = "session_config"
    public let sessionId: String
    public let virtualDesktopWidth: Int
    public let virtualDesktopHeight: Int
    public let streamWidth: Int
    public let streamHeight: Int
    public let targetFps: Int
    public let codec: String
    public let h264Profile: String
    public let h264Level: String
    public let targetBitrateBps: Int
    public let keyframeIntervalSec: Double

    public init(
        sessionId: String,
        virtualDesktopWidth: Int,
        virtualDesktopHeight: Int,
        streamWidth: Int,
        streamHeight: Int,
        targetFps: Int,
        codec: String = "H264",
        h264Profile: String,
        h264Level: String = "4.2",
        targetBitrateBps: Int,
        keyframeIntervalSec: Double
    ) {
        self.sessionId = sessionId
        self.virtualDesktopWidth = virtualDesktopWidth
        self.virtualDesktopHeight = virtualDesktopHeight
        self.streamWidth = streamWidth
        self.streamHeight = streamHeight
        self.targetFps = targetFps
        self.codec = codec
        self.h264Profile = h264Profile
        self.h264Level = h264Level
        self.targetBitrateBps = targetBitrateBps
        self.keyframeIntervalSec = keyframeIntervalSec
    }
}

public struct SignalingSDPMessage: Codable, Equatable, Sendable {
    public let type: String // "sdp_offer" or "sdp_answer"
    public let sdp: String
    public let dtlsFingerprintSha256: String?

    public init(type: String, sdp: String, dtlsFingerprintSha256: String?) {
        self.type = type
        self.sdp = sdp
        self.dtlsFingerprintSha256 = dtlsFingerprintSha256
    }
}

public struct SignalingCandidateMessage: Codable, Equatable, Sendable {
    public var type: String = "ice_candidate"
    public let candidate: String
    public let mid: String

    public init(candidate: String, mid: String) {
        self.candidate = candidate
        self.mid = mid
    }
}

public struct HeartbeatMessage: Codable, Equatable, Sendable {
    public var type: String = "heartbeat"
    public let seq: UInt64
    public let senderTimestampUs: UInt64
    public let echoReceiverTimestampUs: UInt64

    public init(seq: UInt64, senderTimestampUs: UInt64, echoReceiverTimestampUs: UInt64 = 0) {
        self.seq = seq
        self.senderTimestampUs = senderTimestampUs
        self.echoReceiverTimestampUs = echoReceiverTimestampUs
    }
}

public struct TelemetryReportMessage: Codable, Equatable, Sendable {
    public var type: String = "telemetry_report"
    public let seq: UInt64
    public let framesReceived: UInt64
    public let framesDecoded: UInt64
    public let framesDroppedQueue: UInt64
    public let packetsLost: UInt64
    public let jitterMs: Double
    public let rttMs: Double
    public let avgDecodeTimeMs: Double
    public let avgRenderTimeMs: Double
    public let queueDepth: Int
    public let cpuUsagePercent: Double
    public let usingHardwareDecoder: Bool
    public let requestKeyframe: Bool

    public init(
        seq: UInt64,
        framesReceived: UInt64,
        framesDecoded: UInt64,
        framesDroppedQueue: UInt64,
        packetsLost: UInt64,
        jitterMs: Double,
        rttMs: Double,
        avgDecodeTimeMs: Double,
        avgRenderTimeMs: Double,
        queueDepth: Int,
        cpuUsagePercent: Double,
        usingHardwareDecoder: Bool,
        requestKeyframe: Bool
    ) {
        self.seq = seq
        self.framesReceived = framesReceived
        self.framesDecoded = framesDecoded
        self.framesDroppedQueue = framesDroppedQueue
        self.packetsLost = packetsLost
        self.jitterMs = jitterMs
        self.rttMs = rttMs
        self.avgDecodeTimeMs = avgDecodeTimeMs
        self.avgRenderTimeMs = avgRenderTimeMs
        self.queueDepth = queueDepth
        self.cpuUsagePercent = cpuUsagePercent
        self.usingHardwareDecoder = usingHardwareDecoder
        self.requestKeyframe = requestKeyframe
    }
}

public struct MessageTypeProbe: Decodable {
    public let type: String
}

/// Encodes and decodes binary length-prefixed wire frames: `[4-byte uint32_be length][1-byte type][payload]`.
public enum SignalingWireFramer {
    public static let maxPayloadBytes = 65_536
    public static let frameTypePlaintextHello: UInt8 = 0x01
    public static let frameTypeEncryptedAEAD: UInt8 = 0x02

    public static func encodeFrame(type: UInt8, payload: Data) throws -> Data {
        guard payload.count <= maxPayloadBytes else {
            throw NSError(domain: "SignalingWireFramer", code: -10, userInfo: [
                NSLocalizedDescriptionKey: "Signaling payload exceeds 64 KiB limit."
            ])
        }
        let len = UInt32(payload.count)
        var out = Data(capacity: 5 + payload.count)
        out.append(UInt8((len >> 24) & 0xFF))
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(type)
        out.append(payload)
        return out
    }
}
