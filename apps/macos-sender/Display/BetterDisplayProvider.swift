import Foundation
import CoreGraphics

/// Provider A: Integrates with a user-installed BetterDisplay instance via its documented
/// `betterdisplaycli` command-line interface (or adopts an existing user-created BetterDisplay virtual screen).
///
/// Compliance & Licensing Note:
/// - Does NOT bundle or redistribute BetterDisplay binaries.
/// - Creating virtual screens via BetterDisplay requires BetterDisplay Pro after its trial period.
public final class BetterDisplayProvider: VirtualDisplayProvider, @unchecked Sendable {
    public let providerKind: DisplayProviderKind = .betterDisplay

    private let lock = NSLock()
    private var activeDisplayID: CGDirectDisplayID?
    private var createdByUs: Bool = false
    private var virtualScreenName: String = "WirelessDisplayExt"
    private var lifecycle: VirtualDisplayLifecycle = .inactive
    private var statusMessage: String = "Ready"
    private var observers: [UUID: @Sendable (DisplayChangeEvent) -> Void] = [:]

    private static let candidateCLIPaths: [String] = [
        "/usr/local/bin/betterdisplaycli",
        "/opt/homebrew/bin/betterdisplaycli",
        (NSHomeDirectory() as NSString).appendingPathComponent("bin/betterdisplaycli"),
        "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
    ]

    public init() {}

    public static func locateCLIExecutable() -> String? {
        let fm = FileManager.default
        for path in candidateCLIPaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    public static var isBetterDisplayAppInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Applications/BetterDisplay.app")
    }

    public var isAvailable: Bool {
        Self.locateCLIExecutable() != nil || Self.isBetterDisplayAppInstalled
    }

    public func createDisplay(config: VirtualDisplayConfig) async throws -> CGDirectDisplayID {
        let beforeIDs = Set(CoreGraphicsDisplayHelper.secondaryDisplays().map(\.displayID))

        // 1. If CLI is available, create or connect the named virtual screen.
        if let cliPath = Self.locateCLIExecutable() {
            lock.withLock {
                self.lifecycle = .creating
                self.virtualScreenName = config.name.replacingOccurrences(of: "\"", with: "")
                self.statusMessage = "Connecting BetterDisplay virtual screen..."
            }

            let aspect = Self.reducedAspectRatio(width: config.preferredMode.width, height: config.preferredMode.height)

            // Attempt connecting an existing definition first; if absent, create it.
            let connectRes = try? await Self.runCLI(
                executable: cliPath,
                arguments: ["set", "-name=\(virtualScreenName)", "-connected=on"]
            )

            if connectRes == nil || connectRes?.exitCode != 0 {
                _ = try await Self.runCLI(
                    executable: cliPath,
                    arguments: [
                        "create",
                        "-devicetype=virtualscreen",
                        "-virtualscreenname=\(virtualScreenName)",
                        "-aspectWidth=\(aspect.w)",
                        "-aspectHeight=\(aspect.h)"
                    ]
                )
                _ = try await Self.runCLI(
                    executable: cliPath,
                    arguments: ["set", "-name=\(virtualScreenName)", "-connected=on"]
                )
                lock.withLock { self.createdByUs = true }
            }

            // Poll up to 2.5s for WindowServer to register the new CGDirectDisplayID
            for _ in 0..<25 {
                try await Task.sleep(nanoseconds: 100_000_000)
                let currentSecondaries = CoreGraphicsDisplayHelper.secondaryDisplays()
                if let newDisp = currentSecondaries.first(where: { !beforeIDs.contains($0.displayID) }) ?? currentSecondaries.first {
                    try? CoreGraphicsDisplayHelper.configureExtendedArrangement(
                        secondaryID: newDisp.displayID,
                        arrangement: config.arrangement
                    )
                    try? CoreGraphicsDisplayHelper.applyDisplayMode(config.preferredMode, to: newDisp.displayID)

                    let finalMode = Self.currentModeSpec(for: newDisp.displayID) ?? config.preferredMode
                    let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
                        self.activeDisplayID = newDisp.displayID
                        self.lifecycle = .active
                        self.statusMessage = "Connected via BetterDisplay (Display ID \(newDisp.displayID))"
                        return Array(self.observers.values)
                    }
                    handlers.forEach { $0(.created(newDisp.displayID, finalMode)) }
                    return newDisp.displayID
                }
            }
        }

        // 2. Fallback: adopt an already-connected user-created virtual display if BetterDisplay.app is running.
        if Self.isBetterDisplayAppInstalled, let existing = CoreGraphicsDisplayHelper.secondaryDisplays().first {
            try CoreGraphicsDisplayHelper.configureExtendedArrangement(
                secondaryID: existing.displayID,
                arrangement: config.arrangement
            )
            try? CoreGraphicsDisplayHelper.applyDisplayMode(config.preferredMode, to: existing.displayID)
            let mode = Self.currentModeSpec(for: existing.displayID) ?? config.preferredMode
            let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
                self.activeDisplayID = existing.displayID
                self.createdByUs = false
                self.lifecycle = .active
                self.statusMessage = "Adopted user-created virtual display (ID \(existing.displayID))"
                return Array(self.observers.values)
            }
            handlers.forEach { $0(.created(existing.displayID, mode)) }
            return existing.displayID
        }

        lock.withLock {
            self.lifecycle = .error
            self.statusMessage = "BetterDisplay CLI not found"
        }
        throw VirtualDisplayError.providerUnavailable(
            "Install BetterDisplay and enable CLI access (Settings → Application → Integration → Install CLI Tool), or create a virtual screen manually."
        )
    }

    public func destroyDisplay() async throws {
        let (dispID, name, shouldDisconnect) = lock.withLock {
            (self.activeDisplayID, self.virtualScreenName, self.activeDisplayID != nil)
        }
        if shouldDisconnect, let cliPath = Self.locateCLIExecutable() {
            _ = try? await Self.runCLI(
                executable: cliPath,
                arguments: ["set", "-name=\(name)", "-connected=off"]
            )
        }
        let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
            self.activeDisplayID = nil
            self.lifecycle = .inactive
            self.statusMessage = "Disconnected"
            return Array(self.observers.values)
        }
        handlers.forEach { $0(.destroyed(dispID)) }
    }

    public func getDisplayID() -> CGDirectDisplayID? {
        lock.withLock { activeDisplayID }
    }

    public func getAvailableModes() -> [DisplayModeSpec] {
        guard let id = getDisplayID() else {
            return [.qhd60, .fullHD60, .hd60]
        }
        let modes = CoreGraphicsDisplayHelper.availableModes(for: id)
        return modes.isEmpty ? [.fullHD60, .hd60] : modes
    }

    public func updateDisplayMode(_ mode: DisplayModeSpec) async throws {
        guard let id = getDisplayID() else {
            throw VirtualDisplayError.noSecondaryDisplayFound
        }
        if let cliPath = Self.locateCLIExecutable(), let modeNum = mode.backendModeNumber, modeNum >= 0 {
            _ = try? await Self.runCLI(
                executable: cliPath,
                arguments: ["set", "-name=\(virtualScreenName)", "-displaymodenumber=\(modeNum)"]
            )
        } else {
            try CoreGraphicsDisplayHelper.applyDisplayMode(mode, to: id)
        }
        let handlers = lock.withLock { Array(self.observers.values) }
        handlers.forEach { $0(.modeChanged(id, mode)) }
    }

    public func getDisplayState() -> VirtualDisplayState {
        lock.withLock {
            let bounds = activeDisplayID.map { CGDisplayBounds($0) }
            let isExtended = activeDisplayID.map { CGDisplayIsInMirrorSet($0) == 0 && CGDisplayIsMain($0) == 0 } ?? false
            let activeMode = activeDisplayID.flatMap { Self.currentModeSpec(for: $0) }
            return VirtualDisplayState(
                provider: .betterDisplay,
                lifecycle: lifecycle,
                displayID: activeDisplayID,
                activeMode: activeMode,
                bounds: bounds,
                isExtendedMode: isExtended,
                statusMessage: statusMessage
            )
        }
    }

    public func observeDisplayChanges(_ handler: @escaping @Sendable (DisplayChangeEvent) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: id) }
    }

    public func restoreDisplayConfiguration() async {
        try? await destroyDisplay()
        CGRestorePermanentDisplayConfiguration()
    }

    // MARK: - Helpers

    private static func currentModeSpec(for displayID: CGDirectDisplayID) -> DisplayModeSpec? {
        guard let m = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return DisplayModeSpec(
            width: m.width,
            height: m.height,
            refreshRate: m.refreshRate > 0 ? m.refreshRate : 60.0,
            hiDPI: m.pixelWidth > m.width,
            backendModeNumber: m.ioDisplayModeID
        )
    }

    private static func reducedAspectRatio(width: Int, height: Int) -> (w: Int, h: Int) {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let divisor = max(1, gcd(max(1, width), max(1, height)))
        return (width / divisor, height / divisor)
    }

    private struct CLIResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runCLI(executable: String, arguments: [String]) async throws -> CLIResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            process.terminationHandler = { proc in
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: CLIResult(
                    exitCode: proc.terminationStatus,
                    stdout: String(data: outData, encoding: .utf8) ?? "",
                    stderr: String(data: errData, encoding: .utf8) ?? ""
                ))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: VirtualDisplayError.commandExecutionFailed(error.localizedDescription))
            }
        }
    }
}
