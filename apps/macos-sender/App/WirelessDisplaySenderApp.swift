import SwiftUI
import WirelessDisplayCore

@main
struct WirelessDisplaySenderApp: App {
    @StateObject private var sessionManager = SenderSessionManager()

    var body: some Scene {
        WindowGroup("Wireless Extended Display") {
            SenderMainView(session: sessionManager)
        }

        MenuBarExtra("WirelessDisplay", systemImage: "display.2") {
            MenuBarControlView(session: sessionManager)
        }
    }
}
