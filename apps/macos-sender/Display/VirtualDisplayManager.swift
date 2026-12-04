import Foundation
import CoreGraphics
import AppKit

/// Coordinates provider selection, secondary display creation, CoreGraphics reconfiguration monitoring,
/// temporary disconnect hold, and automatic window recovery back to the MacBook display.
public final class VirtualDisplayManager: @unchecked Sendable {
    private let lock = NSLock()
    private let providers: [DisplayProviderKind: VirtualDisplayProvider]
    private var selectedKind: DisplayProviderKind
    private var providerObserverToken: UUID?
    private var listeners: [UUID: @Sendable (DisplayChangeEvent) -> Void] = [:]
    private var reconfigRegistered = false

    public init(
        betterDisplay: VirtualDisplayProvider = BetterDisplayProvider(),
        experimental: VirtualDisplayProvider = ExperimentalCGVirtualDisplayProvider(),
        existingDisplay: VirtualDisplayProvider = ExistingDisplayProvider(),
        initialProvider: DisplayProviderKind = .betterDisplay
    ) {
        self.providers = [
            .betterDisplay: betterDisplay,
            .experimentalCGVirtualDisplay: experimental,
            .existingSecondaryDisplay: existingDisplay
        ]
        self.selectedKind = initialProvider
        bindActiveProviderObserver()
        registerCoreGraphicsCallback()
    }

    deinit {
        unregisterCoreGraphicsCallback()
    }

    public var activeProviderKind: DisplayProviderKind {
        lock.withLock { selectedKind }
    }

    public var activeProvider: VirtualDisplayProvider {
        lock.withLock { providers[selectedKind]! }
    }

    public func provider(for kind: DisplayProviderKind) -> VirtualDisplayProvider? {
        lock.withLock { providers[kind] }
    }

    public func selectProvider(_ kind: DisplayProviderKind) async throws {
        let previous = lock.withLock { selectedKind }
        if previous == kind { return }

        if activeProvider.getDisplayID() != nil {
            try await activeProvider.destroyDisplay()
        }
        lock.withLock { selectedKind = kind }
        bindActiveProviderObserver()
    }

    /// Establishes the secondary extended workspace, verifying that the resulting display is NOT the primary screen.
    public func establishExtendedDisplay(config: VirtualDisplayConfig) async throws -> CGDirectDisplayID {
        let displayID = try await activeProvider.createDisplay(config: config)
        guard CGDisplayIsMain(displayID) == 0 else {
            try? await activeProvider.destroyDisplay()
            throw VirtualDisplayError.creationFailed("Refusing to treat primary MacBook display as extended secondary display.")
        }
        return displayID
    }

    public func releaseExtendedDisplay() async {
        try? await activeProvider.destroyDisplay()
    }

    /// Recovers windows onto the built-in display and tears down the virtual display when a disconnect exceeds recovery timeout.
    public func recoverWindowsAndRestoreConfiguration() async {
        await activeProvider.restoreDisplayConfiguration()
    }

    public func currentState() -> VirtualDisplayState {
        activeProvider.getDisplayState()
    }

    public func availableModes() -> [DisplayModeSpec] {
        activeProvider.getAvailableModes()
    }

    public func updateMode(_ mode: DisplayModeSpec) async throws {
        try await activeProvider.updateDisplayMode(mode)
    }

    public func updateArrangement(_ arrangement: DisplayArrangement) throws {
        guard let displayID = activeProvider.getDisplayID() else {
            throw VirtualDisplayError.noSecondaryDisplayFound
        }
        try CoreGraphicsDisplayHelper.configureExtendedArrangement(secondaryID: displayID, arrangement: arrangement)
        notifyListeners(.arrangementChanged(displayID, CGDisplayBounds(displayID)))
    }

    public func addListener(_ handler: @escaping @Sendable (DisplayChangeEvent) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { listeners[id] = handler }
        return id
    }

    public func removeListener(_ id: UUID) {
        lock.withLock { _ = listeners.removeValue(forKey: id) }
    }

    /// Opens native macOS System Settings → Displays so the user can inspect/arrange displays natively.
    @MainActor
    public func openSystemDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Observation Plumbing

    private func bindActiveProviderObserver() {
        let (provider, oldToken) = lock.withLock { () -> (VirtualDisplayProvider, UUID?) in
            let p = providers[selectedKind]!
            let prev = providerObserverToken
            return (p, prev)
        }
        if let oldToken {
            for p in providers.values { p.removeObserver(oldToken) }
        }
        let token = provider.observeDisplayChanges { [weak self] event in
            self?.notifyListeners(event)
        }
        lock.withLock { providerObserverToken = token }
    }

    private func notifyListeners(_ event: DisplayChangeEvent) {
        let snapshot = lock.withLock { Array(listeners.values) }
        snapshot.forEach { $0(event) }
    }

    private static let cgReconfigCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
        guard let userInfo else { return }
        let manager = Unmanaged<VirtualDisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
        manager.handleCoreGraphicsReconfig(displayID: displayID, flags: flags)
    }

    private func registerCoreGraphicsCallback() {
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(Self.cgReconfigCallback, ptr) == .success {
            lock.withLock { reconfigRegistered = true }
        }
    }

    private func unregisterCoreGraphicsCallback() {
        let shouldRemove = lock.withLock { reconfigRegistered }
        if shouldRemove {
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(Self.cgReconfigCallback, ptr)
        }
    }

    private func handleCoreGraphicsReconfig(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        guard !flags.contains(.beginConfigurationFlag) else { return }
        guard let trackedID = activeProvider.getDisplayID(), trackedID == displayID else { return }

        if flags.contains(.removeFlag) || flags.contains(.disabledFlag) {
            notifyListeners(.destroyed(displayID))
            return
        }

        if flags.contains(.setModeFlag), let m = CGDisplayCopyDisplayMode(displayID) {
            let spec = DisplayModeSpec(
                width: m.width,
                height: m.height,
                refreshRate: m.refreshRate > 0 ? m.refreshRate : 60.0,
                hiDPI: m.pixelWidth > m.width,
                backendModeNumber: m.ioDisplayModeID
            )
            notifyListeners(.modeChanged(displayID, spec))
        } else if flags.contains(.movedFlag) {
            notifyListeners(.arrangementChanged(displayID, CGDisplayBounds(displayID)))
        }
    }
}
