import Foundation
import CoreGraphics

/// Identifies the virtual/secondary display backend strategy.
public enum DisplayProviderKind: String, Codable, CaseIterable, Sendable {
    case betterDisplay = "better_display"
    case experimentalCGVirtualDisplay = "experimental_cg_virtual_display"
    case existingSecondaryDisplay = "existing_secondary_display"

    public var displayName: String {
        switch self {
        case .betterDisplay:
            return "BetterDisplay Integration (Provider A)"
        case .experimentalCGVirtualDisplay:
            return "Experimental Native Virtual Display (Provider B)"
        case .existingSecondaryDisplay:
            return "Physical / Dummy Secondary Display (Provider C)"
        }
    }

    public var complianceNote: String {
        switch self {
        case .betterDisplay:
            return "Uses documented BetterDisplay CLI/HTTP integration or user-created virtual screens. Requires user-installed BetterDisplay (Pro license for virtual screen creation after trial)."
        case .experimentalCGVirtualDisplay:
            return "Experimental & unsupported private CoreGraphics API. Disabled by default; omitted from public-API-only builds."
        case .existingSecondaryDisplay:
            return "Captures an independently attached external monitor or HDMI/USB-C dummy display adapter via documented CoreGraphics APIs."
        }
    }
}

/// Relative placement of the extended display with respect to the primary MacBook display.
public enum DisplayArrangement: String, Codable, CaseIterable, Sendable {
    case right
    case left
    case above
    case below
}

/// Describes a display resolution and refresh mode.
public struct DisplayModeSpec: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(width)x\(height)@\(Int(refreshRate.rounded()))\(hiDPI ? "-hidpi" : "")-\(backendModeNumber ?? -1)" }
    public let width: Int
    public let height: Int
    public let refreshRate: Double
    public let hiDPI: Bool
    public let backendModeNumber: Int32?

    public init(width: Int, height: Int, refreshRate: Double = 60.0, hiDPI: Bool = false, backendModeNumber: Int32? = nil) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.backendModeNumber = backendModeNumber
    }

    public static let fullHD60 = DisplayModeSpec(width: 1920, height: 1080, refreshRate: 60.0, hiDPI: false)
    public static let qhd60 = DisplayModeSpec(width: 2560, height: 1440, refreshRate: 60.0, hiDPI: false)
    public static let hd60 = DisplayModeSpec(width: 1280, height: 720, refreshRate: 60.0, hiDPI: false)
}

/// Desired parameters when creating or attaching to an extended display.
public struct VirtualDisplayConfig: Codable, Equatable, Sendable {
    public var name: String
    public var preferredMode: DisplayModeSpec
    public var arrangement: DisplayArrangement
    public var serialNumber: UInt32

    public init(
        name: String = "Wireless Extended Display",
        preferredMode: DisplayModeSpec = .fullHD60,
        arrangement: DisplayArrangement = .right,
        serialNumber: UInt32 = 0x5744_0001
    ) {
        self.name = name
        self.preferredMode = preferredMode
        self.arrangement = arrangement
        self.serialNumber = serialNumber
    }
}

/// Current lifecycle state of a secondary display.
public enum VirtualDisplayLifecycle: String, Codable, Sendable {
    case inactive
    case creating
    case active
    case reconfiguring
    case disconnectedHold
    case error
}

public struct VirtualDisplayState: Equatable, Sendable {
    public let provider: DisplayProviderKind
    public let lifecycle: VirtualDisplayLifecycle
    public let displayID: CGDirectDisplayID?
    public let activeMode: DisplayModeSpec?
    public let bounds: CGRect?
    public let isExtendedMode: Bool
    public let statusMessage: String

    public init(
        provider: DisplayProviderKind,
        lifecycle: VirtualDisplayLifecycle,
        displayID: CGDirectDisplayID? = nil,
        activeMode: DisplayModeSpec? = nil,
        bounds: CGRect? = nil,
        isExtendedMode: Bool = false,
        statusMessage: String = ""
    ) {
        self.provider = provider
        self.lifecycle = lifecycle
        self.displayID = displayID
        self.activeMode = activeMode
        self.bounds = bounds
        self.isExtendedMode = isExtendedMode
        self.statusMessage = statusMessage
    }
}

public enum DisplayChangeEvent: Equatable, Sendable {
    case created(CGDirectDisplayID, DisplayModeSpec)
    case modeChanged(CGDirectDisplayID, DisplayModeSpec)
    case arrangementChanged(CGDirectDisplayID, CGRect)
    case destroyed(CGDirectDisplayID?)
    case error(String)
}

public enum VirtualDisplayError: LocalizedError, Sendable {
    case providerUnavailable(String)
    case experimentalProviderDisabled
    case creationFailed(String)
    case noSecondaryDisplayFound
    case mirroringDetectedInsteadOfExtended
    case modeSwitchFailed(String)
    case commandExecutionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .providerUnavailable(let detail):
            return "Display provider unavailable: \(detail)"
        case .experimentalProviderDisabled:
            return "Experimental CGVirtualDisplay provider is disabled in compliant builds or settings."
        case .creationFailed(let detail):
            return "Failed to establish secondary display: \(detail)"
        case .noSecondaryDisplayFound:
            return "No secondary extended display detected. Connect a dummy plug/display or install BetterDisplay."
        case .mirroringDetectedInsteadOfExtended:
            return "Secondary display is currently mirroring the main screen rather than extending it."
        case .modeSwitchFailed(let detail):
            return "Failed to switch display mode: \(detail)"
        case .commandExecutionFailed(let detail):
            return "Integration command failed: \(detail)"
        }
    }
}

/// Abstract Display Plane provider contract.
public protocol VirtualDisplayProvider: AnyObject, Sendable {
    var providerKind: DisplayProviderKind { get }
    var isAvailable: Bool { get }

    func createDisplay(config: VirtualDisplayConfig) async throws -> CGDirectDisplayID
    func destroyDisplay() async throws
    func getDisplayID() -> CGDirectDisplayID?
    func getAvailableModes() -> [DisplayModeSpec]
    func updateDisplayMode(_ mode: DisplayModeSpec) async throws
    func getDisplayState() -> VirtualDisplayState
    func observeDisplayChanges(_ handler: @escaping @Sendable (DisplayChangeEvent) -> Void) -> UUID
    func removeObserver(_ id: UUID)
    func restoreDisplayConfiguration() async
}
