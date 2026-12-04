import Foundation
import Network

public struct DiscoveredReceiver: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let endpointDescription: String
    public let nwEndpoint: NWEndpoint
    public let isManualEntry: Bool
    public let protocolVersion: Int

    public init(
        id: String,
        displayName: String,
        endpointDescription: String,
        nwEndpoint: NWEndpoint,
        isManualEntry: Bool = false,
        protocolVersion: Int = 1
    ) {
        self.id = id
        self.displayName = displayName
        self.endpointDescription = endpointDescription
        self.nwEndpoint = nwEndpoint
        self.isManualEntry = isManualEntry
        self.protocolVersion = protocolVersion
    }

    public static func manual(host: String, port: UInt16 = 49820, name: String? = nil) -> DiscoveredReceiver? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let nwHost = NWEndpoint.Host(trimmed)
        let endpoint = NWEndpoint.hostPort(host: nwHost, port: nwPort)
        return DiscoveredReceiver(
            id: "manual-\(trimmed):\(port)",
            displayName: name ?? "\(trimmed):\(port)",
            endpointDescription: "\(trimmed):\(port)",
            nwEndpoint: endpoint,
            isManualEntry: true,
            protocolVersion: 1
        )
    }
}

/// Discovers Windows receivers advertising `_wirelessdisplay._tcp` on the local network via Bonjour/mDNS,
/// while supporting manual IPv4/IPv6 fallback when multicast is blocked on enterprise/guest VLANs.
public final class BonjourDiscoveryService: @unchecked Sendable {
    public static let serviceType = "_wirelessdisplay._tcp"
    public static let serviceDomain = "local."

    private let browserQueue = DispatchQueue(label: "com.wirelessdisplay.discovery", qos: .utility)
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var manualDevices: [DiscoveredReceiver] = []
    private var bonjourDevices: [DiscoveredReceiver] = []

    public var onDevicesUpdated: (@Sendable ([DiscoveredReceiver]) -> Void)?

    public init() {}

    deinit {
        stopBrowsing()
    }

    public func startBrowsing() {
        stopBrowsing()

        let params = NWParameters()
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: Self.serviceType,
            domain: Self.serviceDomain
        )
        let nwBrowser = NWBrowser(for: descriptor, using: params)

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var discovered: [DiscoveredReceiver] = []
            for result in results {
                let txtDict = Self.parseTXTRecord(result.metadata)
                let protoVer = Int(txtDict["v"] ?? "1") ?? 1
                let shortID: String
                let displayName: String

                switch result.endpoint {
                case let .service(name, type, domain, _):
                    shortID = txtDict["id"] ?? "\(name).\(type).\(domain)"
                    displayName = txtDict["name"] ?? name
                default:
                    shortID = txtDict["id"] ?? result.endpoint.debugDescription
                    displayName = txtDict["name"] ?? "Windows Receiver"
                }

                discovered.append(DiscoveredReceiver(
                    id: shortID,
                    displayName: displayName,
                    endpointDescription: result.endpoint.debugDescription,
                    nwEndpoint: result.endpoint,
                    isManualEntry: false,
                    protocolVersion: protoVer
                ))
            }

            let combined = self.lock.withLock { () -> [DiscoveredReceiver] in
                self.bonjourDevices = discovered.sorted { $0.displayName < $1.displayName }
                return self.bonjourDevices + self.manualDevices
            }
            self.onDevicesUpdated?(combined)
        }

        lock.withLock { self.browser = nwBrowser }
        nwBrowser.start(queue: browserQueue)
    }

    public func stopBrowsing() {
        let active = lock.withLock { () -> NWBrowser? in
            let b = self.browser
            self.browser = nil
            return b
        }
        active?.cancel()
    }

    public func addManualReceiver(host: String, port: UInt16 = 49820) -> DiscoveredReceiver? {
        guard let receiver = DiscoveredReceiver.manual(host: host, port: port) else { return nil }
        let combined = lock.withLock { () -> [DiscoveredReceiver] in
            manualDevices.removeAll { $0.id == receiver.id }
            manualDevices.append(receiver)
            return bonjourDevices + manualDevices
        }
        onDevicesUpdated?(combined)
        return receiver
    }

    public func currentDevices() -> [DiscoveredReceiver] {
        lock.withLock { bonjourDevices + manualDevices }
    }

    private static func parseTXTRecord(_ metadata: NWBrowser.Result.Metadata) -> [String: String] {
        guard case let .bonjour(txtRecord) = metadata else { return [:] }
        var out: [String: String] = [:]
        for key in ["v", "id", "name", "cap"] {
            if let entry = txtRecord.getEntry(for: key), case let .string(val) = entry {
                out[key] = val
            }
        }
        return out
    }
}
