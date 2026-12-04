#ifndef WD_PROTOCOL_CONSTANTS_H
#define WD_PROTOCOL_CONSTANTS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Protocol Versioning & Discovery */
#define WD_PROTOCOL_VERSION             1U
#define WD_MDNS_SERVICE_TYPE            "_wirelessdisplay._tcp"
#define WD_MDNS_DOMAIN                  "local."
#define WD_DEFAULT_SIGNALING_PORT       49820U
#define WD_MAX_SIGNALING_FRAME_BYTES    65536U
#define WD_SIGNALING_HEADER_BYTES       5U

/* Wire Frame Envelope Types */
#define WD_FRAME_TYPE_PLAINTEXT_HELLO   0x01U
#define WD_FRAME_TYPE_ENCRYPTED_AEAD    0x02U

/* Cryptographic Domain Separation Labels */
#define WD_TRANSCRIPT_PREFIX            "WD-v1-Transcript"
#define WD_HKDF_INFO_C2S_KEY            "WD-v1-C2S-AES256GCM"
#define WD_HKDF_INFO_S2C_KEY            "WD-v1-S2C-AES256GCM"
#define WD_HKDF_INFO_AUTH_BINDING       "WD-v1-AuthBinding"
#define WD_PIN_PROOF_CLIENT_PREFIX      "WD-v1-PIN-C"
#define WD_PIN_PROOF_SERVER_PREFIX      "WD-v1-PIN-S"
#define WD_TRUST_RECONNECT_PREFIX       "WD-v1-Reconnect"

/* Directional 12-Byte AES-GCM Nonce Prefixes (4 bytes prefix + 8 bytes uint64_be seq) */
#define WD_NONCE_PREFIX_CLIENT_TO_SRV   0x43325300U /* "C2S\0" */
#define WD_NONCE_PREFIX_SRV_TO_CLIENT   0x53324300U /* "S2C\0" */

/* Security & Pairing Limits */
#define WD_PAIRING_PIN_DIGITS           6U
#define WD_PAIRING_PIN_TTL_SEC          120U
#define WD_PAIRING_MAX_ATTEMPTS         3U
#define WD_PAIRING_LOCKOUT_SEC          60U

/* Session Timing & Reconnection */
#define WD_HEARTBEAT_INTERVAL_MS        1000U
#define WD_HEARTBEAT_TIMEOUT_MS         3500U
#define WD_TELEMETRY_INTERVAL_MS        500U
#define WD_RECONNECT_INITIAL_BACKOFF_MS 250U
#define WD_RECONNECT_MAX_BACKOFF_MS     5000U
#define WD_DEFAULT_WINDOW_RECOVERY_SEC  60U

/* WebRTC Media Constants */
#define WD_WEBRTC_H264_PAYLOAD_TYPE     96U
#define WD_WEBRTC_H264_CLOCK_RATE       90000U
#define WD_WEBRTC_VIDEO_SSRC            0x57445631U /* 'WDV1' */
#define WD_WEBRTC_VIDEO_MID             "video0"
#define WD_WEBRTC_CONTROL_CHANNEL_LABEL "telemetry-control"

/* Queue Bounds */
#define WD_MACOS_CAPTURE_QUEUE_DEPTH    3U
#define WD_WINDOWS_DECODE_QUEUE_DEPTH   4U
#define WD_WINDOWS_SWAPCHAIN_BUFFERS    2U

#ifdef __cplusplus
}
#endif

#endif /* WD_PROTOCOL_CONSTANTS_H */
