#include "WindowsTrustAndCrypto.hpp"

#include <openssl/evp.h>
#include <openssl/kdf.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>
#include <openssl/crypto.h>
#include <cstring>
#include <cstdio>
#include <fstream>
#include <nlohmann/json.hpp>

#ifdef _WIN32
#include <windows.h>
#include <wincrypt.h>
#include <shlobj.h>
#endif

namespace wd {

std::array<uint8_t, 12> SignalingCryptoChannel::MakeDirectionalNonce(uint32_t prefix, uint64_t seq) noexcept {
    std::array<uint8_t, 12> n{};
    n[0] = static_cast<uint8_t>((prefix >> 24) & 0xFFU);
    n[1] = static_cast<uint8_t>((prefix >> 16) & 0xFFU);
    n[2] = static_cast<uint8_t>((prefix >> 8) & 0xFFU);
    n[3] = static_cast<uint8_t>(prefix & 0xFFU);
    for (int i = 0; i < 8; ++i) {
        n[4 + i] = static_cast<uint8_t>((seq >> ((7 - i) * 8)) & 0xFFU);
    }
    return n;
}

std::string SignalingCryptoChannel::Base64Encode(const uint8_t* data, size_t len) {
    if (!data || len == 0) return {};
    std::string out(4 * ((len + 2) / 3), '\0');
    const int written = EVP_EncodeBlock(reinterpret_cast<unsigned char*>(out.data()), data, static_cast<int>(len));
    if (written > 0) out.resize(static_cast<size_t>(written));
    return out;
}

std::vector<uint8_t> SignalingCryptoChannel::Base64Decode(const std::string& b64) {
    if (b64.empty()) return {};
    std::vector<uint8_t> buf(b64.size(), 0);
    EVP_ENCODE_CTX* ctx = EVP_ENCODE_CTX_new();
    if (!ctx) return {};
    int outLen1 = 0, outLen2 = 0;
    EVP_DecodeInit(ctx);
    if (EVP_DecodeUpdate(ctx, buf.data(), &outLen1,
                         reinterpret_cast<const unsigned char*>(b64.data()),
                         static_cast<int>(b64.size())) < 0 ||
        EVP_DecodeFinal(ctx, buf.data() + outLen1, &outLen2) < 0) {
        EVP_ENCODE_CTX_free(ctx);
        return {};
    }
    EVP_ENCODE_CTX_free(ctx);
    buf.resize(static_cast<size_t>(outLen1 + outLen2));
    return buf;
}

std::string SignalingCryptoChannel::ShortDeviceFingerprintHex(const std::vector<uint8_t>& ed25519PublicRaw) {
    unsigned char digest[32]{};
    unsigned int dLen = 0;
    EVP_Digest(ed25519PublicRaw.data(), ed25519PublicRaw.size(), digest, &dLen, EVP_sha256(), nullptr);
    char hex[17]{};
    for (int i = 0; i < 8; ++i) {
        snprintf(hex + (i * 2), 3, "%02x", digest[i]);
    }
    return std::string(hex, 16);
}

bool SignalingCryptoChannel::ConstantTimeEquals(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b) noexcept {
    if (a.size() != b.size()) return false;
    return CRYPTO_memcmp(a.data(), b.data(), a.size()) == 0;
}

static void GenerateRawCurveKeyPair(int nid, std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32) {
    EVP_PKEY_CTX* pctx = EVP_PKEY_CTX_new_id(nid, nullptr);
    EVP_PKEY* pkey = nullptr;
    EVP_PKEY_keygen_init(pctx);
    EVP_PKEY_keygen(pctx, &pkey);

    size_t privLen = 32, pubLen = 32;
    outPriv32.resize(32);
    outPub32.resize(32);
    EVP_PKEY_get_raw_private_key(pkey, outPriv32.data(), &privLen);
    EVP_PKEY_get_raw_public_key(pkey, outPub32.data(), &pubLen);

    EVP_PKEY_free(pkey);
    EVP_PKEY_CTX_free(pctx);
}

void SignalingCryptoChannel::GenerateEd25519KeyPair(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32) {
    GenerateRawCurveKeyPair(EVP_PKEY_ED25519, outPriv32, outPub32);
}

void SignalingCryptoChannel::GenerateX25519KeyPair(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32) {
    GenerateRawCurveKeyPair(EVP_PKEY_X25519, outPriv32, outPub32);
}

static bool DeriveHkdfSha256(
    const uint8_t* ikm, size_t ikmLen,
    const uint8_t* salt, size_t saltLen,
    const char* infoStr,
    uint8_t* outKey32
) {
    EVP_PKEY_CTX* kctx = EVP_PKEY_CTX_new_id(EVP_PKEY_HKDF, nullptr);
    if (!kctx) return false;
    size_t outLen = 32;
    const bool ok =
        EVP_PKEY_derive_init(kctx) > 0 &&
        EVP_PKEY_CTX_set_hkdf_md(kctx, EVP_sha256()) > 0 &&
        EVP_PKEY_CTX_set1_hkdf_salt(kctx, salt, static_cast<int>(saltLen)) > 0 &&
        EVP_PKEY_CTX_set1_hkdf_key(kctx, ikm, static_cast<int>(ikmLen)) > 0 &&
        EVP_PKEY_CTX_add1_hkdf_info(kctx, reinterpret_cast<const unsigned char*>(infoStr),
                                     static_cast<int>(strlen(infoStr))) > 0 &&
        EVP_PKEY_derive(kctx, outKey32, &outLen) > 0 &&
        outLen == 32;
    EVP_PKEY_CTX_free(kctx);
    return ok;
}

bool SignalingCryptoChannel::initializeServerSession(
    const std::vector<uint8_t>& serverX25519Priv32,
    const std::vector<uint8_t>& clientX25519Pub32,
    const std::vector<uint8_t>& rawClientHello,
    const std::vector<uint8_t>& rawServerHello
) {
    if (serverX25519Priv32.size() != 32 || clientX25519Pub32.size() != 32) return false;

    EVP_PKEY* localKey = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, nullptr, serverX25519Priv32.data(), 32);
    EVP_PKEY* peerKey = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, nullptr, clientX25519Pub32.data(), 32);
    if (!localKey || !peerKey) {
        EVP_PKEY_free(localKey);
        EVP_PKEY_free(peerKey);
        return false;
    }

    EVP_PKEY_CTX* dctx = EVP_PKEY_CTX_new(localKey, nullptr);
    uint8_t sharedSecret[32]{};
    size_t secretLen = sizeof(sharedSecret);
    const bool derived = dctx &&
        EVP_PKEY_derive_init(dctx) > 0 &&
        EVP_PKEY_derive_set_peer(dctx, peerKey) > 0 &&
        EVP_PKEY_derive(dctx, sharedSecret, &secretLen) > 0 &&
        secretLen == 32;

    EVP_PKEY_CTX_free(dctx);
    EVP_PKEY_free(localKey);
    EVP_PKEY_free(peerKey);
    if (!derived) return false;

    // Transcript hash = SHA256("WD-v1-Transcript" || rawClientHello || rawServerHello)
    EVP_MD_CTX* md = EVP_MD_CTX_new();
    unsigned int mdLen = 0;
    EVP_DigestInit_ex(md, EVP_sha256(), nullptr);
    EVP_DigestUpdate(md, WD_TRANSCRIPT_PREFIX, strlen(WD_TRANSCRIPT_PREFIX));
    EVP_DigestUpdate(md, rawClientHello.data(), rawClientHello.size());
    EVP_DigestUpdate(md, rawServerHello.data(), rawServerHello.size());
    EVP_DigestFinal_ex(md, transcriptHash_.data(), &mdLen);
    EVP_MD_CTX_free(md);

    std::array<uint8_t, 32> c2s{}, s2c{};
    if (!DeriveHkdfSha256(sharedSecret, 32, transcriptHash_.data(), 32, WD_HKDF_INFO_C2S_KEY, c2s.data()) ||
        !DeriveHkdfSha256(sharedSecret, 32, transcriptHash_.data(), 32, WD_HKDF_INFO_S2C_KEY, s2c.data()) ||
        !DeriveHkdfSha256(sharedSecret, 32, transcriptHash_.data(), 32, WD_HKDF_INFO_AUTH_BINDING, authBindingKey_.data())) {
        OPENSSL_cleanse(sharedSecret, sizeof(sharedSecret));
        return false;
    }
    OPENSSL_cleanse(sharedSecret, sizeof(sharedSecret));

    rxKey_ = c2s;
    txKey_ = s2c;
    txSeq_ = 0;
    rxSeq_ = 0;
    initialized_ = true;
    return true;
}

bool SignalingCryptoChannel::seal(const std::vector<uint8_t>& plaintext, std::vector<uint8_t>& outPacket) {
    if (!initialized_) return false;
    const uint64_t seq = txSeq_++;
    const auto nonce = MakeDirectionalNonce(WD_NONCE_PREFIX_SRV_TO_CLIENT, seq);

    uint8_t aad[8]{};
    for (int i = 0; i < 8; ++i) aad[i] = static_cast<uint8_t>((seq >> ((7 - i) * 8)) & 0xFFU);

    outPacket.resize(8 + plaintext.size() + 16);
    memcpy(outPacket.data(), aad, 8);

    EVP_CIPHER_CTX* ctx = EVP_CIPHER_CTX_new();
    int len = 0, finalLen = 0;
    const bool ok = ctx &&
        EVP_EncryptInit_ex(ctx, EVP_aes_256_gcm(), nullptr, nullptr, nullptr) > 0 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, nullptr) > 0 &&
        EVP_EncryptInit_ex(ctx, nullptr, nullptr, txKey_.data(), nonce.data()) > 0 &&
        EVP_EncryptUpdate(ctx, nullptr, &len, aad, 8) > 0 &&
        EVP_EncryptUpdate(ctx, outPacket.data() + 8, &len, plaintext.data(), static_cast<int>(plaintext.size())) > 0 &&
        EVP_EncryptFinal_ex(ctx, outPacket.data() + 8 + len, &finalLen) > 0 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, outPacket.data() + 8 + plaintext.size()) > 0;
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}

bool SignalingCryptoChannel::open(const std::vector<uint8_t>& packet, std::vector<uint8_t>& outPlaintext) {
    if (!initialized_ || packet.size() < 24) return false;
    uint64_t seq = 0;
    for (int i = 0; i < 8; ++i) seq = (seq << 8) | packet[i];
    if (seq != rxSeq_) return false;
    ++rxSeq_;

    const auto nonce = MakeDirectionalNonce(WD_NONCE_PREFIX_CLIENT_TO_SRV, seq);
    const size_t bodyLen = packet.size() - 8 - 16;
    outPlaintext.resize(bodyLen);

    EVP_CIPHER_CTX* ctx = EVP_CIPHER_CTX_new();
    int len = 0, finalLen = 0;
    bool ok = ctx &&
        EVP_DecryptInit_ex(ctx, EVP_aes_256_gcm(), nullptr, nullptr, nullptr) > 0 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, nullptr) > 0 &&
        EVP_DecryptInit_ex(ctx, nullptr, nullptr, rxKey_.data(), nonce.data()) > 0 &&
        EVP_DecryptUpdate(ctx, nullptr, &len, packet.data(), 8) > 0 &&
        EVP_DecryptUpdate(ctx, outPlaintext.data(), &len, packet.data() + 8, static_cast<int>(bodyLen)) > 0 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, const_cast<uint8_t*>(packet.data() + 8 + bodyLen)) > 0 &&
        EVP_DecryptFinal_ex(ctx, outPlaintext.data() + len, &finalLen) > 0;
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}

std::vector<uint8_t> SignalingCryptoChannel::computePinProof(
    bool isClientProof,
    const std::string& pin,
    const std::vector<uint8_t>& senderEd25519Pub,
    const std::vector<uint8_t>& receiverEd25519Pub
) const {
    const char* prefix = isClientProof ? WD_PIN_PROOF_CLIENT_PREFIX : WD_PIN_PROOF_SERVER_PREFIX;
    std::vector<uint8_t> msg;
    msg.insert(msg.end(), prefix, prefix + strlen(prefix));
    msg.insert(msg.end(), pin.begin(), pin.end());
    if (isClientProof) {
        msg.insert(msg.end(), senderEd25519Pub.begin(), senderEd25519Pub.end());
        msg.insert(msg.end(), receiverEd25519Pub.begin(), receiverEd25519Pub.end());
    } else {
        msg.insert(msg.end(), receiverEd25519Pub.begin(), receiverEd25519Pub.end());
        msg.insert(msg.end(), senderEd25519Pub.begin(), senderEd25519Pub.end());
    }

    std::vector<uint8_t> mac(32);
    unsigned int macLen = 0;
    HMAC(EVP_sha256(), authBindingKey_.data(), 32, msg.data(), msg.size(), mac.data(), &macLen);
    return mac;
}

static std::vector<uint8_t> Ed25519Sign(const std::vector<uint8_t>& priv32, const std::vector<uint8_t>& payload) {
    EVP_PKEY* pkey = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nullptr, priv32.data(), priv32.size());
    if (!pkey) return {};
    EVP_MD_CTX* mctx = EVP_MD_CTX_new();
    std::vector<uint8_t> sig(64);
    size_t sigLen = 64;
    const bool ok = mctx &&
        EVP_DigestSignInit(mctx, nullptr, nullptr, nullptr, pkey) > 0 &&
        EVP_DigestSign(mctx, sig.data(), &sigLen, payload.data(), payload.size()) > 0;
    EVP_MD_CTX_free(mctx);
    EVP_PKEY_free(pkey);
    return ok ? sig : std::vector<uint8_t>{};
}

static bool Ed25519Verify(
    const std::vector<uint8_t>& pub32,
    const std::vector<uint8_t>& payload,
    const std::vector<uint8_t>& sig
) {
    if (pub32.size() != 32 || sig.size() != 64) return false;
    EVP_PKEY* pkey = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, nullptr, pub32.data(), 32);
    if (!pkey) return false;
    EVP_MD_CTX* mctx = EVP_MD_CTX_new();
    const bool ok = mctx &&
        EVP_DigestVerifyInit(mctx, nullptr, nullptr, nullptr, pkey) > 0 &&
        EVP_DigestVerify(mctx, sig.data(), sig.size(), payload.data(), payload.size()) == 1;
    EVP_MD_CTX_free(mctx);
    EVP_PKEY_free(pkey);
    return ok;
}

std::vector<uint8_t> SignalingCryptoChannel::signPairingTranscript(
    const std::vector<uint8_t>& ed25519Priv32,
    const std::vector<uint8_t>& pinProof
) const {
    std::vector<uint8_t> payload(transcriptHash_.begin(), transcriptHash_.end());
    payload.insert(payload.end(), pinProof.begin(), pinProof.end());
    return Ed25519Sign(ed25519Priv32, payload);
}

bool SignalingCryptoChannel::verifyPairingTranscript(
    const std::vector<uint8_t>& peerEd25519Pub32,
    const std::vector<uint8_t>& expectedPinProof,
    const std::vector<uint8_t>& receivedPinProof,
    const std::vector<uint8_t>& signature
) const {
    if (!ConstantTimeEquals(expectedPinProof, receivedPinProof)) return false;
    std::vector<uint8_t> payload(transcriptHash_.begin(), transcriptHash_.end());
    payload.insert(payload.end(), receivedPinProof.begin(), receivedPinProof.end());
    return Ed25519Verify(peerEd25519Pub32, payload, signature);
}

std::vector<uint8_t> SignalingCryptoChannel::signTrustedReconnect(const std::vector<uint8_t>& ed25519Priv32) const {
    std::vector<uint8_t> payload(WD_TRUST_RECONNECT_PREFIX, WD_TRUST_RECONNECT_PREFIX + strlen(WD_TRUST_RECONNECT_PREFIX));
    payload.insert(payload.end(), authBindingKey_.begin(), authBindingKey_.end());
    payload.insert(payload.end(), transcriptHash_.begin(), transcriptHash_.end());
    return Ed25519Sign(ed25519Priv32, payload);
}

bool SignalingCryptoChannel::verifyTrustedReconnect(
    const std::vector<uint8_t>& peerEd25519Pub32,
    const std::vector<uint8_t>& signature
) const {
    std::vector<uint8_t> payload(WD_TRUST_RECONNECT_PREFIX, WD_TRUST_RECONNECT_PREFIX + strlen(WD_TRUST_RECONNECT_PREFIX));
    payload.insert(payload.end(), authBindingKey_.begin(), authBindingKey_.end());
    payload.insert(payload.end(), transcriptHash_.begin(), transcriptHash_.end());
    return Ed25519Verify(peerEd25519Pub32, payload, signature);
}

// MARK: - ReceiverPinLimiter

std::string ReceiverPinLimiter::generateFreshPin(uint64_t nowEpochSec) {
    uint32_t rnd = 0;
    RAND_bytes(reinterpret_cast<unsigned char*>(&rnd), sizeof(rnd));
    char buf[8]{};
    snprintf(buf, sizeof(buf), "%06u", rnd % 1000000U);

    std::lock_guard<std::mutex> lock(mutex_);
    activePin_ = buf;
    issuedAtSec_ = nowEpochSec;
    failedAttempts_ = 0;
    return activePin_;
}

std::string ReceiverPinLimiter::currentActivePin() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return activePin_;
}

ReceiverPinLimiter::CheckResult ReceiverPinLimiter::verifyCandidateProof(
    const SignalingCryptoChannel& channel,
    const std::vector<uint8_t>& receivedClientProof,
    const std::vector<uint8_t>& senderEdPub,
    const std::vector<uint8_t>& receiverEdPub,
    uint64_t nowEpochSec,
    int& outRetryAfterSec,
    std::string& outMatchedPin
) {
    std::lock_guard<std::mutex> lock(mutex_);
    outRetryAfterSec = 0;
    if (nowEpochSec < lockoutUntilSec_) {
        outRetryAfterSec = static_cast<int>(lockoutUntilSec_ - nowEpochSec);
        return CheckResult::LockedOut;
    }
    if (activePin_.empty() || (nowEpochSec - issuedAtSec_) > WD_PAIRING_PIN_TTL_SEC) {
        activePin_.clear();
        return CheckResult::Expired;
    }

    const auto expected = channel.computePinProof(true, activePin_, senderEdPub, receiverEdPub);
    if (!SignalingCryptoChannel::ConstantTimeEquals(expected, receivedClientProof)) {
        ++failedAttempts_;
        if (failedAttempts_ >= static_cast<int>(WD_PAIRING_MAX_ATTEMPTS)) {
            activePin_.clear();
            failedAttempts_ = 0;
            lockoutUntilSec_ = nowEpochSec + WD_PAIRING_LOCKOUT_SEC;
            outRetryAfterSec = static_cast<int>(WD_PAIRING_LOCKOUT_SEC);
            return CheckResult::LockedOut;
        }
        return CheckResult::WrongPin;
    }

    outMatchedPin = activePin_;
    activePin_.clear();
    failedAttempts_ = 0;
    return CheckResult::Valid;
}

// MARK: - WindowsTrustStore (DPAPI Protected)

bool WindowsTrustStore::loadOrCreateIdentity(std::vector<uint8_t>& outPriv32, std::vector<uint8_t>& outPub32) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!loaded_) {
        loadFromDiskLocked();
        loaded_ = true;
    }
    if (edPriv32_.size() != 32 || edPub32_.size() != 32) {
        SignalingCryptoChannel::GenerateEd25519KeyPair(edPriv32_, edPub32_);
        saveToDiskLocked();
    }
    outPriv32 = edPriv32_;
    outPub32 = edPub32_;
    return true;
}

std::vector<TrustedSenderEntry> WindowsTrustStore::listTrustedSenders() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!loaded_) {
        loadFromDiskLocked();
        loaded_ = true;
    }
    return senders_;
}

std::optional<TrustedSenderEntry> WindowsTrustStore::findTrustedSender(const std::string& senderDeviceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!loaded_) {
        loadFromDiskLocked();
        loaded_ = true;
    }
    for (const auto& s : senders_) {
        if (s.senderDeviceId == senderDeviceId) return s;
    }
    return std::nullopt;
}

bool WindowsTrustStore::addOrUpdateTrustedSender(const TrustedSenderEntry& entry) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!loaded_) {
        loadFromDiskLocked();
        loaded_ = true;
    }
    senders_.erase(
        std::remove_if(senders_.begin(), senders_.end(), [&](const TrustedSenderEntry& e) {
            return e.senderDeviceId == entry.senderDeviceId;
        }),
        senders_.end()
    );
    senders_.push_back(entry);
    return saveToDiskLocked();
}

bool WindowsTrustStore::revokeAllTrustedSenders() {
    std::lock_guard<std::mutex> lock(mutex_);
    senders_.clear();
    return saveToDiskLocked();
}

#ifdef _WIN32
static std::wstring GetStoreFilePath() {
    PWSTR localAppData = nullptr;
    std::wstring dir = L".";
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &localAppData)) && localAppData) {
        dir = std::wstring(localAppData) + L"\\WirelessDisplay";
        CoTaskMemFree(localAppData);
        CreateDirectoryW(dir.c_str(), nullptr);
    }
    return dir + L"\\trust_store.dpapi";
}

bool WindowsTrustStore::loadFromDiskLocked() {
    std::ifstream ifs(GetStoreFilePath(), std::ios::binary);
    if (!ifs) return false;
    std::vector<uint8_t> encrypted((std::istreambuf_iterator<char>(ifs)), std::istreambuf_iterator<char>());
    if (encrypted.empty()) return false;

    DATA_BLOB inBlob{static_cast<DWORD>(encrypted.size()), encrypted.data()};
    DATA_BLOB outBlob{};
    if (!CryptUnprotectData(&inBlob, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &outBlob)) {
        return false;
    }
    std::string jsonText(reinterpret_cast<const char*>(outBlob.pbData), outBlob.cbData);
    SecureZeroMemory(outBlob.pbData, outBlob.cbData);
    LocalFree(outBlob.pbData);

    auto doc = nlohmann::json::parse(jsonText, nullptr, false);
    if (doc.is_discarded()) return false;

    edPriv32_ = SignalingCryptoChannel::Base64Decode(doc.value("edPriv", ""));
    edPub32_ = SignalingCryptoChannel::Base64Decode(doc.value("edPub", ""));
    senders_.clear();
    if (doc.contains("senders") && doc["senders"].is_array()) {
        for (const auto& item : doc["senders"]) {
            TrustedSenderEntry e;
            e.pairingId = item.value("pairingId", "");
            e.senderDeviceId = item.value("senderDeviceId", "");
            e.senderName = item.value("senderName", "");
            e.ed25519PublicKeyBase64 = item.value("edPub", "");
            senders_.push_back(std::move(e));
        }
    }
    return true;
}

bool WindowsTrustStore::saveToDiskLocked() {
    nlohmann::json arr = nlohmann::json::array();
    for (const auto& s : senders_) {
        arr.push_back({
            {"pairingId", s.pairingId},
            {"senderDeviceId", s.senderDeviceId},
            {"senderName", s.senderName},
            {"edPub", s.ed25519PublicKeyBase64}
        });
    }
    nlohmann::json doc = {
        {"edPriv", SignalingCryptoChannel::Base64Encode(edPriv32_.data(), edPriv32_.size())},
        {"edPub", SignalingCryptoChannel::Base64Encode(edPub32_.data(), edPub32_.size())},
        {"senders", arr}
    };
    std::string serialized = doc.dump();

    DATA_BLOB inBlob{static_cast<DWORD>(serialized.size()), reinterpret_cast<BYTE*>(serialized.data())};
    DATA_BLOB outBlob{};
    if (!CryptProtectData(&inBlob, L"WirelessDisplayTrustStore", nullptr, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &outBlob)) {
        SecureZeroMemory(serialized.data(), serialized.size());
        return false;
    }
    SecureZeroMemory(serialized.data(), serialized.size());

    std::ofstream ofs(GetStoreFilePath(), std::ios::binary | std::ios::trunc);
    ofs.write(reinterpret_cast<const char*>(outBlob.pbData), outBlob.cbData);
    LocalFree(outBlob.pbData);
    return ofs.good();
}
#else
bool WindowsTrustStore::loadFromDiskLocked() { return false; }
bool WindowsTrustStore::saveToDiskLocked() { return true; }
#endif

} // namespace wd
