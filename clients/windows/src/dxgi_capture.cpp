#include "dxgi_capture.hpp"

#include <cstring>

namespace qingkong::win {

using Microsoft::WRL::ComPtr;

DxgiCapture::~DxgiCapture() {
    shutdown();
}

uint64_t DxgiCapture::qpc_now_us() {
    LARGE_INTEGER freq{};
    LARGE_INTEGER counter{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&counter);
    if (freq.QuadPart <= 0) {
        return 0;
    }
    return static_cast<uint64_t>((counter.QuadPart * 1000000ULL) / static_cast<uint64_t>(freq.QuadPart));
}

bool DxgiCapture::create_own_device() {
    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    static constexpr D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
    };
    D3D_FEATURE_LEVEL obtained = D3D_FEATURE_LEVEL_11_0;
    const HRESULT hr = D3D11CreateDevice(
        nullptr,
        D3D_DRIVER_TYPE_HARDWARE,
        nullptr,
        flags,
        levels,
        static_cast<UINT>(sizeof(levels) / sizeof(levels[0])),
        D3D11_SDK_VERSION,
        device_.ReleaseAndGetAddressOf(),
        &obtained,
        context_.ReleaseAndGetAddressOf());
    if (FAILED(hr)) {
        return false;
    }

    ComPtr<ID3D10Multithread> mt;
    if (SUCCEEDED(device_.As(&mt)) && mt) {
        mt->SetMultithreadProtected(TRUE);
    }
    return true;
}

bool DxgiCapture::initialize(ID3D11Device* external_device,
                           const std::wstring& target_device_name,
                           uint32_t fallback_output_index) {
    shutdown();

    target_device_name_ = target_device_name;
    fallback_output_index_ = fallback_output_index;

    if (external_device != nullptr) {
        device_ = external_device;
        device_->GetImmediateContext(context_.ReleaseAndGetAddressOf());
        ComPtr<ID3D10Multithread> mt;
        if (SUCCEEDED(device_.As(&mt)) && mt) {
            mt->SetMultithreadProtected(TRUE);
        }
    } else if (!create_own_device()) {
        return false;
    }

    return open_output_duplication();
}

void DxgiCapture::shutdown() {
    release_frame_if_acquired();
    gpu_copy_texture_.Reset();
    duplication_.Reset();
    output1_.Reset();
    context_.Reset();
    device_.Reset();
    width_ = 0;
    height_ = 0;
    desktop_bounds_ = {};
}

bool DxgiCapture::open_output_duplication() {
    release_frame_if_acquired();
    duplication_.Reset();
    output1_.Reset();

    if (!device_) {
        return false;
    }

    ComPtr<IDXGIDevice> dxgi_device;
    if (FAILED(device_.As(&dxgi_device)) || !dxgi_device) {
        return false;
    }

    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgi_device->GetAdapter(adapter.ReleaseAndGetAddressOf())) || !adapter) {
        return false;
    }

    ComPtr<IDXGIOutput> matched_output;
    DXGI_OUTPUT_DESC matched_desc{};

    if (!target_device_name_.empty()) {
        for (UINT idx = 0;; ++idx) {
            ComPtr<IDXGIOutput> candidate;
            if (adapter->EnumOutputs(idx, candidate.ReleaseAndGetAddressOf()) == DXGI_ERROR_NOT_FOUND) {
                break;
            }
            DXGI_OUTPUT_DESC desc{};
            if (SUCCEEDED(candidate->GetDesc(&desc))) {
                if (target_device_name_ == desc.DeviceName) {
                    matched_output = candidate;
                    matched_desc = desc;
                    break;
                }
            }
        }
    }

    if (!matched_output) {
        ComPtr<IDXGIOutput> candidate;
        if (SUCCEEDED(adapter->EnumOutputs(fallback_output_index_, candidate.ReleaseAndGetAddressOf())) && candidate) {
            if (SUCCEEDED(candidate->GetDesc(&matched_desc))) {
                matched_output = candidate;
            }
        }
    }

    if (!matched_output) {
        return false;
    }

    if (FAILED(matched_output.As(&output1_)) || !output1_) {
        return false;
    }

    HRESULT hr = output1_->DuplicateOutput(device_.Get(), duplication_.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !duplication_) {
        return false;
    }

    desktop_bounds_ = matched_desc.DesktopCoordinates;
    output_name_ = matched_desc.DeviceName;
    width_ = static_cast<uint32_t>(desktop_bounds_.right - desktop_bounds_.left);
    height_ = static_cast<uint32_t>(desktop_bounds_.bottom - desktop_bounds_.top);
    gpu_copy_texture_.Reset();
    return width_ > 0 && height_ > 0;
}

bool DxgiCapture::ensure_copy_texture(const D3D11_TEXTURE2D_DESC& src_desc) {
    if (gpu_copy_texture_) {
        D3D11_TEXTURE2D_DESC cur{};
        gpu_copy_texture_->GetDesc(&cur);
        if (cur.Width == src_desc.Width &&
            cur.Height == src_desc.Height &&
            cur.Format == src_desc.Format) {
            return true;
        }
        gpu_copy_texture_.Reset();
    }

    D3D11_TEXTURE2D_DESC copy_desc = src_desc;
    copy_desc.Usage = D3D11_USAGE_DEFAULT;
    copy_desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    copy_desc.CPUAccessFlags = 0;
    copy_desc.MiscFlags = 0;
    copy_desc.MipLevels = 1;
    copy_desc.ArraySize = 1;
    copy_desc.SampleDesc.Count = 1;
    copy_desc.SampleDesc.Quality = 0;

    return SUCCEEDED(device_->CreateTexture2D(&copy_desc, nullptr, gpu_copy_texture_.ReleaseAndGetAddressOf()));
}

void DxgiCapture::release_frame_if_acquired() {
    if (frame_acquired_ && duplication_) {
        duplication_->ReleaseFrame();
    }
    frame_acquired_ = false;
}

bool DxgiCapture::acquire_next_frame(uint32_t timeout_ms, CapturedFrame& out_frame) {
    out_frame = CapturedFrame{};
    if (!duplication_) {
        if (!open_output_duplication()) {
            return false;
        }
    }

    release_frame_if_acquired();

    DXGI_OUTDUPL_FRAME_INFO frame_info{};
    ComPtr<IDXGIResource> desktop_res;
    HRESULT hr = duplication_->AcquireNextFrame(timeout_ms, &frame_info, desktop_res.ReleaseAndGetAddressOf());

    if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
        out_frame.timed_out = true;
        out_frame.width = width_;
        out_frame.height = height_;
        return true;
    }

    if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_INVALID_CALL) {
        // Desktop switch, UAC prompt, mode change or virtual monitor attach/detach -> reacquire.
        if (!open_output_duplication()) {
            return false;
        }
        hr = duplication_->AcquireNextFrame(timeout_ms, &frame_info, desktop_res.ReleaseAndGetAddressOf());
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
            out_frame.timed_out = true;
            out_frame.width = width_;
            out_frame.height = height_;
            return true;
        }
    }

    if (FAILED(hr) || !desktop_res) {
        return false;
    }

    frame_acquired_ = true;

    ComPtr<ID3D11Texture2D> src_tex;
    if (FAILED(desktop_res.As(&src_tex)) || !src_tex) {
        release_frame_if_acquired();
        return false;
    }

    D3D11_TEXTURE2D_DESC src_desc{};
    src_tex->GetDesc(&src_desc);
    if (!ensure_copy_texture(src_desc)) {
        release_frame_if_acquired();
        return false;
    }

    // GPU-to-GPU copy so we can immediately release the DXGI duplication frame while NVENC reads gpu_copy_texture_.
    context_->CopyResource(gpu_copy_texture_.Get(), src_tex.Get());

    out_frame.texture = gpu_copy_texture_;
    out_frame.width = src_desc.Width;
    out_frame.height = src_desc.Height;
    out_frame.format = src_desc.Format;
    out_frame.pts_us = qpc_now_us();
    out_frame.accumulated_frames = frame_info.AccumulatedFrames;
    out_frame.mouse_updated = (frame_info.LastMouseUpdateTime.QuadPart != 0);

    if (frame_info.TotalMetadataBufferSize > 0) {
        metadata_scratch_.resize(frame_info.TotalMetadataBufferSize);

        UINT move_bytes = 0;
        hr = duplication_->GetFrameMoveRects(
            static_cast<UINT>(metadata_scratch_.size()),
            reinterpret_cast<DXGI_OUTDUPL_MOVE_RECT*>(metadata_scratch_.data()),
            &move_bytes);
        if (SUCCEEDED(hr) && move_bytes > 0) {
            const size_t count = move_bytes / sizeof(DXGI_OUTDUPL_MOVE_RECT);
            const auto* moves = reinterpret_cast<const DXGI_OUTDUPL_MOVE_RECT*>(metadata_scratch_.data());
            out_frame.move_rects.reserve(count);
            for (size_t i = 0; i < count; ++i) {
                out_frame.move_rects.push_back(CaptureMoveRect{moves[i].SourcePoint, moves[i].DestinationRect});
            }
        }

        UINT dirty_bytes = 0;
        hr = duplication_->GetFrameDirtyRects(
            static_cast<UINT>(metadata_scratch_.size()),
            reinterpret_cast<RECT*>(metadata_scratch_.data()),
            &dirty_bytes);
        if (SUCCEEDED(hr) && dirty_bytes > 0) {
            const size_t count = dirty_bytes / sizeof(RECT);
            const auto* rects = reinterpret_cast<const RECT*>(metadata_scratch_.data());
            out_frame.dirty_rects.assign(rects, rects + count);
        }
    }

    release_frame_if_acquired();
    return true;
}

}  // namespace qingkong::win
