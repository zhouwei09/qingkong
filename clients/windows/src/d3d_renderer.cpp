#include "d3d_renderer.hpp"

#include <algorithm>
#include <cstring>

namespace qingkong::win {

using Microsoft::WRL::ComPtr;

D3DRenderer::~D3DRenderer() {
    shutdown();
}

bool D3DRenderer::initialize(HWND hwnd, uint32_t width, uint32_t height, bool prefer_d3d12_probe) {
    shutdown();
    if (hwnd == nullptr || width == 0 || height == 0) {
        return false;
    }

    hwnd_ = hwnd;
    width_ = width;
    height_ = height;

    const UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
    static constexpr D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
    };
    D3D_FEATURE_LEVEL obtained = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(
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
    if (FAILED(hr) || !device_ || !context_) {
        return false;
    }

    ComPtr<ID3D10Multithread> mt;
    if (SUCCEEDED(device_.As(&mt)) && mt) {
        mt->SetMultithreadProtected(TRUE);
    }

    device_.As(&video_device_);
    context_.As(&video_context_);

    if (prefer_d3d12_probe) {
        if (SUCCEEDED(D3D12CreateDevice(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(d3d12_device_.ReleaseAndGetAddressOf()))) &&
            d3d12_device_) {
            D3D12_COMMAND_QUEUE_DESC qdesc{};
            qdesc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
            if (SUCCEEDED(d3d12_device_->CreateCommandQueue(&qdesc, IID_PPV_ARGS(d3d12_queue_.ReleaseAndGetAddressOf())))) {
                stats_.d3d12_interop_ready = true;
            }
        }
    }

    return create_swapchain_resources(width_, height_);
}

bool D3DRenderer::create_swapchain_resources(uint32_t width, uint32_t height) {
    ComPtr<IDXGIDevice> dxgi_device;
    if (FAILED(device_.As(&dxgi_device)) || !dxgi_device) {
        return false;
    }

    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgi_device->GetAdapter(adapter.ReleaseAndGetAddressOf())) || !adapter) {
        return false;
    }

    ComPtr<IDXGIFactory2> factory2;
    if (FAILED(adapter->GetParent(IID_PPV_ARGS(factory2.ReleaseAndGetAddressOf()))) || !factory2) {
        return false;
    }

    ComPtr<IDXGIFactory5> factory5;
    if (SUCCEEDED(factory2.As(&factory5)) && factory5) {
        BOOL allow_tearing = FALSE;
        if (SUCCEEDED(factory5->CheckFeatureSupport(
                DXGI_FEATURE_PRESENT_ALLOW_TEARING,
                &allow_tearing,
                sizeof(allow_tearing)))) {
            tearing_supported_ = (allow_tearing == TRUE);
        }
    }

    DXGI_SWAP_CHAIN_DESC1 sc_desc{};
    sc_desc.Width = width;
    sc_desc.Height = height;
    sc_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sc_desc.SampleDesc.Count = 1;
    sc_desc.SampleDesc.Quality = 0;
    sc_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sc_desc.BufferCount = 2;
    sc_desc.Scaling = DXGI_SCALING_STRETCH;
    sc_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    sc_desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    sc_desc.Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
    if (tearing_supported_) {
        sc_desc.Flags |= DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;
    }

    ComPtr<IDXGISwapChain1> sc1;
    if (FAILED(factory2->CreateSwapChainForHwnd(
            device_.Get(),
            hwnd_,
            &sc_desc,
            nullptr,
            nullptr,
            sc1.ReleaseAndGetAddressOf())) ||
        !sc1) {
        return false;
    }

    factory2->MakeWindowAssociation(hwnd_, DXGI_MWA_NO_ALT_ENTER);

    if (FAILED(sc1.As(&swapchain_)) || !swapchain_) {
        return false;
    }

    swapchain_->SetMaximumFrameLatency(1);
    frame_latency_waitable_ = swapchain_->GetFrameLatencyWaitableObject();
    stats_.waitable_swapchain = (frame_latency_waitable_ != nullptr);

    if (FAILED(swapchain_->GetBuffer(0, IID_PPV_ARGS(backbuffer_.ReleaseAndGetAddressOf()))) || !backbuffer_) {
        return false;
    }

    if (FAILED(device_->CreateRenderTargetView(backbuffer_.Get(), nullptr, rtv_.ReleaseAndGetAddressOf()))) {
        return false;
    }

    return true;
}

void D3DRenderer::shutdown() {
    vp_output_view_.Reset();
    vp_input_texture_.Reset();
    vp_.Reset();
    vp_enum_.Reset();
    video_context_.Reset();
    video_device_.Reset();

    rtv_.Reset();
    backbuffer_.Reset();
    if (frame_latency_waitable_ != nullptr) {
        CloseHandle(frame_latency_waitable_);
        frame_latency_waitable_ = nullptr;
    }
    swapchain_.Reset();
    d3d12_queue_.Reset();
    d3d12_device_.Reset();
    context_.Reset();
    device_.Reset();
    hwnd_ = nullptr;
    stats_ = RendererStats{};
}

bool D3DRenderer::resize(uint32_t width, uint32_t height) {
    if (!swapchain_ || width == 0 || height == 0) {
        return false;
    }
    vp_output_view_.Reset();
    rtv_.Reset();
    backbuffer_.Reset();

    UINT flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
    if (tearing_supported_) {
        flags |= DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;
    }
    if (FAILED(swapchain_->ResizeBuffers(2, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, flags))) {
        return false;
    }
    width_ = width;
    height_ = height;

    if (FAILED(swapchain_->GetBuffer(0, IID_PPV_ARGS(backbuffer_.ReleaseAndGetAddressOf()))) || !backbuffer_) {
        return false;
    }
    return SUCCEEDED(device_->CreateRenderTargetView(backbuffer_.Get(), nullptr, rtv_.ReleaseAndGetAddressOf()));
}

void D3DRenderer::wait_for_frame_latency() {
    if (frame_latency_waitable_ != nullptr) {
        WaitForSingleObjectEx(frame_latency_waitable_, 100, TRUE);
    }
}

bool D3DRenderer::present_texture(ID3D11Texture2D* src_texture) {
    if (!swapchain_ || !backbuffer_ || src_texture == nullptr) {
        return false;
    }
    wait_for_frame_latency();

    D3D11_TEXTURE2D_DESC src_desc{};
    src_texture->GetDesc(&src_desc);
    if (src_desc.Width == width_ && src_desc.Height == height_ && src_desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM) {
        context_->CopyResource(backbuffer_.Get(), src_texture);
    } else if (video_device_ && video_context_ && ensure_video_processor(src_desc.Width, src_desc.Height, src_desc.Format)) {
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in_view_desc{};
        in_view_desc.FourCC = 0;
        in_view_desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        in_view_desc.Texture2D.MipSlice = 0;
        ComPtr<ID3D11VideoProcessorInputView> in_view;
        if (SUCCEEDED(video_device_->CreateVideoProcessorInputView(
                src_texture,
                vp_enum_.Get(),
                &in_view_desc,
                in_view.ReleaseAndGetAddressOf()))) {
            D3D11_VIDEO_PROCESSOR_STREAM stream{};
            stream.Enable = TRUE;
            stream.pInputSurface = in_view.Get();
            video_context_->VideoProcessorBlt(vp_.Get(), vp_output_view_.Get(), 0, 1, &stream);
        }
    } else {
        D3D11_BOX box{0, 0, 0, std::min(src_desc.Width, width_), std::min(src_desc.Height, height_), 1};
        context_->CopySubresourceRegion(backbuffer_.Get(), 0, 0, 0, 0, src_texture, 0, &box);
    }

    const UINT present_flags = tearing_supported_ ? DXGI_PRESENT_ALLOW_TEARING : 0;
    const HRESULT hr = swapchain_->Present(0, present_flags);
    if (SUCCEEDED(hr)) {
        ++stats_.presented_frames;
        return true;
    }
    return false;
}

bool D3DRenderer::ensure_video_processor(uint32_t width, uint32_t height, DXGI_FORMAT src_fmt) {
    if (!video_device_ || !video_context_ || !backbuffer_) {
        return false;
    }
    if (vp_ && vp_output_view_ && vp_width_ == width && vp_height_ == height && vp_format_ == src_fmt) {
        return true;
    }

    vp_output_view_.Reset();
    vp_input_texture_.Reset();
    vp_.Reset();
    vp_enum_.Reset();

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content_desc{};
    content_desc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content_desc.InputWidth = width;
    content_desc.InputHeight = height;
    content_desc.OutputWidth = width_;
    content_desc.OutputHeight = height_;
    content_desc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    if (FAILED(video_device_->CreateVideoProcessorEnumerator(&content_desc, vp_enum_.ReleaseAndGetAddressOf())) || !vp_enum_) {
        return false;
    }
    if (FAILED(video_device_->CreateVideoProcessor(vp_enum_.Get(), 0, vp_.ReleaseAndGetAddressOf())) || !vp_) {
        return false;
    }

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out_desc{};
    out_desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    out_desc.Texture2D.MipSlice = 0;
    if (FAILED(video_device_->CreateVideoProcessorOutputView(
            backbuffer_.Get(),
            vp_enum_.Get(),
            &out_desc,
            vp_output_view_.ReleaseAndGetAddressOf()))) {
        return false;
    }

    D3D11_TEXTURE2D_DESC tex_desc{};
    tex_desc.Width = width;
    tex_desc.Height = height;
    tex_desc.MipLevels = 1;
    tex_desc.ArraySize = 1;
    tex_desc.Format = src_fmt;
    tex_desc.SampleDesc.Count = 1;
    tex_desc.Usage = D3D11_USAGE_DYNAMIC;
    tex_desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    tex_desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(device_->CreateTexture2D(&tex_desc, nullptr, vp_input_texture_.ReleaseAndGetAddressOf()))) {
        return false;
    }

    vp_width_ = width;
    vp_height_ = height;
    vp_format_ = src_fmt;
    return true;
}

bool D3DRenderer::present_yuv_planes(const uint8_t* y_plane,
                                     uint32_t y_stride,
                                     const uint8_t* uv_plane,
                                     uint32_t uv_stride,
                                     uint32_t width,
                                     uint32_t height,
                                     PixelFormat format) {
    if (y_plane == nullptr || uv_plane == nullptr || width == 0 || height == 0) {
        return false;
    }
    const DXGI_FORMAT dxgi_fmt = (format == PixelFormat::P010) ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;
    const uint32_t row_bytes = (format == PixelFormat::P010) ? (width * 2) : width;

    if (!ensure_video_processor(width, height, dxgi_fmt) || !vp_input_texture_) {
        return false;
    }

    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context_->Map(vp_input_texture_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        return false;
    }

    auto* dst = static_cast<uint8_t*>(mapped.pData);
    for (uint32_t row = 0; row < height; ++row) {
        std::memcpy(dst + row * mapped.RowPitch, y_plane + row * y_stride, row_bytes);
    }
    uint8_t* dst_uv = dst + height * mapped.RowPitch;
    const uint32_t uv_rows = height / 2;
    for (uint32_t row = 0; row < uv_rows; ++row) {
        std::memcpy(dst_uv + row * mapped.RowPitch, uv_plane + row * uv_stride, row_bytes);
    }
    context_->Unmap(vp_input_texture_.Get(), 0);

    return present_texture(vp_input_texture_.Get());
}

}  // namespace qingkong::win
