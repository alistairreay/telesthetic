#import "host_mac_internal.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

@interface TeleSurface : NSView
@end
@implementation TeleSurface
- (CALayer *)makeBackingLayer {
    return [CAMetalLayer layer];
}
- (void)layout {
    [super layout];
    CGFloat scale = self.window.backingScaleFactor ?: 1;
    CGSize size = self.bounds.size;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(size.width * scale, size.height * scale);
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    self.needsLayout = YES;
}
@end

@interface TeleViewer : NSObject <NSWindowDelegate> {
  @public
    TeleMacHost *host;
    uint32_t viewerId;
    NSRect bounds;
    NSWindow *window;
    CAMetalLayer *layer;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    CVMetalTextureCacheRef cache;
    VTDecompressionSessionRef decoder;
    CMVideoFormatDescriptionRef format;
    NSArray<NSData *> *parameters;
    uint32_t codec;
    BOOL closed;
}
- (void)close;
@end

@interface TeleViewers : NSObject {
  @public
    NSMutableDictionary<NSNumber *, TeleViewer *> *slots;
    uint32_t next;
}
@end
@implementation TeleViewers
@end

void tele_mac_viewer_init(TeleMacHost *h) {
    h->viewer = [TeleViewers new];
    h->viewer->slots = [NSMutableDictionary dictionary];
}

void tele_mac_viewer_shutdown(TeleMacHost *h) {
    NSArray *remaining;
    @synchronized(h->viewer) {
        remaining = h->viewer->slots.allValues;
        [h->viewer->slots removeAllObjects];
    }
    for (TeleViewer *v in remaining)
        [v close];
    h->viewer = nil;
}

static TeleViewer *lookupViewer(TeleViewers *viewers, uint32_t vid, BOOL remove) {
    @synchronized(viewers) {
        TeleViewer *v = viewers->slots[@(vid)];
        if (remove) [viewers->slots removeObjectForKey:@(vid)];
        return v;
    }
}

@implementation TeleViewer
- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (sender != window || !host) return NO;
    // Only the caller that removes the slot owns teardown.
    TeleViewer *owner = lookupViewer(host->viewer, viewerId, YES);
    if (owner) {
        TeleHostUiAction action = {.kind = TELE_UI_ACT_CLOSE_DISPLAY, .target_lo = viewerId};
        tele_mac_ui_push_action(host, &action);
        [owner close];
    }
    return NO;
}

- (void)close {
    @synchronized(self) {
        closed = YES;
        if (!window) self->host = NULL;
        if (decoder) {
            VTDecompressionSessionInvalidate(decoder);
            CFRelease(decoder);
            decoder = NULL;
        }
        if (format) CFRelease(format);
        format = NULL;
        if (cache) CFRelease(cache);
        cache = NULL;
    }
    if (window)
        tele_mac_main(^{
            self->window.delegate = nil;
            self->host = NULL;
            [self->window close];
            self->window = nil;
        });
}
@end

static BOOL validSize(uint32_t w, uint32_t h) { return w && h && w <= 16384 && h <= 16384; }

static NSRect cocoaFrame(NSRect r) {
    r.origin.y = NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(r);
    return r;
}

static NSString *const shader =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct V { float4 p [[position]]; float2 uv; };\n"
     "vertex V quad(uint i [[vertex_id]]) {\n"
     "  float2 t = float2(i & 1u, i >> 1u);\n"
     "  return {float4(t.x*2-1,1-t.y*2,0,1),t};\n"
     "}\n"
     "fragment float4 pixel(V v [[stage_in]],texture2d<float> tex [[texture(0)]]) {\n"
     "  constexpr sampler s(filter::linear,address::clamp_to_edge);\n"
     "  return float4(tex.sample(s,v.uv).rgb,1);\n"
     "}\n";

static BOOL openNative(TeleViewer *v, BOOL floating, BOOL fullscreen, NSString *title) {
    v->device = MTLCreateSystemDefaultDevice();
    v->queue = [v->device newCommandQueue];
    if (!v->queue || CVMetalTextureCacheCreate(NULL, NULL, v->device, NULL, &v->cache)) return NO;
    id<MTLLibrary> lib = [v->device newLibraryWithSource:shader options:nil error:nil];
    if (!lib) return NO;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"quad"];
    p.fragmentFunction = [lib newFunctionWithName:@"pixel"];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    v->pipeline = [v->device newRenderPipelineStateWithDescriptor:p error:nil];
    if (!v->pipeline) return NO;
    NSWindowStyleMask style =
        floating ? NSWindowStyleMaskBorderless
                 : NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:cocoaFrame(v->bounds)
                                                styleMask:style
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    if (!win) return NO;
    win.releasedWhenClosed = NO;
    win.title = title;
    win.hasShadow = YES;
    TeleSurface *view =
        [[TeleSurface alloc] initWithFrame:NSMakeRect(0, 0, v->bounds.size.width, v->bounds.size.height)];
    view.wantsLayer = YES;
    v->layer = (CAMetalLayer *)view.layer;
    v->layer.device = v->device;
    v->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    win.contentView = view;
    if (floating) {
        win.level = NSFloatingWindowLevel;
        win.opaque = NO;
        win.backgroundColor = NSColor.clearColor;
        v->layer.cornerRadius = 11;
        v->layer.masksToBounds = YES;
        v->layer.borderWidth = 0.5;
        v->layer.borderColor = [NSColor.whiteColor colorWithAlphaComponent:0.18].CGColor;
    } else
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    v->window = win;
    [view layoutSubtreeIfNeeded];
    win.delegate = v;
    win.alphaValue = 0;
    [win orderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.15;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        win.animator.alphaValue = 1;
    } completionHandler:nil];
    if (fullscreen && !floating) [win toggleFullScreen:nil];
    return YES;
}

uint32_t tele_host_viewer_open(uint32_t handle, uint8_t floating, uint8_t fullscreen, int32_t x, int32_t y,
                               uint32_t w, uint32_t height, const uint8_t *title, size_t len) {
    TELE_HOST_PIN(handle, 0);
    if (!validSize(w, height) || (!title && len) || len > INT32_MAX) return 0;
    @autoreleasepool {
        NSString *name = len ? [[NSString alloc] initWithBytes:title length:len encoding:NSUTF8StringEncoding]
                             : @"Telesthetic";
        if (!name) return 0;
        TeleViewer *v = [TeleViewer new];
        v->bounds = NSMakeRect(x, y, w, height);
        TeleViewers *list = h->viewer;
        @synchronized(list) {
            do {
                v->viewerId = ++list->next;
            } while (!v->viewerId || list->slots[@(v->viewerId)]);
        }
        void (^publish)(void) = ^{
            @synchronized(list) {
                list->slots[@(v->viewerId)] = v;
            }
        };
        if (h->headless) {
            publish();
        } else {
            __block BOOL ok;
            tele_mac_main(^{
                v->host = h;
                ok = openNative(v, floating, fullscreen, name);
                if (ok) publish();
                else [v close];
            });
            if (!ok) return 0;
        }
        return v->viewerId;
    }
}

int32_t tele_host_viewer_set_bounds(uint32_t handle, uint32_t vid, int32_t x, int32_t y, uint32_t width,
                                    uint32_t height) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleViewer *v = lookupViewer(h->viewer, vid, NO);
    if (!v || !validSize(width, height)) return TELE_HOST_ERR_ARG;
    NSRect rect = NSMakeRect(x, y, width, height);
    @synchronized(v) {
        if (v->closed) return TELE_HOST_ERR_ARG;
        v->bounds = rect;
    }
    if (!h->headless)
        tele_mac_main(^{
            NSWindow *win = v->window;
            [win setFrame:[win frameRectForContentRect:cocoaFrame(rect)] display:YES];
        });
    return 0;
}

int32_t tele_host_viewer_close(uint32_t handle, uint32_t vid) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleViewer *v = lookupViewer(h->viewer, vid, YES);
    if (!v) return TELE_HOST_ERR_ARG;
    [v close];
    return 0;
}

// Retain both the wrapper and its backing pixel buffer until the GPU finishes.
static int draw(TeleViewer *v, id<MTLTexture> tex, CVMetalTextureRef wrapper, CVPixelBufferRef image) {
    if (!tex) return TELE_HOST_ERR_IO;
    id<CAMetalDrawable> drawable = [v->layer nextDrawable];
    if (!drawable) return TELE_HOST_ERR_BUSY;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cmd = [v->queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) return TELE_HOST_ERR_IO;
    [enc setRenderPipelineState:v->pipeline];
    [enc setFragmentTexture:tex atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
    if (wrapper) {
        CFRetain(wrapper);
        CFRetain(image);
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            (void)buffer;
            CFRelease(wrapper);
            CFRelease(image);
        }];
    }
    [cmd presentDrawable:drawable];
    [cmd commit];
    return 0;
}

int32_t tele_host_viewer_present_rgba(uint32_t handle, uint32_t vid, uint32_t w, uint32_t height,
                                      const uint8_t *rgba, size_t len) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleViewer *v = lookupViewer(h->viewer, vid, NO);
    if (!v || !rgba || !validSize(w, height) || len != (size_t)w * height * 4) return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        @synchronized(v) {
            if (v->closed) return TELE_HOST_ERR_ARG;
            if (h->headless) return 0;
            MTLTextureDescriptor *desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:w
                                                                  height:height
                                                               mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> tex = [v->device newTextureWithDescriptor:desc];
            [tex replaceRegion:MTLRegionMake2D(0, 0, w, height)
                   mipmapLevel:0
                     withBytes:rgba
                   bytesPerRow:w * 4];
            return draw(v, tex, NULL, NULL);
        }
    }
}

static int displayImage(TeleViewer *v, CVPixelBufferRef image) {
    CVMetalTextureRef wrapper = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, v->cache, image, NULL, MTLPixelFormatBGRA8Unorm,
                                                  CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image),
                                                  0, &wrapper))
        return TELE_HOST_ERR_IO;
    int result = draw(v, CVMetalTextureGetTexture(wrapper), wrapper, image);
    CFRelease(wrapper);
    return result;
}

static BOOL configureDecoder(TeleViewer *v, NSArray<NSData *> *sets, const TeleHostFrameMeta *meta) {
    BOOL hevc = meta->codec == TELE_CODEC_HEVC;
    const uint8_t *bytes[3];
    size_t sizes[3];
    for (NSUInteger i = 0; i < sets.count; i++) {
        bytes[i] = sets[i].bytes;
        sizes[i] = sets[i].length;
    }
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus err =
        hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, bytes, sizes, 4, NULL, &format)
             : CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, bytes, sizes, 4, &format);
    if (err) return NO;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format);
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    VTDecompressionSessionRef decoder = NULL;
    if (dims.width != (int32_t)meta->width || dims.height != (int32_t)meta->height ||
        VTDecompressionSessionCreate(NULL, format, NULL, (__bridge CFDictionaryRef)attrs, NULL, &decoder)) {
        CFRelease(format);
        return NO;
    }
    VTSessionSetProperty(decoder, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    if (v->decoder) {
        VTDecompressionSessionInvalidate(v->decoder);
        CFRelease(v->decoder);
        CFRelease(v->format);
    }
    v->decoder = decoder;
    v->format = format;
    return YES;
}

static int decode(TeleViewer *v, NSData *data, const TeleHostFrameMeta *meta) {
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(v->format);
    if (dims.width != (int32_t)meta->width || dims.height != (int32_t)meta->height) return TELE_HOST_ERR_ARG;
    CMBlockBufferRef block = NULL;
    size_t len = data.length;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, len, NULL, NULL, 0, len, 0, &block))
        return TELE_HOST_ERR_IO;
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake(meta->pts_us, 1000000), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    OSStatus err = CMBlockBufferReplaceDataBytes(data.bytes, block, 0, len);
    if (!err) err = CMSampleBufferCreateReady(NULL, block, v->format, 1, 1, &timing, 1, &len, &sample);
    CFRelease(block);
    if (err) return TELE_HOST_ERR_IO;
    __block int result = TELE_HOST_ERR_IO;
    // No asynchronous or temporal processing flags. Output completes before return.
    err = VTDecompressionSessionDecodeFrameWithOutputHandler(
        v->decoder, sample, 0, NULL,
        ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime pts, CMTime duration) {
            (void)flags;
            (void)pts;
            (void)duration;
            if (!status && image) result = displayImage(v, image);
        });
    CFRelease(sample);
    return err ? TELE_HOST_ERR_IO : result;
}

// Accept both 00 00 01 and 00 00 00 01. Strip trailing_zero_8bits before each prefix.
static size_t prefixAt(const uint8_t *p, size_t n, size_t from) {
    for (size_t i = from; i + 2 < n; i++)
        if (!p[i] && !p[i + 1] && p[i + 2] == 1) return i;
    return n;
}

static int present(TeleViewer *v, const TeleHostFrameMeta *m, const uint8_t *p, size_t n, BOOL simulated) {
    BOOL hevc = m->codec == TELE_CODEC_HEVC;
    size_t pos = prefixAt(p, n, 0);
    if (pos == n) return TELE_HOST_ERR_ARG;
    for (size_t i = 0; i < pos; i++)
        if (p[i]) return TELE_HOST_ERR_ARG;
    NSData *sets[3] = {nil};
    BOOL picture = NO, key = NO;
    NSMutableData *payload = simulated ? nil : [NSMutableData data];
    while (pos < n) {
        size_t start = pos + 3;
        pos = prefixAt(p, n, start);
        size_t end = pos;
        while (end > start && !p[end - 1])
            end--;
        if (end - start <= (hevc ? 2u : 1u) || (p[start] & 128)) return TELE_HOST_ERR_ARG;
        unsigned type = hevc ? (p[start] >> 1) & 63 : p[start] & 31;
        if (hevc ? (!(p[start + 1] & 7) || type > 40) : (!type || type > 23)) return TELE_HOST_ERR_ARG;
        if (hevc ? type >= 32 && type <= 34 : type == 7 || type == 8) {
            sets[type - (hevc ? 32 : 7)] = [NSData dataWithBytes:p + start length:end - start];
            continue;
        }
        picture |= hevc ? type <= 31 : type <= 5;
        key |= hevc ? type >= 16 && type <= 21 : type == 5;
        uint32_t length = CFSwapInt32HostToBig((uint32_t)(end - start));
        [payload appendBytes:&length length:4];
        [payload appendBytes:p + start length:end - start];
    }
    if (!picture || key != m->is_keyframe) return TELE_HOST_ERR_ARG;
    if (sets[0] || sets[1] || sets[2]) {
        if (!sets[0] || !sets[1] || (hevc && !sets[2])) return TELE_HOST_ERR_ARG;
        NSArray *params = [NSArray arrayWithObjects:sets count:hevc ? 3 : 2];
        if (v->codec != m->codec || ![params isEqual:v->parameters]) {
            if (!key || (!simulated && !configureDecoder(v, params, m))) return TELE_HOST_ERR_ARG;
            v->parameters = params;
            v->codec = m->codec;
        }
    }
    if (v->codec != m->codec) return TELE_HOST_ERR_ARG;
    return simulated ? 0 : decode(v, payload, m);
}

int32_t tele_host_viewer_present_encoded(uint32_t handle, uint32_t vid, const TeleHostFrameMeta *meta,
                                         const uint8_t *data, size_t len) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleViewer *v = lookupViewer(h->viewer, vid, NO);
    if (!v || !meta || !data || !len || len > INT32_MAX || len != meta->data_len ||
        !validSize(meta->width, meta->height) || meta->is_window > 1 || meta->pts_us > INT64_MAX ||
        (meta->codec != TELE_CODEC_HEVC && meta->codec != TELE_CODEC_H264))
        return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        @synchronized(v) {
            if (v->closed) return TELE_HOST_ERR_ARG;
            return present(v, meta, data, len, h->headless);
        }
    }
}
