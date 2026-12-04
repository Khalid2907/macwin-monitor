import Foundation
import CryptoKit
import Security

public enum PairingCryptoError: LocalizedError, Sendable {
    case invalidPublicKey
    case invalidNonceSequence
    case decryptionFailed
    case pinProofMismatch
    case signatureVerificationFailed
    case rateLimited(retryAfterSeconds: Int)
    case pinExpired

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return "Peer cryptographic public key is malformed."
        case .invalidNonceSequence:
            return "Out-of-order or replayed signaling frame rejected."
        case .decryptionFailed:
            return "Signaling AEAD authentication failed."
        case .pinProofMismatch:
            return "Pairing PIN verification failed."
        case .signatureVerificationFailed:
            return "Peer Ed25519 cryptographic identity signature failed verification."
        case .rateLimited(let sec):
            return "Too many failed pairing attempts. Locked out for \(sec)s."
        case .pinExpired:
            return "Pairing PIN has expired."
        }
    }
}

/// Directional AES-256-GCM channel derived from X25519 ECDH + HKDF-SHA256 over the hello transcript.
public final class SignalingAEADSession: @unchecked Sendable {
    public static let clientToServerPrefix: UInt32 = 0x4332_5300 // "C2S\0"
    public static let serverToClientPrefix: UInt32 = 0x5332_4300 // "S2C\0"

    public let transcriptHash: Data
    public let authBindingKey: SymmetricKey

    private let txKey: SymmetricKey
    private let rxKey: SymmetricKey
    private let txPrefix: UInt32
    private let rxPrefix: UInt32
    private let lock = NSLock()
    private var txSeq: UInt64 = 0
    private var rxSeq: UInt64 = 0

    public init(
        isClient: Bool,
        localX25519PrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerX25519PublicKeyRaw: Data,
        rawClientHello: Data,
        rawServerHello: Data
    ) throws {
        guard let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerX25519PublicKeyRaw) else {
            throw PairingCryptoError.invalidPublicKey
        }
        let sharedSecret = try localX25519PrivateKey.sharedSecretFromKeyAgreement(with: peerPub)

        var hasher = SHA256()
        hasher.update(data: Data("WD-v1-Transcript".utf8))
        hasher.update(data: rawClientHello)
        hasher.update(data: rawServerHello)
        let tHash = Data(hasher.finalize())
        self.transcriptHash = tHash

        let c2sKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: tHash,
            sharedInfo: Data("WD-v1-C2S-AES256GCM".utf8),
            outputByteCount: 32
        )
        let s2cKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: tHash,
            sharedInfo: Data("WD-v1-S2C-AES256GCM".utf8),
            outputByteCount: 32
        )
        self.authBindingKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: tHash,
            sharedInfo: Data("WD-v1-AuthBinding".utf8),
            outputByteCount: 32
        )

        if isClient {
            self.txKey = c2sKey
            self.rxKey = s2cKey
            self.txPrefix = Self.clientToServerPrefix
            self.rxPrefix = Self.serverToClientPrefix
        } else {
            self.txKey = s2cKey
            self.rxKey = c2sKey
            self.txPrefix = Self.serverToClientPrefix
            self.rxPrefix = Self.clientToServerPrefix
        }
    }

    /// Deterministic 12-byte nonce: `[4-byte big-endian direction prefix][8-byte big-endian sequence]`.
    public static func makeNonceData(prefix: UInt32, sequence: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = UInt8((prefix >> 24) & 0xFF)
        bytes[1] = UInt8((prefix >> 16) & 0xFF)
        bytes[2] = UInt8((prefix >> 8) & 0xFF)
        bytes[3] = UInt8(prefix & 0xFF)
        for i in 0..<8 {
            bytes[4 + i] = UInt8((sequence >> ((7 - i) * 8)) & 0xFF)
        }
        return Data(bytes)
    }

    /// Encrypts plaintext into `[8-byte seq_be][ciphertext][16-byte tag]`.
    public func seal(_ plaintext: Data) throws -> Data {
        let seq = lock.withLock { () -> UInt64 in
            let current = txSeq
            txSeq &+= 1
            return current
        }
        let nonceData = Self.makeNonceData(prefix: txPrefix, sequence: seq)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        var seqHeader = Data(capacity: 8)
        for i in 0..<8 {
            seqHeader.append(UInt8((seq >> ((7 - i) * 8)) & 0xFF))
        }
        let sealed = try AES.GCM.seal(plaintext, using: txKey, nonce: nonce, authenticating: seqHeader)
        var out = Data(capacity: 8 + sealed.ciphertext.count + sealed.tag.count)
        out.append(seqHeader)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Opens `[8-byte seq_be][ciphertext][16-byte tag]` enforcing strict monotonic sequence order.
    public func open(_ packet: Data) throws -> Data {
        guard packet.count >= 8 + 16 else {
            throw PairingCryptoError.decryptionFailed
        }
        var seq: UInt64 = 0
        for i in 0..<8 {
            seq = (seq << 8) | UInt64(packet[packet.startIndex + i])
        }

        try lock.withLock {
            guard seq == rxSeq else {
                throw PairingCryptoError.invalidNonceSequence
            }
            rxSeq &+= 1
        }

        let seqHeader = packet.subdata(in: packet.startIndex..<(packet.startIndex + 8))
        let bodyLen = packet.count - 8 - 16
        let ciphertext = packet.subdata(in: (packet.startIndex + 8)..<(packet.startIndex + 8 + bodyLen))
        let tag = packet.subdata(in: (packet.startIndex + 8 + bodyLen)..<packet.endIndex)
        let nonceData = Self.makeNonceData(prefix: rxPrefix, sequence: seq)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        do {
            return try AES.GCM.open(box, using: rxKey, authenticating: seqHeader)
        } catch {
            throw PairingCryptoError.decryptionFailed
        }
    }

    // MARK: - Mutual Pairing & Trusted Reconnect Proofs

    public func computePinProof(
        isClientProof: Bool,
        pin: String,
        senderEd25519Public: Data,
        receiverEd25519Public: Data
    ) -> Data {
        var msg = Data((isClientProof ? "WD-v1-PIN-C" : "WD-v1-PIN-S").utf8)
        msg.append(Data(pin.utf8))
        if isClientProof {
            msg.append(senderEd25519Public)
            msg.append(receiverEd25519Public)
        } else {
            msg.append(receiverEd25519Public)
            msg.append(senderEd25519Public)
        }
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: authBindingKey)
        return Data(mac)
    }

    public func signPairingTranscript(
        signingKey: Curve25519.Signing.PrivateKey,
        pinProof: Data
    ) throws -> Data {
        var payload = Data()
        payload.append(transcriptHash)
        payload.append(pinProof)
        return try signingKey.signature(for: payload)
    }

    public func verifyPairingTranscript(
        peerEd25519PublicRaw: Data,
        expectedPinProof: Data,
        receivedPinProof: Data,
        signature: Data
    ) throws {
        guard Self.constantTimeEqual(expectedPinProof, receivedPinProof) else {
            throw PairingCryptoError.pinProofMismatch
        }
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: peerEd25519PublicRaw) else {
            throw PairingCryptoError.invalidPublicKey
        }
        var payload = Data()
        payload.append(transcriptHash)
        payload.append(receivedPinProof)
        guard pub.isValidSignature(signature, for: payload) else {
            throw PairingCryptoError.signatureVerificationFailed
        }
    }

    public func signTrustedReconnect(signingKey: Curve25519.Signing.PrivateKey) throws -> Data {
        var payload = Data("WD-v1-Reconnect".utf8)
        authBindingKey.withUnsafeBytes { payload.append(contentsOf: $0) }
        payload.append(transcriptHash)
        return try signingKey.signature(for: payload)
    }

    public func verifyTrustedReconnect(peerEd25519PublicRaw: Data, signature: Data) throws {
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: peerEd25519PublicRaw) else {
            throw PairingCryptoError.invalidPublicKey
        }
        var payload = Data("WD-v1-Reconnect".utf8)
        authBindingKey.withUnsafeBytes { payload.append(contentsOf: $0) }
        payload.append(transcriptHash)
        guard pub.isValidSignature(signature, for: payload) else {
            throw PairingCryptoError.signatureVerificationFailed
        }
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[a.startIndex + i] ^ b[b.startIndex + i]
        }
        return diff == 0
    }

    public static func deviceShortFingerprint(ed25519PublicRaw: Data) -> String {
        let digest = SHA256.hash(data: ed25519PublicRaw)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Enforces pairing brute-force protection (max 3 attempts, 60s lockout, 120s PIN expiry).
public final class PairingRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxAttempts: Int
    private let lockoutDurationSec: Double
    private let pinTTLSec: Double

    private var currentPin: String?
    private var pinIssuedAtSec: Double = 0
    private var failedAttempts: Int = 0
    private var lockoutUntilSec: Double = 0

    public init(maxAttempts: Int = 3, lockoutDurationSec: Double = 60.0, pinTTLSec: Double = 120.0) {
        self.maxAttempts = maxAttempts
        self.lockoutDurationSec = lockoutDurationSec
        self.pinTTLSec = pinTTLSec
    }

    public func issueNewPin(nowSec: Double = CFAbsoluteTimeGetCurrent()) -> String {
        var randomValue: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &randomValue)
        let pin = String(format: "%06u", randomValue % 1_000_000)
        lock.withLock {
            self.currentPin = pin
            self.pinIssuedAtSec = nowSec
            self.failedAttempts = 0
        }
        return pin
    }

    public func validateAttempt(candidatePin: String, nowSec: Double = CFAbsoluteTimeGetCurrent()) throws {
        try lock.withLock {
            if nowSec < lockoutUntilSec {
                let rem = max(1, Int(ceil(lockoutUntilSec - nowSec)))
                throw PairingCryptoError.rateLimited(retryAfterSeconds: rem)
            }
            guard let active = currentPin, (nowSec - pinIssuedAtSec) <= pinTTLSec else {
                currentPin = nil
                throw PairingCryptoError.pinExpired
            }
            if !SignalingAEADSession.constantTimeEqual(Data(active.utf8), Data(candidatePin.utf8)) {
                failedAttempts += 1
                if failedAttempts >= maxAttempts {
                    currentPin = nil
                    lockoutUntilSec = nowSec + lockoutDurationSec
                    failedAttempts = 0
                    throw PairingCryptoError.rateLimited(retryAfterSeconds: Int(lockoutDurationSec))
                }
                throw PairingCryptoError.pinProofMismatch
            }
            // One-time PIN consumed on success
            currentPin = nil
            failedAttempts = 0
        }
    }
}
