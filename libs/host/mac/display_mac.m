#import "host_mac_internal.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <objc/message.h>
#include <stdatomic.h>

@interface TeleDisplay : NSObject {
  @public
    TeleHostDisplayInfo info;
    id native;
}
@end
@implementation TeleDisplay
@end

@class TeleStream;
@interface TeleDisplays : NSObject {
  @public
    NSMutableDictionary<NSNumber *, TeleDisplay *> *virtuals;
    NSMutableDictionary<NSNumber *, TeleStream *> *streams;
    uint32_t nextDisplay, nextStream;
    _Atomic int dirty;
    BOOL reconfigRegistered;
}
@end
@implementation TeleDisplays
@end

static void displayReconfigCb(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *ctx) {
    (void)display;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    TeleDisplays *d = (__bridge TeleDisplays *)ctx;
    if (d) atomic_store_explicit(&d->dirty, 1, memory_order_release);
}

void tele_mac_display_init(TeleMacHost *h) {
    TeleDisplays *d = [TeleDisplays new];
    d->virtuals = [NSMutableDictionary dictionary];
    d->streams = [NSMutableDictionary dictionary];
    d->nextDisplay = 0x7E1E0001u;
    d->nextStream = 1;
    atomic_init(&d->dirty, 0);
    if (!h->headless &&
        CGDisplayRegisterReconfigurationCallback(displayReconfigCb, (__bridge void *)d) == kCGErrorSuccess)
        d->reconfigRegistered = YES;
    h->display = d;
}

static BOOL supports(Class cls, NSArray<NSString *> *names) {
    if (!cls) return NO;
    for (NSString *name in names)
        if (![cls instancesRespondToSelector:NSSelectorFromString(name)]) return NO;
    return YES;
}

static BOOL virtualAvailable(void) {
    return supports(NSClassFromString(@"CGVirtualDisplayDescriptor"),
                    @[
                        @"setName:", @"setQueue:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
                        @"setSizeInMillimeters:", @"setVendorID:", @"setProductID:", @"setSerialNum:"
                    ]) &&
           supports(NSClassFromString(@"CGVirtualDisplay"),
                    @[ @"initWithDescriptor:", @"displayID", @"applySettings:" ]) &&
           supports(NSClassFromString(@"CGVirtualDisplaySettings"), @[ @"setHiDPI:", @"setModes:" ]) &&
           supports(NSClassFromString(@"CGVirtualDisplayMode"), @[ @"initWithWidth:height:refreshRate:" ]);
}

static BOOL hardwareEncoder(void) {
    CFArrayRef list = NULL;
    if (VTCopyVideoEncoderList(NULL, &list)) return NO;
    for (NSDictionary *encoder in CFBridgingRelease(list)) {
        unsigned codec = [encoder[(__bridge NSString *)kVTVideoEncoderList_CodecType] unsignedIntValue];
        if ((codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_H264) &&
            [encoder[(__bridge NSString *)kVTVideoEncoderList_IsHardwareAccelerated] boolValue])
            return YES;
    }
    return NO;
}

uint32_t tele_mac_display_caps(TeleMacHost *h) {
    if (h->headless) return TELE_CAP_VIRTUAL_DISPLAY;
    static uint32_t staticCaps = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (virtualAvailable()) staticCaps |= TELE_CAP_VIRTUAL_DISPLAY;
        if (hardwareEncoder()) staticCaps |= TELE_CAP_HW_VIDEO_ENC;
        if (VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) ||
            VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
            staticCaps |= TELE_CAP_HW_VIDEO_DEC;
    });
    uint32_t caps = staticCaps;
    if (@available(macOS 12.3, *)) {
        if (CGPreflightScreenCaptureAccess()) caps |= TELE_CAP_SCREEN_CAPTURE | TELE_CAP_WINDOW_CAPTURE;
    }
    return caps;
}

int32_t tele_host_list_displays(uint32_t handle, TeleHostDisplayInfo *out, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out && cap) return TELE_HOST_ERR_ARG;
    if (!cap) return 0;
    TeleDisplays *d = h->display;
    @autoreleasepool {
        @synchronized(d) {
            atomic_store_explicit(&d->dirty, 0, memory_order_relaxed);
            CGDirectDisplayID ids[128];
            uint32_t n = 0;
            if (CGGetActiveDisplayList(MIN(cap, 128), ids, &n)) {
                if (!h->headless) return TELE_HOST_ERR_IO;
                n = 0;
            }
            for (unsigned i = 0; i < n; i++) {
                CGDirectDisplayID did = ids[i];
                CGRect r = CGDisplayBounds(did);
                CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did);
                double scale = 1, hz = 0;
                if (mode) {
                    if (CGDisplayModeGetWidth(mode))
                        scale = (double)CGDisplayModeGetPixelWidth(mode) / CGDisplayModeGetWidth(mode);
                    hz = CGDisplayModeGetRefreshRate(mode);
                    CGDisplayModeRelease(mode);
                }
                if (hz <= 0 && CGDisplayIsBuiltin(did)) hz = 60;
                out[i] = (TeleHostDisplayInfo) {
                    .display_id = did, .x = r.origin.x, .y = r.origin.y, .width = r.size.width,
                    .height = r.size.height, .scale_milli = lround(scale * 1000),
                    .refresh_mhz = lround(hz * 1000), .is_primary = CGDisplayIsMain(did),
                    .is_virtual = d->virtuals[@(did)] != nil || (CGDisplayVendorNumber(did) == 0x5445 &&
                                                                 CGDisplayModelNumber(did) == 0x7e1e)
                };
            }
            if (h->headless) {
                for (NSNumber *key in [d->virtuals.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    if ((size_t)n == cap) break;
                    out[n++] = d->virtuals[key]->info;
                }
            }
            return n;
        }
    }
}

// The two initializers consume alloc's +1 and return a retained object.
typedef id __attribute__((ns_returns_retained)) (*DisplayInit)(id __attribute__((ns_consumed)), SEL, id);
typedef id __attribute__((ns_returns_retained)) (*ModeInit)(id __attribute__((ns_consumed)), SEL, NSUInteger,
                                                            NSUInteger, double);
#define SET(obj, name, type, value)                                                                          \
    ((void (*)(id, SEL, type))objc_msgSend)(obj, NSSelectorFromString(@name), value)

static id createNative(TeleHostDisplayInfo *i, uint32_t serial) {
    if (!virtualAvailable() || (i->scale_milli != 1000 && i->scale_milli != 2000)) return nil;
    unsigned scale = i->scale_milli / 1000;
    id desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    SET(desc, "setName:", id, @"Telesthetic");
    SET(desc, "setQueue:", dispatch_queue_t, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    SET(desc, "setMaxPixelsWide:", uint32_t, i->width * scale);
    SET(desc, "setMaxPixelsHigh:", uint32_t, i->height * scale);
    SET(desc, "setSizeInMillimeters:", CGSize, CGSizeMake(i->width * 0.25, i->height * 0.25));
    SET(desc, "setVendorID:", uint32_t, 0x5445);
    SET(desc, "setProductID:", uint32_t, 0x7e1e);
    SET(desc, "setSerialNum:", uint32_t, serial);
    id display = ((DisplayInit)objc_msgSend)([NSClassFromString(@"CGVirtualDisplay") alloc],
                                             NSSelectorFromString(@"initWithDescriptor:"), desc);
    id mode = ((ModeInit)objc_msgSend)([NSClassFromString(@"CGVirtualDisplayMode") alloc],
                                       NSSelectorFromString(@"initWithWidth:height:refreshRate:"), i->width,
                                       i->height, i->refresh_mhz / 1000.);
    if (!display || !mode) return nil;
    id settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    SET(settings, "setHiDPI:", uint32_t, scale == 2);
    SET(settings, "setModes:", id, @[ mode ]);
    if (!((BOOL (*)(id, SEL, id))objc_msgSend)(display, NSSelectorFromString(@"applySettings:"), settings))
        return nil;
    i->display_id = ((uint32_t (*)(id, SEL))objc_msgSend)(display, NSSelectorFromString(@"displayID"));
    return display;
}
#undef SET

uint32_t tele_host_create_virtual_display(uint32_t handle, uint32_t w, uint32_t height, uint32_t scale,
                                          uint32_t hz) {
    TELE_HOST_PIN(handle, 0);
    if (!w || !height || w > 16384 || height > 16384 || !scale || !hz || hz > 1000000) return 0;
    TeleDisplays *d = h->display;
    @autoreleasepool {
        @synchronized(d) {
            if (d->virtuals.count >= 64) return 0;
            TeleDisplay *v = [TeleDisplay new];
            v->info = (TeleHostDisplayInfo){
                .width = w, .height = height, .scale_milli = scale, .refresh_mhz = hz, .is_virtual = 1};
            uint32_t serial = d->nextDisplay++;
            if (h->headless)
                v->info.display_id = serial;
            else {
                v->native = createNative(&v->info, serial ^ (handle << 16));
                if (!v->native || !v->info.display_id) return 0;
            }
            d->virtuals[@(v->info.display_id)] = v;
            return v->info.display_id;
        }
    }
}

int32_t tele_host_destroy_virtual_display(uint32_t handle, uint32_t did) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleDisplays *d = h->display;
    @synchronized(d) {
        if (!d->virtuals[@(did)]) return TELE_HOST_ERR_ARG;
        [d->virtuals removeObjectForKey:@(did)];
        return 0;
    }
}

static void appendNAL(NSMutableData *out, const uint8_t *bytes, size_t len) {
    static const uint8_t start[] = {0, 0, 0, 1};
    [out appendBytes:start length:4];
    [out appendBytes:bytes length:len];
}

static NSData *annexB(CMSampleBufferRef sample, BOOL key, BOOL hevc) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!block || !format) return nil;
    NSMutableData *out = [NSMutableData data];
    int prefix = 0;
    size_t count = 1;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *p;
        size_t len;
        OSStatus err =
            hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &p, &len, &count, &prefix)
                 : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &p, &len, &count, &prefix);
        if (err || prefix < 1 || prefix > 4) return nil;
        if (!key) break;
        appendNAL(out, p, len);
    }
    size_t total = CMBlockBufferGetDataLength(block), offset = 0;
    while (offset < total) {
        uint32_t len = 0;
        if (CMBlockBufferCopyDataBytes(block, offset, prefix, (uint8_t *)&len + 4 - prefix)) return nil;
        len = CFSwapInt32BigToHost(len);
        offset += prefix;
        if (!len || offset > total || len > total - offset) return nil;
        char *p;
        size_t contiguous;
        if (CMBlockBufferGetDataPointer(block, offset, &contiguous, NULL, &p)) return nil;
        if (contiguous >= len)
            appendNAL(out, (uint8_t *)p, len);
        else {
            NSMutableData *copy = [NSMutableData dataWithLength:len];
            if (CMBlockBufferCopyDataBytes(block, offset, len, copy.mutableBytes)) return nil;
            appendNAL(out, copy.bytes, len);
        }
        offset += len;
    }
    return out;
}

@interface TeleStream : NSObject <SCStreamOutput, SCStreamDelegate> {
  @public
    SCStream *source;
    SCStreamConfiguration *config;
    VTCompressionSessionRef encoder;
    TeleHostFrameMeta meta;
    NSData *mail;
    BOOL force, needKey, failed, stopped;
    dispatch_queue_t frames;
    uint32_t bitrate;
    NSLock *control;
}
- (void)stop;
@end

static BOOL rates(VTCompressionSessionRef encoder, uint32_t fps, uint32_t kbps) {
    return !VTSessionSetProperty(encoder, kVTCompressionPropertyKey_AverageBitRate,
                                 (__bridge CFNumberRef) @(kbps * 1000)) &&
           !VTSessionSetProperty(encoder, kVTCompressionPropertyKey_ExpectedFrameRate,
                                 (__bridge CFNumberRef) @(fps));
}

static void encoded(void *ctx, void *ref, OSStatus status, VTEncodeInfoFlags flags,
                    CMSampleBufferRef sample) {
    (void)ref;
    TeleStream *s = (__bridge TeleStream *)ctx;
    @autoreleasepool {
        if (status || !sample || (flags & kVTEncodeInfo_FrameDropped)) {
            @synchronized(s) {
                s->needKey = s->force = YES;
            }
            return;
        }
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
        BOOL key = ![attachments.firstObject[(__bridge NSString *)kCMSampleAttachmentKey_NotSync] boolValue];
        NSData *data = annexB(sample, key, s->meta.codec == TELE_CODEC_HEVC);
        @synchronized(s) {
            if (!data.length || data.length > INT32_MAX) {
                s->needKey = s->force = YES;
                return;
            }
            // Dropping an unconsumed reference frame breaks the prediction chain.
            if ((s->mail || s->needKey) && !key) {
                s->needKey = s->force = YES;
                return;
            }
            s->needKey = NO;
            s->mail = data;
            s->meta.data_len = (uint32_t)data.length;
            s->meta.is_keyframe = key;
            s->meta.pts_us = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), 1000000,
                                                kCMTimeRoundingMethod_Default)
                                 .value;
        }
    }
}

@implementation TeleStream
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    @synchronized(self) {
        failed = YES;
    }
}
- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image) return;
    BOOL idr;
    @synchronized(self) {
        if (stopped || failed) return;
        idr = force;
        force = NO;
    }
    NSDictionary *opts = idr ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    OSStatus err =
        VTCompressionSessionEncodeFrame(encoder, image, CMTimeMake(tele_mac_now_us(), 1000000),
                                        kCMTimeInvalid, (__bridge CFDictionaryRef)opts, NULL, NULL);
    if (err) {
        @synchronized(self) { failed = YES; }
    }
}
- (void)stop {
    [control lock];
    @synchronized(self) {
        stopped = YES;
    }
    [source stopCaptureWithCompletionHandler:nil];
    [source removeStreamOutput:self type:SCStreamOutputTypeScreen error:nil];
    source = nil;
    // Let any in-progress EncodeFrame return before invalidating the session.
    dispatch_sync(frames, ^{});
    if (encoder) {
        VTCompressionSessionInvalidate(encoder);
        CFRelease(encoder);
        encoder = NULL;
    }
    [control unlock];
}
@end

static SCContentFilter *findTarget(uint32_t target, BOOL window, SCStreamConfiguration *config) {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block SCShareableContent *content;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                               onScreenWindowsOnly:NO
                                 completionHandler:^(SCShareableContent *result, NSError *error) {
                                     (void)error;
                                     content = result;
                                     dispatch_semaphore_signal(ready);
                                 }];
    if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) return nil;
    if (window) {
        for (SCWindow *w in content.windows) {
            if (w.windowID != target) continue;
            config.width = ceil(w.frame.size.width);
            config.height = ceil(w.frame.size.height);
            return [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
        }
    } else {
        for (SCDisplay *d in content.displays) {
            if (d.displayID != target) continue;
            config.width = d.width;
            config.height = d.height;
            return [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
        }
    }
    return nil;
}

static BOOL startEncoder(TeleStream *s, uint32_t codec, uint32_t fps, uint32_t kbps) {
    NSDictionary *spec =
        @{(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES};
    CMVideoCodecType kind = codec == TELE_CODEC_HEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    VTCompressionSessionRef enc = NULL;
    if (VTCompressionSessionCreate(NULL, s->meta.width, s->meta.height, kind, (__bridge CFDictionaryRef)spec,
                                   NULL, NULL, encoded, (__bridge void *)s, &enc))
        return NO;
    if (VTSessionSetProperty(enc, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue) ||
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse) ||
        !rates(enc, fps, kbps) || VTCompressionSessionPrepareToEncodeFrames(enc)) {
        VTCompressionSessionInvalidate(enc);
        CFRelease(enc);
        return NO;
    }
    s->encoder = enc;
    s->bitrate = kbps;
    s->meta.codec = codec;
    s->needKey = s->force = YES;
    return YES;
}

static BOOL validRates(uint32_t fps, uint32_t kbps) {
    return fps && fps <= 240 && kbps && kbps <= INT32_MAX / 1000;
}

uint32_t tele_host_stream_start_capture(uint32_t handle, uint32_t target, uint8_t window, uint32_t fps,
                                        uint32_t kbps, uint32_t codec) {
    TELE_HOST_PIN(handle, 0);
    if (h->headless || !target || !validRates(fps, kbps) ||
        (codec != TELE_CODEC_HEVC && codec != TELE_CODEC_H264))
        return 0;
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            SCStreamConfiguration *config = [SCStreamConfiguration new];
            SCContentFilter *filter = findTarget(target, window, config);
            if (!filter || !config.width || !config.height || config.width > 16384 || config.height > 16384)
                return 0;
            config.width += config.width % 2;
            config.height += config.height % 2;
            config.minimumFrameInterval = CMTimeMake(1, fps);
            config.queueDepth = 3;
            config.showsCursor = !window;
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            TeleStream *s = [TeleStream new];
            s->control = [NSLock new];
            s->config = config;
            s->meta.width = (uint32_t)config.width;
            s->meta.height = (uint32_t)config.height;
            s->meta.is_window = !!window;
            if (!startEncoder(s, codec, fps, kbps) &&
                !startEncoder(s, codec == TELE_CODEC_HEVC ? TELE_CODEC_H264 : TELE_CODEC_HEVC, fps, kbps))
                return 0;
            s->source = [[SCStream alloc] initWithFilter:filter configuration:config delegate:s];
            s->frames = dispatch_queue_create("tele.capture", DISPATCH_QUEUE_SERIAL);
            if (![s->source addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:s->frames error:nil]) {
                [s stop];
                return 0;
            }
            dispatch_semaphore_t ready = dispatch_semaphore_create(0);
            __block BOOL ok = NO;
            [s->source startCaptureWithCompletionHandler:^(NSError *err) {
                ok = err == nil;
                dispatch_semaphore_signal(ready);
            }];
            if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) || !ok) {
                [s stop];
                return 0;
            }
            TeleDisplays *d = h->display;
            @synchronized(d) {
                uint32_t sid = d->nextStream++;
                d->streams[@(sid)] = s;
                return sid;
            }
        }
    }
    return 0;
}

static TeleStream *streamFor(TeleDisplays *d, uint32_t sid, BOOL remove) {
    @synchronized(d) {
        TeleStream *s = d->streams[@(sid)];
        if (remove) [d->streams removeObjectForKey:@(sid)];
        return s;
    }
}

int32_t tele_host_stream_reconfigure(uint32_t handle, uint32_t sid, uint32_t fps, uint32_t kbps,
                                     uint8_t idr) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    @autoreleasepool {
        TeleStream *s = streamFor(h->display, sid, NO);
        if (!s || !validRates(fps, kbps)) return TELE_HOST_ERR_ARG;
        [s->control lock];
        BOOL ok = !s->stopped && rates(s->encoder, fps, kbps);
        if (ok) {
            BOOL changed = s->config.minimumFrameInterval.timescale != (int32_t)fps;
            s->config.minimumFrameInterval = CMTimeMake(1, fps);
            if (changed)
                [s->source updateConfiguration:s->config
                             completionHandler:^(NSError *error) {
                                 if (error) @synchronized(s) {
                                         s->failed = YES;
                                     }
                             }];
            @synchronized(s) {
                s->force |= changed || idr || kbps != s->bitrate;
                s->bitrate = kbps;
            }
        }
        [s->control unlock];
        return ok ? 0 : TELE_HOST_ERR_IO;
    }
}

int32_t tele_host_stream_poll_encoded(uint32_t handle, uint32_t sid, TeleHostFrameMeta *meta, uint8_t *out,
                                      size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleStream *s = streamFor(h->display, sid, NO);
    if (!s || !meta || (!out && cap)) return TELE_HOST_ERR_ARG;
    @synchronized(s) {
        *meta = s->meta;
        if (!s->mail) {
            meta->data_len = 0;
            return s->failed ? TELE_HOST_ERR_IO : 0;
        }
        if (!out || cap < s->mail.length) return TELE_HOST_ERR_ARG;
        memcpy(out, s->mail.bytes, s->mail.length);
        s->mail = nil;
        return (int32_t)meta->data_len;
    }
}

int32_t tele_host_stream_stop_capture(uint32_t handle, uint32_t sid) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleStream *s = streamFor(h->display, sid, YES);
    if (!s) return TELE_HOST_ERR_ARG;
    [s stop];
    return 0;
}

void tele_mac_display_shutdown(TeleMacHost *h) {
    if (h->display && h->display->reconfigRegistered) {
        CGDisplayRemoveReconfigurationCallback(displayReconfigCb, (__bridge void *)h->display);
        h->display->reconfigRegistered = NO;
    }
    for (TeleStream *s in h->display->streams.allValues)
        [s stop];
    h->display = nil;
}
