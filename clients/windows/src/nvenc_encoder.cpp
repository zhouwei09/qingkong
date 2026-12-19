#include "nvenc_encoder.hpp"

#include <algorithm>
#include <cstring>

namespace qingkong::win {

namespace {

using PFN_NvEncodeAPICreateInstance = NVENCSTATUS(NVENCAPI*)(NV_ENCODE_API_FUNCTION_LIST*);

}  // namespace

NvencEncoder::~NvencEncoder() {
    shutdown();
}

bool NvencEncoder::load_nvenc_library() {
    if (nvenc_module_ != nullptr) {
        return true;
    }

#if defined(_WIN64) || defined(__x86_64__) || defined(_M_X64) || defined(__aarch64__)
    const wchar_t* dll_name = L"nvEncodeAPI64.dll";
#else
    const wchar_t* dll_name = L"nvEncodeAPI.dll";
#endif

    nvenc_module_ = LoadLibraryW(dll_name);
    if (nvenc_module_ == nullptr) {
        return false;
    }

    auto create_instance = reinterpret_cast<PFN_NvEncodeAPICreateInstance>(
        GetProcAddress(nvenc_module_, "NvEncodeAPICreateInstance"));
    if (create_instance == nullptr) {
        FreeLibrary(nvenc_module_);
        nvenc_module_ = nullptr;
        return false;
    }

    std::memset(&fn_, 0, sizeof(fn_));
    fn_.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    if (create_instance(&fn_) != NV_ENC_SUCCESS) {
        FreeLibrary(nvenc_module_);
        nvenc_module_ = nullptr;
        return false;
    }

    return fn_.nvEncOpenEncodeSessionEx != nullptr &&
           fn_.nvEncInitializeEncoder != nullptr &&
           fn_.nvEncEncodePicture != nullptr;
}

NV_ENC_BUFFER_FORMAT NvencEncoder::dxgi_to_nvenc_format(DXGI_FORMAT dxgi_fmt) {
    switch (dxgi_fmt) {
        case DXGI_FORMAT_B8G8R8A8_UNORM:
        case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB:
            return NV_ENC_BUFFER_FORMAT_ARGB;
        case DXGI_FORMAT_R8G8B8A8_UNORM:
        case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB:
            return NV_ENC_BUFFER_FORMAT_ABGR;
        case DXGI_FORMAT_NV12:
            return NV_ENC_BUFFER_FORMAT_NV12;
        case DXGI_FORMAT_P010:
            return NV_ENC_BUFFER_FORMAT_YUV420_10BIT;
        default:
            return NV_ENC_BUFFER_FORMAT_UNDEFINED;
    }
}

bool NvencEncoder::initialize(ID3D11Device* device, const NvencConfig& config) {
    std::lock_guard<std::mutex> lock(mutex_);
    shutdown();

    if (device == nullptr || config.width == 0 || config.height == 0) {
        return false;
    }
    if (!load_nvenc_library()) {
        return false;
    }

    device_ = device;
    config_ = config;

    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS session_params{};
    session_params.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
    session_params.device = device_;
    session_params.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
    session_params.apiVersion = NVENCAPI_VERSION;

    if (fn_.nvEncOpenEncodeSessionEx(&session_params, &encoder_) != NV_ENC_SUCCESS || encoder_ == nullptr) {
        shutdown();
        return false;
    }

    const GUID codec_guid = (config_.codec == VideoCodec::HEVC) ? NV_ENC_CODEC_HEVC_GUID : NV_ENC_CODEC_H264_GUID;
    const GUID preset_guid = NV_ENC_PRESET_P1_GUID;

    NV_ENC_PRESET_CONFIG preset_config{};
    preset_config.version = NV_ENC_PRESET_CONFIG_VER;
    preset_config.presetCfg.version = NV_ENC_CONFIG_VER;
    if (fn_.nvEncGetEncodePresetConfigEx(
            encoder_,
            codec_guid,
            preset_guid,
            NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
            &preset_config) != NV_ENC_SUCCESS) {
        shutdown();
        return false;
    }

    encode_config_ = preset_config.presetCfg;
    encode_config_.version = NV_ENC_CONFIG_VER;
    encode_config_.gopLength = NVENC_INFINITE_GOPLENGTH;
    encode_config_.frameIntervalP = 1;  // Zero B-frames for minimum latency

    encode_config_.rcParams.version = NV_ENC_RC_PARAMS_VER;
    encode_config_.rcParams.rateControlMode = NV_ENC_PARAMS_RC_CBR;
    encode_config_.rcParams.averageBitRate = config_.bitrate_bps;
    encode_config_.rcParams.maxBitRate = std::max(config_.bitrate_bps, config_.max_bitrate_bps);
    encode_config_.rcParams.vbvBufferSize = std::max<uint32_t>(1, config_.bitrate_bps / std::max<uint32_t>(1, config_.fps));
    encode_config_.rcParams.vbvInitialDelay = encode_config_.rcParams.vbvBufferSize;
    encode_config_.rcParams.lowDelayKeyFrameScale = 1;

    if (config_.codec == VideoCodec::HEVC) {
        encode_config_.profileGUID = NV_ENC_HEVC_PROFILE_MAIN_GUID;
        encode_config_.encodeCodecConfig.hevcConfig.idrPeriod = NVENC_INFINITE_GOPLENGTH;
        encode_config_.encodeCodecConfig.hevcConfig.repeatSPSPPS = 1;
        encode_config_.encodeCodecConfig.hevcConfig.enableIntraRefresh = config_.enable_intra_refresh ? 1 : 0;
    } else {
        encode_config_.profileGUID = NV_ENC_H264_PROFILE_HIGH_GUID;
        encode_config_.encodeCodecConfig.h264Config.idrPeriod = NVENC_INFINITE_GOPLENGTH;
        encode_config_.encodeCodecConfig.h264Config.repeatSPSPPS = 1;
        encode_config_.encodeCodecConfig.h264Config.enableIntraRefresh = config_.enable_intra_refresh ? 1 : 0;
    }

    std::memset(&init_params_, 0, sizeof(init_params_));
    init_params_.version = NV_ENC_INITIALIZE_PARAMS_VER;
    init_params_.encodeGUID = codec_guid;
    init_params_.presetGUID = preset_guid;
    init_params_.encodeWidth = config_.width;
    init_params_.encodeHeight = config_.height;
    init_params_.darWidth = config_.width;
    init_params_.darHeight = config_.height;
    init_params_.frameRateNum = config_.fps;
    init_params_.frameRateDen = 1;
    init_params_.enablePTD = 1;
    init_params_.tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
    init_params_.encodeConfig = &encode_config_;
    init_params_.maxEncodeWidth = config_.width;
    init_params_.maxEncodeHeight = config_.height;

    if (fn_.nvEncInitializeEncoder(encoder_, &init_params_) != NV_ENC_SUCCESS) {
        shutdown();
        return false;
    }

    NV_ENC_CREATE_BITSTREAM_BUFFER bs_params{};
    bs_params.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
    if (fn_.nvEncCreateBitstreamBuffer(encoder_, &bs_params) != NV_ENC_SUCCESS) {
        shutdown();
        return false;
    }
    bitstream_buffer_ = bs_params.bitstreamBuffer;

    force_idr_.store(true, std::memory_order_release);
    return true;
}

void NvencEncoder::shutdown() {
    if (encoder_ != nullptr) {
        for (auto& [tex, reg] : registered_surfaces_) {
            (void)tex;
            if (reg.handle != nullptr && fn_.nvEncUnregisterResource != nullptr) {
                fn_.nvEncUnregisterResource(encoder_, reg.handle);
            }
        }
        registered_surfaces_.clear();

        if (bitstream_buffer_ != nullptr && fn_.nvEncDestroyBitstreamBuffer != nullptr) {
            fn_.nvEncDestroyBitstreamBuffer(encoder_, bitstream_buffer_);
            bitstream_buffer_ = nullptr;
        }
        if (fn_.nvEncDestroyEncoder != nullptr) {
            fn_.nvEncDestroyEncoder(encoder_);
        }
        encoder_ = nullptr;
    }
    device_ = nullptr;
    if (nvenc_module_ != nullptr) {
        FreeLibrary(nvenc_module_);
        nvenc_module_ = nullptr;
    }
}

NV_ENC_REGISTERED_PTR NvencEncoder::register_or_lookup_resource(ID3D11Texture2D* texture,
                                                                 uint32_t width,
                                                                 uint32_t height,
                                                                 NV_ENC_BUFFER_FORMAT fmt) {
    auto it = registered_surfaces_.find(texture);
    if (it != registered_surfaces_.end()) {
        if (it->second.width == width && it->second.height == height && it->second.format == fmt) {
            return it->second.handle;
        }
        fn_.nvEncUnregisterResource(encoder_, it->second.handle);
        registered_surfaces_.erase(it);
    }

    NV_ENC_REGISTER_RESOURCE reg{};
    reg.version = NV_ENC_REGISTER_RESOURCE_VER;
    reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
    reg.resourceToRegister = texture;
    reg.width = width;
    reg.height = height;
    reg.pitch = 0;
    reg.bufferFormat = fmt;
    reg.bufferUsage = NV_ENC_INPUT_IMAGE;

    if (fn_.nvEncRegisterResource(encoder_, &reg) != NV_ENC_SUCCESS || reg.registeredResource == nullptr) {
        return nullptr;
    }

    registered_surfaces_.emplace(texture, RegisteredSurface{reg.registeredResource, width, height, fmt});
    return reg.registeredResource;
}

bool NvencEncoder::encode_texture(ID3D11Texture2D* texture, uint64_t pts_us, EncodedPacket& out_packet) {
    out_packet = EncodedPacket{};
    if (texture == nullptr) {
        return false;
    }

    std::lock_guard<std::mutex> lock(mutex_);
    if (encoder_ == nullptr || bitstream_buffer_ == nullptr) {
        return false;
    }

    D3D11_TEXTURE2D_DESC desc{};
    texture->GetDesc(&desc);
    const NV_ENC_BUFFER_FORMAT nv_fmt = dxgi_to_nvenc_format(desc.Format);
    if (nv_fmt == NV_ENC_BUFFER_FORMAT_UNDEFINED) {
        return false;
    }

    NV_ENC_REGISTERED_PTR reg_handle = register_or_lookup_resource(texture, desc.Width, desc.Height, nv_fmt);
    if (reg_handle == nullptr) {
        return false;
    }

    NV_ENC_MAP_INPUT_RESOURCE map_params{};
    map_params.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
    map_params.registeredResource = reg_handle;
    if (fn_.nvEncMapInputResource(encoder_, &map_params) != NV_ENC_SUCCESS) {
        return false;
    }

    NV_ENC_PIC_PARAMS pic_params{};
    pic_params.version = NV_ENC_PIC_PARAMS_VER;
    pic_params.inputWidth = desc.Width;
    pic_params.inputHeight = desc.Height;
    pic_params.inputBuffer = map_params.mappedResource;
    pic_params.outputBitstream = bitstream_buffer_;
    pic_params.bufferFmt = map_params.mappedBufferFmt;
    pic_params.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
    pic_params.inputTimeStamp = pts_us;

    if (force_idr_.exchange(false, std::memory_order_acq_rel)) {
        pic_params.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
    }

    const NVENCSTATUS enc_status = fn_.nvEncEncodePicture(encoder_, &pic_params);
    fn_.nvEncUnmapInputResource(encoder_, map_params.mappedResource);
    if (enc_status != NV_ENC_SUCCESS) {
        return false;
    }

    NV_ENC_LOCK_BITSTREAM lock_bs{};
    lock_bs.version = NV_ENC_LOCK_BITSTREAM_VER;
    lock_bs.outputBitstream = bitstream_buffer_;
    if (fn_.nvEncLockBitstream(encoder_, &lock_bs) != NV_ENC_SUCCESS) {
        return false;
    }

    if (lock_bs.bitstreamBufferPtr != nullptr && lock_bs.bitstreamSizeInBytes > 0) {
        const auto* bytes = static_cast<const uint8_t*>(lock_bs.bitstreamBufferPtr);
        out_packet.data.assign(bytes, bytes + lock_bs.bitstreamSizeInBytes);
    }
    out_packet.pts_us = pts_us;
    out_packet.is_keyframe = (lock_bs.pictureType == NV_ENC_PIC_TYPE_IDR || lock_bs.pictureType == NV_ENC_PIC_TYPE_I);
    out_packet.codec = config_.codec;

    fn_.nvEncUnlockBitstream(encoder_, bitstream_buffer_);
    return !out_packet.data.empty();
}

void NvencEncoder::request_idr() noexcept {
    force_idr_.store(true, std::memory_order_release);
}

bool NvencEncoder::update_bitrate(uint32_t new_bitrate_bps) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (encoder_ == nullptr || new_bitrate_bps == 0) {
        return false;
    }

    config_.bitrate_bps = std::min(new_bitrate_bps, config_.max_bitrate_bps);
    encode_config_.rcParams.averageBitRate = config_.bitrate_bps;
    encode_config_.rcParams.vbvBufferSize =
        std::max<uint32_t>(1, config_.bitrate_bps / std::max<uint32_t>(1, config_.fps));
    encode_config_.rcParams.vbvInitialDelay = encode_config_.rcParams.vbvBufferSize;

    NV_ENC_RECONFIGURE_PARAMS reconfig{};
    reconfig.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    reconfig.reInitEncodeParams = init_params_;
    reconfig.reInitEncodeParams.encodeConfig = &encode_config_;
    reconfig.forceIDR = 0;

    return fn_.nvEncReconfigureEncoder(encoder_, &reconfig) == NV_ENC_SUCCESS;
}

}  // namespace qingkong::win
