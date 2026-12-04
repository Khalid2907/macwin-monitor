#include "WebRTCReceiver.hpp"
#include <sstream>

namespace wd {

WebRTCReceiver::~WebRTCReceiver() {
    close();
}

bool WebRTCReceiver::initialize() {
    close();

    rtc::InitLogger(rtc::LogLevel::Warning);
    rtc::Configuration config;
    config.iceServers.clear(); // Pure LAN ICE host candidates without internet STUN/TURN
    config.disableAutoNegotiation = true;

    auto pc = std::make_shared<rtc::PeerConnection>(config);

    pc->onLocalDescription([this](rtc::Description desc) {
        const std::string sdp = std::string(desc);
        const std::string fp = ExtractDtlsFingerprintSha256(sdp);
        if (onLocalAnswer) {
            onLocalAnswer(sdp, fp);
        }
    });

    pc->onLocalCandidate([this](rtc::Candidate cand) {
        if (onLocalCandidate) {
            onLocalCandidate(std::string(cand), cand.mid());
        }
    });

    pc->onStateChange([this](rtc::PeerConnection::State state) {
        if (onStateChanged) {
            onStateChanged(state);
        }
    });

    pc->onDataChannel([this](std::shared_ptr<rtc::DataChannel> dc) {
        std::lock_guard<std::mutex> lock(mutex_);
        controlChannel_ = std::move(dc);
    });

    pc->onTrack([this](std::shared_ptr<rtc::Track> track) {
        auto depacketizer = std::make_shared<rtc::H264RtpDepacketizer>(
            rtc::NalUnit::Separator::LongStartSequence
        );
        auto rtcpSession = std::make_shared<rtc::RtcpReceivingSession>();
        depacketizer->addToChain(rtcpSession);
        track->setMediaHandler(depacketizer);

        track->onFrame([this](rtc::binary data, rtc::FrameInfo info) {
            if (!data.empty() && onEncodedVideoFrame) {
                onEncodedVideoFrame(
                    reinterpret_cast<const uint8_t*>(data.data()),
                    data.size(),
                    info.timestamp
                );
            }
        });

        std::lock_guard<std::mutex> lock(mutex_);
        videoTrack_ = std::move(track);
    });

    std::lock_guard<std::mutex> lock(mutex_);
    pc_ = std::move(pc);
    return true;
}

void WebRTCReceiver::close() {
    std::shared_ptr<rtc::DataChannel> dc;
    std::shared_ptr<rtc::Track> tr;
    std::shared_ptr<rtc::PeerConnection> pc;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        dc = std::move(controlChannel_);
        tr = std::move(videoTrack_);
        pc = std::move(pc_);
    }
    if (dc) dc->close();
    if (tr) tr->close();
    if (pc) pc->close();
}

bool WebRTCReceiver::applyRemoteOfferAndCreateAnswer(const std::string& offerSdp) {
    std::shared_ptr<rtc::PeerConnection> pc;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        pc = pc_;
    }
    if (!pc) return false;
    try {
        pc->setRemoteDescription(rtc::Description(offerSdp, rtc::Description::Type::Offer));
        pc->setLocalDescription(rtc::Description::Type::Answer);
        return true;
    } catch (...) {
        return false;
    }
}

bool WebRTCReceiver::addRemoteCandidate(const std::string& candidate, const std::string& mid) {
    std::shared_ptr<rtc::PeerConnection> pc;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        pc = pc_;
    }
    if (!pc) return false;
    try {
        pc->addRemoteCandidate(rtc::Candidate(candidate, mid));
        return true;
    } catch (...) {
        return false;
    }
}

bool WebRTCReceiver::requestKeyframePLI() {
    std::shared_ptr<rtc::Track> tr;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        tr = videoTrack_;
    }
    if (!tr || !tr->isOpen()) return false;
    return tr->requestKeyframe();
}

bool WebRTCReceiver::sendTelemetryJson(const std::string& jsonText) {
    std::shared_ptr<rtc::DataChannel> dc;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        dc = controlChannel_;
    }
    if (!dc || !dc->isOpen()) return false;
    try {
        return dc->send(jsonText);
    } catch (...) {
        return false;
    }
}

std::string WebRTCReceiver::ExtractDtlsFingerprintSha256(const std::string& sdp) {
    std::istringstream iss(sdp);
    std::string line;
    const std::string prefix = "a=fingerprint:sha-256 ";
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.size() > prefix.size() && line.compare(0, prefix.size(), prefix) == 0) {
            return line.substr(prefix.size());
        }
    }
    return {};
}

} // namespace wd
