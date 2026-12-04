#pragma once

#include <cstdint>
#include <array>
#include <string>
#include <vector>
#include <mutex>
#include <optional>
#include "wd_protocol_constants.h"

namespace wd {

struct TrustedSenderEntry {
    std::string pairingId;
    std::string senderDeviceId;
    std::string senderName;
    std::string ed25519PublicKeyBase64;
};

/// Cross-platform wire-compatible X25519 + HKDF-SHA256 + AES-256-GCM + Ed25519 cryptographic session
/// matching macOS `SignalingAEADSession` (`PROTOCOL.md` v1.0) byte-for-byte, paired with Windows DPAPI
/// (`CryptProtectData`) persistent identity and trusted-device storage.
class SignalingCryptoChannel {
public:
    static std::array<uint8_t, 12> MakeDirectionalNonce(uint32_t prefix, uint64_t seq) noexcept;
    static std::string Base64Encode(const uint8_t* data, size_t len);
    static std::vector<uint8_t> Base64Decode(const std::string& b64);
    static std::string ShortDeviceFingerprintHex(const std::vector<uint8_t>& ed25519PublicRaw);
    static bool ConstantTimeEquals(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b) noexcept;

    static void GenerateEd25519KeyPair(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32);
    static void GenerateX25519KeyPair(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32);

    bool initializeServerSession(
        const std::vector<uint8_t>& serverX25519Priv32,
        const std::vector<uint8_t>& clientX25519Pub32,
        const std::vector<uint8_t>& rawClientHello,
        const std::vector<uint8_t>& rawServerHello
    );

    bool seal(const std::vector<uint8_t>& plaintext, std::vector<uint8_t>& outPacket);
    bool open(const std::vector<uint8_t>& packet, std::vector<uint8_t>& outPlaintext);

    std::vector<uint8_t> computePinProof(
        bool isClientProof,
        const std::string& pin,
        const std::vector<uint8_t>& senderEd25519Pub,
        const std::vector<uint8_t>& receiverEd25519Pub
    ) const;

    std::vector<uint8_t> signPairingTranscript(
        const std::vector<uint8_t>& ed25519Priv32,
        const std::vector<uint8_t>& pinProof
    ) const;

    bool verifyPairingTranscript(
        const std::vector<uint8_t>& peerEd25519Pub32,
        const std::vector<uint8_t>& expectedPinProof,
        const std::vector<uint8_t>& receivedPinProof,
        const std::vector<uint8_t>& signature
    ) const;

    std::vector<uint8_t> signTrustedReconnect(const std::vector<uint8_t>& ed25519Priv32) const;
    bool verifyTrustedReconnect(
        const std::vector<uint8_t>& peerEd25519Pub32,
        const std::vector<uint8_t>& signature
    ) const;

private:
    std::array<uint8_t, 32> txKey_{}; // Server -> Client
    std::array<uint8_t, 32> rxKey_{}; // Client -> Server
    std::array<uint8_t, 32> authBindingKey_{};
    std::array<uint8_t, 32> transcriptHash_{};
    uint64_t txSeq_ = 0;
    uint64_t rxSeq_ = 0;
    bool initialized_ = false;
};

/// Rate-limits PIN pairing attempts (max 3 failures -> 60s lockout, 120s PIN TTL).
class ReceiverPinLimiter {
public:
    std::string generateFreshPin(uint64_t nowEpochSec);

    enum class CheckResult {
        Valid,
        WrongPin,
        Expired,
        LockedOut
    };

    CheckResult verifyCandidateProof(
        const SignalingCryptoChannel& channel,
        const std::vector<uint8_t>& receivedClientProof,
        const std::vector<uint8_t>& senderEdPub,
        const std::vector<uint8_t>& receiverEdPub,
        uint64_t nowEpochSec,
        int& outRetryAfterSec,
        std::string& outMatchedPin
    );

    std::string currentActivePin() const;

private:
    mutable std::mutex mutex_;
    std::string activePin_;
    uint64_t issuedAtSec_ = 0;
    int failedAttempts_ = 0;
    uint64_t lockoutUntilSec_ = 0;
};

/// Stores persistent Ed25519 device identity and trusted MacBook senders encrypted under Windows DPAPI
/// (`CryptProtectData` bound to the current Windows user account).
class WindowsTrustStore {
public:
    bool loadOrCreateIdentity(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32);
    std::vector<TrustedSenderEntry> listTrustedSenders();
    std::optional<TrustedSenderEntry> findTrustedSender(const std::string& senderDeviceId);
    bool addOrUpdateTrustedSender(const TrustedSenderEntry& entry);
    bool revokeAllTrustedSenders();

private:
    bool loadFromDiskLocked();
    bool saveToDiskLocked();

    std::mutex mutex_;
    bool loaded_ = false;
    std::vector<uint8_t> edPriv32_;
    std::vector<uint8_t> edPub32_;
    std::vector<TrustedSenderEntry> senders_;
};

} // namespace wd
