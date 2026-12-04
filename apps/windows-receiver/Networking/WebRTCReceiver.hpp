#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include <rtc/rtc.hpp>

namespace wd {

/// Native C++20 WebRTC Receiver wrapping `libdatachannel` v0.25.0 (`rtc::PeerConnection`),
/// configured with pure LAN ICE host candidates, DTLS-SRTP encryption, `rtc::H264RtpDepacketizer`
/// (`Separator::LongStartSequence`), `rtc::RtcpReceivingSession` (automatic RTCP RR & NACKs),
/// PLI keyframe requests, and telemetry DataChannel transport.
class WebRTCReceiver {
public:
    WebRTCReceiver() = default;
    ~WebRTCReceiver();

    bool initialize();
    void close();

    bool applyRemoteOfferAndCreateAnswer(const std::string& offerSdp);
    bool addRemoteCandidate(const std::string& candidate, const std::string& mid);

    bool requestKeyframePLI();
    bool sendTelemetryJson(const std::string& jsonText);

    static std::string ExtractDtlsFingerprintSha256(const std::string& sdp);

    std::function<void(const std::string& answerSdp, const std::string& dtlsFp)> onLocalAnswer;
    std::function<void(const std::string& candidate, const std::string& mid)> onLocalCandidate;
    std::function<void(rtc::PeerConnection::State state)> onStateChanged;
    std::function<void(const uint8_t* annexBData, size_t len, uint32_t rtpTimestamp)> onEncodedVideoFrame;

private:
    std::mutex mutex_;
    std::shared_ptr<rtc::PeerConnection> pc_;
    std::shared_ptr<rtc::Track> videoTrack_;
    std::shared_ptr<rtc::DataChannel> controlChannel_;
};

} // namespace wd
