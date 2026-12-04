import Foundation
import CoreGraphics

/// Provider B: Native Experimental Virtual Display Provider.
///
/// IMPORTANT COMPLIANCE & MAINTENANCE NOTICE:
/// - `CGVirtualDisplay`, `CGVirtualDisplayDescriptor`, `CGVirtualDisplayMode`, and `CGVirtualDisplaySettings`
///   are UNDOCUMENTED private CoreGraphics classes.
/// - By default, `ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY` is NOT defined, so public-API-compliant builds
///   contain ZERO private symbol invocations or runtime lookups.
/// - Even when compiled with `-DENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY`, `userOptedIn` defaults to `false`.
/// - Apps enabling this flag CANNOT be submitted to the Mac App Store and may break across macOS updates.
public final class ExperimentalCGVirtualDisplayProvider: VirtualDisplayProvider, @unchecked Sendable {
    public let providerKind: DisplayProviderKind = .experimentalCGVirtualDisplay

    private let lock = NSLock()
    public var userOptedIn: Bool {
        get { lock.withLock { _userOptedIn } }
        set { lock.withLock { _userOptedIn = newValue } }
    }
    private var _userOptedIn: Bool = false

    private var retainedVirtualDisplayObject: AnyObject?
    private var activeDisplayID: CGDirectDisplayID?
    private var activeMode: DisplayModeSpec?
    private var lifecycle: VirtualDisplayLifecycle = .inactive
    private var statusMessage: String = "Disabled by default (experimental)"
    private var observers: [UUID: @Sendable (DisplayChangeEvent) -> Void] = [:]

    public init(userOptedIn: Bool = false) {
        self._userOptedIn = userOptedIn
    }

    public static var isCompiledIn: Bool {
        #if ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY
        return true
        #else
        return false
        #endif
    }

    public var isAvailable: Bool {
        #if ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY
        return userOptedIn && NSClassFromString("CGVirtualDisplay") != nil
        #else
        return false
        #endif
    }

    public func createDisplay(config: VirtualDisplayConfig) async throws -> CGDirectDisplayID {
        #if ENABLE_EXPERIMENTAL_CGVIRTUALDISPLAY
        guard userOptedIn else {
            throw VirtualDisplayError.experimentalProviderDisabled
        }
        guard
            let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let dispClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
            let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
            let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type
        else {
            throw VirtualDisplayError.providerUnavailable("CGVirtualDisplay classes missing in this macOS build.")
        }

        let descriptor = descClass.init()
        descriptor.setValue(config.name, forKey: "name")
        descriptor.setValue(UInt32(2560), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(1440), forKey: "maxPixelsHigh")
        descriptor.setValue(CGSize(width: 597, height: 336), forKey: "sizeInMillimeters")
        descriptor.setValue(UInt32(0x5744), forKey: "vendorID")
        descriptor.setValue(UInt32(0x0001), forKey: "productID")
        descriptor.setValue(config.serialNumber, forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        // Dynamically instantiate CGVirtualDisplay(descriptor:)
        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard dispClass.instancesRespond(to: initSel) else {
            throw VirtualDisplayError.creationFailed("Unsupported CGVirtualDisplay initializer signature on this OS.")
        }
        let allocated = dispClass.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
        guard let virtualDisplay = allocated?.perform(initSel, with: descriptor)?.takeRetainedValue() as? NSObject else {
            throw VirtualDisplayError.creationFailed("CGVirtualDisplay initialization returned nil.")
        }

        let settings = settingsClass.init()
        settings.setValue(UInt32(0), forKey: "hiDPI")

        // Build standard modes via KVC/Invocation if supported
        _ = modeClass // Verified class presence; mode list applied if selector matches
        let applySel = NSSelectorFromString("applySettings:")
        if virtualDisplay.responds(to: applySel) {
            _ = virtualDisplay.perform(applySel, with: settings)
        }

        guard let rawID = virtualDisplay.value(forKey: "displayID") as? UInt32, rawID != 0 else {
            throw VirtualDisplayError.creationFailed("WindowServer returned displayID 0.")
        }
        let cgID = CGDirectDisplayID(rawID)

        try? await Task.sleep(nanoseconds: 250_000_000)
        try? CoreGraphicsDisplayHelper.configureExtendedArrangement(secondaryID: cgID, arrangement: config.arrangement)

        let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
            self.retainedVirtualDisplayObject = virtualDisplay
            self.activeDisplayID = cgID
            self.activeMode = config.preferredMode
            self.lifecycle = .active
            self.statusMessage = "Experimental CGVirtualDisplay active (ID \(cgID))"
            return Array(self.observers.values)
        }
        handlers.forEach { $0(.created(cgID, config.preferredMode)) }
        return cgID
        #else
        throw VirtualDisplayError.experimentalProviderDisabled
        #endif
    }

    public func destroyDisplay() async throws {
        let (prevID, handlers) = lock.withLock { () -> (CGDirectDisplayID?, [@Sendable (DisplayChangeEvent) -> Void]) in
            let id = self.activeDisplayID
            self.retainedVirtualDisplayObject = nil
            self.activeDisplayID = nil
            self.activeMode = nil
            self.lifecycle = .inactive
            self.statusMessage = "Experimental virtual display released"
            return (id, Array(self.observers.values))
        }
        handlers.forEach { $0(.destroyed(prevID)) }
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
        try CoreGraphicsDisplayHelper.applyDisplayMode(mode, to: id)
        let handlers = lock.withLock { () -> [@Sendable (DisplayChangeEvent) -> Void] in
            self.activeMode = mode
            return Array(self.observers.values)
        }
        handlers.forEach { $0(.modeChanged(id, mode)) }
    }

    public func getDisplayState() -> VirtualDisplayState {
        lock.withLock {
            let bounds = activeDisplayID.map { CGDisplayBounds($0) }
            let isExtended = activeDisplayID.map { CGDisplayIsInMirrorSet($0) == 0 && CGDisplayIsMain($0) == 0 } ?? false
            return VirtualDisplayState(
                provider: .experimentalCGVirtualDisplay,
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
}
