#include "link.h"
#include <opus.h>
#include "../rust/qingkong-core/include/qingkong_core.h"
#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#include <dlfcn.h>

static inline int32_t qkCurrentCursorSeed(void) {
    typedef int32_t (*SeedFn)(void);
    static SeedFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (SeedFn)dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed"); });
    return fn ? fn() : -1;
}

static inline void *qkAlloc(Class c) { return ((void *(*)(id, SEL))objc_msgSend)((id)c, sel_registerName("alloc")); }
static inline id qkNew(Class c) { return (__bridge_transfer id)((void *(*)(void *, SEL))objc_msgSend)(qkAlloc(c), sel_registerName("init")); }
static inline void qkSetU(id o, const char *s, unsigned int v) { ((void (*)(id, SEL, unsigned int))objc_msgSend)(o, sel_registerName(s), v); }
static inline void qkSetO(id o, const char *s, id v) { ((void (*)(id, SEL, id))objc_msgSend)(o, sel_registerName(s), v); }
static inline void qkSetP(id o, const char *s, CGPoint v) { ((void (*)(id, SEL, CGPoint))objc_msgSend)(o, sel_registerName(s), v); }
static inline id qkMode(Class c, unsigned int w, unsigned int h, double hz) { return (__bridge_transfer id)((void *(*)(void *, SEL, unsigned int, unsigned int, double))objc_msgSend)(qkAlloc(c), sel_registerName("initWithWidth:height:refreshRate:"), w, h, hz); }
static inline BOOL qkApply(id d, id s) { return ((BOOL (*)(id, SEL, id))objc_msgSend)(d, sel_registerName("applySettings:"), s); }

static inline id qkMakeDisplaySettings(unsigned int w, unsigned int h, unsigned int scale, double fps) {
    Class sc = NSClassFromString(@"CGVirtualDisplaySettings"), mc = NSClassFromString(@"CGVirtualDisplayMode");
    id s = (sc && mc) ? qkNew(sc) : nil;
    if (!s) return nil;
    qkSetU(s, "setHiDPI:", scale > 1 ? 1 : 0);
    double primary = fps >= 100.0 ? 120.0 : (fps >= 80.0 ? 90.0 : 60.0);
    NSMutableArray *modes = [NSMutableArray array];
    id m1 = qkMode(mc, w, h, primary); if (m1) [modes addObject:m1];
    if (primary != 60.0) { id m2 = qkMode(mc, w, h, 60.0); if (m2) [modes addObject:m2]; }
    qkSetO(s, "setModes:", modes);
    return s;
}
static inline id qkCreateVirtualDisplayWithSerial(unsigned int w, unsigned int h, unsigned int scale, double fps, unsigned int serialNum, dispatch_queue_t q, CGDirectDisplayID *outID) {
    Class dc = NSClassFromString(@"CGVirtualDisplayDescriptor"), vc = NSClassFromString(@"CGVirtualDisplay");
    id d = (dc && vc) ? qkNew(dc) : nil;
    if (!d) return nil;
    ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(d, sel_registerName("setQueue:"), q);
    qkSetO(d, "setName:", @"QingKong iPad"); qkSetU(d, "setMaxPixelsWide:", 3840); qkSetU(d, "setMaxPixelsHigh:", 3840);
    ((void (*)(id, SEL, CGSize))objc_msgSend)(d, sel_registerName("setSizeInMillimeters:"), CGSizeMake((double)w * 25.4 / 132.0, (double)h * 25.4 / 132.0));
    qkSetU(d, "setVendorID:", 0x514B); qkSetU(d, "setProductID:", 1); qkSetU(d, "setSerialNum:", serialNum > 0 ? serialNum : 1);
    qkSetP(d, "setRedPrimary:", CGPointMake(0.6400, 0.3300)); qkSetP(d, "setGreenPrimary:", CGPointMake(0.3000, 0.6000));
    qkSetP(d, "setBluePrimary:", CGPointMake(0.1500, 0.0600)); qkSetP(d, "setWhitePoint:", CGPointMake(0.3127, 0.3290));
    id disp = (__bridge_transfer id)((void *(*)(void *, SEL, id))objc_msgSend)(qkAlloc(vc), sel_registerName("initWithDescriptor:"), d);
    id settings = disp ? qkMakeDisplaySettings(w, h, scale, fps) : nil;
    if (!settings || !qkApply(disp, settings)) return nil;
    CGDirectDisplayID did = ((CGDirectDisplayID (*)(id, SEL))objc_msgSend)(disp, sel_registerName("displayID"));
    if (did == kCGNullDirectDisplay) return nil;
    if (outID) *outID = did;
    return disp;
}
static inline id qkCreateVirtualDisplay(unsigned int w, unsigned int h, unsigned int scale, double fps, dispatch_queue_t q, CGDirectDisplayID *outID) {
    return qkCreateVirtualDisplayWithSerial(w, h, scale, fps, 1, q, outID);
}
static inline BOOL qkUpdateVirtualDisplay(id disp, unsigned int w, unsigned int h, unsigned int scale, double fps) {
    id s = disp ? qkMakeDisplaySettings(w, h, scale, fps) : nil;
    return s ? qkApply(disp, s) : NO;
}
#endif
static inline void tuneOpus(OpusEncoder *v) { opus_encoder_ctl(v, OPUS_SET_BITRATE(160000)); opus_encoder_ctl(v, OPUS_SET_COMPLEXITY(6)); opus_encoder_ctl(v, OPUS_SET_SIGNAL(OPUS_SIGNAL_MUSIC)); opus_encoder_ctl(v, OPUS_SET_INBAND_FEC(1)); opus_encoder_ctl(v, OPUS_SET_PACKET_LOSS_PERC(5)); opus_encoder_ctl(v, OPUS_SET_DTX(1)); }
static inline int startLink(const char *ip, const char *secret) { return StartHost((char *)ip, (char *)secret); }
static inline void setHostOptions(const char *name, int direct) { SetHostOptions((char *)name, direct); }
static inline void notifyPeer(int64_t id, const char *msg) { PeerStatus(id, (char *)msg); }
static inline int peerVideoProfile(int64_t id) { return PeerVideoProfile(id); }
static inline void setInbox(int64_t id, const char *path) { SetInbox(id, (char *)path); }
static inline int offerFile(int64_t id, const char *path) { return OfferFile(id, (char *)path); }
