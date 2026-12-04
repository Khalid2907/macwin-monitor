import Foundation
import CoreGraphics

/// Shared CoreGraphics utilities for enumerating online displays, verifying extended (non-mirrored)
/// workspace state, arranging display origins, and switching public CGDisplayMode configurations.
public enum CoreGraphicsDisplayHelper {

    public struct OnlineDisplayInfo: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let isMain: Bool
        public let isBuiltin: Bool
        public let isMirrored: Bool
        public let vendorNumber: UInt32
        public let modelNumber: UInt32
        public let serialNumber: UInt32
        public let bounds: CGRect
        public let pixelWidth: Int
        public let pixelHeight: Int
        public let refreshRate: Double
    }

    public static func listOnlineDisplays() -> [OnlineDisplayInfo] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }

        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            let refresh = mode?.refreshRate ?? 60.0
            let bounds = CGDisplayBounds(id)
            return OnlineDisplayInfo(
                displayID: id,
                isMain: CGDisplayIsMain(id) != 0,
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isMirrored: CGDisplayIsInMirrorSet(id) != 0,
                vendorNumber: CGDisplayVendorNumber(id),
                modelNumber: CGDisplayModelNumber(id),
                serialNumber: CGDisplaySerialNumber(id),
                bounds: bounds,
                pixelWidth: mode?.pixelWidth ?? Int(bounds.width),
                pixelHeight: mode?.pixelHeight ?? Int(bounds.height),
                refreshRate: refresh > 0 ? refresh : 60.0
            )
        }
    }

    /// Returns online displays that are NOT the primary MacBook display.
    public static func secondaryDisplays() -> [OnlineDisplayInfo] {
        listOnlineDisplays().filter { !$0.isMain && !$0.isBuiltin }
    }

    /// Ensures the secondary display is configured in extended desktop mode (disabling mirroring if active)
    /// and arranged relative to the main display.
    public static func configureExtendedArrangement(
        secondaryID: CGDirectDisplayID,
        arrangement: DisplayArrangement
    ) throws {
        let mainID = CGMainDisplayID()
        guard secondaryID != mainID else { return }

        let mainBounds = CGDisplayBounds(mainID)
        let secBounds = CGDisplayBounds(secondaryID)

        let targetOrigin: CGPoint
        switch arrangement {
        case .right:
            targetOrigin = CGPoint(x: mainBounds.maxX, y: mainBounds.minY)
        case .left:
            targetOrigin = CGPoint(x: mainBounds.minX - secBounds.width, y: mainBounds.minY)
        case .above:
            targetOrigin = CGPoint(x: mainBounds.minX, y: mainBounds.minY - secBounds.height)
        case .below:
            targetOrigin = CGPoint(x: mainBounds.minX, y: mainBounds.maxY)
        }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            throw VirtualDisplayError.modeSwitchFailed("CGBeginDisplayConfiguration error \(beginErr.rawValue)")
        }

        if CGDisplayIsInMirrorSet(secondaryID) != 0 {
            CGConfigureDisplayMirrorOfDisplay(config, secondaryID, kCGNullDirectDisplay)
        }

        let originErr = CGConfigureDisplayOrigin(
            config,
            secondaryID,
            Int32(targetOrigin.x.rounded()),
            Int32(targetOrigin.y.rounded())
        )
        guard originErr == .success else {
            CGCancelDisplayConfiguration(config)
            throw VirtualDisplayError.modeSwitchFailed("CGConfigureDisplayOrigin error \(originErr.rawValue)")
        }

        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeErr == .success else {
            throw VirtualDisplayError.modeSwitchFailed("CGCompleteDisplayConfiguration error \(completeErr.rawValue)")
        }
    }

    /// Queries documented CoreGraphics display modes for a given `CGDirectDisplayID`.
    public static func availableModes(for displayID: CGDirectDisplayID) -> [DisplayModeSpec] {
        let options: [CFString: Any] = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any]
        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, options as CFDictionary) as? [CGDisplayMode] else {
            return []
        }

        var seen = Set<String>()
        var specs: [DisplayModeSpec] = []
        for m in rawModes where m.isUsableForDesktopGUI() {
            let hiDPI = m.pixelWidth > m.width
            let rate = m.refreshRate > 0 ? m.refreshRate : 60.0
            let spec = DisplayModeSpec(
                width: m.width,
                height: m.height,
                refreshRate: rate,
                hiDPI: hiDPI,
                backendModeNumber: m.ioDisplayModeID
            )
            let dedupKey = "\(spec.width)x\(spec.height)@\(Int(spec.refreshRate.rounded()))-\(spec.hiDPI)"
            if seen.insert(dedupKey).inserted {
                specs.append(spec)
            }
        }
        return specs.sorted {
            if $0.width != $1.width { return $0.width > $1.width }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.refreshRate > $1.refreshRate
        }
    }

    /// Switches a `CGDirectDisplayID` to the closest matching `CGDisplayMode`.
    public static func applyDisplayMode(_ target: DisplayModeSpec, to displayID: CGDirectDisplayID) throws {
        let options: [CFString: Any] = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any]
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options as CFDictionary) as? [CGDisplayMode] else {
            throw VirtualDisplayError.modeSwitchFailed("Unable to enumerate modes for display \(displayID)")
        }

        let matched = modes.first { mode in
            if let modeID = target.backendModeNumber, mode.ioDisplayModeID == modeID {
                return true
            }
            let hiDPI = mode.pixelWidth > mode.width
            let rate = mode.refreshRate > 0 ? mode.refreshRate : 60.0
            return mode.width == target.width &&
                   mode.height == target.height &&
                   hiDPI == target.hiDPI &&
                   abs(rate - target.refreshRate) < 1.5
        } ?? modes.first { mode in
            mode.width == target.width && mode.height == target.height
        }

        guard let chosenMode = matched else {
            throw VirtualDisplayError.modeSwitchFailed("No matching CGDisplayMode for \(target.width)x\(target.height)")
        }

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            throw VirtualDisplayError.modeSwitchFailed("CGBeginDisplayConfiguration failed")
        }
        let err = CGConfigureDisplayWithDisplayMode(config, displayID, chosenMode, nil)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            throw VirtualDisplayError.modeSwitchFailed("CGConfigureDisplayWithDisplayMode error \(err.rawValue)")
        }
        let commitErr = CGCompleteDisplayConfiguration(config, .forSession)
        guard commitErr == .success else {
            throw VirtualDisplayError.modeSwitchFailed("CGCompleteDisplayConfiguration error \(commitErr.rawValue)")
        }
    }
}
