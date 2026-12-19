#ifndef QINGKONG_HAL_ASRC_H
#define QINGKONG_HAL_ASRC_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdatomic.h>

#ifdef __cplusplus
extern "C" {
#endif

#define QK_SAMPLE_RATE          48000
#define QK_MAX_CHANNELS         2
#define QK_RING_FRAMES          32768u   /* power of 2 (~682.6 ms @ 48kHz) */
#define QK_RING_MASK            (QK_RING_FRAMES - 1u)
#define QK_AEC_ENV_SLOTS        256u     /* power of 2 (1 ms per slot = 256 ms window) */
#define QK_AEC_ENV_MASK         (QK_AEC_ENV_SLOTS - 1u)

#define QK_ASRC_MIN_RATIO       0.995    /* -5000 PPM */
#define QK_ASRC_MAX_RATIO       1.005    /* +5000 PPM */
#define QK_ASRC_MAX_PPM         5000

typedef struct QkSpscRing {
    _Alignas(64) atomic_uint_fast64_t write_pos;
    _Alignas(64) atomic_uint_fast64_t read_pos;
    _Alignas(64) atomic_uint_fast64_t underflows;
    atomic_uint_fast64_t              overflows;
    float                             samples[QK_RING_FRAMES * QK_MAX_CHANNELS];
} QkSpscRing;

typedef struct QkAsrc {
    double                  phase;
    double                  integral_sec;
    double                  ratio;
    uint32_t                target_fill_frames;
    float                   hist[4][QK_MAX_CHANNELS];
    bool                    primed;
    _Atomic int32_t         current_ppm;
} QkAsrc;

typedef struct QkAecSlot {
    _Atomic uint64_t        stamp_ms;
    _Atomic uint32_t        rms_bits;
} QkAecSlot;

typedef struct QkAecConfigSnapshot {
    bool                    enabled;
    float                   ducking_db;
    float                   far_end_threshold;
    uint32_t                delay_min_ms;
    uint32_t                delay_max_ms;
} QkAecConfigSnapshot;

typedef struct QkAecState {
    QkAecSlot               slots[QK_AEC_ENV_SLOTS];
    float                   current_gain;
    _Atomic uint32_t        last_far_rms_bits;
    _Atomic uint32_t        last_atten_db_bits;
} QkAecState;

/* Ring buffer API (RT-safe, zero allocation, lock-free SPSC) */
void     qk_ring_init(QkSpscRing *ring);
void     qk_ring_reset_read_to_write(QkSpscRing *ring);
uint32_t qk_ring_available_read(const QkSpscRing *ring);
uint32_t qk_ring_available_write(const QkSpscRing *ring);
uint32_t qk_ring_write(QkSpscRing *ring, const float *interleaved_2ch, uint32_t frame_count);
uint32_t qk_ring_read(QkSpscRing *ring, float *out_2ch, uint32_t frame_count);

/* PI-ASRC API (RT-safe, zero allocation) */
void     qk_asrc_init(QkAsrc *asrc, uint32_t target_fill_frames);
void     qk_asrc_reset(QkAsrc *asrc);
void     qk_asrc_read(QkAsrc *asrc, QkSpscRing *ring, float *out_2ch, uint32_t frame_count);

/* Delayed far-end AEC envelope & soft ducking API (RT-safe, zero allocation) */
void     qk_aec_init(QkAecState *aec);
void     qk_aec_record_farend(QkAecState *aec, uint64_t now_ms, const float *interleaved_2ch, uint32_t frame_count);
float    qk_aec_query_farend_rms(const QkAecState *aec, uint64_t now_ms, uint32_t delay_min_ms, uint32_t delay_max_ms);
void     qk_aec_process_mic(QkAecState *aec, uint64_t now_ms, const QkAecConfigSnapshot *cfg, float *io_2ch, uint32_t frame_count);

/* Atomic float helpers */
static inline uint32_t qk_float_to_bits(float v) {
    uint32_t u = 0;
    __builtin_memcpy(&u, &v, sizeof(u));
    return u;
}

static inline float qk_bits_to_float(uint32_t u) {
    float v = 0.0f;
    __builtin_memcpy(&v, &u, sizeof(v));
    return v;
}

#ifdef __cplusplus
}
#endif

#endif /* QINGKONG_HAL_ASRC_H */
