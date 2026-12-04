import Foundation
import CWebRTCBridge

public enum WebRTCPeerState: Int32, Sendable {
    case new = 0
    case connecting = 1
    case connected = 2
    case disconnected = 3
    case failed = 4
    case closed = 5
}

/// Native Swift wrapper around pinned `libdatachannel` v0.25.0 (`CWebRTCBridge`), providing
/// zero-encode-copy H.264 RTP packetization, DTLS-SRTP media encryption, NACK selective retransmission,
/// PLI/REMB RTCP feedback, and an unordered low-latency telemetry DataChannel.
public final class WebRTCMediaTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var peerPtr: OpaquePointer?
    private var isClosed = false

    public var onLocalDescription: (@Sendable (_ sdp: String, _ type: String) -> Void)?
    public var onLocalCandidate: (@Sendable (_ candidate: String, _ mid: String) -> Void)?
    public var onStateChanged: (@Sendable (WebRTCPeerState) -> Void)?
    public var onKeyframeRequestedPLI: (@Sendable () -> Void)?
    public var onEstimatedBitrateREMB: (@Sendable (UInt32) -> Void)?
    public var onControlDataReceived: (@Sendable (Data) -> Void)?
    public var onVideoFrameReceived: (@Sendable (_ annexB: Data, _ rtpTimestamp: UInt32) -> Void)?

    public init() {
        wd_webrtc_init_global()
    }

    deinit {
        close()
    }

    public func startSender(profileLevelID: String = "64002a", mtu: UInt16 = 1380) throws {
        close()
        var cbs = makeCallbacksStruct()
        let created = profileLevelID.withCString { profPtr in
            wd_webrtc_create_sender(profPtr, mtu, &cbs)
        }
        guard let created else {
            throw NSError(domain: "WebRTCMediaTransport", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to initialize libdatachannel WebRTC sender."
            ])
        }
        lock.withLock {
            self.peerPtr = created
            self.isClosed = false
        }
    }

    public func startReceiver() throws {
        close()
        var cbs = makeCallbacksStruct()
        guard let created = wd_webrtc_create_receiver(&cbs) else {
            throw NSError(domain: "WebRTCMediaTransport", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to initialize libdatachannel WebRTC receiver."
            ])
        }
        lock.withLock {
            self.peerPtr = created
            self.isClosed = false
        }
    }

    @discardableResult
    public func initiateLocalOffer() -> Bool {
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return "offer".withCString { wd_webrtc_initiate_local_description(ptr, $0) }
    }

    @discardableResult
    public func initiateLocalAnswer() -> Bool {
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return "answer".withCString { wd_webrtc_initiate_local_description(ptr, $0) }
    }

    @discardableResult
    public func setRemoteDescription(sdp: String, type: String) -> Bool {
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return sdp.withCString { sdpPtr in
            type.withCString { typePtr in
                wd_webrtc_set_remote_description(ptr, sdpPtr, typePtr)
            }
        }
    }

    @discardableResult
    public func addRemoteCandidate(_ candidate: String, mid: String) -> Bool {
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return candidate.withCString { candPtr in
            mid.withCString { midPtr in
                wd_webrtc_add_remote_candidate(ptr, candPtr, midPtr)
            }
        }
    }

    /// Sends an Annex-B H.264 access unit directly from an unsafe buffer slice without heap copying.
    @discardableResult
    public func sendAnnexBFrame(_ buffer: UnsafeBufferPointer<UInt8>, timestampUs: UInt64) -> Bool {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return false }
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return wd_webrtc_send_h264_access_unit(ptr, base, buffer.count, timestampUs)
    }

    @discardableResult
    public func sendControlData(_ data: Data) -> Bool {
        guard !data.isEmpty, let ptr = lock.withLock({ peerPtr }) else { return false }
        return data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return wd_webrtc_send_control_message(ptr, base, raw.count)
        }
    }

    @discardableResult
    public func requestKeyframePLI() -> Bool {
        guard let ptr = lock.withLock({ peerPtr }) else { return false }
        return wd_webrtc_request_keyframe_pli(ptr)
    }

    public func close() {
        let old = lock.withLock { () -> OpaquePointer? in
            let p = self.peerPtr
            self.peerPtr = nil
            self.isClosed = true
            return p
        }
        if let old {
            wd_webrtc_destroy(old)
        }
    }

    /// Extracts the `sha-256` DTLS certificate fingerprint from an SDP string for cryptographic verification.
    public static func extractDTLSFingerprint(fromSDP sdp: String) -> String? {
        for line in sdp.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("a=fingerprint:sha-256 ") {
                return String(trimmed.dropFirst("a=fingerprint:sha-256 ".count))
            }
        }
        return nil
    }

    // MARK: - C Trampolines

    private func makeCallbacksStruct() -> wd_webrtc_callbacks_t {
        let selfRaw = Unmanaged.passUnretained(self).toOpaque()
        return wd_webrtc_callbacks_t(
            on_local_description: { sdpPtr, typePtr, ctx in
                guard let ctx, let sdpPtr, let typePtr else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                let sdp = String(cString: sdpPtr)
                let type = String(cString: typePtr)
                obj.onLocalDescription?(sdp, type)
            },
            on_local_candidate: { candPtr, midPtr, ctx in
                guard let ctx, let candPtr, let midPtr else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                obj.onLocalCandidate?(String(cString: candPtr), String(cString: midPtr))
            },
            on_state_change: { rawState, ctx in
                guard let ctx else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                if let st = WebRTCPeerState(rawValue: rawState) {
                    obj.onStateChanged?(st)
                }
            },
            on_pli_request: { ctx in
                guard let ctx else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                obj.onKeyframeRequestedPLI?()
            },
            on_remb_bitrate: { bps, ctx in
                guard let ctx else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                obj.onEstimatedBitrateREMB?(bps)
            },
            on_datachannel_message: { bytesPtr, len, ctx in
                guard let ctx, let bytesPtr, len > 0 else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                obj.onControlDataReceived?(Data(bytes: bytesPtr, count: len))
            },
            on_video_frame_rx: { bytesPtr, len, rtpTs, ctx in
                guard let ctx, let bytesPtr, len > 0 else { return }
                let obj = Unmanaged<WebRTCMediaTransport>.fromOpaque(ctx).takeUnretainedValue()
                obj.onVideoFrameReceived?(Data(bytes: bytesPtr, count: len), rtpTs)
            },
            user_ctx: selfRaw
        )
    }
}
