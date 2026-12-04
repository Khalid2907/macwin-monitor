import Foundation
import Network
import CryptoKit

public enum SignalingClientError: LocalizedError, Sendable {
    case connectionFailed(String)
    case protocolViolation(String)
    case pairingPinRequired(receiverName: String, receiverDeviceId: String)
    case pairingRejected(String)
    case untrustedKeyChangeDetected

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg):
            return "Signaling connection failed: \(msg)"
        case .protocolViolation(let msg):
            return "Protocol error: \(msg)"
        case .pairingPinRequired(let name, _):
            return "Enter the 6-digit pairing PIN displayed on \(name)."
        case .pairingRejected(let reason):
            return "Pairing rejected by receiver: \(reason)"
        case .untrustedKeyChangeDetected:
            return "Receiver cryptographic identity changed unexpectedly; revoke and re-pair to continue."
        }
    }
}

/// Asynchronous encrypted TCP signaling client (`NWConnection`) handling X25519+HKDF key agreement,
/// rate-limited PIN pairing or Ed25519 trusted reconnection, capability exchange, and authenticated SDP/ICE transport.
public final class EncryptedSignalingClient: @unchecked Sendable {
    private let ioQueue = DispatchQueue(label: "com.wirelessdisplay.signaling", qos: .userInitiated)
    private let lock = NSLock()
    private let trustStore: TrustStoreBackend

    private var connection: NWConnection?
    private var aeadSession: SignalingAEADSession?
    private var serverHelloCache: ServerHelloMessage?
    private var localSigningKeyCache: Curve25519.Signing.PrivateKey?

    public var onControlMessage: (@Sendable (_ type: String, _ jsonPayload: Data) -> Void)?
    public var onDisconnected: (@Sendable (Error?) -> Void)?

    public init(trustStore: TrustStoreBackend) {
        self.trustStore = trustStore
    }

    deinit {
        disconnect()
    }

    /// Connects to the receiver, performs ephemeral X25519 handshake, and checks if PIN pairing is needed.
    /// Returns `true` if already mutually authenticated via stored trust, or `false` if `completePinPairing(pin:)` must be called.
    public func connectAndNegotiateTrust(
        endpoint: NWEndpoint,
        senderName: String = Host.current().localizedName ?? "MacBook"
    ) async throws -> (alreadyAuthenticated: Bool, serverHello: ServerHelloMessage) {
        disconnect()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(to: endpoint, using: params)
        lock.withLock { self.connection = conn }

        try await waitReady(conn)

        let signingKey = try trustStore.loadOrCreateIdentityKey()
        let senderPubRaw = Data(signingKey.publicKey.rawRepresentation)
        let senderDeviceID = SignalingAEADSession.deviceShortFingerprint(ed25519PublicRaw: senderPubRaw)

        let ephKey = Curve25519.KeyAgreement.PrivateKey()
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)

        // Check if we have any remembered peer matching endpoint or pass nil on initial discovery
        let remembered = trustStore.listTrustedPeers().first

        let clientHello = ClientHelloMessage(
            senderDeviceId: senderDeviceID,
            senderName: senderName,
            ed25519PublicKey: senderPubRaw.base64EncodedString(),
            x25519EphemeralPublicKey: Data(ephKey.publicKey.rawRepresentation).base64EncodedString(),
            clientNonce: Data(nonceBytes).base64EncodedString(),
            trustedPairingId: remembered?.pairingId
        )
        let rawClientHello = try JSONEncoder().encode(clientHello)
        try await sendRawFrame(
            conn: conn,
            type: SignalingWireFramer.frameTypePlaintextHello,
            payload: rawClientHello
        )

        let (frameType, rawServerHello) = try await receiveRawFrame(conn: conn)
        guard frameType == SignalingWireFramer.frameTypePlaintextHello else {
            throw SignalingClientError.protocolViolation("Expected plaintext ServerHello.")
        }
        let serverHello = try JSONDecoder().decode(ServerHelloMessage.self, from: rawServerHello)
        guard let serverX25519Raw = Data(base64Encoded: serverHello.x25519EphemeralPublicKey),
              let serverEd25519Raw = Data(base64Encoded: serverHello.ed25519PublicKey) else {
            throw SignalingClientError.protocolViolation("Invalid base64 public keys in ServerHello.")
        }

        let session = try SignalingAEADSession(
            isClient: true,
            localX25519PrivateKey: ephKey,
            peerX25519PublicKeyRaw: serverX25519Raw,
            rawClientHello: rawClientHello,
            rawServerHello: rawServerHello
        )

        lock.withLock {
            self.aeadSession = session
            self.serverHelloCache = serverHello
            self.localSigningKeyCache = signingKey
        }

        if let trusted = trustStore.findTrustedPeer(deviceId: serverHello.receiverDeviceId) {
            guard trusted.ed25519PublicKeyBase64 == serverHello.ed25519PublicKey else {
                disconnect()
                throw SignalingClientError.untrustedKeyChangeDetected
            }
            if !serverHello.requiresPinPairing {
                let sig = try session.signTrustedReconnect(signingKey: signingKey)
                try await sendEncryptedCodable(TrustAuthMessage(signatureBase64: sig.base64EncodedString()))

                let respData = try await receiveEncryptedPayload(conn: conn)
                let resp = try JSONDecoder().decode(TrustAuthMessage.self, from: respData)
                guard let srvSig = Data(base64Encoded: resp.signatureBase64) else {
                    throw SignalingClientError.protocolViolation("Invalid server TrustAuth signature.")
                }
                try session.verifyTrustedReconnect(peerEd25519PublicRaw: serverEd25519Raw, signature: srvSig)
                startAsyncReceiveLoop(conn: conn)
                return (true, serverHello)
            }
        }

        return (false, serverHello)
    }

    /// Completes mutual PIN-bound cryptographic pairing over the already-encrypted X25519 AEAD channel.
    public func completePinPairing(pin: String) async throws -> TrustedPeerRecord {
        let (conn, session, serverHello, signingKey) = try lock.withLock {
            () -> (NWConnection, SignalingAEADSession, ServerHelloMessage, Curve25519.Signing.PrivateKey) in
            guard let c = connection, let s = aeadSession, let sh = serverHelloCache, let sk = localSigningKeyCache else {
                throw SignalingClientError.connectionFailed("Handshake session not active.")
            }
            return (c, s, sh, sk)
        }

        let senderPubRaw = Data(signingKey.publicKey.rawRepresentation)
        guard let receiverPubRaw = Data(base64Encoded: serverHello.ed25519PublicKey) else {
            throw SignalingClientError.protocolViolation("Invalid receiver Ed25519 key.")
        }

        let clientProof = session.computePinProof(
            isClientProof: true,
            pin: pin,
            senderEd25519Public: senderPubRaw,
            receiverEd25519Public: receiverPubRaw
        )
        let clientSig = try session.signPairingTranscript(signingKey: signingKey, pinProof: clientProof)

        try await sendEncryptedCodable(PairRequestMessage(
            pinProofBase64: clientProof.base64EncodedString(),
            identitySignatureBase64: clientSig.base64EncodedString()
        ))

        let respPayload = try await receiveEncryptedPayload(conn: conn)
        let pairResp = try JSONDecoder().decode(PairResponseMessage.self, from: respPayload)

        guard pairResp.accepted,
              let pairingId = pairResp.pairingId,
              let srvProofB64 = pairResp.serverPinProofBase64,
              let srvProof = Data(base64Encoded: srvProofB64),
              let srvSigB64 = pairResp.identitySignatureBase64,
              let srvSig = Data(base64Encoded: srvSigB64) else {
            if let retrySec = pairResp.retryAfterSeconds, retrySec > 0 {
                throw PairingCryptoError.rateLimited(retryAfterSeconds: retrySec)
            }
            throw SignalingClientError.pairingRejected(pairResp.errorReason ?? "Invalid PIN or rejected by user.")
        }

        let expectedServerProof = session.computePinProof(
            isClientProof: false,
            pin: pin,
            senderEd25519Public: senderPubRaw,
            receiverEd25519Public: receiverPubRaw
        )
        try session.verifyPairingTranscript(
            peerEd25519PublicRaw: receiverPubRaw,
            expectedPinProof: expectedServerProof,
            receivedPinProof: srvProof,
            signature: srvSig
        )

        let record = TrustedPeerRecord(
            pairingId: pairingId,
            deviceId: serverHello.receiverDeviceId,
            displayName: serverHello.receiverName,
            ed25519PublicKeyBase64: serverHello.ed25519PublicKey
        )
        try trustStore.saveTrustedPeer(record)
        startAsyncReceiveLoop(conn: conn)
        return record
    }

    public func sendEncryptedCodable<T: Encodable>(_ message: T) async throws {
        let (conn, session) = try lock.withLock { () -> (NWConnection, SignalingAEADSession) in
            guard let c = connection, let s = aeadSession else {
                throw SignalingClientError.connectionFailed("Not connected.")
            }
            return (c, s)
        }
        let plaintext = try JSONEncoder().encode(message)
        let sealed = try session.seal(plaintext)
        try await sendRawFrame(conn: conn, type: SignalingWireFramer.frameTypeEncryptedAEAD, payload: sealed)
    }

    public func disconnect() {
        let active = lock.withLock { () -> NWConnection? in
            let c = self.connection
            self.connection = nil
            self.aeadSession = nil
            self.serverHelloCache = nil
            return c
        }
        active?.cancel()
    }

    // MARK: - Framed I/O Helpers

    private func waitReady(_ conn: NWConnection) async throws {
        final class ResumeOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryClaim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
        }
        let gate = ResumeOnce()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryClaim() { cont.resume() }
                case .failed(let err):
                    if gate.tryClaim() { cont.resume(throwing: SignalingClientError.connectionFailed(err.localizedDescription)) }
                case .cancelled:
                    if gate.tryClaim() { cont.resume(throwing: SignalingClientError.connectionFailed("Connection cancelled.")) }
                default:
                    break
                }
            }
            conn.start(queue: self.ioQueue)
        }
    }

    private func sendRawFrame(conn: NWConnection, type: UInt8, payload: Data) async throws {
        let wireData = try SignalingWireFramer.encodeFrame(type: type, payload: payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: wireData, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: SignalingClientError.connectionFailed(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func receiveExactBytes(conn: NWConnection, count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, err in
                if let err {
                    cont.resume(throwing: SignalingClientError.connectionFailed(err.localizedDescription))
                    return
                }
                guard let data, data.count == count else {
                    if isComplete {
                        cont.resume(throwing: SignalingClientError.connectionFailed("Peer closed signaling socket."))
                    } else {
                        cont.resume(throwing: SignalingClientError.protocolViolation("Truncated signaling header/body."))
                    }
                    return
                }
                cont.resume(returning: data)
            }
        }
    }

    private func receiveRawFrame(conn: NWConnection) async throws -> (UInt8, Data) {
        let header = try await receiveExactBytes(conn: conn, count: 5)
        let len = (Int(header[0]) << 24)
            | (Int(header[1]) << 16)
            | (Int(header[2]) << 8)
            | Int(header[3])
        let fType = header[4]
        guard len >= 0, len <= SignalingWireFramer.maxPayloadBytes else {
            throw SignalingClientError.protocolViolation("Invalid frame payload size \(len).")
        }
        if len == 0 { return (fType, Data()) }
        let payload = try await receiveExactBytes(conn: conn, count: len)
        return (fType, payload)
    }

    private func receiveEncryptedPayload(conn: NWConnection) async throws -> Data {
        let (fType, sealed) = try await receiveRawFrame(conn: conn)
        guard fType == SignalingWireFramer.frameTypeEncryptedAEAD else {
            throw SignalingClientError.protocolViolation("Rejected unencrypted frame post-handshake.")
        }
        guard let session = lock.withLock({ aeadSession }) else {
            throw SignalingClientError.connectionFailed("Missing AEAD session.")
        }
        return try session.open(sealed)
    }

    private func startAsyncReceiveLoop(conn: NWConnection) {
        Task.detached { [weak self] in
            while let self {
                do {
                    let plaintext = try await self.receiveEncryptedPayload(conn: conn)
                    if let probe = try? JSONDecoder().decode(MessageTypeProbe.self, from: plaintext) {
                        self.onControlMessage?(probe.type, plaintext)
                    }
                } catch {
                    let cb = self.lock.withLock { self.onDisconnected }
                    cb?(error)
                    break
                }
            }
        }
    }
}
