#include "qingkong_core.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct QkEngine {
    QkRole role;
    QkConfig cfg;
    QkCallbacks callbacks;
    uint32_t next_sid;
    uint32_t last_sid;
    uint64_t tx_bytes;
    uint64_t rx_bytes;
    char fingerprint[65];
};

QkEngine* qk_engine_create(QkRole role, const char *identity_dir_utf8, const QkConfig *cfg, QkCallbacks callbacks) {
    (void)identity_dir_utf8;
    QkEngine *eng = (QkEngine *)calloc(1, sizeof(QkEngine));
    if (!eng) {
        return NULL;
    }
    eng->role = role;
    if (cfg) {
        eng->cfg = *cfg;
    }
    eng->callbacks = callbacks;
    eng->next_sid = 1;
    snprintf(eng->fingerprint, sizeof(eng->fingerprint),
             "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef");
    return eng;
}

void qk_engine_destroy(QkEngine *engine) {
    free(engine);
}

int32_t qk_host_start(QkEngine *engine, const char *bind_ip_utf8, const char *secret_20_utf8, bool allow_direct_connect, uint16_t *out_port) {
    (void)bind_ip_utf8;
    (void)secret_20_utf8;
    (void)allow_direct_connect;
    if (!engine) return -1;
    if (out_port) {
        *out_port = engine->cfg.udp_port != 0 ? engine->cfg.udp_port : 18966;
    }
    return 0;
}

void qk_host_stop(QkEngine *engine) {
    (void)engine;
}

int32_t qk_client_connect(QkEngine *engine, const char *host_ip_utf8, uint16_t port, const char *secret_20_utf8, const char *expected_fingerprint_hex, uint32_t *out_session_id) {
    (void)secret_20_utf8;
    if (!engine || !host_ip_utf8 || port == 0) return -1;
    uint32_t sid = engine->next_sid++;
    engine->last_sid = sid;
    if (out_session_id) {
        *out_session_id = sid;
    }
    if (engine->callbacks.on_event) {
        if (!expected_fingerprint_hex || expected_fingerprint_hex[0] == '\0') {
            engine->callbacks.on_event(engine->callbacks.ctx, sid, QK_EVENT_PEER_VERIFY_TOFU, engine->fingerprint, 0);
        }
        engine->callbacks.on_event(engine->callbacks.ctx, sid, QK_EVENT_CONNECTED, engine->fingerprint, 0);
    }
    return 0;
}

void qk_session_close(QkEngine *engine, uint32_t session_id) {
    if (!engine) return;
    if (engine->callbacks.on_event) {
        engine->callbacks.on_event(engine->callbacks.ctx, session_id, QK_EVENT_DISCONNECTED, "closed", 0);
    }
}

int32_t qk_get_identity_fingerprint(QkEngine *engine, char *out_buf, size_t buf_len) {
    if (!engine || !out_buf || buf_len < 65) return -1;
    memcpy(out_buf, engine->fingerprint, 65);
    return 0;
}

int32_t qk_send_video(QkEngine *engine, uint32_t session_id, uint8_t codec, bool is_key, uint64_t pts_us, const uint8_t *data, size_t len) {
    (void)session_id;
    (void)codec;
    (void)is_key;
    (void)pts_us;
    if (!engine || (!data && len > 0)) return -1;
    engine->tx_bytes += len;
    return 0;
}

int32_t qk_send_audio_pcm(QkEngine *engine, uint32_t session_id, bool is_uplink_mic, uint64_t pts_us, const float *interleaved_pcm, size_t frames) {
    (void)session_id;
    (void)is_uplink_mic;
    (void)pts_us;
    if (!engine || (!interleaved_pcm && frames > 0)) return -1;
    engine->tx_bytes += frames * 2 * sizeof(float);
    return 0;
}

int32_t qk_send_packet(QkEngine *engine, uint32_t session_id, uint8_t channel_type, const uint8_t *data, size_t len) {
    (void)session_id;
    (void)channel_type;
    if (!engine || (!data && len > 0)) return -1;
    engine->tx_bytes += len;
    return 0;
}

int32_t qk_get_stats(QkEngine *engine, uint32_t session_id, QkStats *out_stats) {
    (void)session_id;
    if (!engine || !out_stats) return -1;
    memset(out_stats, 0, sizeof(QkStats));
    out_stats->rtt_us = 1200;
    out_stats->loss_ppm = 0;
    out_stats->fec_recovered = 2;
    out_stats->nack_sent = 0;
    out_stats->asrc_ppm = 12;
    out_stats->tx_bytes = engine->tx_bytes;
    out_stats->rx_bytes = engine->rx_bytes;
    return 0;
}
