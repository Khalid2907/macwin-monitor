import SwiftUI
import WirelessDisplayCore

public struct SenderMainView: View {
    @ObservedObject var session: SenderSessionManager
    @State private var manualHostInput: String = ""
    @State private var manualPortInput: String = "49820"
    @State private var pinInput: String = ""

    public init(session: SenderSessionManager) {
        self.session = session
    }

    public var body: some View {
        NavigationSplitView {
            receiverSidebar
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 340)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionHeaderCard
                    displayPlaneCard
                    qualityAndEncodingCard
                    liveDiagnosticsCard
                    trustedDevicesCard
                }
                .padding(20)
            }
        }
        .frame(minWidth: 820, minHeight: 600)
        .onAppear {
            session.startDiscovery()
        }
        .sheet(isPresented: $session.requiresPinPrompt) {
            pairingPinSheet
        }
    }

    // MARK: - Sidebar (Discovery & Manual Entry)

    private var receiverSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Receivers on LAN")
                    .font(.headline)
                Spacer()
                Button {
                    session.startDiscovery()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh Bonjour/mDNS discovery")
            }
            .padding([.horizontal, .top], 12)

            List(selection: $session.selectedReceiver) {
                if session.discoveredReceivers.isEmpty {
                    Text("Searching `_wirelessdisplay._tcp.local.`…")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    ForEach(session.discoveredReceivers) { receiver in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Image(systemName: "display")
                                Text(receiver.displayName)
                                    .fontWeight(.medium)
                            }
                            Text(receiver.endpointDescription)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .tag(receiver)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Manual IP Connection")
                    .font(.caption)
                    .fontWeight(.semibold)
                HStack(spacing: 6) {
                    TextField("192.168.1.50", text: $manualHostInput)
                        .textFieldStyle(.roundedBorder)
                    TextField("Port", text: $manualPortInput)
                        .frame(width: 62)
                        .textFieldStyle(.roundedBorder)
                }
                Button("Add Receiver") {
                    let port = UInt16(manualPortInput) ?? 49820
                    session.addManualTarget(host: manualHostInput, port: port)
                    manualHostInput = ""
                }
                .disabled(manualHostInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
    }

    // MARK: - Detail Cards

    private var connectionHeaderCard: some View {
        GroupBox {
            HStack(spacing: 16) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 12, height: 12)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Status: \(session.connectionState.rawValue)")
                        .font(.title3)
                        .fontWeight(.semibold)
                    if let err = session.lastErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let target = session.selectedReceiver {
                        Text("Target: \(target.displayName) (\(target.endpointDescription))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Select a Windows receiver on your local network to extend your desktop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if session.connectionState.isActiveMediaSession || session.connectionState == .connecting || session.connectionState == .reconnecting {
                    Button("Disconnect", role: .destructive) {
                        session.disconnectSession()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Connect Extended Display") {
                        if let receiver = session.selectedReceiver {
                            session.connect(to: receiver)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.selectedReceiver == nil)
                }
            }
            .padding(6)
        }
    }

    private var displayPlaneCard: some View {
        GroupBox("Extended Display Configuration") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Virtual Display Provider:", selection: Binding(
                    get: { session.selectedProviderKind },
                    set: { kind in Task { await session.switchDisplayProvider(kind) } }
                )) {
                    ForEach(DisplayProviderKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }

                Text(session.selectedProviderKind.complianceNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 16) {
                    Picker("Arrangement:", selection: $session.preferredArrangement) {
                        ForEach(DisplayArrangement.allCases, id: \.self) { arr in
                            Text(arr.rawValue.capitalized).tag(arr)
                        }
                    }
                    .frame(maxWidth: 240)

                    Picker("Desktop Mode:", selection: $session.preferredDesktopMode) {
                        ForEach(session.availableDesktopModes) { mode in
                            Text("\(mode.width)×\(mode.height) @ \(Int(mode.refreshRate)) Hz")
                                .tag(mode)
                        }
                    }
                    .frame(maxWidth: 280)

                    Spacer()

                    Button("Open macOS Display Settings…") {
                        session.displayManager.openSystemDisplaySettings()
                    }
                }

                HStack {
                    Label(
                        session.displayState.displayID.map { "Display ID: \($0)" } ?? "Display Inactive",
                        systemImage: "rectangle.on.rectangle"
                    )
                    .font(.caption)
                    Spacer()
                    Text(session.displayState.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var qualityAndEncodingCard: some View {
        GroupBox("Stream Quality & Hardware VideoToolbox Encoder") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Automatic Network & Hardware Quality Adaptation", isOn: $session.automaticQualityEnabled)

                HStack(spacing: 16) {
                    Picker("Quality Profile:", selection: Binding(
                        get: { session.selectedQualityProfile },
                        set: { prof in session.applyManualQualityProfile(prof) }
                    )) {
                        ForEach(QualityProfileSpec.allProfiles, id: \.id) { spec in
                            Text(spec.displayName).tag(spec.id)
                        }
                    }
                    .disabled(session.automaticQualityEnabled)

                    HStack(spacing: 6) {
                        Image(systemName: session.diagnostics.hardwareEncoderActive ? "checkmark.seal.fill" : "cpu")
                            .foregroundStyle(session.diagnostics.hardwareEncoderActive ? .green : .secondary)
                        Text(session.diagnostics.hardwareEncoderActive
                             ? "Apple Silicon H.264 HW Active"
                             : "HW Encoder Standby")
                            .font(.caption)
                    }
                }
            }
            .padding(6)
        }
    }

    private var liveDiagnosticsCard: some View {
        GroupBox("Live Telemetry & Performance") {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    metricCell("Encoded Rate", String(format: "%.1f FPS", session.diagnostics.encodedFPS))
                    metricCell("Stream Bitrate", String(format: "%.2f Mbps", session.diagnostics.currentBitrateMbps))
                    metricCell("Encode (p50 / p95)", String(
                        format: "%.1f / %.1f ms",
                        session.diagnostics.encodeLatency.medianMs,
                        session.diagnostics.encodeLatency.p95Ms
                    ))
                    metricCell("Est. E2E (p50 / p95)", String(
                        format: "%.1f / %.1f ms",
                        session.diagnostics.estimatedEndToEndLatency.medianMs,
                        session.diagnostics.estimatedEndToEndLatency.p95Ms
                    ))
                }
                GridRow {
                    metricCell("Network RTT / Jitter", String(
                        format: "%.1f / %.1f ms",
                        session.diagnostics.rttLatency.medianMs,
                        session.diagnostics.jitterMs
                    ))
                    metricCell("Packet Loss", String(format: "%.2f%%", session.diagnostics.packetLossRatio * 100.0))
                    metricCell("Sender CPU / RAM", String(
                        format: "%.1f%% / %.0f MB",
                        session.diagnostics.processCpuPercentOfSystem,
                        session.diagnostics.residentMemoryMB
                    ))
                    metricCell("Stationary Skipped", "\(session.diagnostics.stationaryFramesSkipped)")
                }
            }
            .padding(6)
        }
    }

    private var trustedDevicesCard: some View {
        GroupBox("Trusted Paired Windows Receivers") {
            VStack(alignment: .leading, spacing: 8) {
                if session.trustedPeers.isEmpty {
                    Text("No paired devices saved in macOS Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.trustedPeers) { peer in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(peer.displayName).fontWeight(.medium)
                                Text("Fingerprint ID: \(peer.deviceId) · Paired: \(peer.pairedAtISO8601)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Revoke", role: .destructive) {
                                session.revokeTrust(deviceId: peer.deviceId)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private var pairingPinSheet: some View {
        VStack(spacing: 14) {
            Text("Pair with \(session.pendingPinReceiverName)")
                .font(.headline)
            Text("Enter the 6-digit PIN currently shown on the Windows Receiver window.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("000000", text: $pinInput)
                .font(.system(.title2, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(width: 160)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) {
                    pinInput = ""
                    session.requiresPinPrompt = false
                    session.disconnectSession()
                }
                Button("Verify & Pair") {
                    let submitted = pinInput
                    pinInput = ""
                    session.submitPairingPin(submitted)
                }
                .buttonStyle(.borderedProminent)
                .disabled(pinInput.count != 6)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private func metricCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.callout, design: .monospaced))
                .fontWeight(.medium)
        }
    }

    private var statusColor: Color {
        switch session.connectionState {
        case .streaming: return .green
        case .degraded, .reconnecting, .connecting, .pairing: return .orange
        case .discovering, .idle: return .blue
        case .disconnected: return .red
        }
    }
}
