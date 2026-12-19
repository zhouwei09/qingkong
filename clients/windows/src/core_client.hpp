#pragma once

#include "qingkong_core.h"

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

namespace qingkong::win {

// QKTP channel constants matching docs/ARCHITECTURE.md §3.2
inline constexpr uint8_t kChannelHandshake      = 0x01;
inline constexpr uint8_t kChannelKeepalive      = 0x02;
inline constexpr uint8_t kChannelVideoSlice     = 0x10;
inline constexpr uint8_t kChannelVideoFec       = 0x11;
inline constexpr uint8_t kChannelVideoNack      = 0x12;
inline constexpr uint8_t kChannelAudioDownlink  = 0x20;
inline constexpr uint8_t kChannelAudioUplink    = 0x21;
inline constexpr uint8_t kChannelInputEvent     = 0x30;
inline constexpr uint8_t kChannelControlJson    = 0x40;
inline constexpr uint8_t kChannelReliableAck    = 0x41;
inline constexpr uint8_t kChannelDetailPng      = 0x50;
inline constexpr uint8_t kChannelFileTransfer   = 0x60;

inline constexpr uint8_t kCodecH264Baseline = 0;
inline constexpr uint8_t kCodecH264 = 1;
inline constexpr uint8_t kCodecHevc = 2;

struct CoreCallbacks {
    std::function<void(uint32_t session_id, QkEventType event, const std::string& detail, uint64_t value)> on_event;
    std::function<void(uint32_t session_id, uint8_t codec, bool is_key, uint64_t pts_us, const uint8_t* data, size_t len)> on_video;
    std::function<void(uint32_t session_id, bool is_uplink_mic, uint64_t pts_us, const float* interleaved_pcm, size_t frames)> on_audio;
    std::function<void(uint32_t session_id, uint8_t channel_type, const uint8_t* data, size_t len)> on_control;
};

struct PairingUri {
    std::string host;
    uint16_t port = 0;
    std::string secret;
    std::string fingerprint;
    bool allow_direct = false;
};

// Parses "qingkong://pair?ip=...&port=...&fp=...&code=...&direct=...",
// "qk://host:port?secret=...&fp=...", or "host:port"
std::optional<PairingUri> parse_pairing_uri(const std::string& uri);

// RAII C++20 wrapper over QkEngine* from qingkong_core.h.
// Non-copyable, non-movable (pointer stability for C callback ctx).
class CoreClient {
public:
    CoreClient(QkRole role,
               const std::string& identity_dir,
               const QkConfig& config,
               CoreCallbacks callbacks);
    ~CoreClient();

    CoreClient(const CoreClient&) = delete;
    CoreClient& operator=(const CoreClient&) = delete;
    CoreClient(CoreClient&&) = delete;
    CoreClient& operator=(CoreClient&&) = delete;

    bool is_valid() const noexcept { return engine_ != nullptr; }

    std::string identity_fingerprint() const;

    bool host_start(const std::string& bind_ip,
                    const std::string& secret_20,
                    bool allow_direct_connect,
                    uint16_t* out_port);
    void host_stop();

    bool client_connect(const std::string& host_ip,
                        uint16_t port,
                        const std::string& secret_20,
                        const std::string& expected_fingerprint_hex,
                        uint32_t* out_session_id);

    void session_close(uint32_t session_id);

    bool send_video(uint32_t session_id,
                    uint8_t codec,
                    bool is_key,
                    uint64_t pts_us,
                    const uint8_t* data,
                    size_t len);

    bool send_audio_pcm(uint32_t session_id,
                        bool is_uplink_mic,
                        uint64_t pts_us,
                        const float* interleaved_pcm,
                        size_t frames);

    bool send_packet(uint32_t session_id,
                     uint8_t channel_type,
                     const uint8_t* data,
                     size_t len);

    bool get_stats(uint32_t session_id, QkStats* out_stats) const;

private:
    static void c_on_event(void* ctx, uint32_t session_id, QkEventType event, const char* detail_utf8, uint64_t value);
    static void c_on_video(void* ctx, uint32_t session_id, uint8_t codec, bool is_key, uint64_t pts_us, const uint8_t* data, size_t len);
    static void c_on_audio(void* ctx, uint32_t session_id, bool is_uplink_mic, uint64_t pts_us, const float* interleaved_pcm, size_t frames);
    static void c_on_control(void* ctx, uint32_t session_id, uint8_t channel_type, const uint8_t* data, size_t len);

    QkEngine* engine_ = nullptr;
    CoreCallbacks callbacks_;
    std::atomic<bool> shutting_down_{false};
    mutable std::mutex host_state_mutex_;
    bool host_running_ = false;
};

}  // namespace qingkong::win
