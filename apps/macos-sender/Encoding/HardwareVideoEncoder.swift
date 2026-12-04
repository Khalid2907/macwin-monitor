import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

public enum H264ProfileSpec: String, Codable, CaseIterable, Sendable {
    case constrainedBaseline = "ConstrainedBaseline"
    case main = "Main"
    case high = "High"

    var vtProfileLevel: CFString {
        switch self {
        case .constrainedBaseline:
            return kVTProfileLevel_H264_Baseline_AutoLevel
        case .main:
            return kVTProfileLevel_H264_Main_AutoLevel
        case .high:
            return kVTProfileLevel_H264_High_AutoLevel
        }
    }

    public var sdpProfileLevelID: String {
        switch self {
        case .constrainedBaseline:
            return "42e02a"
        case .main:
            return "4d002a"
        case .high:
            return "64002a"
        }
    }
}

public struct EncoderConfiguration: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var fps: Int
    public var targetBitrateBps: Int
    public var keyframeIntervalSeconds: Double
    public var profile: H264ProfileSpec

    public init(
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 60,
        targetBitrateBps: Int = 15_000_000,
        keyframeIntervalSeconds: Double = 1.5,
        profile: H264ProfileSpec = .high
    ) {
        self.width = width
        self.height = height
        self.fps = max(15, min(120, fps))
        self.targetBitrateBps = max(1_000_000, targetBitrateBps)
        self.keyframeIntervalSeconds = max(0.5, keyframeIntervalSeconds)
        self.profile = profile
    }
}

public enum EncoderError: LocalizedError, Sendable {
    case sessionCreationFailed(OSStatus)
    case hardwareAccelerationUnavailable
    case sessionNotPrepared
    case encodeFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let st):
            return "VTCompressionSessionCreate failed with OSStatus \(st)."
        case .hardwareAccelerationUnavailable:
            return "Hardware-accelerated H.264 encoder is unavailable; refusing silent software fallback."
        case .sessionNotPrepared:
            return "Hardware video encoder session is not initialized."
        case .encodeFailed(let st):
            return "VTCompressionSessionEncodeFrame failed with OSStatus \(st)."
        }
    }
}

public struct EncodedFramePacket: Sendable {
    public let annexBData: Data
    public let isKeyframe: Bool
    public let presentationTimeUs: UInt64
    public let encodeDurationMs: Double
}

/// Hardware-accelerated H.264/AVC VideoToolbox encoder optimized for Apple Silicon (M5) low-latency streaming.
/// Verifies genuine hardware media-engine activation, disables B-frames and frame reordering, supports live
/// bitrate adaptation, and emits Annex-B NALUs with inline SPS/PPS on IDR frames.
public final class HardwareVideoEncoder: @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "com.wirelessdisplay.encode", qos: .userInteractive)
    private let lock = NSLock()

    private var session: VTCompressionSession?
    private var config: EncoderConfiguration?
    private var forceNextKeyframe: Bool = true
    private var hardwareVerified: Bool = false
    private let packetizer = H264AnnexBPacketizer(initialCapacity: 768 * 1024)

    /// Invoked on `encodeQueue` with a zero-copy Annex-B buffer pointer, keyframe flag, PTS (microseconds), and encode time (ms).
    public var onEncodedAnnexBFrame: ((UnsafeBufferPointer<UInt8>, Bool, UInt64, Double) -> Void)?

    public init() {}

    deinit {
        invalidate()
    }

    public var isUsingHardwareEncoder: Bool {
        lock.withLock { hardwareVerified }
    }

    public func configure(_ newConfig: EncoderConfiguration) throws {
        try encodeQueue.sync {
            invalidateLocked()

            let encoderSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any
            ]

            let sourceImageAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: newConfig.width,
                kCVPixelBufferHeightKey: newConfig.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]

            var newSession: VTCompressionSession?
            let createStatus = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(newConfig.width),
                height: Int32(newConfig.height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: sourceImageAttrs as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &newSession
            )

            guard createStatus == noErr, let vtSession = newSession else {
                throw EncoderError.sessionCreationFailed(createStatus)
            }

            // Explicitly verify hardware media-engine activation (do not silently fall back to software).
            var rawValuePtr: UnsafeMutableRawPointer?
            let copyStatus = withUnsafeMutablePointer(to: &rawValuePtr) { ptr in
                VTSessionCopyProperty(
                    vtSession,
                    key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                    allocator: kCFAllocatorDefault,
                    valueOut: ptr
                )
            }
            var isHW = false
            if copyStatus == noErr, let rawValuePtr {
                let cfBool = Unmanaged<CFBoolean>.fromOpaque(rawValuePtr).takeRetainedValue()
                isHW = CFBooleanGetValue(cfBool)
            }
            guard isHW else {
                VTCompressionSessionInvalidate(vtSession)
                throw EncoderError.hardwareAccelerationUnavailable
            }

            // Real-time, zero-B-frame, zero-reordering low-latency configuration
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: newConfig.profile.vtProfileLevel)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: newConfig.fps as CFNumber)

            applyBitrateLocked(session: vtSession, bitrateBps: newConfig.targetBitrateBps)
            applyKeyframeIntervalLocked(
                session: vtSession,
                seconds: newConfig.keyframeIntervalSeconds,
                fps: newConfig.fps
            )

            // ITU-R BT.709 colorimetry for crisp macOS text readability
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_TransferFunction, value: kCMFormatDescriptionTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)

            VTCompressionSessionPrepareToEncodeFrames(vtSession)

            lock.withLock {
                self.session = vtSession
                self.config = newConfig
                self.hardwareVerified = true
                self.forceNextKeyframe = true
            }
        }
    }

    /// Dynamically updates target bitrate on the active hardware session without dropping or recreating it.
    public func updateBitrate(bps: Int) {
        let clamped = max(1_000_000, bps)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let vtSession = self.lock.withLock { () -> VTCompressionSession? in
                self.config?.targetBitrateBps = clamped
                return self.session
            }
            if let vtSession {
                self.applyBitrateLocked(session: vtSession, bitrateBps: clamped)
            }
        }
    }

    /// Requests an immediate IDR keyframe on the next encoded frame (e.g., upon RTCP PLI/FIR or reconnect).
    public func requestImmediateKeyframe() {
        lock.withLock { forceNextKeyframe = true }
    }

    /// Submits a `CVPixelBuffer` (preferring IOSurface-backed NV12) for asynchronous hardware compression.
    public func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeSeconds: Double,
        completion: (@Sendable (Result<Void, Error>) -> Void)? = nil
    ) {
        struct UncheckedPixelBuffer: @unchecked Sendable { let value: CVPixelBuffer }
        let sendablePB = UncheckedPixelBuffer(value: pixelBuffer)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let pb = sendablePB.value
            let (vtSession, forceIDR, fps) = self.lock.withLock { () -> (VTCompressionSession?, Bool, Int) in
                let f = self.forceNextKeyframe
                self.forceNextKeyframe = false
                return (self.session, f, self.config?.fps ?? 60)
            }
            guard let vtSession else {
                completion?(.failure(EncoderError.sessionNotPrepared))
                return
            }

            let startNs = DispatchTime.now().uptimeNanoseconds
            let pts = CMTime(seconds: presentationTimeSeconds, preferredTimescale: 90_000)
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))

            var frameProps: CFDictionary?
            if forceIDR {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            }

            let status = VTCompressionSessionEncodeFrame(
                vtSession,
                imageBuffer: pb,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] encodeStatus, _, sampleBuffer in
                guard let self else { return }
                guard encodeStatus == noErr, let sampleBuffer else {
                    completion?(.failure(EncoderError.encodeFailed(encodeStatus)))
                    return
                }
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                let ptsUs = UInt64(max(0.0, presentationTimeSeconds) * 1_000_000.0)
                self.processEncodedSampleBuffer(sampleBuffer, ptsUs: ptsUs, encodeMs: elapsedMs)
                completion?(.success(()))
            }

            if status != noErr {
                completion?(.failure(EncoderError.encodeFailed(status)))
            }
        }
    }

    public func invalidate() {
        encodeQueue.sync {
            invalidateLocked()
        }
    }

    // MARK: - Private Helpers

    private func invalidateLocked() {
        let old = lock.withLock { () -> VTCompressionSession? in
            let s = self.session
            self.session = nil
            self.hardwareVerified = false
            return s
        }
        if let old {
            VTCompressionSessionInvalidate(old)
        }
    }

    private func applyBitrateLocked(session: VTCompressionSession, bitrateBps: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrateBps as CFNumber)
        let peakBytesPerSec = Int(Double(bitrateBps / 8) * 1.25)
        let limits = [peakBytesPerSec as CFNumber, 1.0 as CFNumber] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func applyKeyframeIntervalLocked(session: VTCompressionSession, seconds: Double, fps: Int) {
        let frames = max(15, Int((seconds * Double(fps)).rounded()))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: frames as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: seconds as CFNumber)
    }

    private func processEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, ptsUs: UInt64, encodeMs: Double) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var spsPtr: UnsafePointer<UInt8>?
        var spsSize: Int = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize: Int = 0
        var nalHeaderLen: Int32 = 4

        if let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsSize,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: &nalHeaderLen
            )
            if isKeyframe {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: 1,
                    parameterSetPointerOut: &ppsPtr,
                    parameterSetSizeOut: &ppsSize,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &nalHeaderLen
                )
            }
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )

        if blockStatus == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 {
            let avccBuf = UnsafeRawBufferPointer(start: dataPointer, count: totalLength)
            let spsBuf = (isKeyframe && spsPtr != nil && spsSize > 0)
                ? UnsafeRawBufferPointer(start: spsPtr, count: spsSize)
                : nil
            let ppsBuf = (isKeyframe && ppsPtr != nil && ppsSize > 0)
                ? UnsafeRawBufferPointer(start: ppsPtr, count: ppsSize)
                : nil

            _ = packetizer.convertInPlace(
                avccBytes: avccBuf,
                nalLengthHeaderBytes: Int(nalHeaderLen),
                isKeyframe: isKeyframe,
                sps: spsBuf,
                pps: ppsBuf
            ) { annexBSlice in
                self.onEncodedAnnexBFrame?(annexBSlice, isKeyframe, ptsUs, encodeMs)
            }
        } else {
            // Non-contiguous CMBlockBuffer fallback
            let length = CMBlockBufferGetDataLength(dataBuffer)
            guard length > 0 else { return }
            var contiguous = [UInt8](repeating: 0, count: length)
            let copyErr = contiguous.withUnsafeMutableBytes { dest in
                CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: dest.baseAddress!)
            }
            guard copyErr == kCMBlockBufferNoErr else { return }
            contiguous.withUnsafeBytes { avccBuf in
                let spsBuf = (isKeyframe && spsPtr != nil && spsSize > 0)
                    ? UnsafeRawBufferPointer(start: spsPtr, count: spsSize)
                    : nil
                let ppsBuf = (isKeyframe && ppsPtr != nil && ppsSize > 0)
                    ? UnsafeRawBufferPointer(start: ppsPtr, count: ppsSize)
                    : nil
                _ = packetizer.convertInPlace(
                    avccBytes: avccBuf,
                    nalLengthHeaderBytes: Int(nalHeaderLen),
                    isKeyframe: isKeyframe,
                    sps: spsBuf,
                    pps: ppsBuf
                ) { annexBSlice in
                    self.onEncodedAnnexBFrame?(annexBSlice, isKeyframe, ptsUs, encodeMs)
                }
            }
        }
    }
}
