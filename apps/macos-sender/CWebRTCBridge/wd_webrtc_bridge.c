#include "wd_webrtc_bridge.h"
#include "../../../../shared/protocol/wd_protocol_constants.h"
#include <rtc/rtc.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

struct wd_webrtc_peer {
    int pc_id;
    int video_track_id;
    int dc_id;
    bool is_sender;
    wd_webrtc_callbacks_t cbs;
};

static bool g_initialized = false;

void wd_webrtc_init_global(void) {
    if (!g_initialized) {
        rtcInitLogger(RTC_LOG_WARNING, NULL);
        rtcPreload();
        g_initialized = true;
    }
}

static void on_desc_trampoline(int pc, const char *sdp, const char *type, void *ptr) {
    (void)pc;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (peer && peer->cbs.on_local_description && sdp && type) {
        peer->cbs.on_local_description(sdp, type, peer->cbs.user_ctx);
    }
}

static void on_cand_trampoline(int pc, const char *cand, const char *mid, void *ptr) {
    (void)pc;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (peer && peer->cbs.on_local_candidate && cand && mid) {
        peer->cbs.on_local_candidate(cand, mid, peer->cbs.user_ctx);
    }
}

static void on_state_trampoline(int pc, rtcState state, void *ptr) {
    (void)pc;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (peer && peer->cbs.on_state_change) {
        peer->cbs.on_state_change((int)state, peer->cbs.user_ctx);
    }
}

static void on_pli_trampoline(int tr, void *ptr) {
    (void)tr;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (peer && peer->cbs.on_pli_request) {
        peer->cbs.on_pli_request(peer->cbs.user_ctx);
    }
}

static void on_remb_trampoline(int tr, unsigned int bitrate, void *ptr) {
    (void)tr;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (peer && peer->cbs.on_remb_bitrate) {
        peer->cbs.on_remb_bitrate(bitrate, peer->cbs.user_ctx);
    }
}

static void on_dc_msg_trampoline(int id, const char *message, int size, void *ptr) {
    (void)id;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (!peer || !peer->cbs.on_datachannel_message || !message) return;
    size_t actual_len = (size >= 0) ? (size_t)size : strlen(message);
    peer->cbs.on_datachannel_message((const uint8_t *)message, actual_len, peer->cbs.user_ctx);
}

static void on_dc_incoming_trampoline(int pc, int dc, void *ptr) {
    (void)pc;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (!peer) return;
    peer->dc_id = dc;
    rtcSetUserPointer(dc, peer);
    rtcSetMessageCallback(dc, on_dc_msg_trampoline);
}

static void on_rx_video_frame_trampoline(int tr, const char *data, int size, const rtcFrameInfo *info, void *ptr) {
    (void)tr;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (!peer || !peer->cbs.on_video_frame_rx || !data || size <= 0) return;
    uint32_t ts = info ? info->timestamp : 0;
    peer->cbs.on_video_frame_rx((const uint8_t *)data, (size_t)size, ts, peer->cbs.user_ctx);
}

static void on_track_incoming_trampoline(int pc, int tr, void *ptr) {
    (void)pc;
    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)ptr;
    if (!peer) return;
    peer->video_track_id = tr;
    rtcSetUserPointer(tr, peer);
    rtcSetH264Depacketizer(tr, RTC_NAL_SEPARATOR_LONG_START_SEQUENCE);
    rtcChainRtcpReceivingSession(tr);
    rtcSetFrameCallback(tr, on_rx_video_frame_trampoline);
}

wd_webrtc_peer_t *wd_webrtc_create_sender(
    const char *profile_level_id,
    uint16_t mtu,
    const wd_webrtc_callbacks_t *callbacks
) {
    wd_webrtc_init_global();

    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)calloc(1, sizeof(wd_webrtc_peer_t));
    if (!peer) return NULL;
    peer->pc_id = -1;
    peer->video_track_id = -1;
    peer->dc_id = -1;
    peer->is_sender = true;
    if (callbacks) {
        peer->cbs = *callbacks;
    }

    rtcConfiguration cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.iceServers = NULL; /* Pure local LAN ICE host candidates; no public STUN/TURN */
    cfg.iceServersCount = 0;
    cfg.disableAutoNegotiation = true;
    cfg.mtu = (mtu >= 576) ? mtu : 1380;

    int pc = rtcCreatePeerConnection(&cfg);
    if (pc < 0) {
        free(peer);
        return NULL;
    }
    peer->pc_id = pc;
    rtcSetUserPointer(pc, peer);
    rtcSetLocalDescriptionCallback(pc, on_desc_trampoline);
    rtcSetLocalCandidateCallback(pc, on_cand_trampoline);
    rtcSetStateChangeCallback(pc, on_state_trampoline);

    char fmtp[128];
    const char *prof = (profile_level_id && strlen(profile_level_id) == 6) ? profile_level_id : "64002a";
    snprintf(fmtp, sizeof(fmtp), "profile-level-id=%s;packetization-mode=1;level-asymmetry-allowed=1", prof);

    rtcTrackInit track_init;
    memset(&track_init, 0, sizeof(track_init));
    track_init.direction = RTC_DIRECTION_SENDONLY;
    track_init.codec = RTC_CODEC_H264;
    track_init.payloadType = WD_WEBRTC_H264_PAYLOAD_TYPE;
    track_init.ssrc = WD_WEBRTC_VIDEO_SSRC;
    track_init.mid = WD_WEBRTC_VIDEO_MID;
    track_init.name = "wireless-display-video";
    track_init.msid = "wireless-display-stream";
    track_init.trackId = "video0";
    track_init.profile = fmtp;

    int tr = rtcAddTrackEx(pc, &track_init);
    if (tr < 0) {
        rtcDeletePeerConnection(pc);
        free(peer);
        return NULL;
    }
    peer->video_track_id = tr;
    rtcSetUserPointer(tr, peer);

    rtcPacketizerInit pkt_init;
    memset(&pkt_init, 0, sizeof(pkt_init));
    pkt_init.ssrc = WD_WEBRTC_VIDEO_SSRC;
    pkt_init.cname = "macos-sender";
    pkt_init.payloadType = WD_WEBRTC_H264_PAYLOAD_TYPE;
    pkt_init.clockRate = WD_WEBRTC_H264_CLOCK_RATE;
    pkt_init.nalSeparator = RTC_NAL_SEPARATOR_LONG_START_SEQUENCE;
    pkt_init.maxFragmentSize = (uint16_t)((cfg.mtu > 180) ? (cfg.mtu - 120) : 1200);

    rtcSetH264Packetizer(tr, &pkt_init);
    rtcChainRtcpSrReporter(tr);
    rtcChainRtcpNackResponder(tr, 1024);
    rtcChainPliHandler(tr, on_pli_trampoline);
    rtcChainRembHandler(tr, on_remb_trampoline);

    rtcDataChannelInit dc_init;
    memset(&dc_init, 0, sizeof(dc_init));
    dc_init.reliability.unordered = true;
    dc_init.reliability.unreliable = true;
    dc_init.reliability.maxRetransmits = 0;

    int dc = rtcCreateDataChannelEx(pc, WD_WEBRTC_CONTROL_CHANNEL_LABEL, &dc_init);
    if (dc >= 0) {
        peer->dc_id = dc;
        rtcSetUserPointer(dc, peer);
        rtcSetMessageCallback(dc, on_dc_msg_trampoline);
    }

    return peer;
}

wd_webrtc_peer_t *wd_webrtc_create_receiver(const wd_webrtc_callbacks_t *callbacks) {
    wd_webrtc_init_global();

    wd_webrtc_peer_t *peer = (wd_webrtc_peer_t *)calloc(1, sizeof(wd_webrtc_peer_t));
    if (!peer) return NULL;
    peer->pc_id = -1;
    peer->video_track_id = -1;
    peer->dc_id = -1;
    peer->is_sender = false;
    if (callbacks) {
        peer->cbs = *callbacks;
    }

    rtcConfiguration cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.iceServers = NULL;
    cfg.iceServersCount = 0;
    cfg.disableAutoNegotiation = true;

    int pc = rtcCreatePeerConnection(&cfg);
    if (pc < 0) {
        free(peer);
        return NULL;
    }
    peer->pc_id = pc;
    rtcSetUserPointer(pc, peer);
    rtcSetLocalDescriptionCallback(pc, on_desc_trampoline);
    rtcSetLocalCandidateCallback(pc, on_cand_trampoline);
    rtcSetStateChangeCallback(pc, on_state_trampoline);
    rtcSetDataChannelCallback(pc, on_dc_incoming_trampoline);
    rtcSetTrackCallback(pc, on_track_incoming_trampoline);

    return peer;
}

bool wd_webrtc_initiate_local_description(wd_webrtc_peer_t *peer, const char *type_or_null) {
    if (!peer || peer->pc_id < 0) return false;
    return rtcSetLocalDescription(peer->pc_id, type_or_null) == RTC_ERR_SUCCESS;
}

bool wd_webrtc_set_remote_description(wd_webrtc_peer_t *peer, const char *sdp, const char *type) {
    if (!peer || peer->pc_id < 0 || !sdp || !type) return false;
    return rtcSetRemoteDescription(peer->pc_id, sdp, type) == RTC_ERR_SUCCESS;
}

bool wd_webrtc_add_remote_candidate(wd_webrtc_peer_t *peer, const char *candidate, const char *mid) {
    if (!peer || peer->pc_id < 0 || !candidate) return false;
    return rtcAddRemoteCandidate(peer->pc_id, candidate, mid ? mid : WD_WEBRTC_VIDEO_MID) == RTC_ERR_SUCCESS;
}

bool wd_webrtc_send_h264_access_unit(
    wd_webrtc_peer_t *peer,
    const uint8_t *annexb_bytes,
    size_t byte_len,
    uint64_t timestamp_us
) {
    if (!peer || peer->video_track_id < 0 || !annexb_bytes || byte_len == 0) return false;
    if (!rtcIsOpen(peer->video_track_id)) return false;

    double elapsed_sec = (double)timestamp_us / 1000000.0;
    uint32_t rtp_ts = 0;
    if (rtcTransformSecondsToTimestamp(peer->video_track_id, elapsed_sec, &rtp_ts) == RTC_ERR_SUCCESS) {
        rtcSetTrackRtpTimestamp(peer->video_track_id, rtp_ts);
    }
    return rtcSendMessage(peer->video_track_id, (const char *)annexb_bytes, (int)byte_len) == RTC_ERR_SUCCESS;
}

bool wd_webrtc_send_control_message(
    wd_webrtc_peer_t *peer,
    const uint8_t *bytes,
    size_t byte_len
) {
    if (!peer || peer->dc_id < 0 || !bytes || byte_len == 0) return false;
    if (!rtcIsOpen(peer->dc_id)) return false;
    return rtcSendMessage(peer->dc_id, (const char *)bytes, (int)byte_len) == RTC_ERR_SUCCESS;
}

bool wd_webrtc_request_keyframe_pli(wd_webrtc_peer_t *peer) {
    if (!peer || peer->video_track_id < 0) return false;
    return rtcRequestKeyframe(peer->video_track_id) == RTC_ERR_SUCCESS;
}

void wd_webrtc_destroy(wd_webrtc_peer_t *peer) {
    if (!peer) return;
    if (peer->dc_id >= 0) {
        rtcSetUserPointer(peer->dc_id, NULL);
        rtcDeleteDataChannel(peer->dc_id);
        peer->dc_id = -1;
    }
    if (peer->video_track_id >= 0) {
        rtcSetUserPointer(peer->video_track_id, NULL);
        rtcDeleteTrack(peer->video_track_id);
        peer->video_track_id = -1;
    }
    if (peer->pc_id >= 0) {
        rtcSetUserPointer(peer->pc_id, NULL);
        rtcClosePeerConnection(peer->pc_id);
        rtcDeletePeerConnection(peer->pc_id);
        peer->pc_id = -1;
    }
    free(peer);
}
