import Foundation
import CryptoKit
import Security

public struct TrustedPeerRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { deviceId }
    public let pairingId: String
    public let deviceId: String
    public var displayName: String
    public let ed25519PublicKeyBase64: String
    public let pairedAtISO8601: String

    public init(
        pairingId: String,
        deviceId: String,
        displayName: String,
        ed25519PublicKeyBase64: String,
        pairedAtISO8601: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.pairingId = pairingId
        self.deviceId = deviceId
        self.displayName = displayName
        self.ed25519PublicKeyBase64 = ed25519PublicKeyBase64
        self.pairedAtISO8601 = pairedAtISO8601
    }
}

public protocol TrustStoreBackend: AnyObject, Sendable {
    func loadOrCreateIdentityKey() throws -> Curve25519.Signing.PrivateKey
    func listTrustedPeers() -> [TrustedPeerRecord]
    func saveTrustedPeer(_ record: TrustedPeerRecord) throws
    func revokeTrustedPeer(deviceId: String) throws
    func findTrustedPeer(deviceId: String) -> TrustedPeerRecord?
}

/// Production macOS Keychain-backed persistent device identity and trusted receiver store.
public final class KeychainTrustStore: TrustStoreBackend, @unchecked Sendable {
    private let serviceName: String
    private let identityAccount = "local-ed25519-identity"
    private let peersAccount = "trusted-receivers-v1"
    private let lock = NSLock()

    public init(serviceName: String = "com.wirelessdisplay.macos-sender") {
        self.serviceName = serviceName
    }

    public func loadOrCreateIdentityKey() throws -> Curve25519.Signing.PrivateKey {
        try lock.withLock {
            if let existingData = readKeychainItem(account: identityAccount),
               let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: existingData) {
                return key
            }
            let fresh = Curve25519.Signing.PrivateKey()
            try writeKeychainItem(account: identityAccount, data: fresh.rawRepresentation)
            return fresh
        }
    }

    public func listTrustedPeers() -> [TrustedPeerRecord] {
        lock.withLock {
            guard let data = readKeychainItem(account: peersAccount),
                  let peers = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) else {
                return []
            }
            return peers
        }
    }

    public func saveTrustedPeer(_ record: TrustedPeerRecord) throws {
        try lock.withLock {
            var current: [TrustedPeerRecord] = []
            if let data = readKeychainItem(account: peersAccount),
               let decoded = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) {
                current = decoded
            }
            current.removeAll { $0.deviceId == record.deviceId }
            current.append(record)
            let encoded = try JSONEncoder().encode(current)
            try writeKeychainItem(account: peersAccount, data: encoded)
        }
    }

    public func revokeTrustedPeer(deviceId: String) throws {
        try lock.withLock {
            guard let data = readKeychainItem(account: peersAccount),
                  var current = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) else {
                return
            }
            current.removeAll { $0.deviceId == deviceId }
            let encoded = try JSONEncoder().encode(current)
            try writeKeychainItem(account: peersAccount, data: encoded)
        }
    }

    public func findTrustedPeer(deviceId: String) -> TrustedPeerRecord? {
        listTrustedPeers().first { $0.deviceId == deviceId }
    }

    // MARK: - Keychain Helpers

    private func readKeychainItem(account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: account,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private func writeKeychainItem(account: String, data: Data) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes { addQuery[k] = v }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
        } else if updateStatus != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
        }
    }
}

/// Ephemeral in-memory trust store used for isolated automated unit & security tests.
public final class InMemoryTrustStore: TrustStoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var identity = Curve25519.Signing.PrivateKey()
    private var peers: [String: TrustedPeerRecord] = [:]

    public init() {}

    public func loadOrCreateIdentityKey() throws -> Curve25519.Signing.PrivateKey {
        lock.withLock { identity }
    }

    public func listTrustedPeers() -> [TrustedPeerRecord] {
        lock.withLock { Array(peers.values).sorted { $0.deviceId < $1.deviceId } }
    }

    public func saveTrustedPeer(_ record: TrustedPeerRecord) throws {
        lock.withLock { peers[record.deviceId] = record }
    }

    public func revokeTrustedPeer(deviceId: String) throws {
        lock.withLock { _ = peers.removeValue(forKey: deviceId) }
    }

    public func findTrustedPeer(deviceId: String) -> TrustedPeerRecord? {
        lock.withLock { peers[deviceId] }
    }
}
