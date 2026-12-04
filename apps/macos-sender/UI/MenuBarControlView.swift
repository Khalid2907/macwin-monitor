import SwiftUI
import WirelessDisplayCore

public struct MenuBarControlView: View {
    @ObservedObject var session: SenderSessionManager

    public init(session: SenderSessionManager) {
        self.session = session
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Wireless Extended Display")
                .font(.headline)

            Text("Status: \(session.connectionState.rawValue)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if session.connectionState.isActiveMediaSession {
                Text(String(
                    format: "%.0f FPS · %.1f Mbps · p50 %.1f ms",
                    session.diagnostics.encodedFPS,
                    session.diagnostics.currentBitrateMbps,
                    session.diagnostics.estimatedEndToEndLatency.medianMs
                ))
                .font(.system(.caption2, design: .monospaced))

                Button("Disconnect Extended Display") {
                    session.disconnectSession()
                }
            } else if !session.discoveredReceivers.isEmpty {
                Divider()
                ForEach(session.discoveredReceivers) { receiver in
                    Button("Connect to \(receiver.displayName)") {
                        session.connect(to: receiver)
                    }
                }
            }

            Divider()

            Button("macOS Display Settings…") {
                session.displayManager.openSystemDisplaySettings()
            }

            Button("Quit WirelessDisplay") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(8)
    }
}
