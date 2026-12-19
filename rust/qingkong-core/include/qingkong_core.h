#ifndef QINGKONG_CORE_H
#define QINGKONG_CORE_H
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct QkEngine QkEngine;

typedef enum {
    QK_ROLE_HOST = 1,
    QK_ROLE_CLIENT = 2
} QkRole;

typedef enum {
    QK_EVENT_CONNECTED = 1,
    QK_EVENT_DISCONNECTED = 2,
    QK_EVENT_PEER_VERIFY_TOFU = 3,
    QK_EVENT_KEYFRAME_REQUESTED = 4,
    QK_EVENT_BITRATE_ADAPT = 5,
    QK_EVENT_ERROR = 6
} QkEventType;

typedef struct {
    uint16_t udp_port;           // 0 = ephemeral
    uint8_t  fec_parity_pct;     // e.g. 15 => ~15% FEC overhead
    bool     enable_nack;
    bool     enable_asrc;
    uint32_t target_audio_jitter_ms;
} QkConfig;

// 指针所有权与重入契约：
// 1. data / detail_utf8 / interleaved_pcm 仅在回调函数返回前有效，调用方需异步持有时必须自行拷贝；
// 2. 引擎派发任意回调前必须释放内部状态锁，允许在回调内安全重入调用 qk_send_* / qk_session_close。
typedef void (*QkEventCallback)(void *ctx, uint32_t session_id, QkEventType event, const char *detail_utf8, uint64_t value);
typedef void (*QkVideoFrameCallback)(void *ctx, uint32_t session_id, uint8_t codec, bool is_key, uint64_t pts_us, const uint8_t *data, size_t len);
typedef void (*QkAudioPcmCallback)(void *ctx, uint32_t session_id, bool is_uplink_mic, uint64_t pts_us, const float *interleaved_pcm, size_t frames);
typedef void (*QkControlCallback)(void *ctx, uint32_t session_id, uint8_t channel_type, const uint8_t *data, size_t len);

typedef struct {
    void *ctx;
    QkEventCallback on_event;
    QkVideoFrameCallback on_video;
    QkAudioPcmCallback on_audio;
    QkControlCallback on_control;
} QkCallbacks;

QkEngine* qk_engine_create(QkRole role, const char *identity_dir_utf8, const QkConfig *cfg, QkCallbacks callbacks);
void      qk_engine_destroy(QkEngine *engine);

int32_t   qk_host_start(QkEngine *engine, const char *bind_ip_utf8, const char *secret_20_utf8, bool allow_direct_connect, uint16_t *out_port);
void      qk_host_stop(QkEngine *engine);
int32_t   qk_client_connect(QkEngine *engine, const char *host_ip_utf8, uint16_t port, const char *secret_20_utf8, const char *expected_fingerprint_hex, uint32_t *out_session_id);
void      qk_session_close(QkEngine *engine, uint32_t session_id);
int32_t   qk_get_identity_fingerprint(QkEngine *engine, char *out_buf, size_t buf_len);

int32_t   qk_send_video(QkEngine *engine, uint32_t session_id, uint8_t codec, bool is_key, uint64_t pts_us, const uint8_t *data, size_t len);
// qk_send_audio_pcm 支持传入任意 frames；内部维护残留 FIFO，自动按 960 采样（20ms @ 48kHz 立体声）切分 Opus 帧编码发送
int32_t   qk_send_audio_pcm(QkEngine *engine, uint32_t session_id, bool is_uplink_mic, uint64_t pts_us, const float *interleaved_pcm, size_t frames);
int32_t   qk_send_packet(QkEngine *engine, uint32_t session_id, uint8_t channel_type, const uint8_t *data, size_t len);

typedef struct {
    uint64_t rtt_us;
    uint32_t loss_ppm;
    uint32_t fec_recovered;
    uint32_t nack_sent;
    int32_t  asrc_ppm;
    uint64_t tx_bytes;
    uint64_t rx_bytes;
} QkStats;
int32_t   qk_get_stats(QkEngine *engine, uint32_t session_id, QkStats *out_stats);

#ifdef __cplusplus
}
#endif
#endif
