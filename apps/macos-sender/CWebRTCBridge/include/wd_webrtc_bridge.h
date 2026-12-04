#ifndef WD_WEBRTC_BRIDGE_H
#define WD_WEBRTC_BRIDGE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*wd_local_description_cb)(const char *sdp, const char *type, void *ctx);
typedef void (*wd_local_candidate_cb)(const char *candidate, const char *mid, void *ctx);
typedef void (*wd_state_change_cb)(int state, void *ctx);
typedef void (*wd_pli_request_cb)(void *ctx);
typedef void (*wd_remb_bitrate_cb)(unsigned int bitrate_bps, void *ctx);
typedef void (*wd_datachannel_msg_cb)(const uint8_t *bytes, size_t len, void *ctx);
typedef void (*wd_video_frame_rx_cb)(const uint8_t *bytes, size_t len, uint32_t rtp_timestamp, void *ctx);

typedef struct wd_webrtc_callbacks {
    wd_local_description_cb on_local_description;
    wd_local_candidate_cb on_local_candidate;
    wd_state_change_cb on_state_change;
    wd_pli_request_cb on_pli_request;
    wd_remb_bitrate_cb on_remb_bitrate;
    wd_datachannel_msg_cb on_datachannel_message;
    wd_video_frame_rx_cb on_video_frame_rx;
    void *user_ctx;
} wd_webrtc_callbacks_t;

typedef struct wd_webrtc_peer wd_webrtc_peer_t;

/// Initializes libdatachannel logging once per process.
void wd_webrtc_init_global(void);

/// Creates a LAN-first WebRTC sender peer with an H.264 SendOnly RTP track (PT=96, 90kHz,
/// Annex-B H264 packetizer, RTCP SR reporter, NACK selective retransmission responder, PLI & REMB handlers)
/// plus an unordered low-latency telemetry DataChannel.
wd_webrtc_peer_t *wd_webrtc_create_sender(
    const char *profile_level_id,
    uint16_t mtu,
    const wd_webrtc_callbacks_t *callbacks
);

/// Creates a LAN-first WebRTC receiver peer (used for loopback integration tests on macOS).
wd_webrtc_peer_t *wd_webrtc_create_receiver(
    const wd_webrtc_callbacks_t *callbacks
);

/// Generates and sets the local SDP offer/answer.
bool wd_webrtc_initiate_local_description(wd_webrtc_peer_t *peer, const char *type_or_null);

/// Applies remote SDP offer/answer.
bool wd_webrtc_set_remote_description(wd_webrtc_peer_t *peer, const char *sdp, const char *type);

/// Adds a remote ICE candidate.
bool wd_webrtc_add_remote_candidate(wd_webrtc_peer_t *peer, const char *candidate, const char *mid);

/// Transmits an Annex-B H.264 encoded access unit over DTLS-SRTP RTP.
bool wd_webrtc_send_h264_access_unit(
    wd_webrtc_peer_t *peer,
    const uint8_t *annexb_bytes,
    size_t byte_len,
    uint64_t timestamp_us
);

/// Sends a message over the telemetry/control DataChannel.
bool wd_webrtc_send_control_message(
    wd_webrtc_peer_t *peer,
    const uint8_t *bytes,
    size_t byte_len
);

/// Requests a keyframe (RTCP PLI) on a receiver peer's video track.
bool wd_webrtc_request_keyframe_pli(wd_webrtc_peer_t *peer);

/// Closes and frees the peer connection and its tracks/channels.
void wd_webrtc_destroy(wd_webrtc_peer_t *peer);

#ifdef __cplusplus
}
#endif

#endif /* WD_WEBRTC_BRIDGE_H */
