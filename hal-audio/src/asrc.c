#include "asrc.h"
#include <math.h>
#include <string.h>

static inline uint32_t min_u32(uint32_t a, uint32_t b) {
    return (a < b) ? a : b;
}

void qk_ring_init(QkSpscRing *ring) {
    if (!ring) return;
    atomic_store_explicit(&ring->write_pos, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->read_pos, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->underflows, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->overflows, 0, memory_order_relaxed);
    memset(ring->samples, 0, sizeof(ring->samples));
}

void qk_ring_reset_read_to_write(QkSpscRing *ring) {
    if (!ring) return;
    uint64_t wp = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    atomic_store_explicit(&ring->read_pos, wp, memory_order_release);
}

uint32_t qk_ring_available_read(const QkSpscRing *ring) {
    if (!ring) return 0;
    uint64_t wp = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    uint64_t rp = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    if (wp <= rp) return 0;
    uint64_t diff = wp - rp;
    if (diff > QK_RING_FRAMES) return QK_RING_FRAMES;
    return (uint32_t)diff;
}

uint32_t qk_ring_available_write(const QkSpscRing *ring) {
    if (!ring) return 0;
    uint32_t avail_r = qk_ring_available_read(ring);
    return (avail_r >= QK_RING_FRAMES) ? 0u : (QK_RING_FRAMES - avail_r);
}

uint32_t qk_ring_write(QkSpscRing *ring, const float *interleaved_2ch, uint32_t frame_count) {
    if (!ring || !interleaved_2ch || frame_count == 0) return 0;

    uint64_t wp = atomic_load_explicit(&ring->write_pos, memory_order_relaxed);
    uint64_t rp = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    uint64_t used = (wp >= rp) ? (wp - rp) : 0;
    uint32_t free_frames = (used < QK_RING_FRAMES) ? (uint32_t)(QK_RING_FRAMES - used) : 0u;

    uint32_t to_write = min_u32(frame_count, free_frames);
    if (to_write < frame_count) {
        atomic_fetch_add_explicit(&ring->overflows, 1, memory_order_relaxed);
    }
    if (to_write == 0) return 0;

    uint32_t idx = (uint32_t)(wp & QK_RING_MASK);
    uint32_t first = min_u32(to_write, QK_RING_FRAMES - idx);
    memcpy(&ring->samples[idx * QK_MAX_CHANNELS],
           interleaved_2ch,
           (size_t)first * QK_MAX_CHANNELS * sizeof(float));

    uint32_t rem = to_write - first;
    if (rem > 0) {
        memcpy(&ring->samples[0],
               interleaved_2ch + (size_t)first * QK_MAX_CHANNELS,
               (size_t)rem * QK_MAX_CHANNELS * sizeof(float));
    }

    atomic_store_explicit(&ring->write_pos, wp + to_write, memory_order_release);
    return to_write;
}

uint32_t qk_ring_read(QkSpscRing *ring, float *out_2ch, uint32_t frame_count) {
    if (!ring || !out_2ch || frame_count == 0) return 0;

    uint64_t wp = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    uint64_t rp = atomic_load_explicit(&ring->read_pos, memory_order_relaxed);
    uint64_t avail64 = (wp >= rp) ? (wp - rp) : 0;
    uint32_t avail = (avail64 > QK_RING_FRAMES) ? QK_RING_FRAMES : (uint32_t)avail64;

    uint32_t to_read = min_u32(frame_count, avail);
    if (to_read > 0) {
        uint32_t idx = (uint32_t)(rp & QK_RING_MASK);
        uint32_t first = min_u32(to_read, QK_RING_FRAMES - idx);
        memcpy(out_2ch,
               &ring->samples[idx * QK_MAX_CHANNELS],
               (size_t)first * QK_MAX_CHANNELS * sizeof(float));
        uint32_t rem = to_read - first;
        if (rem > 0) {
            memcpy(out_2ch + (size_t)first * QK_MAX_CHANNELS,
                   &ring->samples[0],
                   (size_t)rem * QK_MAX_CHANNELS * sizeof(float));
        }
        atomic_store_explicit(&ring->read_pos, rp + to_read, memory_order_release);
    }

    if (to_read < frame_count) {
        memset(out_2ch + (size_t)to_read * QK_MAX_CHANNELS,
               0,
               (size_t)(frame_count - to_read) * QK_MAX_CHANNELS * sizeof(float));
        if (avail > 0) {
            atomic_fetch_add_explicit(&ring->underflows, 1, memory_order_relaxed);
        }
    }
    return to_read;
}

static bool qk_ring_pop_one(QkSpscRing *ring, float out_frame[QK_MAX_CHANNELS]) {
    uint64_t wp = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    uint64_t rp = atomic_load_explicit(&ring->read_pos, memory_order_relaxed);
    if (wp <= rp) return false;
    uint32_t idx = (uint32_t)(rp & QK_RING_MASK);
    out_frame[0] = ring->samples[idx * QK_MAX_CHANNELS + 0];
    out_frame[1] = ring->samples[idx * QK_MAX_CHANNELS + 1];
    atomic_store_explicit(&ring->read_pos, rp + 1, memory_order_release);
    return true;
}

void qk_asrc_init(QkAsrc *asrc, uint32_t target_fill_frames) {
    if (!asrc) return;
    memset(asrc, 0, sizeof(*asrc));
    asrc->ratio = 1.0;
    asrc->target_fill_frames = (target_fill_frames > 0) ? target_fill_frames : 960u;
    atomic_store_explicit(&asrc->current_ppm, 0, memory_order_relaxed);
}

void qk_asrc_reset(QkAsrc *asrc) {
    if (!asrc) return;
    uint32_t target = asrc->target_fill_frames;
    qk_asrc_init(asrc, target);
}

static inline float catmull_rom(float y0, float y1, float y2, float y3, float t) {
    float a0 = -0.5f * y0 + 1.5f * y1 - 1.5f * y2 + 0.5f * y3;
    float a1 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
    float a2 = -0.5f * y0 + 0.5f * y2;
    float a3 = y1;
    return ((a0 * t + a1) * t + a2) * t + a3;
}

void qk_asrc_read(QkAsrc *asrc, QkSpscRing *ring, float *out_2ch, uint32_t frame_count) {
    if (!out_2ch || frame_count == 0) return;
    if (!asrc || !ring) {
        memset(out_2ch, 0, (size_t)frame_count * QK_MAX_CHANNELS * sizeof(float));
        return;
    }

    uint32_t avail = qk_ring_available_read(ring);
    if (!asrc->primed) {
        if (avail == 0) {
            memset(out_2ch, 0, (size_t)frame_count * QK_MAX_CHANNELS * sizeof(float));
            return;
        }
        float f1[2] = {0.0f, 0.0f};
        float f2[2] = {0.0f, 0.0f};
        float f3[2] = {0.0f, 0.0f};
        qk_ring_pop_one(ring, f1);
        if (!qk_ring_pop_one(ring, f2)) {
            f2[0] = f1[0]; f2[1] = f1[1];
        }
        if (!qk_ring_pop_one(ring, f3)) {
            f3[0] = f2[0]; f3[1] = f2[1];
        }
        for (int ch = 0; ch < QK_MAX_CHANNELS; ++ch) {
            asrc->hist[0][ch] = f1[ch];
            asrc->hist[1][ch] = f1[ch];
            asrc->hist[2][ch] = f2[ch];
            asrc->hist[3][ch] = f3[ch];
        }
        asrc->phase = 0.0;
        asrc->primed = true;
    }

    /* Recompute PI controller once per IO block using pre-read fill level */
    uint32_t avail_now = qk_ring_available_read(ring);
    if (avail_now > 0) {
        /* +2 for the lookahead frames already staged in hist[2], hist[3] */
        double effective_fill = (double)avail_now + 2.0 - asrc->phase;
        double err_sec = (effective_fill - (double)asrc->target_fill_frames) / (double)QK_SAMPLE_RATE;
        double dt_sec  = (double)frame_count / (double)QK_SAMPLE_RATE;

        /* Critically damped PI (wn = 2.5 rad/s, zeta = 1.0 => kp = 5.0, ki = 6.25) */
        const double kp = 5.0;
        const double ki = 6.25;
        const double max_delta = 0.005; /* +/- 5000 PPM */

        double new_integral = asrc->integral_sec + err_sec * dt_sec;
        double max_int = max_delta / ki;
        if (new_integral > max_int) new_integral = max_int;
        if (new_integral < -max_int) new_integral = -max_int;

        double delta = kp * err_sec + ki * new_integral;
        if (delta > max_delta) {
            delta = max_delta;
        } else if (delta < -max_delta) {
            delta = -max_delta;
        } else {
            asrc->integral_sec = new_integral;
        }

        double ratio = 1.0 + delta;
        if (ratio < QK_ASRC_MIN_RATIO) ratio = QK_ASRC_MIN_RATIO;
        if (ratio > QK_ASRC_MAX_RATIO) ratio = QK_ASRC_MAX_RATIO;
        asrc->ratio = ratio;

        int32_t ppm = (int32_t)llround((ratio - 1.0) * 1000000.0);
        if (ppm > QK_ASRC_MAX_PPM) ppm = QK_ASRC_MAX_PPM;
        if (ppm < -QK_ASRC_MAX_PPM) ppm = -QK_ASRC_MAX_PPM;
        atomic_store_explicit(&asrc->current_ppm, ppm, memory_order_relaxed);
    }

    uint32_t tail_zeros = 0;
    bool underflow_hit = false;

    for (uint32_t i = 0; i < frame_count; ++i) {
        while (asrc->phase >= 1.0) {
            float next_frame[2] = {0.0f, 0.0f};
            if (qk_ring_pop_one(ring, next_frame)) {
                tail_zeros = 0;
            } else {
                next_frame[0] = 0.0f;
                next_frame[1] = 0.0f;
                ++tail_zeros;
                if (tail_zeros > 2 && !underflow_hit) {
                    underflow_hit = true;
                    atomic_fetch_add_explicit(&ring->underflows, 1, memory_order_relaxed);
                }
            }
            for (int ch = 0; ch < QK_MAX_CHANNELS; ++ch) {
                asrc->hist[0][ch] = asrc->hist[1][ch];
                asrc->hist[1][ch] = asrc->hist[2][ch];
                asrc->hist[2][ch] = asrc->hist[3][ch];
                asrc->hist[3][ch] = next_frame[ch];
            }
            asrc->phase -= 1.0;
        }

        if (tail_zeros > 2) {
            out_2ch[i * QK_MAX_CHANNELS + 0] = 0.0f;
            out_2ch[i * QK_MAX_CHANNELS + 1] = 0.0f;
        } else {
            float t = (float)asrc->phase;
            out_2ch[i * QK_MAX_CHANNELS + 0] = catmull_rom(
                asrc->hist[0][0], asrc->hist[1][0], asrc->hist[2][0], asrc->hist[3][0], t);
            out_2ch[i * QK_MAX_CHANNELS + 1] = catmull_rom(
                asrc->hist[0][1], asrc->hist[1][1], asrc->hist[2][1], asrc->hist[3][1], t);
        }

        asrc->phase += asrc->ratio;
    }

    if (tail_zeros > 2) {
        /* Stream went dry; wait cleanly for next producer burst */
        asrc->primed = false;
        asrc->phase = 0.0;
    }
}

void qk_aec_init(QkAecState *aec) {
    if (!aec) return;
    for (uint32_t i = 0; i < QK_AEC_ENV_SLOTS; ++i) {
        atomic_store_explicit(&aec->slots[i].stamp_ms, 0, memory_order_relaxed);
        atomic_store_explicit(&aec->slots[i].rms_bits, 0, memory_order_relaxed);
    }
    aec->current_gain = 1.0f;
    atomic_store_explicit(&aec->last_far_rms_bits, 0, memory_order_relaxed);
    atomic_store_explicit(&aec->last_atten_db_bits, 0, memory_order_relaxed);
}

void qk_aec_record_farend(QkAecState *aec, uint64_t now_ms, const float *interleaved_2ch, uint32_t frame_count) {
    if (!aec || !interleaved_2ch || frame_count == 0 || now_ms == 0) return;

    const uint32_t frames_per_ms = QK_SAMPLE_RATE / 1000u; /* 48 */
    uint32_t offset = 0;
    uint64_t ms_idx = now_ms;

    while (offset < frame_count) {
        uint32_t chunk = min_u32(frames_per_ms, frame_count - offset);
        double sum_sq = 0.0;
        for (uint32_t i = 0; i < chunk; ++i) {
            float l = interleaved_2ch[(offset + i) * 2 + 0];
            float r = interleaved_2ch[(offset + i) * 2 + 1];
            sum_sq += 0.5 * ((double)l * (double)l + (double)r * (double)r);
        }
        float rms = (float)sqrt(sum_sq / (double)chunk);
        uint32_t slot = (uint32_t)(ms_idx & QK_AEC_ENV_MASK);

        atomic_store_explicit(&aec->slots[slot].rms_bits, qk_float_to_bits(rms), memory_order_relaxed);
        atomic_store_explicit(&aec->slots[slot].stamp_ms, ms_idx, memory_order_release);

        offset += chunk;
        ++ms_idx;
    }
}

float qk_aec_query_farend_rms(const QkAecState *aec, uint64_t now_ms, uint32_t delay_min_ms, uint32_t delay_max_ms) {
    if (!aec || now_ms == 0) return 0.0f;
    if (delay_min_ms < 1u) delay_min_ms = 1u;
    if (delay_max_ms > 250u) delay_max_ms = 250u;
    if (delay_max_ms < delay_min_ms) delay_max_ms = delay_min_ms;

    float max_rms = 0.0f;
    for (uint32_t d = delay_min_ms; d <= delay_max_ms; ++d) {
        if (now_ms <= d) continue;
        uint64_t q_ms = now_ms - d;
        uint32_t slot = (uint32_t)(q_ms & QK_AEC_ENV_MASK);
        uint64_t stamp = atomic_load_explicit(&aec->slots[slot].stamp_ms, memory_order_acquire);
        if (stamp == q_ms) {
            float r = qk_bits_to_float(atomic_load_explicit(&aec->slots[slot].rms_bits, memory_order_relaxed));
            if (r > max_rms) max_rms = r;
        }
    }
    return max_rms;
}

void qk_aec_process_mic(QkAecState *aec, uint64_t now_ms, const QkAecConfigSnapshot *cfg, float *io_2ch, uint32_t frame_count) {
    if (!aec || !cfg || !io_2ch || frame_count == 0) return;

    float far_rms = qk_aec_query_farend_rms(aec, now_ms, cfg->delay_min_ms, cfg->delay_max_ms);
    atomic_store_explicit(&aec->last_far_rms_bits, qk_float_to_bits(far_rms), memory_order_relaxed);

    if (!cfg->enabled) {
        aec->current_gain = 1.0f;
        atomic_store_explicit(&aec->last_atten_db_bits, 0, memory_order_relaxed);
        return;
    }

    double sum_sq = 0.0;
    for (uint32_t i = 0; i < frame_count; ++i) {
        float l = io_2ch[i * 2 + 0];
        float r = io_2ch[i * 2 + 1];
        sum_sq += 0.5 * ((double)l * (double)l + (double)r * (double)r);
    }
    float near_rms = (float)sqrt(sum_sq / (double)frame_count);

    float target_gain = 1.0f;
    if (far_rms > cfg->far_end_threshold && cfg->ducking_db > 0.0f) {
        float duck_db = cfg->ducking_db;
        if (duck_db > 60.0f) duck_db = 60.0f;
        /* Soft double-talk protection only if near-end is overwhelmingly louder (>12 dB) than far-end */
        if (near_rms > far_rms * 4.0f) {
            duck_db *= 0.25f;
        }
        target_gain = powf(10.0f, -duck_db / 20.0f);
    }

    /* Fast attack (~2 ms), smooth release (~60 ms) at 48 kHz */
    const float attack_coeff  = 0.0104f; /* 1 - exp(-1 / (0.002 * 48000)) */
    const float release_coeff = 0.00035f;/* 1 - exp(-1 / (0.060 * 48000)) */
    float g = aec->current_gain;

    for (uint32_t i = 0; i < frame_count; ++i) {
        float coeff = (target_gain < g) ? attack_coeff : release_coeff;
        g += coeff * (target_gain - g);
        io_2ch[i * 2 + 0] *= g;
        io_2ch[i * 2 + 1] *= g;
    }
    aec->current_gain = g;

    float atten_db = (g < 0.9999f && g > 1e-6f) ? (-20.0f * log10f(g)) : (g <= 1e-6f ? 60.0f : 0.0f);
    atomic_store_explicit(&aec->last_atten_db_bits, qk_float_to_bits(atten_db), memory_order_relaxed);
}
