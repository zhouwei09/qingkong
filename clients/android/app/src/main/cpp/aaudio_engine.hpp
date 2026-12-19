#pragma once

#include <aaudio/AAudio.h>

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <thread>
#include <vector>

namespace qingkong::android {

// Lock-free Single-Producer Single-Consumer ring buffer for interleaved Float32 stereo frames.
class LockFreePcmRingBuffer {
public:
    explicit LockFreePcmRingBuffer(size_t capacity_frames_pow2 = 16384);

    size_t write(const float* interleaved_stereo, size_t frames) noexcept;
    size_t read(float* out_interleaved_stereo, size_t frames) noexcept;
    size_t available_read() const noexcept;
    void clear() noexcept;

private:
    const size_t capacity_frames_;
    const size_t mask_;
    std::vector<float> buffer_;
    alignas(64) std::atomic<size_t> write_idx_{0};
    alignas(64) std::atomic<size_t> read_idx_{0};
};

// Direct NDK <aaudio/AAudio.h> full-duplex low-latency audio engine (48 kHz stereo Float32).
class AAudioEngine {
public:
    using CaptureCallback = std::function<void(const float* interleaved_pcm, size_t frames, uint64_t pts_us)>;

    AAudioEngine() = default;
    ~AAudioEngine();

    AAudioEngine(const AAudioEngine&) = delete;
    AAudioEngine& operator=(const AAudioEngine&) = delete;

    bool start(bool enable_mic_capture, CaptureCallback on_capture);
    void stop();

    void set_mic_enabled(bool enabled) noexcept;
    bool is_mic_enabled() const noexcept { return mic_enabled_.load(std::memory_order_acquire); }

    // Called from Rust/C audio downlink callback thread (lock-free into playback ring).
    size_t enqueue_playback(const float* interleaved_pcm, size_t frames) noexcept;

    uint64_t playback_underruns() const noexcept { return playback_underruns_.load(std::memory_order_relaxed); }

private:
    bool open_playback_stream();
    bool open_capture_stream();
    void close_playback_stream();
    void close_capture_stream();
    void recovery_thread_loop();
    void capture_worker_loop();

    static aaudio_data_callback_result_t on_playback_data(AAudioStream* stream,
                                                          void* user_data,
                                                          void* audio_data,
                                                          int32_t num_frames);
    static aaudio_data_callback_result_t on_capture_data(AAudioStream* stream,
                                                         void* user_data,
                                                         void* audio_data,
                                                         int32_t num_frames);
    static void on_playback_error(AAudioStream* stream, void* user_data, aaudio_result_t error);
    static void on_capture_error(AAudioStream* stream, void* user_data, aaudio_result_t error);

    static uint64_t monotonic_now_us() noexcept;

    LockFreePcmRingBuffer playback_ring_{16384};  // ~341 ms @ 48 kHz
    LockFreePcmRingBuffer capture_ring_{16384};   // Symmetric lock-free SPSC ring for RT mic capture
    std::vector<float> capture_stereo_scratch_;
    CaptureCallback capture_callback_;

    AAudioStream* playback_stream_ = nullptr;
    AAudioStream* capture_stream_ = nullptr;
    int32_t capture_channels_ = 1;

    std::atomic<bool> running_{false};
    std::atomic<bool> mic_requested_{false};
    std::atomic<bool> mic_enabled_{false};
    std::atomic<bool> playback_needs_reopen_{false};
    std::atomic<bool> capture_needs_reopen_{false};
    std::atomic<uint64_t> playback_underruns_{0};
    std::atomic<uint64_t> capture_overruns_{0};

    std::mutex stream_mutex_;
    std::mutex recovery_mutex_;
    std::condition_variable recovery_cv_;
    std::thread recovery_thread_;
    std::thread capture_worker_thread_;
};

}  // namespace qingkong::android
