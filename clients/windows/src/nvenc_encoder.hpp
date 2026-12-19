#pragma once

#include <d3d11.h>
#include <dxgi.h>
#include <nvEncodeAPI.h>

#include <atomic>
#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace qingkong::win {

enum class VideoCodec : uint8_t {
    H264 = 1,
    HEVC = 2,
};

struct NvencConfig {
    uint32_t width = 2752;
    uint32_t height = 2064;
    uint32_t fps = 120;
    uint32_t bitrate_bps = 50'000'000;
    uint32_t max_bitrate_bps = 120'000'000;
    VideoCodec codec = VideoCodec::HEVC;
    bool enable_intra_refresh = false;
};

struct EncodedPacket {
    std::vector<uint8_t> data;
    uint64_t pts_us = 0;
    bool is_keyframe = false;
    VideoCodec codec = VideoCodec::HEVC;
};

// Dynamic NvEncodeAPI hardware encoder accepting zero-copy ID3D11Texture2D inputs.
class NvencEncoder {
public:
    NvencEncoder() = default;
    ~NvencEncoder();

    NvencEncoder(const NvencEncoder&) = delete;
    NvencEncoder& operator=(const NvencEncoder&) = delete;

    bool initialize(ID3D11Device* device, const NvencConfig& config);
    void shutdown();

    // Encodes a GPU-resident D3D11 texture (BGRA8 / ABGR8 / NV12 / P010).
    bool encode_texture(ID3D11Texture2D* texture, uint64_t pts_us, EncodedPacket& out_packet);

    void request_idr() noexcept;
    bool update_bitrate(uint32_t new_bitrate_bps);

    bool is_initialized() const noexcept { return encoder_ != nullptr; }
    const NvencConfig& config() const noexcept { return config_; }

private:
    struct RegisteredSurface {
        NV_ENC_REGISTERED_PTR handle = nullptr;
        uint32_t width = 0;
        uint32_t height = 0;
        NV_ENC_BUFFER_FORMAT format = NV_ENC_BUFFER_FORMAT_ARGB;
    };

    bool load_nvenc_library();
    NV_ENC_REGISTERED_PTR register_or_lookup_resource(ID3D11Texture2D* texture,
                                                      uint32_t width,
                                                      uint32_t height,
                                                      NV_ENC_BUFFER_FORMAT fmt);
    static NV_ENC_BUFFER_FORMAT dxgi_to_nvenc_format(DXGI_FORMAT dxgi_fmt);

    HMODULE nvenc_module_ = nullptr;
    NV_ENCODE_API_FUNCTION_LIST fn_{};
    void* encoder_ = nullptr;
    ID3D11Device* device_ = nullptr;
    NV_ENC_OUTPUT_PTR bitstream_buffer_ = nullptr;

    NvencConfig config_{};
    NV_ENC_INITIALIZE_PARAMS init_params_{};
    NV_ENC_CONFIG encode_config_{};

    std::unordered_map<ID3D11Texture2D*, RegisteredSurface> registered_surfaces_;
    std::atomic<bool> force_idr_{false};
    std::mutex mutex_;
};

}  // namespace qingkong::win
