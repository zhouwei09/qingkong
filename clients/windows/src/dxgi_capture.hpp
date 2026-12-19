#pragma once

#include <d3d11.h>
#include <dxgi1_2.h>
#include <wrl/client.h>

#include <cstdint>
#include <string>
#include <vector>

namespace qingkong::win {

struct CaptureMoveRect {
    POINT source_point{};
    RECT dest_rect{};
};

struct CapturedFrame {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;  // GPU texture owned by capture ring/staging
    uint32_t width = 0;
    uint32_t height = 0;
    DXGI_FORMAT format = DXGI_FORMAT_B8G8R8A8_UNORM;
    uint64_t pts_us = 0;
    uint32_t accumulated_frames = 0;
    bool mouse_updated = false;
    bool timed_out = false;
    std::vector<RECT> dirty_rects;
    std::vector<CaptureMoveRect> move_rects;
};

// Zero-copy DXGI Desktop Duplication capture on a D3D11 device.
class DxgiCapture {
public:
    DxgiCapture() = default;
    ~DxgiCapture();

    DxgiCapture(const DxgiCapture&) = delete;
    DxgiCapture& operator=(const DxgiCapture&) = delete;

    // Initializes D3D11 device (if not supplied externally) and binds IDXGIOutputDuplication
    // to either a named display device (e.g. L"\\\\.\\DISPLAY2") or output_index.
    bool initialize(ID3D11Device* external_device,
                    const std::wstring& target_device_name = L"",
                    uint32_t fallback_output_index = 0);
    void shutdown();

    // Acquires the next updated desktop frame into a GPU-resident D3D11 texture (zero CPU copy).
    // Returns true on success (check frame.timed_out for idle screen); returns false on fatal error
    // after attempting automatic DXGI_ERROR_ACCESS_LOST recovery.
    bool acquire_next_frame(uint32_t timeout_ms, CapturedFrame& out_frame);

    ID3D11Device* device() const noexcept { return device_.Get(); }
    ID3D11DeviceContext* context() const noexcept { return context_.Get(); }
    uint32_t width() const noexcept { return width_; }
    uint32_t height() const noexcept { return height_; }
    RECT desktop_bounds() const noexcept { return desktop_bounds_; }
    const std::wstring& output_name() const noexcept { return output_name_; }

private:
    bool create_own_device();
    bool open_output_duplication();
    bool ensure_copy_texture(const D3D11_TEXTURE2D_DESC& src_desc);
    void release_frame_if_acquired();
    static uint64_t qpc_now_us();

    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
    Microsoft::WRL::ComPtr<IDXGIOutput1> output1_;
    Microsoft::WRL::ComPtr<IDXGIOutputDuplication> duplication_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> gpu_copy_texture_;

    std::wstring target_device_name_;
    uint32_t fallback_output_index_ = 0;
    std::wstring output_name_;
    RECT desktop_bounds_{};
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    bool frame_acquired_ = false;
    std::vector<uint8_t> metadata_scratch_;
};

}  // namespace qingkong::win
