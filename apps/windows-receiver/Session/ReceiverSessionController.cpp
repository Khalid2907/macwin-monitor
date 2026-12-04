#include "ReceiverSessionController.hpp"

#ifdef _WIN32
#include <avrt.h>
#include <ctime>
#include <nlohmann/json.hpp>
#include "wd_protocol_constants.h"

namespace wd {

static std::wstring Utf8ToWideStr(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), n);
    return out;
}

ReceiverSessionController::~ReceiverSessionController() {
    stop();
}

bool ReceiverSessionController::start(HWND renderWindow, uint16_t signalingPort) {
    stop();
    hwnd_ = renderWindow;
    port_ = signalingPort;

    wchar_t compName[MAX_COMPUTERNAME_LENGTH + 1]{};
    DWORD compLen = MAX_COMPUTERNAME_LENGTH + 1;
    if (GetComputerNameW(compName, &compLen)) {
        int uLen = WideCharToMultiByte(CP_UTF8, 0, compName, -1, nullptr, 0, nullptr, nullptr);
        if (uLen > 1) {
            receiverName_.resize(static_cast<size_t>(uLen - 1));
            WideCharToMultiByte(CP_UTF8, 0, compName, -1, receiverName_.data(), uLen, nullptr, nullptr);
        }
    }

    std::vector<uint8_t> edPriv, edPub;
    trustStore_.loadOrCreateIdentity(edPriv, edPub);
    receiverShortId_ = SignalingCryptoChannel::ShortDeviceFingerprintHex(edPub);

    capabilities_ = HardwareCapabilityDetector::Detect(hwnd_);
    if (!renderer_.initialize(hwnd_)) {
        return false;
    }
    decoder_.initialize(
        renderer_.device(),
        renderer_.dxgiDeviceManager(),
        static_cast<uint32_t>(capabilities_.maxDecodeWidth),
        static_cast<uint32_t>(capabilities_.maxDecodeHeight),
        capabilities_.hardwareH264Decode
    );

    // Create dual-stack IPv6/IPv4 listening socket
    listenSock_ = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP);
    if (listenSock_ != INVALID_SOCKET) {
        DWORD v6Only = 0;
        setsockopt(listenSock_, IPPROTO_IPV6, IPV6_V6ONLY, reinterpret_cast<const char*>(&v6Only), sizeof(v6Only));
        BOOL reuse = TRUE;
        setsockopt(listenSock_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&reuse), sizeof(reuse));

        sockaddr_in6 addr6{};
        addr6.sin6_family = AF_INET6;
        addr6.sin6_addr = in6addr_any;
        addr6.sin6_port = htons(port_);
        if (bind(listenSock_, reinterpret_cast<sockaddr*>(&addr6), sizeof(addr6)) != 0 ||
            listen(listenSock_, 2) != 0) {
            closesocket(listenSock_);
            listenSock_ = INVALID_SOCKET;
        }
    }
    if (listenSock_ == INVALID_SOCKET) {
        listenSock_ = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (listenSock_ == INVALID_SOCKET) return false;
        sockaddr_in addr4{};
        addr4.sin_family = AF_INET;
        addr4.sin_addr.s_addr = INADDR_ANY;
        addr4.sin_port = htons(port_);
        if (bind(listenSock_, reinterpret_cast<sockaddr*>(&addr4), sizeof(addr4)) != 0 ||
            listen(listenSock_, 2) != 0) {
            closesocket(listenSock_);
            listenSock_ = INVALID_SOCKET;
            return false;
        }
    }

    mdns_.startAdvertising(receiverName_, receiverShortId_, port_);

    running_ = true;
    state_ = ReceiverState::Discovering;
    setBanner(L"Ready: " + Utf8ToWideStr(receiverName_) + L" (Port " + std::to_wstring(port_) + L") — Waiting for MacBook…");

    acceptThread_ = std::thread(&ReceiverSessionController::signalingAcceptLoop, this);
    renderThread_ = std::thread(&ReceiverSessionController::decodeAndRenderLoop, this, hwnd_);
    return true;
}

void ReceiverSessionController::stop() {
    running_ = false;
    mdns_.stopAdvertising();
    frameQueue_.close();
    webrtc_.close();

    if (listenSock_ != INVALID_SOCKET) {
        closesocket(listenSock_);
        listenSock_ = INVALID_SOCKET;
    }
    if (acceptThread_.joinable()) acceptThread_.join();
    if (renderThread_.joinable()) renderThread_.join();

    std::lock_guard<std::mutex> lock(renderMutex_);
    decoder_.shutdown();
    renderer_.shutdown();
    state_ = ReceiverState::Disconnected;
}

void ReceiverSessionController::onWindowResized(uint32_t width, uint32_t height) {
    std::lock_guard<std::mutex> lock(renderMutex_);
    renderer_.resize(width, height);
}

void ReceiverSessionController::toggleFullscreen(HWND hwnd) {
    std::lock_guard<std::mutex> lock(renderMutex_);
    renderer_.toggleBorderlessFullscreen(hwnd);
}

void ReceiverSessionController::exitFullscreen(HWND hwnd) {
    std::lock_guard<std::mutex> lock(renderMutex_);
    renderer_.exitBorderlessFullscreen(hwnd);
}

void ReceiverSessionController::toggleDiagnosticsOverlay() {
    showDiagnostics_ = !showDiagnostics_.load();
}

void ReceiverSessionController::revokeTrustedMacBooks() {
    trustStore_.revokeAllTrustedSenders();
    setBanner(L"Trusted MacBook credentials revoked. Next connection will require PIN pairing.");
}

void ReceiverSessionController::setBanner(const std::wstring& msg) {
    std::lock_guard<std::mutex> lock(bannerMutex_);
    currentBannerText_ = msg;
}

std::wstring ReceiverSessionController::getBanner() {
    std::lock_guard<std::mutex> lock(bannerMutex_);
    return currentBannerText_;
}

// MARK: - Signaling Loop

void ReceiverSessionController::signalingAcceptLoop() {
    while (running_) {
        SOCKET client = accept(listenSock_, nullptr, nullptr);
        if (client == INVALID_SOCKET) {
            if (!running_) break;
            continue;
        }
        BOOL noDelay = TRUE;
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&noDelay), sizeof(noDelay));
        handleClientSocket(client);
        closesocket(client);

        if (running_) {
            state_ = ReceiverState::Reconnecting;
            setBanner(L"Connection interrupted — Holding last desktop frame & awaiting MacBook reconnect…");
        }
    }
}

void ReceiverSessionController::handleClientSocket(SOCKET clientSock) {
    uint8_t fType = 0;
    std::vector<uint8_t> rawClientHello;
    if (!RecvFramed(clientSock, fType, rawClientHello) || fType != WD_FRAME_TYPE_PLAINTEXT_HELLO) {
        return;
    }

    auto chJson = nlohmann::json::parse(rawClientHello.begin(), rawClientHello.end(), nullptr, false);
    if (chJson.is_discarded() || chJson.value("type", "") != "client_hello") return;

    const std::string senderId = chJson.value("senderDeviceId", "");
    const std::string senderName = chJson.value("senderName", "MacBook");
    const std::string senderEdB64 = chJson.value("ed25519PublicKey", "");
    const std::string senderEphB64 = chJson.value("x25519EphemeralPublicKey", "");
    const std::string reqPairingId = chJson.value("trustedPairingId", "");

    const auto senderEdRaw = SignalingCryptoChannel::Base64Decode(senderEdB64);
    const auto senderEphRaw = SignalingCryptoChannel::Base64Decode(senderEphB64);
    if (senderEdRaw.size() != 32 || senderEphRaw.size() != 32) return;

    std::vector<uint8_t> srvEdPriv, srvEdPub, srvEphPriv, srvEphPub;
    trustStore_.loadOrCreateIdentity(srvEdPriv, srvEdPub);
    SignalingCryptoChannel::GenerateX25519KeyPair(srvEphPriv, srvEphPub);

    auto remembered = trustStore_.findTrustedSender(senderId);
    const bool alreadyTrusted = remembered.has_value() &&
        remembered->ed25519PublicKeyBase64 == senderEdB64 &&
        (!reqPairingId.empty() && remembered->pairingId == reqPairingId);

    uint8_t srvNonce[16]{};
    for (int i = 0; i < 16; ++i) srvNonce[i] = static_cast<uint8_t>(rand() & 0xFF);

    nlohmann::json shJson = {
        {"type", "server_hello"},
        {"protocolVersion", 1},
        {"receiverDeviceId", receiverShortId_},
        {"receiverName", receiverName_},
        {"ed25519PublicKey", SignalingCryptoChannel::Base64Encode(srvEdPub.data(), srvEdPub.size())},
        {"x25519EphemeralPublicKey", SignalingCryptoChannel::Base64Encode(srvEphPub.data(), srvEphPub.size())},
        {"serverNonce", SignalingCryptoChannel::Base64Encode(srvNonce, sizeof(srvNonce))},
        {"requiresPinPairing", !alreadyTrusted}
    };
    const std::string shDump = shJson.dump();
    std::vector<uint8_t> rawServerHello(shDump.begin(), shDump.end());

    SignalingCryptoChannel crypto;
    if (!crypto.initializeServerSession(srvEphPriv, senderEphRaw, rawClientHello, rawServerHello)) {
        return;
    }
    if (!SendFramed(clientSock, WD_FRAME_TYPE_PLAINTEXT_HELLO, rawServerHello)) {
        return;
    }

    std::mutex sockSendMtx;

    // Mutual Authentication Step
    if (!alreadyTrusted) {
        state_ = ReceiverState::Pairing;
        const std::string pin = pinLimiter_.generateFreshPin(static_cast<uint64_t>(std::time(nullptr)));
        setBanner(L"Pairing Request from " + Utf8ToWideStr(senderName) + L" — PIN: " + Utf8ToWideStr(pin));

        bool userApproved = true;
        if (onApprovePairingPrompt) {
            userApproved = onApprovePairingPrompt(senderName, pin);
        }

        std::vector<uint8_t> sealedReq, plainReq;
        if (!RecvFramed(clientSock, fType, sealedReq) || fType != WD_FRAME_TYPE_ENCRYPTED_AEAD ||
            !crypto.open(sealedReq, plainReq)) {
            return;
        }
        auto prJson = nlohmann::json::parse(plainReq.begin(), plainReq.end(), nullptr, false);
        if (prJson.is_discarded() || prJson.value("type", "") != "pair_request") return;

        const auto clientProof = SignalingCryptoChannel::Base64Decode(prJson.value("pinProofBase64", ""));
        const auto clientSig = SignalingCryptoChannel::Base64Decode(prJson.value("identitySignatureBase64", ""));

        int retryAfter = 0;
        std::string matchedPin;
        const auto checkRes = pinLimiter_.verifyCandidateProof(
            crypto, clientProof, senderEdRaw, srvEdPub,
            static_cast<uint64_t>(std::time(nullptr)), retryAfter, matchedPin
        );

        const auto expectedClientProof = crypto.computePinProof(true, matchedPin, senderEdRaw, srvEdPub);
        const bool sigValid = (checkRes == ReceiverPinLimiter::CheckResult::Valid) &&
            userApproved &&
            crypto.verifyPairingTranscript(senderEdRaw, expectedClientProof, clientProof, clientSig);

        if (!sigValid) {
            nlohmann::json rejectResp = {
                {"type", "pair_response"},
                {"accepted", false},
                {"errorReason", userApproved ? "Invalid or expired pairing PIN." : "Declined on Windows receiver."},
                {"retryAfterSeconds", retryAfter}
            };
            SendEncryptedJson(clientSock, crypto, sockSendMtx, rejectResp.dump());
            setBanner(L"Rejected unauthorized pairing attempt from " + Utf8ToWideStr(senderName));
            return;
        }

        const std::string newPairingId = "pair-" + senderId + "-" + std::to_string(std::time(nullptr));
        const auto srvProof = crypto.computePinProof(false, matchedPin, senderEdRaw, srvEdPub);
        const auto srvSig = crypto.signPairingTranscript(srvEdPriv, srvProof);

        trustStore_.addOrUpdateTrustedSender(TrustedSenderEntry{
            newPairingId, senderId, senderName, senderEdB64
        });

        nlohmann::json acceptResp = {
            {"type", "pair_response"},
            {"accepted", true},
            {"pairingId", newPairingId},
            {"serverPinProofBase64", SignalingCryptoChannel::Base64Encode(srvProof.data(), srvProof.size())},
            {"identitySignatureBase64", SignalingCryptoChannel::Base64Encode(srvSig.data(), srvSig.size())}
        };
        if (!SendEncryptedJson(clientSock, crypto, sockSendMtx, acceptResp.dump())) return;
    } else {
        std::vector<uint8_t> sealedAuth, plainAuth;
        if (!RecvFramed(clientSock, fType, sealedAuth) || fType != WD_FRAME_TYPE_ENCRYPTED_AEAD ||
            !crypto.open(sealedAuth, plainAuth)) {
            return;
        }
        auto authJson = nlohmann::json::parse(plainAuth.begin(), plainAuth.end(), nullptr, false);
        if (authJson.is_discarded() || authJson.value("type", "") != "trust_auth") return;
        const auto clientSig = SignalingCryptoChannel::Base64Decode(authJson.value("signatureBase64", ""));
        if (!crypto.verifyTrustedReconnect(senderEdRaw, clientSig)) return;

        const auto srvSig = crypto.signTrustedReconnect(srvEdPriv);
        nlohmann::json srvAuth = {
            {"type", "trust_auth"},
            {"signatureBase64", SignalingCryptoChannel::Base64Encode(srvSig.data(), srvSig.size())}
        };
        if (!SendEncryptedJson(clientSock, crypto, sockSendMtx, srvAuth.dump())) return;
    }

    // Authenticated! Prepare WebRTC receiver & send HardwareCapabilities
    state_ = ReceiverState::Connecting;
    frameQueue_.reset();
    webrtc_.initialize();

    webrtc_.onLocalAnswer = [&](const std::string& answerSdp, const std::string& fp) {
        nlohmann::json msg = {
            {"type", "sdp_answer"},
            {"sdp", answerSdp},
            {"dtlsFingerprintSha256", fp}
        };
        SendEncryptedJson(clientSock, crypto, sockSendMtx, msg.dump());
    };
    webrtc_.onLocalCandidate = [&](const std::string& cand, const std::string& mid) {
        nlohmann::json msg = {
            {"type", "ice_candidate"},
            {"candidate", cand},
            {"mid", mid}
        };
        SendEncryptedJson(clientSock, crypto, sockSendMtx, msg.dump());
    };
    webrtc_.onStateChanged = [&](rtc::PeerConnection::State st) {
        if (st == rtc::PeerConnection::State::Connected) {
            state_ = ReceiverState::Streaming;
            setBanner(L"");
            webrtc_.requestKeyframePLI();
        } else if (st == rtc::PeerConnection::State::Failed || st == rtc::PeerConnection::State::Disconnected) {
            state_ = ReceiverState::Reconnecting;
            setBanner(L"Network degraded — Reconnecting to MacBook…");
        }
    };
    webrtc_.onEncodedVideoFrame = [&](const uint8_t* bytes, size_t len, uint32_t rtpTs) {
        diagnostics_.recordNetworkBytes(len);
        EncodedAccessUnit unit;
        unit.annexBData.assign(bytes, bytes + len);
        unit.rtpTimestamp = rtpTs;
        unit.isKeyframe = ContainsH264KeyframeNAL(bytes, len);
        if (frameQueue_.push(std::move(unit)) || frameQueue_.consumeKeyframeRequestFlag()) {
            webrtc_.requestKeyframePLI();
        }
    };

    nlohmann::json capsMsg = {
        {"type", "receiver_capabilities"},
        {"cpuCores", capabilities_.cpuCores},
        {"totalRamMB", capabilities_.totalRamMB},
        {"gpuAdapterName", capabilities_.gpuAdapterName},
        {"d3d11FeatureLevel", capabilities_.d3d11FeatureLevel},
        {"hardwareH264Decode", capabilities_.hardwareH264Decode},
        {"supportedH264Profiles", capabilities_.supportedH264Profiles},
        {"maxH264Level", capabilities_.maxH264Level},
        {"maxDecodeWidth", capabilities_.maxDecodeWidth},
        {"maxDecodeHeight", capabilities_.maxDecodeHeight},
        {"maxDecodeFps", capabilities_.maxDecodeFps},
        {"monitorWidth", capabilities_.monitorWidth},
        {"monitorHeight", capabilities_.monitorHeight},
        {"monitorRefreshHz", capabilities_.monitorRefreshHz}
    };
    if (!SendEncryptedJson(clientSock, crypto, sockSendMtx, capsMsg.dump())) return;

    // Periodic 500ms telemetry emitter thread scoped to this active session
    std::atomic<bool> sessionAlive{true};
    std::thread telemetryThread([&]() {
        uint64_t seq = 0;
        while (running_ && sessionAlive) {
            std::this_thread::sleep_for(std::chrono::milliseconds(WD_TELEMETRY_INTERVAL_MS));
            if (!running_ || !sessionAlive) break;
            if (state_ != ReceiverState::Streaming && state_ != ReceiverState::Degraded) continue;

            const auto snap = diagnostics_.snapshot(frameQueue_.droppedFrames());
            const bool needIdr = frameQueue_.consumeKeyframeRequestFlag();
            nlohmann::json report = {
                {"type", "telemetry_report"},
                {"seq", ++seq},
                {"framesReceived", snap.framesReceived},
                {"framesDecoded", snap.framesDecoded},
                {"framesDroppedQueue", snap.framesDroppedQueue},
                {"packetsLost", 0},
                {"jitterMs", 1.0},
                {"rttMs", 2.5},
                {"avgDecodeTimeMs", snap.avgDecodeMs},
                {"avgRenderTimeMs", snap.avgRenderMs},
                {"queueDepth", static_cast<int>(frameQueue_.depth())},
                {"cpuUsagePercent", snap.cpuUsagePercent},
                {"usingHardwareDecoder", snap.hardwareDecoderActive},
                {"requestKeyframe", needIdr}
            };
            const std::string dump = report.dump();
            if (!webrtc_.sendTelemetryJson(dump)) {
                SendEncryptedJson(clientSock, crypto, sockSendMtx, dump);
            }
        }
    });

    // Encrypted control loop
    while (running_) {
        std::vector<uint8_t> sealed, plain;
        if (!RecvFramed(clientSock, fType, sealed) || fType != WD_FRAME_TYPE_ENCRYPTED_AEAD ||
            !crypto.open(sealed, plain)) {
            break;
        }
        auto msg = nlohmann::json::parse(plain.begin(), plain.end(), nullptr, false);
        if (msg.is_discarded()) continue;
        const std::string mType = msg.value("type", "");

        if (mType == "sdp_offer") {
            const std::string offerSdp = msg.value("sdp", "");
            const std::string expectedFp = msg.value("dtlsFingerprintSha256", "");
            const std::string actualFp = WebRTCReceiver::ExtractDtlsFingerprintSha256(offerSdp);
            if (!expectedFp.empty() && expectedFp != actualFp) {
                break; // Pinning mismatch
            }
            webrtc_.applyRemoteOfferAndCreateAnswer(offerSdp);
        } else if (mType == "ice_candidate") {
            webrtc_.addRemoteCandidate(msg.value("candidate", ""), msg.value("mid", "video0"));
        } else if (mType == "heartbeat") {
            nlohmann::json pong = {
                {"type", "heartbeat"},
                {"seq", msg.value("seq", 0ULL)},
                {"senderTimestampUs", 0ULL},
                {"echoReceiverTimestampUs", msg.value("senderTimestampUs", 0ULL)}
            };
            SendEncryptedJson(clientSock, crypto, sockSendMtx, pong.dump());
        } else if (mType == "session_teardown") {
            break;
        }
    }

    sessionAlive = false;
    if (telemetryThread.joinable()) telemetryThread.join();
    webrtc_.close();
}

// MARK: - MMCSS Decode & Direct3D 11 Render Thread

void ReceiverSessionController::decodeAndRenderLoop(HWND hwnd) {
    DWORD taskIndex = 0;
    HANDLE mmcssHandle = AvSetMmThreadCharacteristicsW(L"Pro Audio", &taskIndex);

    while (running_) {
        auto nextUnit = frameQueue_.popWait(33); // Wakes immediately on frame arrival; 30Hz idle refresh
        if (!running_) break;

        std::lock_guard<std::mutex> lock(renderMutex_);
        if (renderer_.needsDeviceRecovery()) {
            if (renderer_.recoverGraphicsDevice(hwnd)) {
                decoder_.initialize(
                    renderer_.device(),
                    renderer_.dxgiDeviceManager(),
                    static_cast<uint32_t>(capabilities_.maxDecodeWidth),
                    static_cast<uint32_t>(capabilities_.maxDecodeHeight),
                    capabilities_.hardwareH264Decode
                );
                frameQueue_.markReferenceLostRequireKeyframe();
                webrtc_.requestKeyframePLI();
            }
        }

        const bool showDiag = showDiagnostics_.load();
        if (nextUnit.has_value()) {
            const bool reconnecting = (state_.load() == ReceiverState::Reconnecting);
            const bool ok = decoder_.decodeAccessUnit(
                nextUnit->annexBData.data(),
                nextUnit->annexBData.size(),
                nextUnit->arrivalTimeUs,
                [&](const DecodedGpuFrame& gpuFrame) {
                    diagnostics_.recordDecodeSample(gpuFrame.decodeDurationMs, gpuFrame.hardwareAccelerated);
                    double renderMs = 0.0;
                    const auto snap = diagnostics_.snapshot(frameQueue_.droppedFrames());
                    if (renderer_.presentDecodedFrame(gpuFrame, reconnecting, showDiag, snap, renderMs)) {
                        diagnostics_.recordRenderSample(renderMs);
                    }
                }
            );
            if (!ok) {
                frameQueue_.markReferenceLostRequireKeyframe();
                webrtc_.requestKeyframePLI();
            }
        } else {
            const auto snap = diagnostics_.snapshot(frameQueue_.droppedFrames());
            renderer_.presentStatusOrHeldFrame(getBanner(), showDiag, snap);
        }
    }

    if (mmcssHandle) {
        AvRevertMmThreadCharacteristics(mmcssHandle);
    }
}

// MARK: - Socket Framing Helpers

static bool SendAll(SOCKET s, const uint8_t* buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        const int n = send(s, reinterpret_cast<const char*>(buf + sent), static_cast<int>(len - sent), 0);
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

static bool RecvAll(SOCKET s, uint8_t* buf, size_t len) {
    size_t recvd = 0;
    while (recvd < len) {
        const int n = recv(s, reinterpret_cast<char*>(buf + recvd), static_cast<int>(len - recvd), 0);
        if (n <= 0) return false;
        recvd += static_cast<size_t>(n);
    }
    return true;
}

bool ReceiverSessionController::SendFramed(SOCKET sock, uint8_t frameType, const std::vector<uint8_t>& payload) {
    if (payload.size() > WD_MAX_SIGNALING_FRAME_BYTES) return false;
    const uint32_t len = static_cast<uint32_t>(payload.size());
    uint8_t hdr[5] = {
        static_cast<uint8_t>((len >> 24) & 0xFFU),
        static_cast<uint8_t>((len >> 16) & 0xFFU),
        static_cast<uint8_t>((len >> 8) & 0xFFU),
        static_cast<uint8_t>(len & 0xFFU),
        frameType
    };
    if (!SendAll(sock, hdr, 5)) return false;
    return payload.empty() || SendAll(sock, payload.data(), payload.size());
}

bool ReceiverSessionController::RecvFramed(SOCKET sock, uint8_t& outFrameType, std::vector<uint8_t>& outPayload) {
    uint8_t hdr[5]{};
    if (!RecvAll(sock, hdr, 5)) return false;
    const uint32_t len = (static_cast<uint32_t>(hdr[0]) << 24) |
                         (static_cast<uint32_t>(hdr[1]) << 16) |
                         (static_cast<uint32_t>(hdr[2]) << 8) |
                         static_cast<uint32_t>(hdr[3]);
    outFrameType = hdr[4];
    if (len > WD_MAX_SIGNALING_FRAME_BYTES) return false;
    outPayload.resize(len);
    return len == 0 || RecvAll(sock, outPayload.data(), len);
}

bool ReceiverSessionController::SendEncryptedJson(
    SOCKET sock,
    SignalingCryptoChannel& crypto,
    std::mutex& sendMtx,
    const std::string& jsonStr
) {
    std::lock_guard<std::mutex> lock(sendMtx);
    std::vector<uint8_t> plain(jsonStr.begin(), jsonStr.end());
    std::vector<uint8_t> sealed;
    if (!crypto.seal(plain, sealed)) return false;
    return SendFramed(sock, WD_FRAME_TYPE_ENCRYPTED_AEAD, sealed);
}

} // namespace wd
#endif
