#pragma once

#include <d3d11.h>
#include <d3d11_1.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <wrl/client.h>

#include <cstdint>

namespace qingkong::win {

enum class PixelFormat : uint8_t {
    BGRA8 = 0,
    NV12 = 1,
    P010 = 2,
};

struct RendererStats {
    uint64_t presented_frames = 0;
    bool waitable_swapchain = false;
    bool d3d12_interop_ready = false;
};

// Low-latency flip-model swapchain renderer (DXGI_SWAP_EFFECT_FLIP_DISCARD + waitable frame latency object).
// Supports GPU NV12/P010 -> RGBA presentation via D3D11 VideoProcessor as well as BGRA8 textures,
// and probes D3D12 command queue capability for future/hybrid D3D12 workloads.
class D3DRenderer {
public:
    D3DRenderer() = default;
    ~D3DRenderer();

    D3DRenderer(const D3DRenderer&) = delete;
    D3DRenderer& operator=(const D3DRenderer&) = delete;

    bool initialize(HWND hwnd, uint32_t width, uint32_t height, bool prefer_d3d12_probe = true);
    void shutdown();

    bool resize(uint32_t width, uint32_t height);

    // Presents a BGRA8 D3D11 texture directly into the backbuffer.
    bool present_texture(ID3D11Texture2D* src_texture);

    // Uploads and presents planar NV12 or P010 CPU/decoded frame via D3D11 VideoProcessor (zero CPU CSC).
    bool present_yuv_planes(const uint8_t* y_plane,
                            uint32_t y_stride,
                            const uint8_t* uv_plane,
                            uint32_t uv_stride,
                            uint32_t width,
                            uint32_t height,
                            PixelFormat format);

    RendererStats stats() const noexcept { return stats_; }

private:
    bool create_swapchain_resources(uint32_t width, uint32_t height);
    bool ensure_video_processor(uint32_t width, uint32_t height, DXGI_FORMAT src_fmt);
    void wait_for_frame_latency();

    HWND hwnd_ = nullptr;
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    bool tearing_supported_ = false;

    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
    Microsoft::WRL::ComPtr<IDXGISwapChain3> swapchain_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> backbuffer_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_;
    HANDLE frame_latency_waitable_ = nullptr;

    // VideoProcessor for NV12 / P010 -> RGBA8/RGBA10 GPU conversion
    Microsoft::WRL::ComPtr<ID3D11VideoDevice> video_device_;
    Microsoft::WRL::ComPtr<ID3D11VideoContext> video_context_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator> vp_enum_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessor> vp_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView> vp_output_view_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> vp_input_texture_;
    uint32_t vp_width_ = 0;
    uint32_t vp_height_ = 0;
    DXGI_FORMAT vp_format_ = DXGI_FORMAT_UNKNOWN;

    // Optional D3D12 device + direct command queue probe
    Microsoft::WRL::ComPtr<ID3D12Device> d3d12_device_;
    Microsoft::WRL::ComPtr<ID3D12CommandQueue> d3d12_queue_;

    RendererStats stats_{};
};

}  // namespace qingkong::win
