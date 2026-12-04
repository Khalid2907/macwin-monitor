import Foundation
import CoreGraphics
import Network
import Combine

/// Main-actor observable session coordinator that keeps all media, encoding, and socket I/O off the UI thread
/// while publishing live connection, virtual-display, pairing, and diagnostic telemetry to SwiftUI.
@MainActor
public final class SenderSessionManager: ObservableObject {
    @Published public private(set) var connectionState: SessionConnectionState = .idle
    @Published public private(set) var discoveredReceivers: [DiscoveredReceiver] = []
    @Published public var selectedReceiver: DiscoveredReceiver?
    @Published public private(set) var trustedPeers: [TrustedPeerRecord] = []

    @Published public var selectedProviderKind: DisplayProviderKind = .betterDisplay
    @Published public var preferredDesktopMode: DisplayModeSpec = .fullHD60
    @Published public var preferredArrangement: DisplayArrangement = .right
    @Published public private(set) var displayState: VirtualDisplayState
    @Published public private(set) var availableDesktopModes: [DisplayModeSpec] = [.qhd60, .fullHD60, .hd60]

    @Published public var automaticQualityEnabled: Bool = true {
        didSet { qualityController.automaticMode = automaticQualityEnabled }
    }
    @Published public var selectedQualityProfile: QualityProfileID = .recommended
    @Published public var windowRecoveryTimeoutSeconds: Double = 60.0

    @Published public var requiresPinPrompt: Bool = false
    @Published public var pendingPinReceiverName: String = ""
    @Published public var lastErrorMessage: String?
    @Published public private(set) var diagnostics: LiveDiagnosticsSnapshot = .empty
    @Published public private(set) var activeSessionConfig: SessionConfigMessage?

    public let displayManager: VirtualDisplayManager
    public let trustStore: TrustStoreBackend
    private let discoveryService = BonjourDiscoveryService()
    private let captureEngine = ScreenCaptureEngine()
    private let videoEncoder = HardwareVideoEncoder()
    private let mediaTransport = WebRTCMediaTransport()
    private let qualityController = AdaptiveQualityController()
    private let diagnosticsCollector = PipelineDiagnosticsCollector()
    private let signalingClient: EncryptedSignalingClient

    private var stateMachine = ConnectionStateMachine()
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.wirelessdisplay.pathmonitor", qos: .utility)

    private var heartbeatTask: Task<Void, Never>?
    private var diagnosticsTimerTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var windowRecoveryTask: Task<Void, Never>?

    private var lastPongReceivedTime: Double = CFAbsoluteTimeGetCurrent()
    private var heartbeatSeq: UInt64 = 0
    private var remoteDtlsFingerprint: String?
    private var displayListenerToken: UUID?

    public init(
        displayManager: VirtualDisplayManager = VirtualDisplayManager(),
        trustStore: TrustStoreBackend = KeychainTrustStore()
    ) {
        self.displayManager = displayManager
        self.trustStore = trustStore
        self.signalingClient = EncryptedSignalingClient(trustStore: trustStore)
        self.displayState = displayManager.currentState()
        self.trustedPeers = trustStore.listTrustedPeers()

        wireCallbacks()
        startDiagnosticsRefreshLoop()
        startNetworkPathMonitor()
    }

    public func startDiscovery() {
        setState(.discovering)
        discoveryService.startBrowsing()
    }

    public func stopDiscovery() {
        discoveryService.stopBrowsing()
        if connectionState == .discovering {
            setState(.idle)
        }
    }

    public func addManualTarget(host: String, port: UInt16 = 49820) {
        if let added = discoveryService.addManualReceiver(host: host, port: port) {
            selectedReceiver = added
        }
    }

    public func revokeTrust(deviceId: String) {
        try? trustStore.revokeTrustedPeer(deviceId: deviceId)
        trustedPeers = trustStore.listTrustedPeers()
    }

    public func applyManualQualityProfile(_ profile: QualityProfileID) {
        selectedQualityProfile = profile
        automaticQualityEnabled = false
        let decision = qualityController.setManualProfile(profile)
        Task { await applyQualityDecision(decision) }
    }

    public func switchDisplayProvider(_ kind: DisplayProviderKind) async {
        do {
            try await displayManager.selectProvider(kind)
            selectedProviderKind = kind
            displayState = displayManager.currentState()
            availableDesktopModes = displayManager.availableModes()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func connect(to receiver: DiscoveredReceiver) {
        selectedReceiver = receiver
        lastErrorMessage = nil
        reconnectTask?.cancel()
        windowRecoveryTask?.cancel()

        Task {
            await performConnectionAttempt(receiver: receiver, isReconnect: false)
        }
    }

    public func submitPairingPin(_ pin: String) {
        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6 else {
            lastErrorMessage = "Pairing PIN must be 6 digits."
            return
        }
        Task {
            do {
                _ = try await signalingClient.completePinPairing(pin: trimmed)
                trustedPeers = trustStore.listTrustedPeers()
                requiresPinPrompt = false
                setState(.connecting)
            } catch {
                lastErrorMessage = error.localizedDescription
                requiresPinPrompt = false
                setState(.disconnected)
            }
        }
    }

    public func disconnectSession() {
        reconnectTask?.cancel()
        windowRecoveryTask?.cancel()
        heartbeatTask?.cancel()
        signalingClient.disconnect()
        mediaTransport.close()

        Task {
            await captureEngine.stopCapture()
            videoEncoder.invalidate()
            await displayManager.releaseExtendedDisplay()
            displayState = displayManager.currentState()
            setState(.disconnected)
        }
    }

    // MARK: - Connection, Negotiation & Streaming Pipeline

    private func performConnectionAttempt(receiver: DiscoveredReceiver, isReconnect: Bool) async {
        do {
            if !isReconnect {
                setState(.connecting)
            }
            let (alreadyTrusted, serverHello) = try await signalingClient.connectAndNegotiateTrust(
                endpoint: receiver.nwEndpoint
            )
            if !alreadyTrusted {
                pendingPinReceiverName = serverHello.receiverName
                requiresPinPrompt = true
                setState(.pairing)
                return
            }
            setState(.connecting)
        } catch {
            lastErrorMessage = error.localizedDescription
            if isReconnect {
                scheduleAutomaticReconnect()
            } else {
                setState(.disconnected)
            }
        }
    }

    private func handleIncomingControlMessage(type: String, payload: Data) async {
        let decoder = JSONDecoder()
        switch type {
        case "receiver_capabilities":
            guard let caps = try? decoder.decode(ReceiverCapabilitiesMessage.self, from: payload) else { return }
            await startMediaPipelineWithReceiverCapabilities(caps)

        case "sdp_answer":
            guard let msg = try? decoder.decode(SignalingSDPMessage.self, from: payload) else { return }
            if let expectedFp = msg.dtlsFingerprintSha256,
               let sdpFp = WebRTCMediaTransport.extractDTLSFingerprint(fromSDP: msg.sdp),
               expectedFp.caseInsensitiveCompare(sdpFp) != .orderedSame {
                lastErrorMessage = "DTLS-SRTP fingerprint mismatch; aborting session."
                disconnectSession()
                return
            }
            remoteDtlsFingerprint = msg.dtlsFingerprintSha256
            _ = mediaTransport.setRemoteDescription(sdp: msg.sdp, type: "answer")

        case "ice_candidate":
            guard let cand = try? decoder.decode(SignalingCandidateMessage.self, from: payload) else { return }
            _ = mediaTransport.addRemoteCandidate(cand.candidate, mid: cand.mid)

        case "heartbeat":
            guard let hb = try? decoder.decode(HeartbeatMessage.self, from: payload) else { return }
            let nowUs = UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000.0)
            lastPongReceivedTime = CFAbsoluteTimeGetCurrent()
            if hb.echoReceiverTimestampUs > 0 && nowUs >= hb.echoReceiverTimestampUs {
                let rttMs = Double(nowUs - hb.echoReceiverTimestampUs) / 1000.0
                let skipped = captureEngine.statistics().skippedStationary
                diagnosticsCollector.recordReceiverTelemetry(
                    rttMs: rttMs,
                    jitterMs: diagnostics.jitterMs,
                    packetLossRatio: diagnostics.packetLossRatio,
                    decodeMs: diagnostics.receiverDecodeMs,
                    renderMs: diagnostics.receiverRenderMs,
                    droppedQueueFrames: diagnostics.droppedFrames,
                    hwDecoderActive: diagnostics.receiverHardwareDecoderActive,
                    stationarySkippedFrames: skipped
                )
            }

        case "telemetry_report":
            guard let report = try? decoder.decode(TelemetryReportMessage.self, from: payload) else { return }
            handleReceiverTelemetry(report)

        case "keyframe_request":
            videoEncoder.requestImmediateKeyframe()

        default:
            break
        }
    }

    private func startMediaPipelineWithReceiverCapabilities(_ caps: ReceiverCapabilitiesMessage) async {
        do {
            // 1. Establish or reuse the genuine secondary virtual/extended display
            let displayID: CGDirectDisplayID
            if let existingID = displayManager.activeProvider.getDisplayID() {
                displayID = existingID
            } else {
                let vdConfig = VirtualDisplayConfig(
                    name: "Wireless Extended Display",
                    preferredMode: preferredDesktopMode,
                    arrangement: preferredArrangement
                )
                displayID = try await displayManager.establishExtendedDisplay(config: vdConfig)
            }
            displayState = displayManager.currentState()
            availableDesktopModes = displayManager.availableModes()

            // 2. Intersect receiver decode capabilities with AdaptiveQualityController
            let decision = qualityController.applyReceiverCapabilityCeiling(
                hardwareDecodeSupported: caps.hardwareH264Decode,
                maxWidth: caps.maxDecodeWidth,
                maxHeight: caps.maxDecodeHeight,
                maxFPS: caps.maxDecodeFps
            )
            selectedQualityProfile = decision.profile.id

            let chosenProfile: H264ProfileSpec
            if caps.supportedH264Profiles.contains("High") {
                chosenProfile = .high
            } else if caps.supportedH264Profiles.contains("Main") {
                chosenProfile = .main
            } else {
                chosenProfile = .constrainedBaseline
            }

            // 3. Configure Apple Silicon Hardware VideoToolbox H.264 Encoder
            try videoEncoder.configure(EncoderConfiguration(
                width: decision.profile.streamWidth,
                height: decision.profile.streamHeight,
                fps: decision.profile.fps,
                targetBitrateBps: decision.targetBitrateBps,
                keyframeIntervalSeconds: decision.profile.keyframeIntervalSec,
                profile: chosenProfile
            ))

            // 4. Send SessionConfig over encrypted signaling
            let sessionCfg = SessionConfigMessage(
                sessionId: UUID().uuidString,
                virtualDesktopWidth: preferredDesktopMode.width,
                virtualDesktopHeight: preferredDesktopMode.height,
                streamWidth: decision.profile.streamWidth,
                streamHeight: decision.profile.streamHeight,
                targetFps: decision.profile.fps,
                h264Profile: chosenProfile.rawValue,
                h264Level: caps.maxH264Level,
                targetBitrateBps: decision.targetBitrateBps,
                keyframeIntervalSec: decision.profile.keyframeIntervalSec
            )
            activeSessionConfig = sessionCfg
            try await signalingClient.sendEncryptedCodable(sessionCfg)

            // 5. Start WebRTC transport & offer SDP with pinned DTLS fingerprint
            try mediaTransport.startSender(profileLevelID: chosenProfile.sdpProfileLevelID)
            _ = mediaTransport.initiateLocalOffer()

            // 6. Start ScreenCaptureKit strictly on secondary `displayID`
            try await captureEngine.startCapture(config: CaptureConfiguration(
                displayID: displayID,
                streamWidth: decision.profile.streamWidth,
                streamHeight: decision.profile.streamHeight,
                targetFPS: decision.profile.fps,
                queueDepth: 3,
                showsCursor: true,
                allowPrimaryDisplayCapture: false
            ))

            startHeartbeatMonitor()
        } catch {
            lastErrorMessage = error.localizedDescription
            setState(.disconnected)
        }
    }

    private func handleReceiverTelemetry(_ report: TelemetryReportMessage) {
        let totalExpected = max(1, report.framesReceived + report.packetsLost)
        let lossRatio = Double(report.packetsLost) / Double(totalExpected)
        let skipped = captureEngine.statistics().skippedStationary

        diagnosticsCollector.recordReceiverTelemetry(
            rttMs: report.rttMs,
            jitterMs: report.jitterMs,
            packetLossRatio: lossRatio,
            decodeMs: report.avgDecodeTimeMs,
            renderMs: report.avgRenderTimeMs,
            droppedQueueFrames: report.framesDroppedQueue,
            hwDecoderActive: report.usingHardwareDecoder,
            stationarySkippedFrames: skipped
        )

        if report.requestKeyframe {
            videoEncoder.requestImmediateKeyframe()
        }

        let thermalState = ProcessInfo.processInfo.thermalState
        let isThermalConstrained = (thermalState == .serious || thermalState == .critical)
        let encodeMed = diagnosticsCollector.snapshot().encodeLatency.medianMs

        let decision = qualityController.evaluate(sample: QualityTelemetrySample(
            timestampSec: CFAbsoluteTimeGetCurrent(),
            packetLossRatio: lossRatio,
            rttMs: report.rttMs,
            jitterMs: report.jitterMs,
            encodeTimeMs: encodeMed,
            decodeTimeMs: report.avgDecodeTimeMs,
            renderTimeMs: report.avgRenderTimeMs,
            receiverQueueDepth: report.queueDepth,
            receiverCpuPercent: report.cpuUsagePercent,
            thermalSeriousOrCritical: isThermalConstrained
        ))

        if decision.isDegradedNetwork && connectionState == .streaming {
            setState(.degraded)
        } else if !decision.isDegradedNetwork && connectionState == .degraded {
            setState(.streaming)
        }

        if decision.profileChanged || decision.bitrateChanged || decision.requestKeyframe {
            Task { await applyQualityDecision(decision) }
        }
    }

    private func applyQualityDecision(_ decision: QualityAdaptationDecision) async {
        selectedQualityProfile = decision.profile.id
        if decision.profileChanged {
            // Reconfigure capture scaling & encoder geometry WITHOUT mutating virtual desktop resolution!
            try? await captureEngine.updateStreamParameters(
                streamWidth: decision.profile.streamWidth,
                streamHeight: decision.profile.streamHeight,
                targetFPS: decision.profile.fps
            )
            try? videoEncoder.configure(EncoderConfiguration(
                width: decision.profile.streamWidth,
                height: decision.profile.streamHeight,
                fps: decision.profile.fps,
                targetBitrateBps: decision.targetBitrateBps,
                keyframeIntervalSeconds: decision.profile.keyframeIntervalSec,
                profile: .high
            ))
        } else if decision.bitrateChanged {
            videoEncoder.updateBitrate(bps: decision.targetBitrateBps)
        }
        if decision.requestKeyframe {
            videoEncoder.requestImmediateKeyframe()
        }
    }

    // MARK: - Heartbeat, Fault Recovery & Reconnection

    private func startHeartbeatMonitor() {
        heartbeatTask?.cancel()
        lastPongReceivedTime = CFAbsoluteTimeGetCurrent()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { break }
                guard self.connectionState.isActiveMediaSession else { continue }

                let now = CFAbsoluteTimeGetCurrent()
                if (now - self.lastPongReceivedTime) > 3.5 {
                    self.scheduleAutomaticReconnect()
                    break
                }

                self.heartbeatSeq &+= 1
                let hb = HeartbeatMessage(
                    seq: self.heartbeatSeq,
                    senderTimestampUs: UInt64(now * 1_000_000.0)
                )
                try? await self.signalingClient.sendEncryptedCodable(hb)
            }
        }
    }

    private func scheduleAutomaticReconnect() {
        guard connectionState != .disconnected && connectionState != .idle else { return }
        setState(.reconnecting)

        heartbeatTask?.cancel()
        signalingClient.disconnect()
        mediaTransport.close()
        Task { await captureEngine.stopCapture() }

        // Keep virtual display alive during transient network drops up to `windowRecoveryTimeoutSeconds`
        if windowRecoveryTask == nil {
            let timeoutNs = UInt64(max(5.0, windowRecoveryTimeoutSeconds) * 1_000_000_000.0)
            windowRecoveryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled, let self else { return }
                if self.connectionState == .reconnecting {
                    await self.displayManager.recoverWindowsAndRestoreConfiguration()
                    self.displayState = self.displayManager.currentState()
                    self.setState(.disconnected)
                }
            }
        }

        let attempt = max(1, stateMachine.reconnectAttempt)
        let delaySec = ConnectionStateMachine.backoffDelaySeconds(forAttempt: attempt)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000.0))
            guard !Task.isCancelled, let self, let target = self.selectedReceiver else { return }
            await self.performConnectionAttempt(receiver: target, isReconnect: true)
        }
    }

    // MARK: - Wiring & Background Monitors

    private func wireCallbacks() {
        discoveryService.onDevicesUpdated = { [weak self] list in
            Task { @MainActor [weak self] in
                self?.discoveredReceivers = list
            }
        }

        displayListenerToken = displayManager.addListener { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.displayState = self.displayManager.currentState()
                if case let .modeChanged(_, newMode) = event {
                    self.preferredDesktopMode = newMode
                    // Keep capture pipeline synchronized if user changes mode in macOS System Settings -> Displays
                    if self.connectionState.isActiveMediaSession {
                        let q = self.qualityController.currentState().profile
                        try? await self.captureEngine.updateStreamParameters(
                            streamWidth: q.streamWidth,
                            streamHeight: q.streamHeight,
                            targetFPS: q.fps
                        )
                    }
                }
            }
        }

        captureEngine.onFrameCaptured = { [weak self] sample in
            guard let self else { return }
            self.videoEncoder.encode(
                pixelBuffer: sample.pixelBuffer,
                presentationTimeSeconds: sample.presentationTimeSeconds
            )
        }

        videoEncoder.onEncodedAnnexBFrame = { [weak self] annexBBuffer, _, ptsUs, encodeMs in
            guard let self else { return }
            _ = self.mediaTransport.sendAnnexBFrame(annexBBuffer, timestampUs: ptsUs)
            self.diagnosticsCollector.recordEncodedFrame(
                byteCount: annexBBuffer.count,
                encodeMs: encodeMs,
                hwActive: self.videoEncoder.isUsingHardwareEncoder
            )
        }

        mediaTransport.onLocalDescription = { [weak self] sdp, type in
            guard let self else { return }
            let fp = WebRTCMediaTransport.extractDTLSFingerprint(fromSDP: sdp)
            let msg = SignalingSDPMessage(type: "sdp_\(type)", sdp: sdp, dtlsFingerprintSha256: fp)
            Task { try? await self.signalingClient.sendEncryptedCodable(msg) }
        }

        mediaTransport.onLocalCandidate = { [weak self] cand, mid in
            guard let self else { return }
            let msg = SignalingCandidateMessage(candidate: cand, mid: mid)
            Task { try? await self.signalingClient.sendEncryptedCodable(msg) }
        }

        mediaTransport.onStateChanged = { [weak self] peerState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch peerState {
                case .connected:
                    self.windowRecoveryTask?.cancel()
                    self.windowRecoveryTask = nil
                    self.videoEncoder.requestImmediateKeyframe()
                    self.setState(.streaming)
                case .failed, .disconnected:
                    if self.connectionState.isActiveMediaSession {
                        self.scheduleAutomaticReconnect()
                    }
                default:
                    break
                }
            }
        }

        mediaTransport.onKeyframeRequestedPLI = { [weak self] in
            self?.videoEncoder.requestImmediateKeyframe()
        }

        mediaTransport.onControlDataReceived = { [weak self] data in
            guard let self,
                  let report = try? JSONDecoder().decode(TelemetryReportMessage.self, from: data) else { return }
            Task { @MainActor [weak self] in
                self?.handleReceiverTelemetry(report)
            }
        }

        signalingClient.onControlMessage = { [weak self] type, payload in
            Task { @MainActor [weak self] in
                await self?.handleIncomingControlMessage(type: type, payload: payload)
            }
        }

        signalingClient.onDisconnected = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.connectionState.isActiveMediaSession {
                    self.scheduleAutomaticReconnect()
                }
            }
        }
    }

    private func startDiagnosticsRefreshLoop() {
        diagnosticsTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { break }
                self.diagnostics = self.diagnosticsCollector.snapshot()
            }
        }
    }

    private func startNetworkPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.connectionState == .reconnecting, let target = self.selectedReceiver {
                    self.reconnectTask?.cancel()
                    await self.performConnectionAttempt(receiver: target, isReconnect: true)
                }
            }
        }
        monitor.start(queue: pathQueue)
        self.pathMonitor = monitor
    }

    private func setState(_ next: SessionConnectionState) {
        try? stateMachine.transition(to: next)
        connectionState = stateMachine.state
    }
}
