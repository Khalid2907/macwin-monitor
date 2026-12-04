import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit
import AppKit

public struct CaptureConfiguration: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    public var streamWidth: Int
    public var streamHeight: Int
    public var targetFPS: Int
    public var queueDepth: Int
    public var showsCursor: Bool
    public var allowPrimaryDisplayCapture: Bool

    public init(
        displayID: CGDirectDisplayID,
        streamWidth: Int = 1920,
        streamHeight: Int = 1080,
        targetFPS: Int = 60,
        queueDepth: Int = 3,
        showsCursor: Bool = true,
        allowPrimaryDisplayCapture: Bool = false
    ) {
        self.displayID = displayID
        self.streamWidth = streamWidth
        self.streamHeight = streamHeight
        self.targetFPS = max(15, min(120, targetFPS))
        self.queueDepth = max(2, min(4, queueDepth))
        self.showsCursor = showsCursor
        self.allowPrimaryDisplayCapture = allowPrimaryDisplayCapture
    }
}

public enum CaptureError: LocalizedError, Sendable {
    case permissionDenied
    case primaryDisplayCaptureForbidden
    case targetDisplayNotFound(CGDirectDisplayID)
    case streamNotRunning
    case internalFailure(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required in System Settings → Privacy & Security → Screen & System Audio Recording."
        case .primaryDisplayCaptureForbidden:
            return "Refusing to capture the primary MacBook screen without explicit override."
        case .targetDisplayNotFound(let id):
            return "Target secondary display (ID \(id)) is not present in ScreenCaptureKit shareable content."
        case .streamNotRunning:
            return "ScreenCaptureKit stream is not currently running."
        case .internalFailure(let msg):
            return "Screen capture failure: \(msg)"
        }
    }
}

public struct CapturedFrameSample: @unchecked Sendable {
    public let sampleBuffer: CMSampleBuffer
    public let pixelBuffer: CVPixelBuffer
    public let presentationTimeSeconds: Double
    public let captureTimestampUs: UInt64
    public let isIOSurfaceBacked: Bool
    public let contentWidth: Int
    public let contentHeight: Int
}

/// Captures ONLY the designated secondary extended display via Apple ScreenCaptureKit using a bounded
/// NV12 IOSurface-backed pixel buffer queue and stationary-frame suppression.
public final class ScreenCaptureEngine: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    private let captureQueue = DispatchQueue(label: "com.wirelessdisplay.capture", qos: .userInteractive)
    private let lock = NSLock()

    private var stream: SCStream?
    private var currentConfig: CaptureConfiguration?
    private var isCapturing = false
    private var lastEmittedTimeNs: UInt64 = 0
    private var stationarySkippedFrames: UInt64 = 0
    private var deliveredFrames: UInt64 = 0
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    public var onFrameCaptured: (@Sendable (CapturedFrameSample) -> Void)?
    public var onStreamStopped: (@Sendable (Error?) -> Void)?

    public override init() {
        super.init()
    }

    deinit {
        removeWorkspaceObservers()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func startCapture(config: CaptureConfiguration) async throws {
        if !config.allowPrimaryDisplayCapture && CGDisplayIsMain(config.displayID) != 0 {
            throw CaptureError.primaryDisplayCaptureForbidden
        }

        if !Self.hasScreenRecordingPermission() {
            let granted = Self.requestScreenRecordingPermission()
            if !granted {
                throw CaptureError.permissionDenied
            }
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw CaptureError.permissionDenied
        }

        guard let scDisplay = shareable.displays.first(where: { $0.displayID == config.displayID }) else {
            throw CaptureError.targetDisplayNotFound(config.displayID)
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let scConfig = Self.makeSCStreamConfiguration(from: config)

        let newStream = SCStream(filter: filter, configuration: scConfig, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await newStream.startCapture()

        lock.withLock {
            self.stream = newStream
            self.currentConfig = config
            self.isCapturing = true
            self.lastEmittedTimeNs = 0
        }
        installWorkspaceObservers()
    }

    /// Dynamically updates encoded stream resolution or FPS on the GPU compositor without mutating
    /// the macOS virtual desktop resolution (preventing window rearrangement).
    public func updateStreamParameters(streamWidth: Int, streamHeight: Int, targetFPS: Int) async throws {
        let (activeStream, updatedConfig) = try lock.withLock { () -> (SCStream, CaptureConfiguration) in
            guard let s = self.stream, var cfg = self.currentConfig, self.isCapturing else {
                throw CaptureError.streamNotRunning
            }
            cfg.streamWidth = streamWidth
            cfg.streamHeight = streamHeight
            cfg.targetFPS = max(15, min(120, targetFPS))
            self.currentConfig = cfg
            return (s, cfg)
        }
        let scConfig = Self.makeSCStreamConfiguration(from: updatedConfig)
        try await activeStream.updateConfiguration(scConfig)
    }

    public func stopCapture() async {
        removeWorkspaceObservers()
        let activeStream = lock.withLock { () -> SCStream? in
            let s = self.stream
            self.stream = nil
            self.isCapturing = false
            return s
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }
    }

    public func statistics() -> (delivered: UInt64, skippedStationary: UInt64) {
        lock.withLock { (deliveredFrames, stationarySkippedFrames) }
    }

    // MARK: - SCStreamOutput

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        // Inspect ScreenCaptureKit frame attachment dictionary for idle/stationary suppression
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let info = attachments.first {
            if let rawStatus = info[.status] as? Int,
               let status = SCFrameStatus(rawValue: rawStatus) {
                switch status {
                case .complete:
                    break
                case .idle:
                    // Content and cursor unchanged: send at most one keepalive refresh every 500 ms
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let shouldSkip = lock.withLock { () -> Bool in
                        if nowNs - self.lastEmittedTimeNs < 500_000_000 {
                            self.stationarySkippedFrames &+= 1
                            return true
                        }
                        return false
                    }
                    if shouldSkip { return }
                case .blank, .suspended, .started, .stopped:
                    return
                @unknown default:
                    return
                }
            }

            if let dirtyRects = info[.dirtyRects] as? [NSDictionary], dirtyRects.isEmpty {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let shouldSkip = lock.withLock { () -> Bool in
                    if nowNs - self.lastEmittedTimeNs < 500_000_000 {
                        self.stationarySkippedFrames &+= 1
                        return true
                    }
                    return false
                }
                if shouldSkip { return }
            }
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSec = pts.isValid ? CMTimeGetSeconds(pts) : Double(nowNs) * 1e-9
        let ioSurfaceBacked = CVPixelBufferGetIOSurface(pixelBuffer) != nil
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)

        let callback = lock.withLock { () -> (@Sendable (CapturedFrameSample) -> Void)? in
            self.lastEmittedTimeNs = nowNs
            self.deliveredFrames &+= 1
            return self.onFrameCaptured
        }

        callback?(CapturedFrameSample(
            sampleBuffer: sampleBuffer,
            pixelBuffer: pixelBuffer,
            presentationTimeSeconds: ptsSec,
            captureTimestampUs: nowNs / 1_000,
            isIOSurfaceBacked: ioSurfaceBacked,
            contentWidth: w,
            contentHeight: h
        ))
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let cb = lock.withLock { () -> (@Sendable (Error?) -> Void)? in
            self.isCapturing = false
            self.stream = nil
            return self.onStreamStopped
        }
        cb?(error)
    }

    // MARK: - Helpers & Sleep/Wake Handling

    private static func makeSCStreamConfiguration(from config: CaptureConfiguration) -> SCStreamConfiguration {
        let sc = SCStreamConfiguration()
        sc.width = config.streamWidth
        sc.height = config.streamHeight
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.targetFPS))
        sc.queueDepth = config.queueDepth
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // Hardware-native NV12
        sc.showsCursor = config.showsCursor
        sc.colorSpaceName = CGColorSpace.itur_709
        sc.capturesAudio = false
        return sc
    }

    private func installWorkspaceObservers() {
        removeWorkspaceObservers()
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let cb = self.lock.withLock { self.onStreamStopped }
            cb?(nil)
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let cfg = self.lock.withLock { self.currentConfig }
            if let cfg {
                Task { try? await self.startCapture(config: cfg) }
            }
        }
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        if let sleepObserver { nc.removeObserver(sleepObserver) }
        if let wakeObserver { nc.removeObserver(wakeObserver) }
        sleepObserver = nil
        wakeObserver = nil
    }
}
