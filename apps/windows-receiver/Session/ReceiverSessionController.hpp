#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include "Decoding/HardwareVideoDecoder.hpp"
#include "Diagnostics/HardwareCapabilityDetector.hpp"
#include "Diagnostics/ReceiverDiagnostics.hpp"
#include "Networking/MdnsAdvertiser.hpp"
#include "Networking/WebRTCReceiver.hpp"
#include "Rendering/DisplayRenderer.hpp"
#include "Security/WindowsTrustAndCrypto.hpp"
#include "Session/BoundedFrameQueue.hpp"

namespace wd {

enum class ReceiverState {
    Idle,
    Discovering,
    Pairing,
    Connecting,
    Streaming,
    Degraded,
    Reconnecting,
    Disconnected
};

class ReceiverSessionController {
public:
    ReceiverSessionController() = default;
    ~ReceiverSessionController();

    bool start(HWND renderWindow, uint16_t signalingPort = WD_DEFAULT_SIGNALING_PORT);
    void stop();

    void onWindowResized(uint32_t width, uint32_t height);
    void toggleFullscreen(HWND hwnd);
    void exitFullscreen(HWND hwnd);
    void toggleDiagnosticsOverlay();
    void revokeTrustedMacBooks();

    /// Invoked by Win32 UI to ask explicit user approval on initial PIN pairing.
    std::function<bool(const std::string& senderName, const std::string& activePin)> onApprovePairingPrompt;

    std::string deviceDisplayName() const { return receiverName_; }
    std::string shortDeviceId() const { return receiverShortId_; }

private:
    void signalingAcceptLoop();
    void handleClientSocket(SOCKET clientSock);
    void decodeAndRenderLoop(HWND hwnd);

    static bool SendFramed(SOCKET sock, uint8_t frameType, const std::vector<uint8_t>& payload);
    static bool RecvFramed(SOCKET sock, uint8_t& outFrameType, std::vector<uint8_t>& outPayload);
    static bool SendEncryptedJson(SOCKET sock, SignalingCryptoChannel& crypto, std::mutex& sendMtx, const std::string& jsonStr);

    HWND hwnd_ = nullptr;
    uint16_t port_ = WD_DEFAULT_SIGNALING_PORT;
    std::string receiverName_ = "Windows-Monitor";
    std::string receiverShortId_;

    WindowsTrustStore trustStore_;
    ReceiverPinLimiter pinLimiter_;
    MdnsAdvertiser mdns_;
    HardwareCapabilities capabilities_;
    DisplayRenderer renderer_;
    HardwareVideoDecoder decoder_;
    WebRTCReceiver webrtc_;
    BoundedFrameQueue frameQueue_{WD_WINDOWS_DECODE_QUEUE_DEPTH};
    ReceiverDiagnostics diagnostics_;

    std::mutex renderMutex_;
    std::atomic<bool> running_{false};
    std::atomic<bool> showDiagnostics_{false}; // Disabled by default per Section 14
    std::atomic<ReceiverState> state_{ReceiverState::Idle};

    SOCKET listenSock_ = INVALID_SOCKET;
    std::thread acceptThread_;
    std::thread renderThread_;
    std::wstring currentBannerText_ = L"Waiting for MacBook on local network…";
    std::mutex bannerMutex_;

    void setBanner(const std::wstring& msg);
    std::wstring getBanner();
};

} // namespace wd
#endif
