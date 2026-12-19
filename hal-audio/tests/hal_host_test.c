#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define QK_PROP_STATUS      ((AudioObjectPropertySelector)'qkSt')
#define QK_PROP_AEC_CONFIG  ((AudioObjectPropertySelector)'qkAc')

#define CHECK(cond, fmt, ...) do { \
    if (!(cond)) { \
        fprintf(stderr, "[FAIL] %s:%d: " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); \
        return 1; \
    } \
} while (0)

typedef void *(*CreateFn)(CFAllocatorRef, CFUUIDRef);

static AudioServerPlugInDriverRef gDriver = NULL;
static uint64_t gTicksPerMs = 0;

static OSStatus host_PropertiesChanged(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID, UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
    (void)inHost; (void)inObjectID; (void)inNumberAddresses; (void)inAddresses;
    return kAudioHardwareNoError;
}

static OSStatus host_CopyFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef *outData) {
    (void)inHost; (void)inKey;
    if (outData) *outData = NULL;
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus host_WriteToStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData) {
    (void)inHost; (void)inKey; (void)inData;
    return kAudioHardwareNoError;
}

static OSStatus host_DeleteFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey) {
    (void)inHost; (void)inKey;
    return kAudioHardwareNoError;
}

static OSStatus host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inHost;
    if (!gDriver || !(*gDriver)->PerformDeviceConfigurationChange) {
        return kAudioHardwareUnspecifiedError;
    }
    return (*gDriver)->PerformDeviceConfigurationChange(gDriver, inDeviceObjectID, inChangeAction, inChangeInfo);
}

static const AudioServerPlugInHostInterface gHostInterface = {
    host_PropertiesChanged,
    host_CopyFromStorage,
    host_WriteToStorage,
    host_DeleteFromStorage,
    host_RequestDeviceConfigurationChange
};

static AudioServerPlugInIOCycleInfo make_cycle(uint64_t cycleIdx, uint32_t frames, double sampleTime, uint64_t hostTime) {
    AudioServerPlugInIOCycleInfo info;
    memset(&info, 0, sizeof(info));
    info.mIOCycleCounter = cycleIdx;
    info.mNominalIOBufferFrameSize = frames;
    info.mCurrentTime.mFlags = kAudioTimeStampHostTimeValid;
    info.mCurrentTime.mHostTime = hostTime;
    info.mInputTime.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    info.mInputTime.mSampleTime = sampleTime;
    info.mInputTime.mHostTime = hostTime;
    info.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    info.mOutputTime.mSampleTime = sampleTime;
    info.mOutputTime.mHostTime = hostTime;
    info.mMainHostTicksPerFrame = ((double)gTicksPerMs * 1000.0) / 48000.0;
    info.mDeviceHostTicksPerFrame = info.mMainHostTicksPerFrame;
    return info;
}

static double compute_rms(const float *buf, size_t count) {
    double s = 0.0;
    for (size_t i = 0; i < count; ++i) {
        s += (double)buf[i] * (double)buf[i];
    }
    return sqrt(s / (double)count);
}

static bool get_cfstring_prop(AudioObjectID obj, AudioObjectPropertySelector sel, char *outBuf, size_t cap) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef str = NULL;
    UInt32 sz = sizeof(str);
    OSStatus st = (*gDriver)->GetPropertyData(gDriver, obj, 0, &addr, 0, NULL, sizeof(str), &sz, &str);
    if (st != kAudioHardwareNoError || !str) return false;
    Boolean ok = CFStringGetCString(str, outBuf, (CFIndex)cap, kCFStringEncodingUTF8);
    CFRelease(str);
    return ok;
}

static bool get_u32_prop(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 *outVal) {
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    UInt32 sz = sizeof(*outVal);
    return (*gDriver)->GetPropertyData(gDriver, obj, 0, &addr, 0, NULL, sizeof(*outVal), &sz, outVal) == kAudioHardwareNoError;
}

static bool read_status_dict(AudioObjectID obj, int32_t *outAsrcPpm, int64_t *outMicUnder, int64_t *outMicOver, int32_t *outMicCh, float *outAttenDb, float *outFarRms) {
    AudioObjectPropertyAddress addr = { QK_PROP_STATUS, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFPropertyListRef plist = NULL;
    UInt32 sz = sizeof(plist);
    OSStatus st = (*gDriver)->GetPropertyData(gDriver, obj, 0, &addr, 0, NULL, sizeof(plist), &sz, &plist);
    if (st != kAudioHardwareNoError || !plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) {
        if (plist) CFRelease(plist);
        return false;
    }
    CFDictionaryRef d = (CFDictionaryRef)plist;
    CFNumberRef n;
    if (outAsrcPpm && (n = CFDictionaryGetValue(d, CFSTR("asrcPpm")))) CFNumberGetValue(n, kCFNumberSInt32Type, outAsrcPpm);
    if (outMicUnder && (n = CFDictionaryGetValue(d, CFSTR("micUnderflows")))) CFNumberGetValue(n, kCFNumberSInt64Type, outMicUnder);
    if (outMicOver && (n = CFDictionaryGetValue(d, CFSTR("micOverflows")))) CFNumberGetValue(n, kCFNumberSInt64Type, outMicOver);
    if (outMicCh && (n = CFDictionaryGetValue(d, CFSTR("micChannels")))) CFNumberGetValue(n, kCFNumberSInt32Type, outMicCh);
    if (outAttenDb && (n = CFDictionaryGetValue(d, CFSTR("aecAttenuationDb")))) CFNumberGetValue(n, kCFNumberFloat32Type, outAttenDb);
    if (outFarRms && (n = CFDictionaryGetValue(d, CFSTR("farEndPeakRms")))) CFNumberGetValue(n, kCFNumberFloat32Type, outFarRms);
    CFRelease(plist);
    return true;
}

static bool set_aec_config(AudioObjectID obj, bool enabled, float duckingDb, float thresh) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 6, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFNumberRef nDuck = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &duckingDb);
    CFNumberRef nThresh = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &thresh);
    int32_t dMin = 20, dMax = 200;
    CFNumberRef nMin = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dMin);
    CFNumberRef nMax = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dMax);
    CFDictionarySetValue(d, CFSTR("aecEnabled"), enabled ? kCFBooleanTrue : kCFBooleanFalse);
    CFDictionarySetValue(d, CFSTR("duckingDb"), nDuck);
    CFDictionarySetValue(d, CFSTR("farEndEnergyThreshold"), nThresh);
    CFDictionarySetValue(d, CFSTR("delayMinMs"), nMin);
    CFDictionarySetValue(d, CFSTR("delayMaxMs"), nMax);
    CFRelease(nDuck); CFRelease(nThresh); CFRelease(nMin); CFRelease(nMax);

    AudioObjectPropertyAddress addr = { QK_PROP_AEC_CONFIG, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFPropertyListRef plist = d;
    OSStatus st = (*gDriver)->SetPropertyData(gDriver, obj, 0, &addr, 0, NULL, sizeof(plist), &plist);
    CFRelease(d);
    return st == kAudioHardwareNoError;
}

int main(int argc, char **argv) {
    const char *driverPath = (argc > 1) ? argv[1] : "build/QingKongAudio.driver/Contents/MacOS/QingKongAudio";

    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    gTicksPerMs = (uint64_t)(1000000.0 * (double)tb.denom / (double)tb.numer);

    printf("[TEST] Loading HAL driver binary: %s\n", driverPath);
    void *handle = dlopen(driverPath, RTLD_NOW | RTLD_LOCAL);
    CHECK(handle != NULL, "dlopen failed: %s", dlerror());

    CreateFn createFn = (CreateFn)dlsym(handle, "QingKongAudio_Create");
    CHECK(createFn != NULL, "dlsym(QingKongAudio_Create) failed");

    void *rawRef = createFn(kCFAllocatorDefault, kAudioServerPlugInTypeUUID);
    CHECK(rawRef != NULL, "QingKongAudio_Create returned NULL");

    AudioServerPlugInDriverRef iface = NULL;
    CFUUIDBytes drvBytes = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    REFIID iid;
    memcpy(&iid, &drvBytes, sizeof(iid));
    HRESULT hr = (*(AudioServerPlugInDriverRef)rawRef)->QueryInterface(rawRef, iid, (LPVOID *)&iface);
    CHECK(hr == S_OK && iface != NULL, "QueryInterface failed: 0x%x", (unsigned)hr);
    gDriver = iface;

    OSStatus st = (*gDriver)->Initialize(gDriver, &gHostInterface);
    CHECK(st == kAudioHardwareNoError, "Initialize failed: %d", (int)st);
    printf("[PASS] Initialize & QueryInterface\n");

    /* 1. Device enumeration & visibility flags */
    AudioObjectPropertyAddress devListAddr = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 devListSize = 0;
    CHECK((*gDriver)->GetPropertyDataSize(gDriver, kAudioObjectPlugInObject, 0, &devListAddr, 0, NULL, &devListSize) == kAudioHardwareNoError, "GetPropertyDataSize(DeviceList)");
    CHECK(devListSize == 4 * sizeof(AudioObjectID), "Expected 4 devices, got size %u", (unsigned)devListSize);

    AudioObjectID devIDs[4] = {0};
    CHECK((*gDriver)->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &devListAddr, 0, NULL, devListSize, &devListSize, devIDs) == kAudioHardwareNoError, "GetPropertyData(DeviceList)");

    AudioObjectID spkID = 0, tapID = 0, micID = 0, feedID = 0;
    AudioObjectID spkStream = 0, tapStream = 0, micStream = 0, feedStream = 0;

    for (int i = 0; i < 4; ++i) {
        char uid[128] = {0}, name[128] = {0};
        UInt32 hidden = 99, canDefault = 99, zPeriod = 0;
        CHECK(get_cfstring_prop(devIDs[i], kAudioDevicePropertyDeviceUID, uid, sizeof(uid)), "UID");
        CHECK(get_cfstring_prop(devIDs[i], kAudioObjectPropertyName, name, sizeof(name)), "Name");
        CHECK(get_u32_prop(devIDs[i], kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &hidden), "IsHidden");
        CHECK(get_u32_prop(devIDs[i], kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal, &zPeriod), "ZeroTSPeriod");
        CHECK(zPeriod >= 10923u, "ZeroTimeStampPeriod %u < 10923", (unsigned)zPeriod);

        if (strcmp(uid, "local.zhou.qingkong.audio.speaker") == 0) {
            spkID = devIDs[i];
            CHECK(hidden == 0, "Speaker must be visible");
            CHECK(get_u32_prop(spkID, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, &canDefault) && canDefault == 1, "Speaker canBeDefault");
            CHECK(get_u32_prop(spkID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, &spkStream), "Speaker stream");
        } else if (strcmp(uid, "local.zhou.qingkong.audio.speaker.tap") == 0) {
            tapID = devIDs[i];
            CHECK(hidden == 1, "Speaker Tap must be hidden");
            CHECK(get_u32_prop(tapID, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, &canDefault) && canDefault == 0, "Tap cannot be default");
            CHECK(get_u32_prop(tapID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, &tapStream), "Tap stream");
        } else if (strcmp(uid, "local.zhou.qingkong.audio.mic") == 0) {
            micID = devIDs[i];
            CHECK(hidden == 0, "Virtual Mic must be visible");
            CHECK(get_u32_prop(micID, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, &canDefault) && canDefault == 1, "Mic canBeDefault");
            CHECK(get_u32_prop(micID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, &micStream), "Mic stream");
        } else if (strcmp(uid, "local.zhou.qingkong.audio.mic.feed") == 0) {
            feedID = devIDs[i];
            CHECK(hidden == 1, "Mic Feed must be hidden");
            CHECK(get_u32_prop(feedID, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, &canDefault) && canDefault == 0, "Feed cannot be default");
            CHECK(get_u32_prop(feedID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, &feedStream), "Feed stream");
        }
        printf("  Device %u: name='%s' uid='%s' hidden=%u\n", (unsigned)devIDs[i], name, uid, (unsigned)hidden);
    }
    CHECK(spkID && tapID && micID && feedID, "Missing expected devices");
    printf("[PASS] Device enumeration & hidden/default flags\n");

    /* 2. Custom properties registered on BOTH PlugIn and Device objects */
    AudioObjectPropertyAddress custAddr = { kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    for (int k = 0; k < 2; ++k) {
        AudioObjectID target = (k == 0) ? kAudioObjectPlugInObject : micID;
        AudioServerPlugInCustomPropertyInfo infos[4];
        UInt32 sz = sizeof(infos);
        CHECK((*gDriver)->GetPropertyData(gDriver, target, 0, &custAddr, 0, NULL, sz, &sz, infos) == kAudioHardwareNoError, "CustomPropertyInfoList");
        CHECK(sz == 2 * sizeof(AudioServerPlugInCustomPropertyInfo), "Expected 2 custom props on obj %u", (unsigned)target);
        CHECK((infos[0].mSelector == QK_PROP_STATUS && infos[1].mSelector == QK_PROP_AEC_CONFIG) ||
              (infos[1].mSelector == QK_PROP_STATUS && infos[0].mSelector == QK_PROP_AEC_CONFIG), "Missing qkSt/qkAc");
    }
    printf("[PASS] Custom properties ('qkSt', 'qkAc') attached to PlugIn & Device objects\n");

    /* 3. Add clients & StartIO + GetZeroTimeStamp shared clock */
    AudioServerPlugInClientInfo client = { 101, getpid(), true, CFSTR("local.zhou.qingkong.test") };
    for (int i = 0; i < 4; ++i) {
        CHECK((*gDriver)->AddDeviceClient(gDriver, devIDs[i], &client) == kAudioHardwareNoError, "AddDeviceClient");
    }
    Boolean willDo = false, inPlace = false;
    CHECK((*gDriver)->WillDoIOOperation(gDriver, spkID, 101, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == kAudioHardwareNoError && willDo && inPlace, "WillDo WriteMix");
    CHECK((*gDriver)->WillDoIOOperation(gDriver, tapID, 101, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == kAudioHardwareNoError && willDo && inPlace, "WillDo ReadInput");

    Float64 s0 = 0, s1 = 0;
    UInt64 h0 = 0, h1 = 0, seed0 = 0, seed1 = 0;
    CHECK((*gDriver)->GetZeroTimeStamp(gDriver, spkID, 101, &s0, &h0, &seed0) == kAudioHardwareNoError, "ZeroTS spk");
    CHECK((*gDriver)->GetZeroTimeStamp(gDriver, micID, 101, &s1, &h1, &seed1) == kAudioHardwareNoError, "ZeroTS mic");
    CHECK(seed0 == seed1 && s0 == s1, "Shared clock anchor mismatch");

    /* 4. Speaker -> Tap loopback PCM fidelity & >20ms silence gate */
    CHECK((*gDriver)->StartIO(gDriver, spkID, 101) == kAudioHardwareNoError, "StartIO spk");
    CHECK((*gDriver)->StartIO(gDriver, tapID, 101) == kAudioHardwareNoError, "StartIO tap");

    const uint32_t kFrames = 480; /* 10 ms */
    float spkBuf[480 * 2];
    float tapBuf[480 * 2];
    uint64_t tNow = mach_absolute_time();

    for (uint32_t i = 0; i < kFrames; ++i) {
        float v = 0.5f * sinf(2.0f * (float)M_PI * 1000.0f * (float)i / 48000.0f);
        spkBuf[i * 2 + 0] = v;
        spkBuf[i * 2 + 1] = -v;
    }
    AudioServerPlugInIOCycleInfo cyc = make_cycle(1, kFrames, 0.0, tNow);
    CHECK((*gDriver)->DoIOOperation(gDriver, spkID, spkStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &cyc, spkBuf, NULL) == kAudioHardwareNoError, "Speaker WriteMix");
    CHECK((*gDriver)->DoIOOperation(gDriver, tapID, tapStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &cyc, tapBuf, NULL) == kAudioHardwareNoError, "Tap ReadInput");

    double maxErr = 0.0;
    for (uint32_t i = 0; i < kFrames * 2; ++i) {
        double e = fabs((double)tapBuf[i] - (double)spkBuf[i]);
        if (e > maxErr) maxErr = e;
    }
    CHECK(maxErr < 1e-6, "Speaker->Tap PCM mismatch maxErr=%g", maxErr);
    printf("[PASS] Speaker -> Tap loopback PCM fidelity (maxErr=%g)\n", maxErr);

    /* Stale timeout > 20 ms silence gate */
    CHECK((*gDriver)->DoIOOperation(gDriver, spkID, spkStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &cyc, spkBuf, NULL) == kAudioHardwareNoError, "Speaker WriteMix pre-stall");
    tNow += 25ULL * gTicksPerMs;
    AudioServerPlugInIOCycleInfo staleCyc = make_cycle(2, kFrames, 480.0, tNow);
    memset(tapBuf, 0x3f, sizeof(tapBuf));
    CHECK((*gDriver)->DoIOOperation(gDriver, tapID, tapStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &staleCyc, tapBuf, NULL) == kAudioHardwareNoError, "Tap ReadInput stale");
    double staleRms = compute_rms(tapBuf, kFrames * 2);
    CHECK(staleRms == 0.0, "Stale >20ms silence gate failed: rms=%g", staleRms);

    /* StopIO silence gate */
    AudioServerPlugInIOCycleInfo freshCyc = make_cycle(3, kFrames, 960.0, tNow);
    CHECK((*gDriver)->DoIOOperation(gDriver, spkID, spkStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &freshCyc, spkBuf, NULL) == kAudioHardwareNoError, "Speaker WriteMix");
    CHECK((*gDriver)->StopIO(gDriver, spkID, 101) == kAudioHardwareNoError, "StopIO spk");
    memset(tapBuf, 0x3f, sizeof(tapBuf));
    CHECK((*gDriver)->DoIOOperation(gDriver, tapID, tapStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &freshCyc, tapBuf, NULL) == kAudioHardwareNoError, "Tap ReadInput after StopIO");
    CHECK(compute_rms(tapBuf, kFrames * 2) == 0.0, "StopIO silence gate failed");
    CHECK((*gDriver)->StopIO(gDriver, tapID, 101) == kAudioHardwareNoError, "StopIO tap");
    printf("[PASS] Speaker >20ms stale timeout & StopIO silence gate\n");

    /* 5. Mic Feed -> Virtual Mic 2ch loopback & 1ch average downmix */
    CHECK((*gDriver)->StartIO(gDriver, feedID, 101) == kAudioHardwareNoError, "StartIO feed");
    CHECK((*gDriver)->StartIO(gDriver, micID, 101) == kAudioHardwareNoError, "StartIO mic");

    float feedBuf[480 * 2];
    float micBuf[480 * 2];
    for (uint32_t i = 0; i < kFrames; ++i) {
        float s = sinf(2.0f * (float)M_PI * 500.0f * (float)i / 48000.0f);
        feedBuf[i * 2 + 0] = 0.6f * s;
        feedBuf[i * 2 + 1] = -0.2f * s;
    }
    CHECK((*gDriver)->DoIOOperation(gDriver, feedID, feedStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &freshCyc, feedBuf, NULL) == kAudioHardwareNoError, "Feed WriteMix 2ch");
    CHECK((*gDriver)->DoIOOperation(gDriver, micID, micStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &freshCyc, micBuf, NULL) == kAudioHardwareNoError, "Mic ReadInput 2ch");
    double lRms = 0.0, rRms = 0.0;
    for (uint32_t i = 0; i < kFrames; ++i) {
        lRms += (double)micBuf[i * 2 + 0] * (double)micBuf[i * 2 + 0];
        rRms += (double)micBuf[i * 2 + 1] * (double)micBuf[i * 2 + 1];
    }
    lRms = sqrt(lRms / kFrames);
    rRms = sqrt(rRms / kFrames);
    CHECK(fabs(lRms - 0.6 / sqrt(2.0)) < 0.02 && fabs(rRms - 0.2 / sqrt(2.0)) < 0.02, "Mic 2ch RMS mismatch L=%g R=%g", lRms, rRms);

    /* Switch Virtual Mic to 1ch */
    AudioStreamBasicDescription asbd1 = { 48000.0, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 4, 1, 4, 1, 32, 0 };
    AudioObjectPropertyAddress fmtAddr = { kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CHECK((*gDriver)->SetPropertyData(gDriver, micStream, 0, &fmtAddr, 0, NULL, sizeof(asbd1), &asbd1) == kAudioHardwareNoError, "Set Mic 1ch");
    int32_t micChRead = 0;
    CHECK(read_status_dict(micID, NULL, NULL, NULL, &micChRead, NULL, NULL) && micChRead == 1, "Mic channels did not switch to 1");

    for (uint32_t i = 0; i < kFrames; ++i) {
        float s = sinf(2.0f * (float)M_PI * 500.0f * (float)i / 48000.0f);
        feedBuf[i * 2 + 0] = 0.8f * s;
        feedBuf[i * 2 + 1] = 0.2f * s; /* average = 0.5 * s */
    }
    CHECK((*gDriver)->DoIOOperation(gDriver, feedID, feedStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &freshCyc, feedBuf, NULL) == kAudioHardwareNoError, "Feed WriteMix 1ch test");
    CHECK((*gDriver)->DoIOOperation(gDriver, micID, micStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &freshCyc, micBuf, NULL) == kAudioHardwareNoError, "Mic ReadInput 1ch");
    double monoRms = compute_rms(micBuf, kFrames);
    CHECK(fabs(monoRms - 0.5 / sqrt(2.0)) < 0.02, "Mic 1ch downmix RMS mismatch: got=%g expected=%g", monoRms, 0.5 / sqrt(2.0));

    /* Switch back to 2ch */
    AudioStreamBasicDescription asbd2 = { 48000.0, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0 };
    CHECK((*gDriver)->SetPropertyData(gDriver, micStream, 0, &fmtAddr, 0, NULL, sizeof(asbd2), &asbd2) == kAudioHardwareNoError, "Set Mic 2ch");
    printf("[PASS] Mic Feed -> Virtual Mic 2ch & 1ch downmix (2ch L=%.3f R=%.3f, 1ch=%.3f)\n", lRms, rRms, monoRms);

    /* 6. Injected clock drift (+300 PPM & -300 PPM) ASRC convergence */
    const double drifts[2] = { +300e-6, -300e-6 };
    for (int d = 0; d < 2; ++d) {
        /* Drain & re-initialize cleanly to reset ring counters */
        CHECK((*gDriver)->StopIO(gDriver, feedID, 101) == kAudioHardwareNoError, "Stop feed");
        CHECK((*gDriver)->StopIO(gDriver, micID, 101) == kAudioHardwareNoError, "Stop mic");
        CHECK((*gDriver)->Initialize(gDriver, &gHostInterface) == kAudioHardwareNoError, "Re-init for drift");
        CHECK((*gDriver)->StartIO(gDriver, feedID, 101) == kAudioHardwareNoError, "Start feed");
        CHECK((*gDriver)->StartIO(gDriver, micID, 101) == kAudioHardwareNoError, "Start mic");

        /* Prefill 20 ms (960 frames) target level */
        float prefill[960 * 2];
        uint64_t sampleCursor = 0;
        for (uint32_t i = 0; i < 960; ++i) {
            float v = 0.25f * sinf(2.0f * (float)M_PI * 440.0f * (float)sampleCursor / 48000.0f);
            prefill[i * 2 + 0] = v;
            prefill[i * 2 + 1] = v;
            ++sampleCursor;
        }
        CHECK((*gDriver)->DoIOOperation(gDriver, feedID, feedStream, 101, kAudioServerPlugInIOOperationWriteMix, 960, &freshCyc, prefill, NULL) == kAudioHardwareNoError, "Prefill");

        double fracAccum = 0.0;
        float driftIn[512 * 2];
        for (int cycIdx = 0; cycIdx < 800; ++cycIdx) { /* 8 seconds */
            fracAccum += 480.0 * (1.0 + drifts[d]);
            uint32_t nWrite = (uint32_t)floor(fracAccum + 1e-9);
            fracAccum -= (double)nWrite;
            for (uint32_t i = 0; i < nWrite; ++i) {
                float v = 0.25f * sinf(2.0f * (float)M_PI * 440.0f * (float)(sampleCursor % 48000ULL) / 48000.0f);
                driftIn[i * 2 + 0] = v;
                driftIn[i * 2 + 1] = v;
                ++sampleCursor;
            }
            tNow += 10ULL * gTicksPerMs;
            AudioServerPlugInIOCycleInfo dc = make_cycle((uint64_t)(cycIdx + 10), 480, (double)cycIdx * 480.0, tNow);
            CHECK((*gDriver)->DoIOOperation(gDriver, feedID, feedStream, 101, kAudioServerPlugInIOOperationWriteMix, nWrite, &dc, driftIn, NULL) == kAudioHardwareNoError, "Drift write");
            CHECK((*gDriver)->DoIOOperation(gDriver, micID, micStream, 101, kAudioServerPlugInIOOperationReadInput, 480, &dc, micBuf, NULL) == kAudioHardwareNoError, "Drift read");
        }

        int32_t ppm = 0;
        int64_t ufl = -1, ofl = -1;
        CHECK(read_status_dict(kAudioObjectPlugInObject, &ppm, &ufl, &ofl, NULL, NULL, NULL), "Read status");
        int32_t expectedPpm = (int32_t)llround(drifts[d] * 1e6);
        printf("  Drift %+d PPM => measured asrcPpm=%d, underflows=%lld, overflows=%lld\n",
               expectedPpm, ppm, (long long)ufl, (long long)ofl);
        CHECK(ufl == 0 && ofl == 0, "Drift test had underflow/overflow (%lld/%lld)", (long long)ufl, (long long)ofl);
        CHECK(abs(ppm - expectedPpm) <= 60, "ASRC did not converge to %+d PPM (got %d)", expectedPpm, ppm);
    }
    printf("[PASS] ASRC PI convergence at +300 PPM and -300 PPM with 0 underflow/overflow\n");

    /* 7. Delayed Far-End AEC attenuation across 80 ms delay window */
    CHECK((*gDriver)->StartIO(gDriver, spkID, 101) == kAudioHardwareNoError, "StartIO spk for AEC");
    CHECK(set_aec_config(micID, true, 18.0f, 0.02f), "Set 'qkAc' on Mic device");

    /* Verify 'qkAc' round-trips on PlugIn object as well */
    AudioObjectPropertyAddress aecAddr = { QK_PROP_AEC_CONFIG, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFPropertyListRef aecRead = NULL;
    UInt32 aecSz = sizeof(aecRead);
    CHECK((*gDriver)->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &aecAddr, 0, NULL, sizeof(aecRead), &aecSz, &aecRead) == kAudioHardwareNoError && aecRead != NULL, "Read 'qkAc' on PlugIn");
    CFRelease(aecRead);

    /* Feed 20 ms of loud far-end signal on Speaker at tNow */
    for (uint32_t i = 0; i < kFrames; ++i) {
        float v = 0.5f * sinf(2.0f * (float)M_PI * 700.0f * (float)i / 48000.0f);
        spkBuf[i * 2 + 0] = v;
        spkBuf[i * 2 + 1] = v;
    }
    for (int b = 0; b < 2; ++b) {
        tNow += 10ULL * gTicksPerMs;
        AudioServerPlugInIOCycleInfo sc = make_cycle((uint64_t)(1000 + b), kFrames, 0.0, tNow);
        CHECK((*gDriver)->DoIOOperation(gDriver, spkID, spkStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &sc, spkBuf, NULL) == kAudioHardwareNoError, "AEC Speaker WriteMix");
    }

    /* Advance 80 ms (within 20..200 ms AEC window) and feed echo on Mic Feed */
    tNow += 80ULL * gTicksPerMs;
    for (uint32_t i = 0; i < kFrames; ++i) {
        float v = 0.3f * sinf(2.0f * (float)M_PI * 700.0f * (float)i / 48000.0f);
        feedBuf[i * 2 + 0] = v;
        feedBuf[i * 2 + 1] = v;
    }
    double echoBaselineRms = 0.3 / sqrt(2.0);
    double attenRms = 0.0;
    for (int b = 0; b < 3; ++b) {
        tNow += 10ULL * gTicksPerMs;
        AudioServerPlugInIOCycleInfo mc = make_cycle((uint64_t)(1010 + b), kFrames, 0.0, tNow);
        CHECK((*gDriver)->DoIOOperation(gDriver, feedID, feedStream, 101, kAudioServerPlugInIOOperationWriteMix, kFrames, &mc, feedBuf, NULL) == kAudioHardwareNoError, "AEC Mic Feed WriteMix");
        CHECK((*gDriver)->DoIOOperation(gDriver, micID, micStream, 101, kAudioServerPlugInIOOperationReadInput, kFrames, &mc, micBuf, NULL) == kAudioHardwareNoError, "AEC Mic ReadInput");
        attenRms = compute_rms(micBuf, kFrames * 2);
    }
    float attenDb = 0.0f, farRms = 0.0f;
    CHECK(read_status_dict(micID, NULL, NULL, NULL, NULL, &attenDb, &farRms), "Read AEC status");
    double measuredDropDb = 20.0 * log10(echoBaselineRms / (attenRms + 1e-9));
    printf("  AEC 80ms window: baselineRms=%.4f, attenuatedRms=%.4f, drop=%.1f dB, statusAtten=%.1f dB, farRms=%.3f\n",
           echoBaselineRms, attenRms, measuredDropDb, attenDb, farRms);
    CHECK(measuredDropDb >= 14.0 && farRms > 0.2f, "AEC attenuation insufficient (%.1f dB)", measuredDropDb);
    printf("[PASS] Delayed far-end AEC attenuation across 80 ms window\n");

    /* 8. Clean StopIO & Teardown */
    for (int i = 0; i < 4; ++i) {
        (*gDriver)->StopIO(gDriver, devIDs[i], 101);
        (*gDriver)->RemoveDeviceClient(gDriver, devIDs[i], &client);
    }
    (*gDriver)->Release(gDriver);
    dlclose(handle);
    printf("[PASS] All HAL driver host tests passed!\n");
    return 0;
}
