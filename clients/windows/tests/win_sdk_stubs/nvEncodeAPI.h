#pragma once

#include "windows.h"

#define NVENCAPI
#define NVENCAPI_MAJOR_VERSION 12
#define NVENCAPI_MINOR_VERSION 2
#define NVENCAPI_VERSION (NVENCAPI_MAJOR_VERSION | (NVENCAPI_MINOR_VERSION << 24))
#define NVENCAPI_STRUCT_VERSION(ver) ((uint32_t)NVENCAPI_VERSION | ((ver) << 16) | (0x7 << 28))

#define NV_ENCODE_API_FUNCTION_LIST_VER NVENCAPI_STRUCT_VERSION(2)
#define NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER NVENCAPI_STRUCT_VERSION(1)
#define NV_ENC_PRESET_CONFIG_VER NVENCAPI_STRUCT_VERSION(4)
#define NV_ENC_CONFIG_VER NVENCAPI_STRUCT_VERSION(8)
#define NV_ENC_RC_PARAMS_VER NVENCAPI_STRUCT_VERSION(1)
#define NV_ENC_INITIALIZE_PARAMS_VER NVENCAPI_STRUCT_VERSION(6)
#define NV_ENC_CREATE_BITSTREAM_BUFFER_VER NVENCAPI_STRUCT_VERSION(1)
#define NV_ENC_REGISTER_RESOURCE_VER NVENCAPI_STRUCT_VERSION(4)
#define NV_ENC_MAP_INPUT_RESOURCE_VER NVENCAPI_STRUCT_VERSION(4)
#define NV_ENC_PIC_PARAMS_VER NVENCAPI_STRUCT_VERSION(6)
#define NV_ENC_LOCK_BITSTREAM_VER NVENCAPI_STRUCT_VERSION(2)
#define NV_ENC_RECONFIGURE_PARAMS_VER NVENCAPI_STRUCT_VERSION(1)

#define NVENC_INFINITE_GOPLENGTH 0xFFFFFFFFU
#define NV_ENC_PIC_FLAG_FORCEIDR 0x0002
#define NV_ENC_PIC_FLAG_OUTPUT_SPSPPS 0x0004

typedef enum _NVENCSTATUS {
    NV_ENC_SUCCESS = 0,
} NVENCSTATUS;

typedef enum _NV_ENC_DEVICE_TYPE {
    NV_ENC_DEVICE_TYPE_DIRECTX = 0x0,
} NV_ENC_DEVICE_TYPE;

typedef enum _NV_ENC_INPUT_RESOURCE_TYPE {
    NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX = 0x0,
} NV_ENC_INPUT_RESOURCE_TYPE;

typedef enum _NV_ENC_BUFFER_USAGE {
    NV_ENC_INPUT_IMAGE = 0x0,
} NV_ENC_BUFFER_USAGE;

typedef enum _NV_ENC_BUFFER_FORMAT {
    NV_ENC_BUFFER_FORMAT_UNDEFINED = 0x0,
    NV_ENC_BUFFER_FORMAT_NV12 = 0x1,
    NV_ENC_BUFFER_FORMAT_YUV420_10BIT = 0x20,
    NV_ENC_BUFFER_FORMAT_ARGB = 0x100,
    NV_ENC_BUFFER_FORMAT_ABGR = 0x200,
} NV_ENC_BUFFER_FORMAT;

typedef enum _NV_ENC_TUNING_INFO {
    NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY = 3,
} NV_ENC_TUNING_INFO;

typedef enum _NV_ENC_PARAMS_RC_MODE {
    NV_ENC_PARAMS_RC_CBR = 0x2,
} NV_ENC_PARAMS_RC_MODE;

typedef enum _NV_ENC_PIC_STRUCT {
    NV_ENC_PIC_STRUCT_FRAME = 0x01,
} NV_ENC_PIC_STRUCT;

typedef enum _NV_ENC_PIC_TYPE {
    NV_ENC_PIC_TYPE_P = 0,
    NV_ENC_PIC_TYPE_B = 1,
    NV_ENC_PIC_TYPE_I = 2,
    NV_ENC_PIC_TYPE_IDR = 3,
} NV_ENC_PIC_TYPE;

typedef void* NV_ENC_REGISTERED_PTR;
typedef void* NV_ENC_INPUT_PTR;
typedef void* NV_ENC_OUTPUT_PTR;

static constexpr GUID NV_ENC_CODEC_H264_GUID = {};
static constexpr GUID NV_ENC_CODEC_HEVC_GUID = {};
static constexpr GUID NV_ENC_PRESET_P1_GUID = {};
static constexpr GUID NV_ENC_H264_PROFILE_HIGH_GUID = {};
static constexpr GUID NV_ENC_HEVC_PROFILE_MAIN_GUID = {};

typedef struct _NV_ENC_RC_PARAMS {
    uint32_t version;
    NV_ENC_PARAMS_RC_MODE rateControlMode;
    uint32_t averageBitRate;
    uint32_t maxBitRate;
    uint32_t vbvBufferSize;
    uint32_t vbvInitialDelay;
    uint32_t lowDelayKeyFrameScale;
} NV_ENC_RC_PARAMS;

typedef struct _NV_ENC_CONFIG_H264 {
    uint32_t idrPeriod;
    uint32_t repeatSPSPPS;
    uint32_t enableIntraRefresh;
} NV_ENC_CONFIG_H264;

typedef struct _NV_ENC_CONFIG_HEVC {
    uint32_t idrPeriod;
    uint32_t repeatSPSPPS;
    uint32_t enableIntraRefresh;
} NV_ENC_CONFIG_HEVC;

typedef union _NV_ENC_CODEC_CONFIG {
    NV_ENC_CONFIG_H264 h264Config;
    NV_ENC_CONFIG_HEVC hevcConfig;
} NV_ENC_CODEC_CONFIG;

typedef struct _NV_ENC_CONFIG {
    uint32_t version;
    GUID profileGUID;
    uint32_t gopLength;
    int32_t frameIntervalP;
    NV_ENC_RC_PARAMS rcParams;
    NV_ENC_CODEC_CONFIG encodeCodecConfig;
} NV_ENC_CONFIG;

typedef struct _NV_ENC_PRESET_CONFIG {
    uint32_t version;
    NV_ENC_CONFIG presetCfg;
} NV_ENC_PRESET_CONFIG;

typedef struct _NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS {
    uint32_t version;
    NV_ENC_DEVICE_TYPE deviceType;
    void* device;
    uint32_t apiVersion;
} NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS;

typedef struct _NV_ENC_INITIALIZE_PARAMS {
    uint32_t version;
    GUID encodeGUID;
    GUID presetGUID;
    uint32_t encodeWidth;
    uint32_t encodeHeight;
    uint32_t darWidth;
    uint32_t darHeight;
    uint32_t frameRateNum;
    uint32_t frameRateDen;
    uint32_t enablePTD;
    uint32_t maxEncodeWidth;
    uint32_t maxEncodeHeight;
    NV_ENC_CONFIG* encodeConfig;
    NV_ENC_TUNING_INFO tuningInfo;
} NV_ENC_INITIALIZE_PARAMS;

typedef struct _NV_ENC_CREATE_BITSTREAM_BUFFER {
    uint32_t version;
    NV_ENC_OUTPUT_PTR bitstreamBuffer;
} NV_ENC_CREATE_BITSTREAM_BUFFER;

typedef struct _NV_ENC_REGISTER_RESOURCE {
    uint32_t version;
    NV_ENC_INPUT_RESOURCE_TYPE resourceType;
    uint32_t width;
    uint32_t height;
    uint32_t pitch;
    void* resourceToRegister;
    NV_ENC_REGISTERED_PTR registeredResource;
    NV_ENC_BUFFER_FORMAT bufferFormat;
    NV_ENC_BUFFER_USAGE bufferUsage;
} NV_ENC_REGISTER_RESOURCE;

typedef struct _NV_ENC_MAP_INPUT_RESOURCE {
    uint32_t version;
    NV_ENC_REGISTERED_PTR registeredResource;
    NV_ENC_INPUT_PTR mappedResource;
    NV_ENC_BUFFER_FORMAT mappedBufferFmt;
} NV_ENC_MAP_INPUT_RESOURCE;

typedef struct _NV_ENC_PIC_PARAMS {
    uint32_t version;
    uint32_t inputWidth;
    uint32_t inputHeight;
    NV_ENC_INPUT_PTR inputBuffer;
    NV_ENC_OUTPUT_PTR outputBitstream;
    NV_ENC_BUFFER_FORMAT bufferFmt;
    NV_ENC_PIC_STRUCT pictureStruct;
    uint64_t inputTimeStamp;
    uint32_t encodePicFlags;
} NV_ENC_PIC_PARAMS;

typedef struct _NV_ENC_LOCK_BITSTREAM {
    uint32_t version;
    NV_ENC_OUTPUT_PTR outputBitstream;
    void* bitstreamBufferPtr;
    uint32_t bitstreamSizeInBytes;
    NV_ENC_PIC_TYPE pictureType;
} NV_ENC_LOCK_BITSTREAM;

typedef struct _NV_ENC_RECONFIGURE_PARAMS {
    uint32_t version;
    NV_ENC_INITIALIZE_PARAMS reInitEncodeParams;
    uint32_t forceIDR;
} NV_ENC_RECONFIGURE_PARAMS;

typedef struct _NV_ENCODE_API_FUNCTION_LIST {
    uint32_t version;
    NVENCSTATUS(NVENCAPI* nvEncOpenEncodeSessionEx)(NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS*, void**);
    NVENCSTATUS(NVENCAPI* nvEncGetEncodePresetConfigEx)(void*, GUID, GUID, NV_ENC_TUNING_INFO, NV_ENC_PRESET_CONFIG*);
    NVENCSTATUS(NVENCAPI* nvEncInitializeEncoder)(void*, NV_ENC_INITIALIZE_PARAMS*);
    NVENCSTATUS(NVENCAPI* nvEncCreateBitstreamBuffer)(void*, NV_ENC_CREATE_BITSTREAM_BUFFER*);
    NVENCSTATUS(NVENCAPI* nvEncDestroyBitstreamBuffer)(void*, NV_ENC_OUTPUT_PTR);
    NVENCSTATUS(NVENCAPI* nvEncEncodePicture)(void*, NV_ENC_PIC_PARAMS*);
    NVENCSTATUS(NVENCAPI* nvEncLockBitstream)(void*, NV_ENC_LOCK_BITSTREAM*);
    NVENCSTATUS(NVENCAPI* nvEncUnlockBitstream)(void*, NV_ENC_OUTPUT_PTR);
    NVENCSTATUS(NVENCAPI* nvEncRegisterResource)(void*, NV_ENC_REGISTER_RESOURCE*);
    NVENCSTATUS(NVENCAPI* nvEncUnregisterResource)(void*, NV_ENC_REGISTERED_PTR);
    NVENCSTATUS(NVENCAPI* nvEncMapInputResource)(void*, NV_ENC_MAP_INPUT_RESOURCE*);
    NVENCSTATUS(NVENCAPI* nvEncUnmapInputResource)(void*, NV_ENC_INPUT_PTR);
    NVENCSTATUS(NVENCAPI* nvEncReconfigureEncoder)(void*, NV_ENC_RECONFIGURE_PARAMS*);
    NVENCSTATUS(NVENCAPI* nvEncDestroyEncoder)(void*);
} NV_ENCODE_API_FUNCTION_LIST;
