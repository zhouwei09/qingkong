#pragma once

#include "dxgi.h"

#define D3D11_SDK_VERSION 7

typedef enum D3D_DRIVER_TYPE {
    D3D_DRIVER_TYPE_HARDWARE = 1,
} D3D_DRIVER_TYPE;

typedef enum D3D_FEATURE_LEVEL {
    D3D_FEATURE_LEVEL_11_0 = 0xb000,
    D3D_FEATURE_LEVEL_11_1 = 0xb100,
} D3D_FEATURE_LEVEL;

typedef enum D3D11_CREATE_DEVICE_FLAG {
    D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT = 0x800,
} D3D11_CREATE_DEVICE_FLAG;

typedef enum D3D11_USAGE {
    D3D11_USAGE_DEFAULT = 0,
    D3D11_USAGE_DYNAMIC = 2,
} D3D11_USAGE;

typedef enum D3D11_BIND_FLAG {
    D3D11_BIND_SHADER_RESOURCE = 0x8L,
    D3D11_BIND_RENDER_TARGET = 0x20L,
} D3D11_BIND_FLAG;

typedef enum D3D11_CPU_ACCESS_FLAG {
    D3D11_CPU_ACCESS_WRITE = 0x10000L,
} D3D11_CPU_ACCESS_FLAG;

typedef enum D3D11_MAP {
    D3D11_MAP_WRITE_DISCARD = 4,
} D3D11_MAP;

typedef struct D3D11_TEXTURE2D_DESC {
    UINT Width;
    UINT Height;
    UINT MipLevels;
    UINT ArraySize;
    DXGI_FORMAT Format;
    DXGI_SAMPLE_DESC SampleDesc;
    D3D11_USAGE Usage;
    UINT BindFlags;
    UINT CPUAccessFlags;
    UINT MiscFlags;
} D3D11_TEXTURE2D_DESC;

typedef struct D3D11_BOX {
    UINT left;
    UINT top;
    UINT front;
    UINT right;
    UINT bottom;
    UINT back;
} D3D11_BOX;

typedef struct D3D11_MAPPED_SUBRESOURCE {
    void* pData;
    UINT RowPitch;
    UINT DepthPitch;
} D3D11_MAPPED_SUBRESOURCE;

struct ID3D11DeviceChild : public IUnknown {};
struct ID3D11Resource : public ID3D11DeviceChild {};
struct ID3D11RenderTargetView : public ID3D11DeviceChild {};

struct ID3D11Texture2D : public ID3D11Resource {
    virtual void STDMETHODCALLTYPE GetDesc(D3D11_TEXTURE2D_DESC* pDesc) = 0;
};

struct ID3D10Multithread : public IUnknown {
    virtual BOOL STDMETHODCALLTYPE SetMultithreadProtected(BOOL bMTProtect) = 0;
};

struct ID3D11DeviceContext : public ID3D11DeviceChild {
    virtual void STDMETHODCALLTYPE CopyResource(ID3D11Resource* pDstResource, ID3D11Resource* pSrcResource) = 0;
    virtual void STDMETHODCALLTYPE CopySubresourceRegion(ID3D11Resource* pDstResource, UINT DstSubresource, UINT DstX, UINT DstY, UINT DstZ, ID3D11Resource* pSrcResource, UINT SrcSubresource, const D3D11_BOX* pSrcBox) = 0;
    virtual HRESULT STDMETHODCALLTYPE Map(ID3D11Resource* pResource, UINT Subresource, D3D11_MAP MapType, UINT MapFlags, D3D11_MAPPED_SUBRESOURCE* pMappedResource) = 0;
    virtual void STDMETHODCALLTYPE Unmap(ID3D11Resource* pResource, UINT Subresource) = 0;
};

struct ID3D11Device : public IUnknown {
    virtual HRESULT STDMETHODCALLTYPE CreateTexture2D(const D3D11_TEXTURE2D_DESC* pDesc, const void* pInitialData, ID3D11Texture2D** ppTexture2D) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateRenderTargetView(ID3D11Resource* pResource, const void* pDesc, ID3D11RenderTargetView** ppRTView) = 0;
    virtual void STDMETHODCALLTYPE GetImmediateContext(ID3D11DeviceContext** ppImmediateContext) = 0;
};

// Video processor stubs
typedef enum D3D11_VIDEO_FRAME_FORMAT {
    D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE = 0,
} D3D11_VIDEO_FRAME_FORMAT;

typedef enum D3D11_VIDEO_USAGE {
    D3D11_VIDEO_USAGE_PLAYBACK_NORMAL = 0,
} D3D11_VIDEO_USAGE;

typedef struct D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
    D3D11_VIDEO_FRAME_FORMAT InputFrameFormat;
    UINT InputWidth;
    UINT InputHeight;
    UINT OutputWidth;
    UINT OutputHeight;
    D3D11_VIDEO_USAGE Usage;
} D3D11_VIDEO_PROCESSOR_CONTENT_DESC;

typedef enum D3D11_VPIV_DIMENSION {
    D3D11_VPIV_DIMENSION_TEXTURE2D = 1,
} D3D11_VPIV_DIMENSION;

typedef struct D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
    UINT FourCC;
    D3D11_VPIV_DIMENSION ViewDimension;
    struct {
        UINT MipSlice;
    } Texture2D;
} D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC;

typedef enum D3D11_VPOV_DIMENSION {
    D3D11_VPOV_DIMENSION_TEXTURE2D = 1,
} D3D11_VPOV_DIMENSION;

typedef struct D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
    D3D11_VPOV_DIMENSION ViewDimension;
    struct {
        UINT MipSlice;
    } Texture2D;
} D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC;

struct ID3D11VideoProcessorInputView : public ID3D11DeviceChild {};
struct ID3D11VideoProcessorOutputView : public ID3D11DeviceChild {};
struct ID3D11VideoProcessorEnumerator : public ID3D11DeviceChild {};
struct ID3D11VideoProcessor : public ID3D11DeviceChild {};

typedef struct D3D11_VIDEO_PROCESSOR_STREAM {
    BOOL Enable;
    ID3D11VideoProcessorInputView* pInputSurface;
} D3D11_VIDEO_PROCESSOR_STREAM;

struct ID3D11VideoDevice : public IUnknown {
    virtual HRESULT STDMETHODCALLTYPE CreateVideoProcessorEnumerator(const D3D11_VIDEO_PROCESSOR_CONTENT_DESC* pDesc, ID3D11VideoProcessorEnumerator** ppEnum) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateVideoProcessor(ID3D11VideoProcessorEnumerator* pEnum, UINT RateConversionIndex, ID3D11VideoProcessor** ppVideoProcessor) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateVideoProcessorInputView(ID3D11Resource* pResource, ID3D11VideoProcessorEnumerator* pEnum, const D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC* pDesc, ID3D11VideoProcessorInputView** ppVPIView) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateVideoProcessorOutputView(ID3D11Resource* pResource, ID3D11VideoProcessorEnumerator* pEnum, const D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC* pDesc, ID3D11VideoProcessorOutputView** ppVPOView) = 0;
};

struct ID3D11VideoContext : public ID3D11DeviceChild {
    virtual HRESULT STDMETHODCALLTYPE VideoProcessorBlt(ID3D11VideoProcessor* pVideoProcessor, ID3D11VideoProcessorOutputView* pView, UINT OutputFrame, UINT StreamCount, const D3D11_VIDEO_PROCESSOR_STREAM* pStreams) = 0;
};

inline HRESULT D3D11CreateDevice(
    IDXGIAdapter*,
    D3D_DRIVER_TYPE,
    HMODULE,
    UINT,
    const D3D_FEATURE_LEVEL*,
    UINT,
    UINT,
    ID3D11Device**,
    D3D_FEATURE_LEVEL*,
    ID3D11DeviceContext**) {
    return S_OK;
}
