#include <cassert>
#include <cstdio>
#include <cstring>
#include <array>
#include "wd_protocol_constants.h"

namespace {
std::array<uint8_t, 12> MakeNonce(uint32_t prefix, uint64_t seq) {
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

void FormatHex(const uint8_t* bytes, size_t len, char* outHex) {
    for (size_t i = 0; i < len; ++i) {
        std::snprintf(outHex + (i * 2), 3, "%02x", bytes[i]);
    }
}
} // namespace

int main() {
    // Verify C++ directional nonce generation matches shared/test-vectors/crypto_pairing_vectors.json
    char hex[25]{};

    auto n0 = MakeNonce(WD_NONCE_PREFIX_CLIENT_TO_SRV, 0);
    FormatHex(n0.data(), n0.size(), hex);
    assert(std::strcmp(hex, "433253000000000000000000") == 0);

    auto n258 = MakeNonce(WD_NONCE_PREFIX_CLIENT_TO_SRV, 258);
    FormatHex(n258.data(), n258.size(), hex);
    assert(std::strcmp(hex, "433253000000000000000102") == 0);

    auto s1 = MakeNonce(WD_NONCE_PREFIX_SRV_TO_CLIENT, 1);
    FormatHex(s1.data(), s1.size(), hex);
    assert(std::strcmp(hex, "533243000000000000000001") == 0);

    // Verify protocol security constants
    assert(WD_PAIRING_PIN_DIGITS == 6U);
    assert(WD_PAIRING_MAX_ATTEMPTS == 3U);
    assert(WD_PAIRING_LOCKOUT_SEC == 60U);
    assert(WD_PAIRING_PIN_TTL_SEC == 120U);

    std::printf("[PASS] C++20 security nonce & rate-limit protocol vectors verified.\n");
    return 0;
}
