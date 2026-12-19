#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "asrc.h"

/*==================================================================================================
 * Constants, Object IDs, Custom Property Selectors
 *==================================================================================================*/

#define QK_PLUGIN_BUNDLE_ID     "local.zhou.qingkong.audio"
#define QK_MODEL_UID            "local.zhou.qingkong.audio.model"

#define QK_UID_SPEAKER          "local.zhou.qingkong.audio.speaker"
#define QK_UID_SPEAKER_TAP      "local.zhou.qingkong.audio.speaker.tap"
#define QK_UID_MIC              "local.zhou.qingkong.audio.mic"
#define QK_UID_MIC_FEED         "local.zhou.qingkong.audio.mic.feed"

#define QK_PROP_STATUS          ((AudioObjectPropertySelector)'qkSt')
#define QK_PROP_AEC_CONFIG      ((AudioObjectPropertySelector)'qkAc')

#define QK_ZERO_TIMESTAMP_PERIOD 16384u
#define QK_CLOCK_DOMAIN         ((UInt32)'QKCK')

#define QK_CONFIG_ACTION_MIC_CH 1ULL

enum {
    kObjPlugIn        = kAudioObjectPlugInObject, /* 1 */
    kObjSpeakerDev    = 10,
    kObjSpeakerStream = 11,
    kObjTapDev        = 20,
    kObjTapStream     = 21,
    kObjMicDev        = 30,
    kObjMicStream     = 31,
    kObjFeedDev       = 40,
    kObjFeedStream    = 41
};

typedef struct QkDeviceDesc {
    AudioObjectID   deviceID;
    AudioObjectID   streamID;
    Boolean         isInput;
    Boolean         isHidden;
    Boolean         canBeDefault;
    Boolean         canBeDefaultSystem;
    const char*     name;
    const char*     uid;
    UInt32          terminalType;
} QkDeviceDesc;

static const QkDeviceDesc kDevices[4] = {
    {
        .deviceID = kObjSpeakerDev,
        .streamID = kObjSpeakerStream,
        .isInput = false,
        .isHidden = false,
        .canBeDefault = true,
        .canBeDefaultSystem = true,
        .name = "QingKong Virtual Speaker",
        .uid = QK_UID_SPEAKER,
        .terminalType = kAudioStreamTerminalTypeSpeaker
    },
    {
        .deviceID = kObjTapDev,
        .streamID = kObjTapStream,
        .isInput = true,
        .isHidden = true,
        .canBeDefault = false,
        .canBeDefaultSystem = false,
        .name = "QingKong Speaker Tap",
        .uid = QK_UID_SPEAKER_TAP,
        .terminalType = kAudioStreamTerminalTypeLine
    },
    {
        .deviceID = kObjMicDev,
        .streamID = kObjMicStream,
        .isInput = true,
        .isHidden = false,
        .canBeDefault = true,
        .canBeDefaultSystem = false,
        .name = "QingKong Virtual Mic",
        .uid = QK_UID_MIC,
        .terminalType = kAudioStreamTerminalTypeMicrophone
    },
    {
        .deviceID = kObjFeedDev,
        .streamID = kObjFeedStream,
        .isInput = false,
        .isHidden = true,
        .canBeDefault = false,
        .canBeDefaultSystem = false,
        .name = "QingKong Mic Feed",
        .uid = QK_UID_MIC_FEED,
        .terminalType = kAudioStreamTerminalTypeLine
    }
};

/*==================================================================================================
 * Global Driver State (No heap allocations on RT paths)
 *==================================================================================================*/

static pthread_mutex_t          gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef gHost = NULL;
static atomic_uint              gRefCount = 0;

/* Shared monotonic clock anchor */
static uint64_t                 gClockAnchorHostTime = 0;
static double                   gHostTicksPerFrame = 0.0;
static double                   gHostTicksPerMs = 0.0;
static uint64_t                 gHostTicksPer20Ms = 0;

/* Active IO counts per device */
static atomic_uint_fast32_t     gSpeakerActiveCount = 0;
static atomic_uint_fast32_t     gTapActiveCount = 0;
static atomic_uint_fast32_t     gMicActiveCount = 0;
static atomic_uint_fast32_t     gFeedActiveCount = 0;
static atomic_uint_fast64_t     gSpeakerLastWriteTicks = 0;

/* Mic channel config (1ch or 2ch, default 2ch) */
static atomic_uint_fast32_t     gMicChannels = 2;
static atomic_uint_fast32_t     gPendingMicChannels = 2;

/* Lock-free audio pipelines */
static QkSpscRing               gSpeakerRing;
static QkSpscRing               gMicRing;
static QkAsrc                   gMicAsrc;
static QkAecState               gAecState;

/* Lock-free AEC configuration snapshot (updated via SetPropertyData, read in DoIOOperation) */
static atomic_bool              gAecEnabled = false;
static atomic_uint_fast32_t     gAecDuckingDbBits = 0;
static atomic_uint_fast32_t     gAecThresholdBits = 0;
static atomic_uint_fast32_t     gAecDelayMinMs = 20;
static atomic_uint_fast32_t     gAecDelayMaxMs = 200;

/*==================================================================================================
 * Helpers
 *==================================================================================================*/

static const QkDeviceDesc* find_device(AudioObjectID id) {
    for (size_t i = 0; i < 4; ++i) {
        if (kDevices[i].deviceID == id) return &kDevices[i];
    }
    return NULL;
}

static const QkDeviceDesc* find_device_by_stream(AudioObjectID streamID) {
    for (size_t i = 0; i < 4; ++i) {
        if (kDevices[i].streamID == streamID) return &kDevices[i];
    }
    return NULL;
}

static atomic_uint_fast32_t* active_counter_for_device(AudioObjectID id) {
    switch (id) {
        case kObjSpeakerDev: return &gSpeakerActiveCount;
        case kObjTapDev:     return &gTapActiveCount;
        case kObjMicDev:     return &gMicActiveCount;
        case kObjFeedDev:    return &gFeedActiveCount;
        default:             return NULL;
    }
}

static AudioStreamBasicDescription make_asbd(UInt32 channels) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = (Float64)QK_SAMPLE_RATE;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = channels * (UInt32)sizeof(Float32);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = channels * (UInt32)sizeof(Float32);
    asbd.mChannelsPerFrame = channels;
    asbd.mBitsPerChannel = 32;
    return asbd;
}

static AudioStreamRangedDescription make_ranged_asbd(UInt32 channels) {
    AudioStreamRangedDescription rd;
    rd.mFormat = make_asbd(channels);
    rd.mSampleRateRange.mMinimum = (Float64)QK_SAMPLE_RATE;
    rd.mSampleRateRange.mMaximum = (Float64)QK_SAMPLE_RATE;
    return rd;
}

static inline UInt32 get_device_channels(AudioObjectID devID) {
    if (devID == kObjMicDev) {
        UInt32 ch = (UInt32)atomic_load_explicit(&gMicChannels, memory_order_acquire);
        return (ch == 1u) ? 1u : 2u;
    }
    return 2u;
}

static void init_globals_once(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double ns_per_tick = (double)tb.numer / (double)tb.denom;
    gHostTicksPerMs = 1000000.0 / ns_per_tick;
    gHostTicksPerFrame = (1000000000.0 / (double)QK_SAMPLE_RATE) / ns_per_tick;
    gHostTicksPer20Ms = (uint64_t)(20.0 * gHostTicksPerMs);
    gClockAnchorHostTime = mach_absolute_time();

    qk_ring_init(&gSpeakerRing);
    qk_ring_init(&gMicRing);
    qk_asrc_init(&gMicAsrc, 960u); /* 20 ms target buffer */
    qk_aec_init(&gAecState);

    atomic_store_explicit(&gSpeakerActiveCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gTapActiveCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gMicActiveCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gFeedActiveCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gSpeakerLastWriteTicks, 0, memory_order_relaxed);
    atomic_store_explicit(&gMicChannels, 2, memory_order_relaxed);
    atomic_store_explicit(&gPendingMicChannels, 2, memory_order_relaxed);

    atomic_store_explicit(&gAecEnabled, false, memory_order_relaxed);
    atomic_store_explicit(&gAecDuckingDbBits, qk_float_to_bits(18.0f), memory_order_relaxed);
    atomic_store_explicit(&gAecThresholdBits, qk_float_to_bits(0.02f), memory_order_relaxed);
    atomic_store_explicit(&gAecDelayMinMs, 20u, memory_order_relaxed);
    atomic_store_explicit(&gAecDelayMaxMs, 200u, memory_order_relaxed);
}

static CFDictionaryRef build_status_dict(void) {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 16, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!dict) return NULL;

    int32_t spkBuf = (int32_t)qk_ring_available_read(&gSpeakerRing);
    int64_t spkUnder = (int64_t)atomic_load_explicit(&gSpeakerRing.underflows, memory_order_relaxed);
    int64_t spkOver  = (int64_t)atomic_load_explicit(&gSpeakerRing.overflows, memory_order_relaxed);
    int32_t micBuf = (int32_t)qk_ring_available_read(&gMicRing);
    int64_t micUnder = (int64_t)atomic_load_explicit(&gMicRing.underflows, memory_order_relaxed);
    int64_t micOver  = (int64_t)atomic_load_explicit(&gMicRing.overflows, memory_order_relaxed);
    int32_t asrcPpm  = atomic_load_explicit(&gMicAsrc.current_ppm, memory_order_relaxed);
    bool    spkActive = atomic_load_explicit(&gSpeakerActiveCount, memory_order_acquire) > 0;
    int32_t micCh = (int32_t)atomic_load_explicit(&gMicChannels, memory_order_acquire);
    bool    aecEn = atomic_load_explicit(&gAecEnabled, memory_order_acquire);
    float   duckDb = qk_bits_to_float(atomic_load_explicit(&gAecDuckingDbBits, memory_order_relaxed));
    float   thresh = qk_bits_to_float(atomic_load_explicit(&gAecThresholdBits, memory_order_relaxed));
    float   attenDb = qk_bits_to_float(atomic_load_explicit(&gAecState.last_atten_db_bits, memory_order_relaxed));
    float   farRms  = qk_bits_to_float(atomic_load_explicit(&gAecState.last_far_rms_bits, memory_order_relaxed));

    CFNumberRef nSpkBuf = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &spkBuf);
    CFNumberRef nSpkUnder = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &spkUnder);
    CFNumberRef nSpkOver = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &spkOver);
    CFNumberRef nMicBuf = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &micBuf);
    CFNumberRef nMicUnder = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &micUnder);
    CFNumberRef nMicOver = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &micOver);
    CFNumberRef nAsrcPpm = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &asrcPpm);
    CFNumberRef nMicCh = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &micCh);
    CFNumberRef nDuckDb = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &duckDb);
    CFNumberRef nThresh = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &thresh);
    CFNumberRef nAtten = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &attenDb);
    CFNumberRef nFarRms = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &farRms);

    if (nSpkBuf)   { CFDictionarySetValue(dict, CFSTR("speakerBufferFrames"), nSpkBuf); CFRelease(nSpkBuf); }
    if (nSpkUnder) { CFDictionarySetValue(dict, CFSTR("speakerUnderflows"), nSpkUnder); CFRelease(nSpkUnder); }
    if (nSpkOver)  { CFDictionarySetValue(dict, CFSTR("speakerOverflows"), nSpkOver); CFRelease(nSpkOver); }
    if (nMicBuf)   { CFDictionarySetValue(dict, CFSTR("micBufferFrames"), nMicBuf); CFRelease(nMicBuf); }
    if (nMicUnder) { CFDictionarySetValue(dict, CFSTR("micUnderflows"), nMicUnder); CFRelease(nMicUnder); }
    if (nMicOver)  { CFDictionarySetValue(dict, CFSTR("micOverflows"), nMicOver); CFRelease(nMicOver); }
    if (nAsrcPpm)  { CFDictionarySetValue(dict, CFSTR("asrcPpm"), nAsrcPpm); CFRelease(nAsrcPpm); }
    CFDictionarySetValue(dict, CFSTR("speakerActive"), spkActive ? kCFBooleanTrue : kCFBooleanFalse);
    if (nMicCh)    { CFDictionarySetValue(dict, CFSTR("micChannels"), nMicCh); CFRelease(nMicCh); }
    CFDictionarySetValue(dict, CFSTR("aecEnabled"), aecEn ? kCFBooleanTrue : kCFBooleanFalse);
    if (nDuckDb)   { CFDictionarySetValue(dict, CFSTR("duckingDb"), nDuckDb); CFRelease(nDuckDb); }
    if (nThresh)   { CFDictionarySetValue(dict, CFSTR("farEndEnergyThreshold"), nThresh); CFRelease(nThresh); }
    if (nAtten)    { CFDictionarySetValue(dict, CFSTR("aecAttenuationDb"), nAtten); CFRelease(nAtten); }
    if (nFarRms)   { CFDictionarySetValue(dict, CFSTR("farEndPeakRms"), nFarRms); CFRelease(nFarRms); }

    return dict;
}

static CFDictionaryRef build_aec_config_dict(void) {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 8, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!dict) return NULL;

    bool aecEn = atomic_load_explicit(&gAecEnabled, memory_order_acquire);
    float duckDb = qk_bits_to_float(atomic_load_explicit(&gAecDuckingDbBits, memory_order_acquire));
    float thresh = qk_bits_to_float(atomic_load_explicit(&gAecThresholdBits, memory_order_acquire));
    int32_t dMin = (int32_t)atomic_load_explicit(&gAecDelayMinMs, memory_order_acquire);
    int32_t dMax = (int32_t)atomic_load_explicit(&gAecDelayMaxMs, memory_order_acquire);

    CFNumberRef nDuck = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &duckDb);
    CFNumberRef nThresh = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &thresh);
    CFNumberRef nMin = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dMin);
    CFNumberRef nMax = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dMax);

    CFDictionarySetValue(dict, CFSTR("aecEnabled"), aecEn ? kCFBooleanTrue : kCFBooleanFalse);
    if (nDuck)   { CFDictionarySetValue(dict, CFSTR("duckingDb"), nDuck); CFRelease(nDuck); }
    if (nThresh) { CFDictionarySetValue(dict, CFSTR("farEndEnergyThreshold"), nThresh); CFRelease(nThresh); }
    if (nMin)    { CFDictionarySetValue(dict, CFSTR("delayMinMs"), nMin); CFRelease(nMin); }
    if (nMax)    { CFDictionarySetValue(dict, CFSTR("delayMaxMs"), nMax); CFRelease(nMax); }

    return dict;
}

static OSStatus apply_aec_config_plist(CFPropertyListRef plist) {
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) {
        return kAudioHardwareIllegalOperationError;
    }
    CFDictionaryRef dict = (CFDictionaryRef)plist;

    bool en = atomic_load_explicit(&gAecEnabled, memory_order_acquire);
    float duckDb = qk_bits_to_float(atomic_load_explicit(&gAecDuckingDbBits, memory_order_acquire));
    float thresh = qk_bits_to_float(atomic_load_explicit(&gAecThresholdBits, memory_order_acquire));
    uint32_t dMin = (uint32_t)atomic_load_explicit(&gAecDelayMinMs, memory_order_acquire);
    uint32_t dMax = (uint32_t)atomic_load_explicit(&gAecDelayMaxMs, memory_order_acquire);

    CFTypeRef val = CFDictionaryGetValue(dict, CFSTR("aecEnabled"));
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            en = CFBooleanGetValue((CFBooleanRef)val);
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            int iv = 0;
            CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &iv);
            en = (iv != 0);
        }
    }

    val = CFDictionaryGetValue(dict, CFSTR("duckingDb"));
    if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
        Float64 dv = 0.0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberFloat64Type, &dv)) {
            if (dv < 0.0) dv = 0.0;
            if (dv > 60.0) dv = 60.0;
            duckDb = (float)dv;
        }
    }

    val = CFDictionaryGetValue(dict, CFSTR("farEndEnergyThreshold"));
    if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
        Float64 tv = 0.0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberFloat64Type, &tv)) {
            if (tv < 0.0) tv = 0.0;
            if (tv > 1.0) tv = 1.0;
            thresh = (float)tv;
        }
    }

    val = CFDictionaryGetValue(dict, CFSTR("delayMinMs"));
    if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
        int32_t mv = 20;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt32Type, &mv)) {
            if (mv < 1) mv = 1;
            if (mv > 250) mv = 250;
            dMin = (uint32_t)mv;
        }
    }

    val = CFDictionaryGetValue(dict, CFSTR("delayMaxMs"));
    if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
        int32_t mv = 200;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt32Type, &mv)) {
            if (mv < 1) mv = 1;
            if (mv > 250) mv = 250;
            dMax = (uint32_t)mv;
        }
    }
    if (dMax < dMin) dMax = dMin;

    atomic_store_explicit(&gAecDuckingDbBits, qk_float_to_bits(duckDb), memory_order_release);
    atomic_store_explicit(&gAecThresholdBits, qk_float_to_bits(thresh), memory_order_release);
    atomic_store_explicit(&gAecDelayMinMs, dMin, memory_order_release);
    atomic_store_explicit(&gAecDelayMaxMs, dMax, memory_order_release);
    atomic_store_explicit(&gAecEnabled, en, memory_order_release);

    if (gHost && gHost->PropertiesChanged) {
        AudioObjectPropertyAddress addr = {
            QK_PROP_AEC_CONFIG,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        gHost->PropertiesChanged(gHost, kObjPlugIn, 1, &addr);
        gHost->PropertiesChanged(gHost, kObjMicDev, 1, &addr);
    }
    return kAudioHardwareNoError;
}

static bool scope_matches_device(const QkDeviceDesc *dev, AudioObjectPropertyScope scope) {
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard) {
        return true;
    }
    if (dev->isInput) {
        return scope == kAudioObjectPropertyScopeInput;
    }
    return scope == kAudioObjectPropertyScopeOutput;
}

/*==================================================================================================
 * Forward Declarations of AudioServerPlugInDriverInterface Methods
 *==================================================================================================*/

static HRESULT STDMETHODCALLTYPE QK_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG   STDMETHODCALLTYPE QK_AddRef(void *inDriver);
static ULONG   STDMETHODCALLTYPE QK_Release(void *inDriver);

static OSStatus STDMETHODCALLTYPE QK_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus STDMETHODCALLTYPE QK_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus STDMETHODCALLTYPE QK_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus STDMETHODCALLTYPE QK_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus STDMETHODCALLTYPE QK_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus STDMETHODCALLTYPE QK_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus STDMETHODCALLTYPE QK_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);

static Boolean  STDMETHODCALLTYPE QK_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus STDMETHODCALLTYPE QK_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus STDMETHODCALLTYPE QK_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus STDMETHODCALLTYPE QK_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus STDMETHODCALLTYPE QK_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);

static OSStatus STDMETHODCALLTYPE QK_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus STDMETHODCALLTYPE QK_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus STDMETHODCALLTYPE QK_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus STDMETHODCALLTYPE QK_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus STDMETHODCALLTYPE QK_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus STDMETHODCALLTYPE QK_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus STDMETHODCALLTYPE QK_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    QK_QueryInterface,
    QK_AddRef,
    QK_Release,
    QK_Initialize,
    QK_CreateDevice,
    QK_DestroyDevice,
    QK_AddDeviceClient,
    QK_RemoveDeviceClient,
    QK_PerformDeviceConfigurationChange,
    QK_AbortDeviceConfigurationChange,
    QK_HasProperty,
    QK_IsPropertySettable,
    QK_GetPropertyDataSize,
    QK_GetPropertyData,
    QK_SetPropertyData,
    QK_StartIO,
    QK_StopIO,
    QK_GetZeroTimeStamp,
    QK_WillDoIOOperation,
    QK_BeginIOOperation,
    QK_DoIOOperation,
    QK_EndIOOperation
};

static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;

/*==================================================================================================
 * COM IUnknown + Factory
 *==================================================================================================*/

static HRESULT STDMETHODCALLTYPE QK_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (!outInterface) return E_POINTER;
    *outInterface = NULL;

    CFUUIDRef reqUUID = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, inUUID);
    if (!reqUUID) return E_NOINTERFACE;

    Boolean match = CFEqual(reqUUID, IUnknownUUID) || CFEqual(reqUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(reqUUID);

    if (!match) return E_NOINTERFACE;

    QK_AddRef(inDriver);
    *outInterface = inDriver;
    return S_OK;
}

static ULONG STDMETHODCALLTYPE QK_AddRef(void *inDriver) {
    (void)inDriver;
    return (ULONG)atomic_fetch_add_explicit(&gRefCount, 1u, memory_order_relaxed) + 1u;
}

static ULONG STDMETHODCALLTYPE QK_Release(void *inDriver) {
    (void)inDriver;
    unsigned int prev = atomic_fetch_sub_explicit(&gRefCount, 1u, memory_order_acq_rel);
    if (prev <= 1u) {
        atomic_store_explicit(&gRefCount, 0u, memory_order_relaxed);
        return 0u;
    }
    return prev - 1u;
}

__attribute__((visibility("default")))
void *QingKongAudio_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID && CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        QK_AddRef(&gDriverInterfacePtr);
        return (void *)&gDriverInterfacePtr;
    }
    return NULL;
}

/*==================================================================================================
 * Lifecycle & Device Management
 *==================================================================================================*/

static OSStatus STDMETHODCALLTYPE QK_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    gHost = inHost;
    init_globals_once();
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE QK_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE QK_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    if (!find_device(inDeviceObjectID)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    if (!find_device(inDeviceObjectID)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver;
    if (inDeviceObjectID == kObjMicDev && inChangeAction == QK_CONFIG_ACTION_MIC_CH) {
        UInt32 targetCh = (UInt32)(uintptr_t)inChangeInfo;
        if (targetCh != 1u && targetCh != 2u) {
            targetCh = (UInt32)atomic_load_explicit(&gPendingMicChannels, memory_order_acquire);
        }
        if (targetCh == 1u || targetCh == 2u) {
            atomic_store_explicit(&gMicChannels, targetCh, memory_order_release);
        }
        return kAudioHardwareNoError;
    }
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    UInt32 cur = (UInt32)atomic_load_explicit(&gMicChannels, memory_order_acquire);
    atomic_store_explicit(&gPendingMicChannels, cur, memory_order_release);
    return kAudioHardwareNoError;
}

/*==================================================================================================
 * Property Dispatch
 *==================================================================================================*/

static Boolean STDMETHODCALLTYPE QK_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress) return false;

    if (inObjectID == kObjPlugIn) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyBundleID:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyResourceBundle:
            case kAudioObjectPropertyCustomPropertyInfoList:
            case QK_PROP_STATUS:
            case QK_PROP_AEC_CONFIG:
                return true;
            default:
                return false;
        }
    }

    const QkDeviceDesc *dev = find_device(inObjectID);
    if (dev) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyModelName:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertySerialNumber:
            case kAudioObjectPropertyFirmwareVersion:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyRelatedDevices:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyControlList:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyNominalSampleRate:
            case kAudioDevicePropertyAvailableNominalSampleRates:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyPreferredChannelsForStereo:
            case kAudioDevicePropertyPreferredChannelLayout:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
            case kAudioObjectPropertyCustomPropertyInfoList:
            case QK_PROP_STATUS:
            case QK_PROP_AEC_CONFIG:
                return true;
            default:
                return false;
        }
    }

    const QkDeviceDesc *sdev = find_device_by_stream(inObjectID);
    if (sdev) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyPhysicalFormat:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                return true;
            default:
                return false;
        }
    }

    return false;
}

static OSStatus STDMETHODCALLTYPE QK_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;

    *outIsSettable = false;

    if (inObjectID == kObjPlugIn) {
        if (!QK_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
        *outIsSettable = (inAddress->mSelector == QK_PROP_AEC_CONFIG);
        return kAudioHardwareNoError;
    }

    if (find_device(inObjectID)) {
        if (!QK_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
        if (inAddress->mSelector == QK_PROP_AEC_CONFIG ||
            inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
            *outIsSettable = true;
        }
        return kAudioHardwareNoError;
    }

    if (find_device_by_stream(inObjectID)) {
        if (!QK_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
        if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
            inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
            *outIsSettable = true;
        }
        return kAudioHardwareNoError;
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE QK_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;

    if (inObjectID == kObjPlugIn) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyManufacturer:
            case kAudioPlugInPropertyBundleID:
            case kAudioPlugInPropertyResourceBundle:
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
                *outDataSize = 4u * sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 2u * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            case QK_PROP_STATUS:
            case QK_PROP_AEC_CONFIG:
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    const QkDeviceDesc *dev = find_device(inObjectID);
    if (dev) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyModelName:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertySerialNumber:
            case kAudioObjectPropertyFirmwareVersion:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                *outDataSize = scope_matches_device(dev, inAddress->mScope) ? sizeof(AudioObjectID) : 0u;
                return kAudioHardwareNoError;
            case kAudioObjectPropertyControlList:
                *outDataSize = 0u;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                *outDataSize = 2u * sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyNominalSampleRate:
                *outDataSize = sizeof(Float64);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *outDataSize = sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelsForStereo:
                *outDataSize = 2u * sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelLayout: {
                UInt32 ch = get_device_channels(inObjectID);
                *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + ch * sizeof(AudioChannelDescription));
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 2u * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            case QK_PROP_STATUS:
            case QK_PROP_AEC_CONFIG:
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    const QkDeviceDesc *sdev = find_device_by_stream(inObjectID);
    if (sdev) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
                *outDataSize = 0u;
                return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *outDataSize = sizeof(AudioStreamBasicDescription);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *outDataSize = ((inObjectID == kObjMicStream) ? 2u : 1u) * sizeof(AudioStreamRangedDescription);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE QK_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;

    /* PlugIn Object */
    if (inObjectID == kObjPlugIn) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioPlugInClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                *(AudioObjectID *)outData = kAudioObjectUnknown;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyManufacturer:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR("QingKong"));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioPlugInPropertyBundleID:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR(QK_PLUGIN_BUNDLE_ID));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioPlugInPropertyResourceBundle:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR(""));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList: {
                UInt32 count = inDataSize / sizeof(AudioObjectID);
                if (count > 4u) count = 4u;
                AudioObjectID *ids = (AudioObjectID *)outData;
                for (UInt32 i = 0; i < count; ++i) ids[i] = kDevices[i].deviceID;
                *outDataSize = count * sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                if (inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) {
                    return kAudioHardwareBadPropertySizeError;
                }
                CFStringRef qUID = *(const CFStringRef *)inQualifierData;
                AudioObjectID found = kAudioObjectUnknown;
                if (qUID && CFGetTypeID(qUID) == CFStringGetTypeID()) {
                    for (size_t i = 0; i < 4; ++i) {
                        CFStringRef dUID = CFStringCreateWithCString(kCFAllocatorDefault, kDevices[i].uid, kCFStringEncodingUTF8);
                        if (dUID) {
                            if (CFEqual(qUID, dUID)) found = kDevices[i].deviceID;
                            CFRelease(dUID);
                        }
                        if (found != kAudioObjectUnknown) break;
                    }
                }
                *(AudioObjectID *)outData = found;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyCustomPropertyInfoList: {
                UInt32 count = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                if (count > 2u) count = 2u;
                AudioServerPlugInCustomPropertyInfo *info = (AudioServerPlugInCustomPropertyInfo *)outData;
                if (count >= 1u) {
                    info[0].mSelector = QK_PROP_STATUS;
                    info[0].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                    info[0].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                }
                if (count >= 2u) {
                    info[1].mSelector = QK_PROP_AEC_CONFIG;
                    info[1].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                    info[1].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                }
                *outDataSize = count * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            }
            case QK_PROP_STATUS: {
                if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                CFDictionaryRef d = build_status_dict();
                if (!d) return kAudioHardwareUnspecifiedError;
                *(CFPropertyListRef *)outData = d;
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            }
            case QK_PROP_AEC_CONFIG: {
                if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                CFDictionaryRef d = build_aec_config_dict();
                if (!d) return kAudioHardwareUnspecifiedError;
                *(CFPropertyListRef *)outData = d;
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    /* Device Objects */
    const QkDeviceDesc *dev = find_device(inObjectID);
    if (dev) {
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioDeviceClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                *(AudioObjectID *)outData = kObjPlugIn;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFStringCreateWithCString(kCFAllocatorDefault, dev->name, kCFStringEncodingUTF8);
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyModelName:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR("QingKong Audio"));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyManufacturer:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR("QingKong"));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertySerialNumber:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR("QK-HAL-120"));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyFirmwareVersion:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR("1.2.0"));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyDeviceUID:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFStringCreateWithCString(kCFAllocatorDefault, dev->uid, kCFStringEncodingUTF8);
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyModelUID:
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                *(CFStringRef *)outData = CFRetain(CFSTR(QK_MODEL_UID));
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyTransportType:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices: {
                UInt32 count = inDataSize / sizeof(AudioObjectID);
                if (count > 2u) count = 2u;
                AudioObjectID *ids = (AudioObjectID *)outData;
                if (inObjectID == kObjSpeakerDev || inObjectID == kObjTapDev) {
                    if (count >= 1u) ids[0] = kObjSpeakerDev;
                    if (count >= 2u) ids[1] = kObjTapDev;
                } else {
                    if (count >= 1u) ids[0] = kObjMicDev;
                    if (count >= 2u) ids[1] = kObjFeedDev;
                }
                *outDataSize = count * sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyClockDomain:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = QK_CLOCK_DOMAIN;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyDeviceIsAlive:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = 1u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyDeviceIsRunning: {
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                atomic_uint_fast32_t *ctr = active_counter_for_device(inObjectID);
                UInt32 running = (ctr && atomic_load_explicit(ctr, memory_order_acquire) > 0u) ? 1u : 0u;
                *(UInt32 *)outData = running;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: {
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                Boolean ok = dev->canBeDefault && scope_matches_device(dev, inAddress->mScope);
                *(UInt32 *)outData = ok ? 1u : 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: {
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                Boolean ok = dev->canBeDefaultSystem && scope_matches_device(dev, inAddress->mScope);
                *(UInt32 *)outData = ok ? 1u : 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyIsHidden:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = dev->isHidden ? 1u : 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (!scope_matches_device(dev, inAddress->mScope)) {
                    *outDataSize = 0u;
                    return kAudioHardwareNoError;
                }
                if (inDataSize < sizeof(AudioObjectID)) {
                    *outDataSize = 0u;
                    return kAudioHardwareNoError;
                }
                *(AudioObjectID *)outData = dev->streamID;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyControlList:
                *outDataSize = 0u;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyNominalSampleRate:
                if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                *(Float64 *)outData = (Float64)QK_SAMPLE_RATE;
                *outDataSize = sizeof(Float64);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                ((AudioValueRange *)outData)->mMinimum = (Float64)QK_SAMPLE_RATE;
                ((AudioValueRange *)outData)->mMaximum = (Float64)QK_SAMPLE_RATE;
                *outDataSize = sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (inDataSize < 2u * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                UInt32 ch = get_device_channels(inObjectID);
                UInt32 *chs = (UInt32 *)outData;
                chs[0] = 1u;
                chs[1] = (ch == 1u) ? 1u : 2u;
                *outDataSize = 2u * sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                UInt32 ch = get_device_channels(inObjectID);
                UInt32 reqSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + ch * sizeof(AudioChannelDescription));
                if (inDataSize < reqSize) return kAudioHardwareBadPropertySizeError;
                AudioChannelLayout *acl = (AudioChannelLayout *)outData;
                memset(acl, 0, reqSize);
                acl->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                acl->mNumberChannelDescriptions = ch;
                if (ch == 1u) {
                    acl->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
                } else {
                    acl->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    acl->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                }
                *outDataSize = reqSize;
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyZeroTimeStampPeriod:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = QK_ZERO_TIMESTAMP_PERIOD;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyClockAlgorithm:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = kAudioDeviceClockAlgorithmRaw;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyClockIsStable:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = 1u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyCustomPropertyInfoList: {
                UInt32 count = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                if (count > 2u) count = 2u;
                AudioServerPlugInCustomPropertyInfo *info = (AudioServerPlugInCustomPropertyInfo *)outData;
                if (count >= 1u) {
                    info[0].mSelector = QK_PROP_STATUS;
                    info[0].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                    info[0].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                }
                if (count >= 2u) {
                    info[1].mSelector = QK_PROP_AEC_CONFIG;
                    info[1].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                    info[1].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                }
                *outDataSize = count * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            }
            case QK_PROP_STATUS: {
                if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                CFDictionaryRef d = build_status_dict();
                if (!d) return kAudioHardwareUnspecifiedError;
                *(CFPropertyListRef *)outData = d;
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            }
            case QK_PROP_AEC_CONFIG: {
                if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                CFDictionaryRef d = build_aec_config_dict();
                if (!d) return kAudioHardwareUnspecifiedError;
                *(CFPropertyListRef *)outData = d;
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    /* Stream Objects */
    const QkDeviceDesc *sdev = find_device_by_stream(inObjectID);
    if (sdev) {
        UInt32 ch = get_device_channels(sdev->deviceID);
        switch (inAddress->mSelector) {
            case kAudioObjectPropertyBaseClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyClass:
                if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                *(AudioClassID *)outData = kAudioStreamClassID;
                *outDataSize = sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                *(AudioObjectID *)outData = sdev->deviceID;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
                *outDataSize = 0u;
                return kAudioHardwareNoError;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyStartingChannel:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = 1u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyDirection:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = sdev->isInput ? 1u : 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyTerminalType:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = sdev->terminalType;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyLatency:
                if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                *(UInt32 *)outData = 0u;
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                *(AudioStreamBasicDescription *)outData = make_asbd(ch);
                *outDataSize = sizeof(AudioStreamBasicDescription);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                UInt32 maxCount = (inObjectID == kObjMicStream) ? 2u : 1u;
                UInt32 count = inDataSize / sizeof(AudioStreamRangedDescription);
                if (count > maxCount) count = maxCount;
                AudioStreamRangedDescription *arr = (AudioStreamRangedDescription *)outData;
                if (count >= 1u) arr[0] = make_ranged_asbd(2u);
                if (count >= 2u && inObjectID == kObjMicStream) arr[1] = make_ranged_asbd(1u);
                *outDataSize = count * sizeof(AudioStreamRangedDescription);
                return kAudioHardwareNoError;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE QK_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;

    if (inObjectID == kObjPlugIn || find_device(inObjectID)) {
        if (inAddress->mSelector == QK_PROP_AEC_CONFIG) {
            if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
            CFPropertyListRef plist = *(const CFPropertyListRef *)inData;
            return apply_aec_config_plist(plist);
        }
        if (find_device(inObjectID) && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            Float64 sr = *(const Float64 *)inData;
            if (sr != (Float64)QK_SAMPLE_RATE) return kAudioDeviceUnsupportedFormatError;
            return kAudioHardwareNoError;
        }
        return kAudioHardwareUnknownPropertyError;
    }

    const QkDeviceDesc *sdev = find_device_by_stream(inObjectID);
    if (sdev) {
        if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
            inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)inData;
            if (asbd->mSampleRate != (Float64)QK_SAMPLE_RATE ||
                asbd->mFormatID != kAudioFormatLinearPCM ||
                (asbd->mFormatFlags & kAudioFormatFlagIsFloat) == 0 ||
                asbd->mBitsPerChannel != 32) {
                return kAudioDeviceUnsupportedFormatError;
            }
            if (inObjectID == kObjMicStream) {
                if (asbd->mChannelsPerFrame != 1u && asbd->mChannelsPerFrame != 2u) {
                    return kAudioDeviceUnsupportedFormatError;
                }
                UInt32 curCh = get_device_channels(kObjMicDev);
                if (asbd->mChannelsPerFrame != curCh) {
                    UInt32 newCh = asbd->mChannelsPerFrame;
                    atomic_store_explicit(&gPendingMicChannels, newCh, memory_order_release);
                    if (gHost && gHost->RequestDeviceConfigurationChange) {
                        return gHost->RequestDeviceConfigurationChange(
                            gHost, kObjMicDev, QK_CONFIG_ACTION_MIC_CH, (void *)(uintptr_t)newCh);
                    } else {
                        atomic_store_explicit(&gMicChannels, newCh, memory_order_release);
                    }
                }
                return kAudioHardwareNoError;
            } else {
                if (asbd->mChannelsPerFrame != 2u) {
                    return kAudioDeviceUnsupportedFormatError;
                }
                return kAudioHardwareNoError;
            }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    return kAudioHardwareBadObjectError;
}

/*==================================================================================================
 * IO Operations (Real-Time Path: ZERO malloc, ZERO locks, ZERO CFPropertyList)
 *==================================================================================================*/

static OSStatus STDMETHODCALLTYPE QK_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    atomic_uint_fast32_t *ctr = active_counter_for_device(inDeviceObjectID);
    if (!ctr) return kAudioHardwareBadObjectError;

    uint32_t prev = atomic_fetch_add_explicit(ctr, 1u, memory_order_acq_rel);
    if (inDeviceObjectID == kObjSpeakerDev && prev == 0u) {
        qk_ring_reset_read_to_write(&gSpeakerRing);
        atomic_store_explicit(&gSpeakerLastWriteTicks, 0, memory_order_release);
    }
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    atomic_uint_fast32_t *ctr = active_counter_for_device(inDeviceObjectID);
    if (!ctr) return kAudioHardwareBadObjectError;

    uint32_t prev = atomic_load_explicit(ctr, memory_order_acquire);
    while (prev > 0u && !atomic_compare_exchange_weak_explicit(ctr, &prev, prev - 1u, memory_order_acq_rel, memory_order_acquire)) {
    }
    if (inDeviceObjectID == kObjSpeakerDev && prev <= 1u) {
        atomic_store_explicit(&gSpeakerLastWriteTicks, 0, memory_order_release);
        qk_ring_reset_read_to_write(&gSpeakerRing);
    }
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inDriver; (void)inClientID;
    if (!find_device(inDeviceObjectID)) return kAudioHardwareBadObjectError;
    if (!outSampleTime || !outHostTime || !outSeed) return kAudioHardwareIllegalOperationError;

    uint64_t now = mach_absolute_time();
    uint64_t elapsed = (now >= gClockAnchorHostTime) ? (now - gClockAnchorHostTime) : 0ULL;
    double periodTicks = (double)QK_ZERO_TIMESTAMP_PERIOD * gHostTicksPerFrame;
    uint64_t numPeriods = (periodTicks > 0.0) ? (uint64_t)((double)elapsed / periodTicks) : 0ULL;

    *outSampleTime = (Float64)(numPeriods * (uint64_t)QK_ZERO_TIMESTAMP_PERIOD);
    *outHostTime = gClockAnchorHostTime + (uint64_t)((double)numPeriods * periodTicks);
    *outSeed = 1ULL;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inDriver; (void)inClientID;
    const QkDeviceDesc *dev = find_device(inDeviceObjectID);
    if (!dev) return kAudioHardwareBadObjectError;
    if (!outWillDo || !outWillDoInPlace) return kAudioHardwareIllegalOperationError;

    *outWillDo = false;
    *outWillDoInPlace = true;

    if (dev->isInput) {
        if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
            *outWillDo = true;
            *outWillDoInPlace = true;
        }
    } else {
        if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
            *outWillDo = true;
            *outWillDoInPlace = true;
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static inline uint64_t resolve_cycle_host_ticks(const AudioServerPlugInIOCycleInfo *info) {
    if (info && (info->mCurrentTime.mFlags & kAudioTimeStampHostTimeValid) && info->mCurrentTime.mHostTime != 0ULL) {
        return info->mCurrentTime.mHostTime;
    }
    return mach_absolute_time();
}

static inline uint64_t ticks_to_elapsed_ms(uint64_t ticks) {
    if (ticks <= gClockAnchorHostTime || gHostTicksPerMs <= 0.0) return 1ULL;
    return (uint64_t)((double)(ticks - gClockAnchorHostTime) / gHostTicksPerMs) + 1ULL;
}

static OSStatus STDMETHODCALLTYPE QK_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inDriver; (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;
    if (!ioMainBuffer || inIOBufferFrameSize == 0u) return kAudioHardwareNoError;

    uint64_t now_ticks = resolve_cycle_host_ticks(inIOCycleInfo);
    uint64_t now_ms = ticks_to_elapsed_ms(now_ticks);

    if (inDeviceObjectID == kObjSpeakerDev && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        const float *inBuf = (const float *)ioMainBuffer;
        /* Prevent latency drift if Tap is not consuming */
        if (atomic_load_explicit(&gTapActiveCount, memory_order_acquire) == 0u) {
            uint32_t avail = qk_ring_available_read(&gSpeakerRing);
            if (avail > 4096u) {
                qk_ring_reset_read_to_write(&gSpeakerRing);
            }
        }
        qk_ring_write(&gSpeakerRing, inBuf, inIOBufferFrameSize);
        qk_aec_record_farend(&gAecState, now_ms, inBuf, inIOBufferFrameSize);
        atomic_store_explicit(&gSpeakerLastWriteTicks, now_ticks, memory_order_release);
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kObjTapDev && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        float *outBuf = (float *)ioMainBuffer;
        bool spkActive = atomic_load_explicit(&gSpeakerActiveCount, memory_order_acquire) > 0u;
        uint64_t lastWrite = atomic_load_explicit(&gSpeakerLastWriteTicks, memory_order_acquire);
        bool stale = (!spkActive) || (lastWrite == 0ULL) ||
                     (now_ticks > lastWrite && (now_ticks - lastWrite) > gHostTicksPer20Ms);
        if (stale) {
            memset(outBuf, 0, (size_t)inIOBufferFrameSize * QK_MAX_CHANNELS * sizeof(float));
            qk_ring_reset_read_to_write(&gSpeakerRing);
        } else {
            qk_ring_read(&gSpeakerRing, outBuf, inIOBufferFrameSize);
        }
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kObjFeedDev && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        const float *inBuf = (const float *)ioMainBuffer;
        qk_ring_write(&gMicRing, inBuf, inIOBufferFrameSize);
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kObjMicDev && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        float *outBuf = (float *)ioMainBuffer;
        UInt32 ch = get_device_channels(kObjMicDev);

        QkAecConfigSnapshot aecCfg;
        aecCfg.enabled = atomic_load_explicit(&gAecEnabled, memory_order_acquire);
        aecCfg.ducking_db = qk_bits_to_float(atomic_load_explicit(&gAecDuckingDbBits, memory_order_relaxed));
        aecCfg.far_end_threshold = qk_bits_to_float(atomic_load_explicit(&gAecThresholdBits, memory_order_relaxed));
        aecCfg.delay_min_ms = (uint32_t)atomic_load_explicit(&gAecDelayMinMs, memory_order_relaxed);
        aecCfg.delay_max_ms = (uint32_t)atomic_load_explicit(&gAecDelayMaxMs, memory_order_relaxed);

        enum { kStackChunkFrames = 2048 };
        float stereoTmp[kStackChunkFrames * QK_MAX_CHANNELS];

        uint32_t offset = 0u;
        while (offset < inIOBufferFrameSize) {
            uint32_t chunk = inIOBufferFrameSize - offset;
            if (chunk > kStackChunkFrames) chunk = kStackChunkFrames;

            qk_asrc_read(&gMicAsrc, &gMicRing, stereoTmp, chunk);
            qk_aec_process_mic(&gAecState, now_ms, &aecCfg, stereoTmp, chunk);

            if (ch == 1u) {
                float *dst = outBuf + offset;
                for (uint32_t i = 0; i < chunk; ++i) {
                    dst[i] = 0.5f * (stereoTmp[i * 2u + 0u] + stereoTmp[i * 2u + 1u]);
                }
            } else {
                float *dst = outBuf + (size_t)offset * QK_MAX_CHANNELS;
                memcpy(dst, stereoTmp, (size_t)chunk * QK_MAX_CHANNELS * sizeof(float));
            }
            offset += chunk;
        }
        return kAudioHardwareNoError;
    }

    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE QK_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}
