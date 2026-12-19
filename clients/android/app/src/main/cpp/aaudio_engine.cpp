#include "aaudio_engine.hpp"

#include <android/log.h>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <ctime>

#define QK_LOG_TAG "QingKongAAudio"
#define QK_LOGI(...) __android_log_print(ANDROID_LOG_INFO, QK_LOG_TAG, __VA_ARGS__)
#define QK_LOGW(...) __android_log_print(ANDROID_LOG_WARN, QK_LOG_TAG, __VA_ARGS__)
#define QK_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, QK_LOG_TAG, __VA_ARGS__)

namespace qingkong::android {

namespace {

size_t next_pow2(size_t v) {
    size_t p = 1;
    while (p < v) {
        p <<= 1;
    }
    return p;
}

}  // namespace

LockFreePcmRingBuffer::LockFreePcmRingBuffer(size_t capacity_frames_pow2)
    : capacity_frames_(next_pow2(std::max<size_t>(1024, capacity_frames_pow2))),
      mask_(capacity_frames_ - 1),
      buffer_(capacity_frames_ * 2, 0.0f) {}

size_t LockFreePcmRingBuffer::available_read() const noexcept {
    const size_t w = write_idx_.load(std::memory_order_acquire);
    const size_t r = read_idx_.load(std::memory_order_acquire);
    return w - r;
}

void LockFreePcmRingBuffer::clear() noexcept {
    read_idx_.store(write_idx_.load(std::memory_order_acquire), std::memory_order_release);
}

size_t LockFreePcmRingBuffer::write(const float* interleaved_stereo, size_t frames) noexcept {
    if (interleaved_stereo == nullptr || frames == 0) {
        return 0;
    }
    const size_t w = write_idx_.load(std::memory_order_relaxed);
    const size_t r = read_idx_.load(std::memory_order_acquire);
    const size_t used = w - r;
    const size_t free_frames = (capacity_frames_ > used) ? (capacity_frames_ - used) : 0;
    const size_t to_write = std::min(frames, free_frames);
    if (to_write == 0) {
        return 0;
    }

    const size_t start = w & mask_;
    const size_t first = std::min(to_write, capacity_frames_ - start);
    std::memcpy(&buffer_[start * 2], interleaved_stereo, first * 2 * sizeof(float));
    const size_t second = to_write - first;
    if (second > 0) {
        std::memcpy(&buffer_[0], interleaved_stereo + first * 2, second * 2 * sizeof(float));
    }

    write_idx_.store(w + to_write, std::memory_order_release);
    return to_write;
}

size_t LockFreePcmRingBuffer::read(float* out_interleaved_stereo, size_t frames) noexcept {
    if (out_interleaved_stereo == nullptr || frames == 0) {
        return 0;
    }
    const size_t r = read_idx_.load(std::memory_order_relaxed);
    const size_t w = write_idx_.load(std::memory_order_acquire);
    const size_t avail = w - r;
    const size_t to_read = std::min(frames, avail);
    if (to_read == 0) {
        return 0;
    }

    const size_t start = r & mask_;
    const size_t first = std::min(to_read, capacity_frames_ - start);
    std::memcpy(out_interleaved_stereo, &buffer_[start * 2], first * 2 * sizeof(float));
    const size_t second = to_read - first;
    if (second > 0) {
        std::memcpy(out_interleaved_stereo + first * 2, &buffer_[0], second * 2 * sizeof(float));
    }

    read_idx_.store(r + to_read, std::memory_order_release);
    return to_read;
}

AAudioEngine::~AAudioEngine() {
    stop();
}

uint64_t AAudioEngine::monotonic_now_us() noexcept {
    struct timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<uint64_t>(ts.tv_sec) * 1000000ULL + static_cast<uint64_t>(ts.tv_nsec / 1000L);
}

bool AAudioEngine::start(bool enable_mic_capture, CaptureCallback on_capture) {
    stop();

    capture_callback_ = std::move(on_capture);
    mic_requested_.store(enable_mic_capture, std::memory_order_release);
    mic_enabled_.store(enable_mic_capture, std::memory_order_release);
    playback_ring_.clear();
    capture_ring_.clear();
    playback_needs_reopen_.store(false, std::memory_order_release);
    capture_needs_reopen_.store(false, std::memory_order_release);

    {
        std::lock_guard<std::mutex> lock(stream_mutex_);
        if (!open_playback_stream()) {
            QK_LOGE("Failed to open AAudio low-latency playback stream");
            return false;
        }
        if (enable_mic_capture) {
            if (!open_capture_stream()) {
                QK_LOGW("Mic capture stream unavailable; continuing playback-only");
            }
        }
    }

    running_.store(true, std::memory_order_release);
    recovery_thread_ = std::thread(&AAudioEngine::recovery_thread_loop, this);
    capture_worker_thread_ = std::thread(&AAudioEngine::capture_worker_loop, this);
    return true;
}

void AAudioEngine::stop() {
    running_.store(false, std::memory_order_release);
    recovery_cv_.notify_all();
    if (recovery_thread_.joinable()) {
        recovery_thread_.join();
    }
    if (capture_worker_thread_.joinable()) {
        capture_worker_thread_.join();
    }

    std::lock_guard<std::mutex> lock(stream_mutex_);
    close_capture_stream();
    close_playback_stream();
    capture_ring_.clear();
    capture_callback_ = nullptr;
}

void AAudioEngine::set_mic_enabled(bool enabled) noexcept {
    mic_enabled_.store(enabled, std::memory_order_release);
}

size_t AAudioEngine::enqueue_playback(const float* interleaved_pcm, size_t frames) noexcept {
    return playback_ring_.write(interleaved_pcm, frames);
}

bool AAudioEngine::open_playback_stream() {
    close_playback_stream();

    AAudioStreamBuilder* builder = nullptr;
    if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK || builder == nullptr) {
        return false;
    }

    AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_OUTPUT);
    AAudioStreamBuilder_setSampleRate(builder, 48000);
    AAudioStreamBuilder_setChannelCount(builder, 2);
    AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
    AAudioStreamBuilder_setPerformanceMode(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
    AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_EXCLUSIVE);
    AAudioStreamBuilder_setUsage(builder, AAUDIO_USAGE_GAME);
    AAudioStreamBuilder_setContentType(builder, AAUDIO_CONTENT_TYPE_SPEECH);
    AAudioStreamBuilder_setDataCallback(builder, &AAudioEngine::on_playback_data, this);
    AAudioStreamBuilder_setErrorCallback(builder, &AAudioEngine::on_playback_error, this);

    aaudio_result_t res = AAudioStreamBuilder_openStream(builder, &playback_stream_);
    if (res != AAUDIO_OK) {
        // Retry with SHARED mode if EXCLUSIVE is unsupported
        AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_SHARED);
        res = AAudioStreamBuilder_openStream(builder, &playback_stream_);
    }
    AAudioStreamBuilder_delete(builder);

    if (res != AAUDIO_OK || playback_stream_ == nullptr) {
        playback_stream_ = nullptr;
        return false;
    }

    const int32_t frames_per_burst = AAudioStream_getFramesPerBurst(playback_stream_);
    if (frames_per_burst > 0) {
        AAudioStream_setBufferSizeInFrames(playback_stream_, frames_per_burst * 2);
    }

    if (AAudioStream_requestStart(playback_stream_) != AAUDIO_OK) {
        close_playback_stream();
        return false;
    }

    QK_LOGI("AAudio playback opened: sr=%d ch=%d burst=%d",
            AAudioStream_getSampleRate(playback_stream_),
            AAudioStream_getChannelCount(playback_stream_),
            frames_per_burst);
    return true;
}

bool AAudioEngine::open_capture_stream() {
    close_capture_stream();

    AAudioStreamBuilder* builder = nullptr;
    if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK || builder == nullptr) {
        return false;
    }

    AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_INPUT);
    AAudioStreamBuilder_setSampleRate(builder, 48000);
    AAudioStreamBuilder_setChannelCount(builder, 1);
    AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
    AAudioStreamBuilder_setPerformanceMode(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
    AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_SHARED);
    AAudioStreamBuilder_setInputPreset(builder, AAUDIO_INPUT_PRESET_VOICE_COMMUNICATION);
    AAudioStreamBuilder_setDataCallback(builder, &AAudioEngine::on_capture_data, this);
    AAudioStreamBuilder_setErrorCallback(builder, &AAudioEngine::on_capture_error, this);

    aaudio_result_t res = AAudioStreamBuilder_openStream(builder, &capture_stream_);
    AAudioStreamBuilder_delete(builder);

    if (res != AAUDIO_OK || capture_stream_ == nullptr) {
        capture_stream_ = nullptr;
        return false;
    }

    capture_channels_ = AAudioStream_getChannelCount(capture_stream_);
    if (capture_channels_ <= 0) {
        capture_channels_ = 1;
    }
    capture_stereo_scratch_.assign(4096 * 2, 0.0f);

    if (AAudioStream_requestStart(capture_stream_) != AAUDIO_OK) {
        close_capture_stream();
        return false;
    }

    QK_LOGI("AAudio mic capture opened: sr=%d ch=%d",
            AAudioStream_getSampleRate(capture_stream_),
            capture_channels_);
    return true;
}

void AAudioEngine::close_playback_stream() {
    if (playback_stream_ != nullptr) {
        AAudioStream_requestStop(playback_stream_);
        AAudioStream_close(playback_stream_);
        playback_stream_ = nullptr;
    }
}

void AAudioEngine::close_capture_stream() {
    if (capture_stream_ != nullptr) {
        AAudioStream_requestStop(capture_stream_);
        AAudioStream_close(capture_stream_);
        capture_stream_ = nullptr;
    }
}

aaudio_data_callback_result_t AAudioEngine::on_playback_data(AAudioStream* stream,
                                                             void* user_data,
                                                             void* audio_data,
                                                             int32_t num_frames) {
    (void)stream;
    auto* self = static_cast<AAudioEngine*>(user_data);
    if (self == nullptr || audio_data == nullptr || num_frames <= 0) {
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }

    auto* out = static_cast<float*>(audio_data);
    const size_t wanted = static_cast<size_t>(num_frames);
    const size_t read = self->playback_ring_.read(out, wanted);
    if (read < wanted) {
        std::memset(out + read * 2, 0, (wanted - read) * 2 * sizeof(float));
        self->playback_underruns_.fetch_add(1, std::memory_order_relaxed);
    }
    return AAUDIO_CALLBACK_RESULT_CONTINUE;
}

aaudio_data_callback_result_t AAudioEngine::on_capture_data(AAudioStream* stream,
                                                            void* user_data,
                                                            void* audio_data,
                                                            int32_t num_frames) {
    (void)stream;
    auto* self = static_cast<AAudioEngine*>(user_data);
    if (self == nullptr || audio_data == nullptr || num_frames <= 0) {
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }
    if (!self->mic_enabled_.load(std::memory_order_acquire)) {
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }

    const size_t frames = static_cast<size_t>(num_frames);
    if (frames * 2 > self->capture_stereo_scratch_.size()) {
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }

    const auto* in = static_cast<const float*>(audio_data);
    float* stereo = self->capture_stereo_scratch_.data();
    if (self->capture_channels_ == 1) {
        for (size_t i = 0; i < frames; ++i) {
            stereo[2 * i] = in[i];
            stereo[2 * i + 1] = in[i];
        }
    } else {
        for (size_t i = 0; i < frames; ++i) {
            stereo[2 * i] = in[i * static_cast<size_t>(self->capture_channels_)];
            stereo[2 * i + 1] = in[i * static_cast<size_t>(self->capture_channels_) + 1];
        }
    }

    // Lock-free SPSC write only: never call qk_send_audio_pcm / Opus / sendto inside RT audio thread.
    const size_t written = self->capture_ring_.write(stereo, frames);
    if (written < frames) {
        self->capture_overruns_.fetch_add(1, std::memory_order_relaxed);
    }
    return AAUDIO_CALLBACK_RESULT_CONTINUE;
}

void AAudioEngine::capture_worker_loop() {
    constexpr size_t kChunkFrames = 960;  // 20 ms @ 48 kHz
    std::vector<float> drain_buf(kChunkFrames * 2, 0.0f);

    while (running_.load(std::memory_order_acquire)) {
        bool drained_any = false;
        while (running_.load(std::memory_order_acquire)) {
            const size_t read_frames = capture_ring_.read(drain_buf.data(), kChunkFrames);
            if (read_frames == 0) {
                break;
            }
            drained_any = true;
            if (mic_enabled_.load(std::memory_order_acquire) && capture_callback_) {
                capture_callback_(drain_buf.data(), read_frames, monotonic_now_us());
            }
        }
        if (!drained_any) {
            std::this_thread::sleep_for(std::chrono::milliseconds(4));
        }
    }
}

void AAudioEngine::on_playback_error(AAudioStream* stream, void* user_data, aaudio_result_t error) {
    (void)stream;
    auto* self = static_cast<AAudioEngine*>(user_data);
    if (self != nullptr && error == AAUDIO_ERROR_DISCONNECTED) {
        self->playback_needs_reopen_.store(true, std::memory_order_release);
        self->recovery_cv_.notify_all();
    }
}

void AAudioEngine::on_capture_error(AAudioStream* stream, void* user_data, aaudio_result_t error) {
    (void)stream;
    auto* self = static_cast<AAudioEngine*>(user_data);
    if (self != nullptr && error == AAUDIO_ERROR_DISCONNECTED) {
        self->capture_needs_reopen_.store(true, std::memory_order_release);
        self->recovery_cv_.notify_all();
    }
}

void AAudioEngine::recovery_thread_loop() {
    while (running_.load(std::memory_order_acquire)) {
        std::unique_lock<std::mutex> lk(recovery_mutex_);
        recovery_cv_.wait(lk, [&]() {
            return !running_.load(std::memory_order_acquire) ||
                   playback_needs_reopen_.load(std::memory_order_acquire) ||
                   capture_needs_reopen_.load(std::memory_order_acquire);
        });
        lk.unlock();

        if (!running_.load(std::memory_order_acquire)) {
            break;
        }

        std::lock_guard<std::mutex> stream_lk(stream_mutex_);
        if (playback_needs_reopen_.exchange(false, std::memory_order_acq_rel)) {
            QK_LOGW("AAudio playback disconnected, reopening...");
            open_playback_stream();
        }
        if (capture_needs_reopen_.exchange(false, std::memory_order_acq_rel) &&
            mic_requested_.load(std::memory_order_acquire)) {
            QK_LOGW("AAudio capture disconnected, reopening...");
            open_capture_stream();
        }
    }
}

}  // namespace qingkong::android
