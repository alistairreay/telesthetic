#import "host_mac_internal.h"

// Keep all headless clipboard traffic local, even when a pasteboard server is available.
@implementation TeleLocalPasteboard {
    NSMutableDictionary<NSString *, NSData *> *contents;
    NSInteger generation;
    NSString *localName;
}
- (instancetype)init {
    if ((self = [super init])) {
        contents = [NSMutableDictionary dictionary];
        localName = NSUUID.UUID.UUIDString;
    }
    return self;
}
- (NSPasteboardName)name {
    return localName;
}
- (oneway void)releaseGlobally {
}
- (NSInteger)changeCount {
    @synchronized(self) {
        return generation;
    }
}
- (NSInteger)clearContents {
    @synchronized(self) {
        [contents removeAllObjects];
        return ++generation;
    }
}
- (NSArray<NSPasteboardType> *)types {
    @synchronized(self) {
        return contents.allKeys;
    }
}
- (BOOL)setData:(NSData *)data forType:(NSPasteboardType)type {
    @synchronized(self) {
        contents[type] = [data copy];
        ++generation;
        return YES;
    }
}
- (NSData *)dataForType:(NSPasteboardType)type {
    @synchronized(self) {
        return contents[type];
    }
}
- (BOOL)setString:(NSString *)string forType:(NSPasteboardType)type {
    return [self setData:[string dataUsingEncoding:NSUTF8StringEncoding] forType:type];
}
- (NSString *)stringForType:(NSPasteboardType)type {
    NSData *data = [self dataForType:type];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
@end

@interface TeleDragView : NSView <NSDraggingSource>
@property(weak) NSMutableSet<NSWindow *> *sources;
@end

@implementation TeleDragView
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationCopy;
}
- (void)draggingSession:(NSDraggingSession *)session
           endedAtPoint:(NSPoint)point
              operation:(NSDragOperation)operation {
    NSWindow *window = self.window;
    [window orderOut:nil];
    if (window) [self.sources removeObject:window];
}
@end

void tele_mac_share_init(TeleMacHost *h) {
    h->share.pasteboard =
        h->headless ? [TeleLocalPasteboard new] : (id<TelePasteboard>)NSPasteboard.generalPasteboard;
    if (!h->headless) h->share.state = [NSMutableSet set];
}

void tele_mac_share_shutdown(TeleMacHost *h) {
    if (!h->headless)
        tele_mac_main(^{
            for (NSWindow *window in [h->share.state copy])
                [window orderOut:nil];
            h->share.state = nil;
        });
    h->share.pasteboard = nil;
}

static NSPasteboardType clipType(uint32_t format) {
    switch (format) {
    case TELE_CLIP_PNG:
        return NSPasteboardTypePNG;
    case TELE_CLIP_RTF:
        return NSPasteboardTypeRTF;
    case TELE_CLIP_HTML:
        return NSPasteboardTypeHTML;
    case TELE_CLIP_TEXT:
        return NSPasteboardTypeString;
    default:
        return nil;
    }
}

int32_t tele_host_clipboard_read(uint32_t handle, TeleHostClipMeta *meta, uint8_t *out, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!meta || (!out && cap)) return TELE_HOST_ERR_ARG;
    *meta = (TeleHostClipMeta){0};
    @autoreleasepool {
        id<TelePasteboard> board = h->share.pasteboard;
        if (!board) return TELE_HOST_ERR_IO;
        @synchronized(board) {
            @try {
                for (int attempt = 0; attempt < 2; ++attempt) {
                    NSInteger before = board.changeCount;
                    NSArray *types = board.types;
                    TeleHostClipMeta m = {.change_count = before,
                                          .is_private = tele_mac_pasteboard_types_are_private(types),
                                          .is_files = [types containsObject:NSPasteboardTypeFileURL]};
                    NSData *bytes = nil;
                    if (!m.is_private) {
                        for (unsigned f = TELE_CLIP_PNG; f >= TELE_CLIP_TEXT; --f) {
                            if (![types containsObject:clipType(f)]) continue;
                            bytes = [board dataForType:clipType(f)];
                            if (bytes) {
                                m.format = f;
                                break;
                            }
                        }
                    }
                    if (before != board.changeCount) continue;
                    if (bytes.length > UINT32_MAX) return TELE_HOST_ERR_IO;
                    m.data_len = (uint32_t)bytes.length;
                    *meta = m;
                    if (!out || !m.data_len) return 0;
                    if (cap < m.data_len || m.data_len > INT32_MAX) return TELE_HOST_ERR_ARG;
                    memcpy(out, bytes.bytes, m.data_len);
                    return (int32_t)m.data_len;
                }
                return TELE_HOST_ERR_BUSY;
            } @catch (NSException *exception) {
                return TELE_HOST_ERR_IO;
            }
        }
    }
}

int32_t tele_host_clipboard_write(uint32_t handle, uint32_t format, const uint8_t *marker, size_t markerLen,
                                  const uint8_t *data, size_t len) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if ((!marker && markerLen) || (!data && len) || len > INT32_MAX || markerLen > INT32_MAX ||
        !clipType(format))
        return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        id<TelePasteboard> board = h->share.pasteboard;
        if (!board) return TELE_HOST_ERR_IO;
        @synchronized(board) {
            @try {
                [board clearContents];
                if (marker && ![board setData:[NSData dataWithBytes:marker length:markerLen]
                                      forType:@"io.telesthetic.remote"])
                    return TELE_HOST_ERR_IO;
                return [board setData:[NSData dataWithBytes:data length:len] forType:clipType(format)]
                           ? TELE_HOST_OK
                           : TELE_HOST_ERR_IO;
            } @catch (NSException *exception) {
                return TELE_HOST_ERR_IO;
            }
        }
    }
}

int32_t tele_host_dnd_active_files(uint32_t handle, uint8_t *out, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out && cap) return TELE_HOST_ERR_ARG;
    if (h->headless || !cap) return 0;
    @autoreleasepool {
        @try {
            NSPasteboard *board = [NSPasteboard pasteboardWithName:NSPasteboardNameDrag];
            NSDictionary *options = @{NSPasteboardURLReadingFileURLsOnlyKey : @YES};
            size_t used = 0;
            for (NSURL *url in [board readObjectsForClasses:@[ NSURL.class ] options:options]) {
                const char *path = url.path.UTF8String;
                if (!path || !*path) continue;
                size_t n = strlen(path) + 1;
                if (n > MIN(cap, (size_t)INT32_MAX) - used) break;
                memcpy(out + used, path, n);
                used += n;
            }
            return (int32_t)used;
        } @catch (NSException *exception) {
            return 0;
        }
    }
}

static BOOL beginDrag(NSMutableSet *sources, int32_t x, int32_t y, NSArray *paths) {
    NSWindow *window = nil;
    @try {
        NSRect rect = NSMakeRect(x, CGDisplayBounds(CGMainDisplayID()).size.height - y - 1, 2, 2);
        window = [[NSPanel alloc]
            initWithContentRect:rect
                      styleMask:NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.opaque = NO;
        window.backgroundColor = NSColor.clearColor;
        window.ignoresMouseEvents = YES;
        window.hasShadow = NO;
        TeleDragView *view = [[TeleDragView alloc] initWithFrame:NSMakeRect(0, 0, 2, 2)];
        view.sources = sources;
        window.contentView = view;
        NSMutableArray *items = [NSMutableArray array];
        for (NSString *path in paths) {
            NSDraggingItem *item =
                [[NSDraggingItem alloc] initWithPasteboardWriter:[NSURL fileURLWithPath:path]];
            [item setDraggingFrame:NSMakeRect(-16, -15, 32, 32)
                          contents:[NSWorkspace.sharedWorkspace iconForFile:path]];
            [items addObject:item];
        }
        [sources addObject:window];
        [window orderFrontRegardless];
        NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
                                            location:NSMakePoint(0, 1)
                                       modifierFlags:0
                                           timestamp:NSProcessInfo.processInfo.systemUptime
                                        windowNumber:window.windowNumber
                                             context:nil
                                         eventNumber:0
                                          clickCount:1
                                            pressure:1];
        if ([view beginDraggingSessionWithItems:items event:event source:view]) return YES;
    } @catch (NSException *exception) {
    }
    [window orderOut:nil];
    if (window) [sources removeObject:window];
    return NO;
}

int32_t tele_host_dnd_begin_native_drag(uint32_t handle, int32_t x, int32_t y, const uint8_t *p, size_t n) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!p || !n || n > INT32_MAX) return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        NSMutableArray *paths = [NSMutableArray array];
        while (n) {
            const uint8_t *end = memchr(p, 0, n);
            size_t len = end ? (size_t)(end - p) : n;
            NSString *path = [[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding];
            if (!path.length) return TELE_HOST_ERR_ARG;
            [paths addObject:path];
            size_t consumed = len + (end != NULL);
            p += consumed;
            n -= consumed;
        }
        if (h->headless) return TELE_HOST_OK;
        __block BOOL started;
        tele_mac_main(^{
            started = beginDrag(h->share.state, x, y, paths);
        });
        return started ? TELE_HOST_OK : TELE_HOST_ERR_IO;
    }
}
