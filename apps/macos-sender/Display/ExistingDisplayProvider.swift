import Foundation
import CoreGraphics

/// Provider C: Existing Physical or Dummy Display Adapter Provider.
///
/// Captures an independently recognized extended secondary display (such as an HDMI/USB-C dummy EDID plug
/// or attached secondary display) using 100% documented public CoreGraphics APIs.
/// Explicitly labeled as a hardware-assisted fallback rather than a software-only virtual display.
public final class ExistingDisplayProvider: VirtualDisplayProvider, @unchecked Sendable {
    public let providerKind: DisplayProviderKind = .existingSecondaryDisplay

    private let lock = NSLock()
    private var selectedDisplayID: CGDirectDisplayID?
    private var lifecycle: VirtualDisplayLifecycle = .inactive
    private var statusMessage: String = "Awaiting secondary display / dummy adapter"
    private var observers: [UUID: @Sendable (DisplayChangeEvent) -> Void] = [:]

    public init() {}

    public var isAvailable: Bool {
        !CoreGraphicsDisplayHelper.secondaryDisplays().isEmpty
    }

    public func createDisplay(config: VirtualDisplayConfig) async throws -> CGDirectDisplayID {
        let candidates = CoreGraphicsDisplayHelper.secondaryDisplays()
        guard let chosen = candidates.first else {
            lock.withLock {
                self.lifecycle = .error
                self.statusMessage = "No physical or dummy secondary display detected"
            }
            throw VirtualDisplayError.noSecondaryDisplayFound
        }

        try CoreGraphicsDisplayHelper.configureExtendedArrangement(
            secondaryID: chosen.displayID,
            arrangement: config.arrangement
        )
        try? CoreGraphicsDisplayHelper.applyDisplayMode(config.preferredMode, to: chosen.displayID)

        guard CGDisplayIsInMirrorSet(chosen.displayID) == 0 else {
            throw VirtualDisplayError.mirroringDetectedInsteadOfExtended
        }

        let activeMode = CoreGraphicsDisplayHelper.availableModes(for: chosen.displayID).first ?? config.preferredMode
        let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
            self.selectedDisplayID = chosen.displayID
            self.lifecycle = .active
            self.statusMessage = "Attached to secondary display ID \(chosen.displayID) (hardware/dummy fallback)"
            return Array(self.observers.values)
        }
        handlers.forEach { $0(.created(chosen.displayID, activeMode)) }
        return chosen.displayID
    }

    public func destroyDisplay() async throws {
        let (prevID, handlers) = lock.withLock { () -> (CGDirectDisplayID?, [@Sendable (DisplayChangeEvent) -> Void]) in
            let id = self.selectedDisplayID
            self.selectedDisplayID = nil
            self.lifecycle = .inactive
            self.statusMessage = "Detached from secondary display"
            return (id, Array(self.observers.values))
        }
        handlers.forEach { $0(.destroyed(prevID)) }
    }

    public func getDisplayID() -> CGDirectDisplayID? {
        lock.withLock { selectedDisplayID }
    }

    public func getAvailableModes() -> [DisplayModeSpec] {
        guard let id = getDisplayID() ?? CoreGraphicsDisplayHelper.secondaryDisplays().first?.displayID else {
            return []
        }
        return CoreGraphicsDisplayHelper.availableModes(for: id)
    }

    public func updateDisplayMode(_ mode: DisplayModeSpec) async throws {
        guard let id = getDisplayID() else {
            throw VirtualDisplayError.noSecondaryDisplayFound
        }
        try CoreGraphicsDisplayHelper.applyDisplayMode(mode, to: id)
        let handlers = lock.withLock { Array(self.observers.values) }
        handlers.forEach { $0(.modeChanged(id, mode)) }
    }

    public func getDisplayState() -> VirtualDisplayState {
        lock.withLock {
            let bounds = selectedDisplayID.map { CGDisplayBounds($0) }
            let isExtended = selectedDisplayID.map { CGDisplayIsInMirrorSet($0) == 0 && CGDisplayIsMain($0) == 0 } ?? false
            let mode = selectedDisplayID.flatMap { id -> DisplayModeSpec? in
                guard let m = CGDisplayCopyDisplayMode(id) else { return nil }
                return DisplayModeSpec(
                    width: m.width,
                    height: m.height,
                    refreshRate: m.refreshRate > 0 ? m.refreshRate : 60.0,
                    hiDPI: m.pixelWidth > m.width,
                    backendModeNumber: m.ioDisplayModeID
                )
            }
            return VirtualDisplayState(
                provider: .existingSecondaryDisplay,
                lifecycle: lifecycle,
                displayID: selectedDisplayID,
                activeMode: mode,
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
}
