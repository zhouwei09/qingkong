#include "opus.h"
#include <stdint.h>

OpusEncoder *qk_shim_opus_enc_create(int32_t fs, int channels, int application, int *err) {
    return opus_encoder_create((opus_int32)fs, channels, application, err);
}

int qk_shim_opus_enc_set_bitrate(OpusEncoder *st, int32_t bitrate) {
    return opus_encoder_ctl(st, OPUS_SET_BITRATE((opus_int32)bitrate));
}

int qk_shim_opus_enc_set_inband_fec(OpusEncoder *st, int32_t enabled) {
    return opus_encoder_ctl(st, OPUS_SET_INBAND_FEC((opus_int32)enabled));
}

int qk_shim_opus_enc_set_dtx(OpusEncoder *st, int32_t enabled) {
    return opus_encoder_ctl(st, OPUS_SET_DTX((opus_int32)enabled));
}

int qk_shim_opus_enc_set_packet_loss_perc(OpusEncoder *st, int32_t perc) {
    return opus_encoder_ctl(st, OPUS_SET_PACKET_LOSS_PERC((opus_int32)perc));
}

int qk_shim_opus_enc_set_complexity(OpusEncoder *st, int32_t complexity) {
    return opus_encoder_ctl(st, OPUS_SET_COMPLEXITY((opus_int32)complexity));
}

int qk_shim_opus_enc_set_signal(OpusEncoder *st, int32_t signal) {
    return opus_encoder_ctl(st, OPUS_SET_SIGNAL((opus_int32)signal));
}

int qk_shim_opus_enc_encode_float(
    OpusEncoder *st,
    const float *pcm,
    int frame_size,
    unsigned char *data,
    int32_t max_data_bytes
) {
    return (int)opus_encode_float(st, pcm, frame_size, data, (opus_int32)max_data_bytes);
}

void qk_shim_opus_enc_destroy(OpusEncoder *st) {
    if (st) {
        opus_encoder_destroy(st);
    }
}

OpusDecoder *qk_shim_opus_dec_create(int32_t fs, int channels, int *err) {
    return opus_decoder_create((opus_int32)fs, channels, err);
}

int qk_shim_opus_dec_decode_float(
    OpusDecoder *st,
    const unsigned char *data,
    int32_t len,
    float *pcm,
    int frame_size,
    int decode_fec
) {
    return opus_decode_float(st, data, (opus_int32)len, pcm, frame_size, decode_fec);
}

void qk_shim_opus_dec_destroy(OpusDecoder *st) {
    if (st) {
        opus_decoder_destroy(st);
    }
}
