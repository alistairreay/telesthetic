#import "host_mac_internal.h"
#import <ApplicationServices/ApplicationServices.h>
#include <pthread.h>
#include <dlfcn.h>

@interface TeleInput : NSObject {
  @public
    os_unfair_lock queueLock;
    TeleHostInputEvent events[1024];
    unsigned head, count;
    pthread_t thread;
    dispatch_semaphore_t ready;
    CFRunLoopRef loop;
    CFMachPortRef tap;
    CGRect bounds[64];
    unsigned displays;
    int edges;
    uint64_t keys[4];
    uint8_t buttons;
    CGPoint cursor;
    BOOL hidden;
    NSMutableDictionary *parked;
    CGPoint press, current;
    CGRect initial;
    CGWindowID candidate;
    unsigned sequence;
    BOOL dragging;
}
@end
@implementation TeleInput
@end

void tele_mac_input_init(TeleMacHost *h) {
    h->input = [TeleInput new];
    h->input->parked = [NSMutableDictionary dictionary];
    if (!h->headless) {
        CGEventRef event = CGEventCreate(NULL);
        if (event) {
            h->input->cursor = CGEventGetLocation(event);
            CFRelease(event);
        }
    }
}

uint32_t tele_mac_input_caps(TeleMacHost *h) {
    if (h->headless) return 0;
    uint32_t caps = CGPreflightPostEventAccess() ? TELE_CAP_INPUT_EMULATE : 0;
    if (AXIsProcessTrusted()) caps |= TELE_CAP_INPUT_CAPTURE | TELE_CAP_TRACKPAD_GEST;
    return caps;
}

static NSArray *windows(CGWindowID wid) {
    CGWindowListOption options = wid ? kCGWindowListOptionIncludingWindow
                                     : kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;
    return CFBridgingRelease(CGWindowListCopyWindowInfo(options, wid));
}

static CGRect frame(NSDictionary *info) {
    CGRect r = CGRectZero;
    NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
    if (bounds) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &r);
    return r;
}

// Snapshot at press, off the event-tap thread. Reject late results after mouse-up.
static void snapshot(TeleInput *s, CGPoint point, unsigned sequence) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        for (NSDictionary *w in windows(0)) {
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue]) continue;
            CGRect r = frame(w);
            if (!CGRectContainsPoint(r, point)) continue;
            CGWindowID wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            os_unfair_lock_lock(&s->queueLock);
            if (sequence == s->sequence) {
                s->initial = r;
                s->candidate = wid;
            }
            os_unfair_lock_unlock(&s->queueLock);
            break;
        }
    });
}

static int32_t fixedPixel(double v) { return (int32_t)llround(fmax(INT32_MIN, fmin(INT32_MAX, v * 256))); }

static const int64_t marker = 0x54454c45494e;
static CGEventRef capture(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    (void)proxy;
    TeleInput *s = (__bridge TeleInput *)ctx;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(s->tap, true);
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == marker) return event;
    CGPoint p = CGEventGetLocation(event);
    TeleHostInputEvent e = {.timestamp_us = tele_mac_now_us(), .x = p.x, .y = p.y};
    switch ((unsigned)type) {
    case kCGEventMouseMoved:
    case kCGEventLeftMouseDragged:
    case kCGEventRightMouseDragged:
    case kCGEventOtherMouseDragged:
        e.kind = TELE_IN_POINTER_MOTION;
        e.dx = CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
        e.dy = CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
        break;
    case kCGEventLeftMouseDown:
    case kCGEventLeftMouseUp:
    case kCGEventRightMouseDown:
    case kCGEventRightMouseUp:
    case kCGEventOtherMouseDown:
    case kCGEventOtherMouseUp:
        e.kind = TELE_IN_BUTTON;
        e.code = CGEventGetIntegerValueField(event, kCGMouseEventButtonNumber);
        e.value =
            type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown;
        break;
    case kCGEventScrollWheel:
        e.kind = TELE_IN_SCROLL;
        e.x = fixedPixel(CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis2));
        e.y = fixedPixel(CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1));
        break;
    case kCGEventKeyDown:
    case kCGEventKeyUp:
    case kCGEventFlagsChanged: {
        e.kind = TELE_IN_KEY;
        e.code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        // Low bit is down. Preserve Quartz device-independent modifiers above bit 15.
        uint32_t flags = CGEventGetFlags(event);
        BOOL down = type == kCGEventKeyDown;
        if (type == kCGEventFlagsChanged) {
            static const unsigned masks[] = {8, 16, 2, 0, 32, 1, 4, 64, 8192};
            if (e.code == 57)
                down = !!(flags & kCGEventFlagMaskAlphaShift);
            else if (e.code == 63)
                down = !!(flags & kCGEventFlagMaskSecondaryFn);
            else if (e.code >= 54 && e.code <= 62)
                down = !!(flags & masks[e.code - 54]);
        }
        e.value = (flags & 0xffff0000u) | down;
        break;
    }
    default: {
        @autoreleasepool {
            NSEvent *n = [NSEvent eventWithCGEvent:event];
            e.kind = TELE_IN_GESTURE;
            e.code = n.type;
            e.value = n.phase;
            switch (n.type) {
            case NSEventTypeMagnify:
                e.dx = fixedPixel(n.magnification);
                break;
            case NSEventTypeRotate:
                e.dx = fixedPixel(n.rotation);
                break;
            case NSEventTypeSwipe:
                e.dx = fixedPixel(n.deltaX);
                e.dy = fixedPixel(n.deltaY);
                break;
            case NSEventTypeSmartMagnify:
            case NSEventTypeGesture:
                break;
            default:
                return event;
            }
        }
    }
    }
    os_unfair_lock_lock(&s->queueLock);
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp) {
        s->candidate = 0;
        s->dragging = NO;
        s->press = p;
        s->sequence++;
    }
    if (type == kCGEventLeftMouseDragged) {
        s->current = p;
        s->dragging = YES;
    }
    unsigned seq = s->sequence;
    int mask = s->edges;
    CGRect r = CGRectNull;
    if (mask && e.kind == TELE_IN_POINTER_MOTION) {
        CGPoint previous = CGPointMake(p.x - e.dx, p.y - e.dy);
        for (unsigned i = 0; i < s->displays; i++) {
            if (CGRectContainsPoint(s->bounds[i], previous)) {
                r = s->bounds[i];
                break;
            }
            if (CGRectContainsPoint(s->bounds[i], p)) r = s->bounds[i];
        }
    }
    if (s->count == 1024) {
        s->head = (s->head + 1) % 1024;
        s->count--;
    }
    s->events[(s->head + s->count++) % 1024] = e;
    os_unfair_lock_unlock(&s->queueLock);
    if (type == kCGEventLeftMouseDown) snapshot(s, p, seq);
    if (!CGRectIsNull(r)) {
        if (mask & 1) p.x = MAX(p.x, CGRectGetMinX(r));
        if (mask & 2) p.x = MIN(p.x, CGRectGetMaxX(r) - 1);
        if (mask & 4) p.y = MAX(p.y, CGRectGetMinY(r));
        if (mask & 8) p.y = MIN(p.y, CGRectGetMaxY(r) - 1);
        CGEventSetLocation(event, p);
    }
    return event;
}

static void *runTap(void *ctx) {
    @autoreleasepool {
        TeleInput *s = (__bridge TeleInput *)ctx;
        CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, s->tap, 0);
        if (!source) {
            dispatch_semaphore_signal(s->ready);
            return NULL;
        }
        s->loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        CFRunLoopAddSource(s->loop, source, kCFRunLoopDefaultMode);
        CFRelease(source);
        CGEventTapEnable(s->tap, true);
        dispatch_semaphore_signal(s->ready);
        CFRunLoopRun();
    }
    return NULL;
}

static void stopTap(TeleInput *s) {
    if (s->tap) {
        CFRunLoopPerformBlock(s->loop, kCFRunLoopDefaultMode, ^{
            CFRunLoopStop(CFRunLoopGetCurrent());
        });
        CFRunLoopWakeUp(s->loop);
        pthread_join(s->thread, NULL);
        CFRelease(s->loop);
        s->loop = NULL;
        CFMachPortInvalidate(s->tap);
        CFRelease(s->tap);
        s->tap = NULL;
    }
    os_unfair_lock_lock(&s->queueLock);
    s->count = 0;
    s->sequence++;
    s->dragging = NO;
    os_unfair_lock_unlock(&s->queueLock);
}

static int startTap(TeleInput *s) {
    CGEventMask mask = 0;
    for (unsigned i = 1; i <= 13; i++)
        if (i != 8 && i != 9) mask |= CGEventMaskBit(i);
    unsigned extra[] = {kCGEventScrollWheel,       kCGEventOtherMouseDown,  kCGEventOtherMouseUp,
                        kCGEventOtherMouseDragged, NSEventTypeGesture,      NSEventTypeMagnify,
                        NSEventTypeRotate,         NSEventTypeSmartMagnify, NSEventTypeSwipe};
    for (unsigned i = 0; i < sizeof(extra) / sizeof(*extra); i++)
        mask |= CGEventMaskBit(extra[i]);
    for (int i = 0; i < 2 && !s->tap; i++)
        s->tap = CGEventTapCreate(i ? kCGSessionEventTap : kCGHIDEventTap, kCGHeadInsertEventTap,
                                  kCGEventTapOptionDefault, mask, capture, (__bridge void *)s);
    if (!s->tap) return TELE_HOST_ERR_PERM;
    s->ready = dispatch_semaphore_create(0);
    if (pthread_create(&s->thread, NULL, runTap, (__bridge void *)s)) {
        CFRelease(s->tap);
        s->tap = NULL;
        return TELE_HOST_ERR_IO;
    }
    dispatch_semaphore_wait(s->ready, DISPATCH_TIME_FOREVER);
    if (!s->loop) {
        pthread_join(s->thread, NULL);
        CFRelease(s->tap);
        s->tap = NULL;
        return TELE_HOST_ERR_IO;
    }
    return 0;
}

int32_t tele_host_input_set_capture(uint32_t handle, uint8_t active, int32_t mask) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleInput *s = h->input;
    @synchronized(s) {
        if (!active) {
            stopTap(s);
            return 0;
        }
        if (h->headless) return 0;
        CGDirectDisplayID ids[64];
        uint32_t count = 0;
        CGRect bounds[64];
        if (mask && CGGetActiveDisplayList(64, ids, &count)) return TELE_HOST_ERR_IO;
        for (unsigned i = 0; i < count; i++)
            bounds[i] = CGDisplayBounds(ids[i]);
        os_unfair_lock_lock(&s->queueLock);
        memcpy(s->bounds, bounds, count * sizeof(CGRect));
        s->displays = count;
        s->edges = mask;
        os_unfair_lock_unlock(&s->queueLock);
        return s->tap ? 0 : startTap(s);
    }
}

int32_t tele_host_input_poll(uint32_t handle, TeleHostInputEvent *out, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out && cap) return TELE_HOST_ERR_ARG;
    TeleInput *s = h->input;
    os_unfair_lock_lock(&s->queueLock);
    unsigned n = MIN(cap, s->count);
    for (unsigned i = 0; i < n; i++)
        out[i] = s->events[(s->head + i) % 1024];
    s->head = (s->head + n) % 1024;
    s->count -= n;
    os_unfair_lock_unlock(&s->queueLock);
    return n;
}

static id attribute(AXUIElementRef elem, CFStringRef name) {
    CFTypeRef result = NULL;
    AXUIElementCopyAttributeValue(elem, name, &result);
    return CFBridgingRelease(result);
}

static id matchWindow(NSDictionary *info) {
    pid_t pid = [info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
    CGWindowID wid = [info[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
    if (!pid || !wid || !AXIsProcessTrusted()) return nil;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    NSArray *list = attribute(app, kAXWindowsAttribute);
    CFRelease(app);
    AXError (*getID)(AXUIElementRef, CGWindowID *) = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
    CGRect r = frame(info);
    id match = nil;
    for (id item in list) {
        AXUIElementRef elem = (__bridge AXUIElementRef)item;
        CGWindowID actual = 0;
        if (getID && getID(elem, &actual) == kAXErrorSuccess && actual) {
            if (actual == wid) return item;
            continue;
        }
        id pos = attribute(elem, kAXPositionAttribute), size = attribute(elem, kAXSizeAttribute);
        CGRect a;
        if (pos && size && AXValueGetValue((__bridge AXValueRef)pos, kAXValueCGPointType, &a.origin) &&
            AXValueGetValue((__bridge AXValueRef)size, kAXValueCGSizeType, &a.size) &&
            CGRectEqualToRect(r, a)) {
            if (match) return nil;
            match = item;
        }
    }
    return match;
}

int32_t tele_host_active_drag_window(uint32_t handle, TeleHostWindowInfo *out, uint8_t *title, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out || (!title && cap)) return TELE_HOST_ERR_ARG;
    *out = (TeleHostWindowInfo){0};
    if (cap) title[0] = 0;
    if (h->headless) return 0;
    TeleInput *s = h->input;
    os_unfair_lock_lock(&s->queueLock);
    CGWindowID wid = s->dragging ? s->candidate : 0;
    CGRect initial = s->initial;
    CGPoint a = s->press, b = s->current;
    unsigned seq = s->sequence;
    os_unfair_lock_unlock(&s->queueLock);
    if (!wid) return 0;
    @autoreleasepool {
        NSDictionary *info = windows(wid).firstObject;
        CGRect r = frame(info);
        double dx = r.origin.x - initial.origin.x, dy = r.origin.y - initial.origin.y;
        if (hypot(dx, dy) < 2 || fabs(dx - b.x + a.x) > 32 || fabs(dy - b.y + a.y) > 32 ||
            !CGSizeEqualToSize(initial.size, r.size))
            return 0;
        id item = matchWindow(info);
        if (!item) return 0;
        AXUIElementRef elem = (__bridge AXUIElementRef)item;
        NSString *name = attribute(elem, kAXTitleAttribute) ?: info[(__bridge NSString *)kCGWindowName];
        BOOL focused = [attribute(elem, kAXFocusedAttribute) boolValue];
        os_unfair_lock_lock(&s->queueLock);
        BOOL valid = s->sequence == seq;
        os_unfair_lock_unlock(&s->queueLock);
        if (!valid || !CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, 0)) return 0;
        *out = (TeleHostWindowInfo){.window_id = wid,
                                    .x = r.origin.x,
                                    .y = r.origin.y,
                                    .width = r.size.width,
                                    .height = r.size.height,
                                    .flags = 2u | focused,
                                    .pid = [info[(__bridge NSString *)kCGWindowOwnerPID] unsignedIntValue]};
        if (cap && name) {
            NSUInteger n = 0;
            [name getBytes:title
                     maxLength:cap - 1
                    usedLength:&n
                      encoding:NSUTF8StringEncoding
                       options:0
                         range:NSMakeRange(0, name.length)
                remainingRange:NULL];
            title[n] = 0;
        }
        return 1;
    }
}

int32_t tele_host_park_window(uint32_t handle, uint32_t wid, uint8_t park, int32_t x, int32_t y) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!wid) return TELE_HOST_ERR_ARG;
    TeleInput *s = h->input;
    @autoreleasepool {
        @synchronized(s) {
            CGPoint p = CGPointMake(x, y);
            if (h->headless) {
                if (park && s->parked.count >= 256 && !s->parked[@(wid)]) return TELE_HOST_ERR_BUSY;
                if (park)
                    s->parked[@(wid)] = [NSValue valueWithPoint:p];
                else
                    [s->parked removeObjectForKey:@(wid)];
                return 0;
            }
            if (!AXIsProcessTrusted()) return TELE_HOST_ERR_PERM;
            NSDictionary *info = windows(wid).firstObject;
            id item = matchWindow(info);
            if (!item) return TELE_HOST_ERR_ARG;
            if (park) {
                CGDirectDisplayID ids[64];
                uint32_t n = 0;
                if (CGGetActiveDisplayList(64, ids, &n)) return TELE_HOST_ERR_IO;
                p = frame(info).origin;
                for (unsigned i = 0; i < n; i++)
                    p.x = MAX(p.x, CGRectGetMaxX(CGDisplayBounds(ids[i])) + 1);
            }
            AXValueRef pos = AXValueCreate(kAXValueCGPointType, &p);
            if (!pos) return TELE_HOST_ERR_IO;
            AXError err =
                AXUIElementSetAttributeValue((__bridge AXUIElementRef)item, kAXPositionAttribute, pos);
            CFRelease(pos);
            return err ? TELE_HOST_ERR_IO : 0;
        }
    }
}

static int inject(TeleMacHost *h, const TeleHostInputEvent *e) {
    TeleInput *s = h->input;
    BOOL down = e->value & 1;
    CGEventRef event = NULL;
    CGPoint p = s->cursor;
    if (!h->headless && !CGPreflightPostEventAccess()) return TELE_HOST_ERR_PERM;
    switch (e->kind) {
    case TELE_IN_KEY:
        if (e->code >= 256) return TELE_HOST_ERR_ARG;
        if (!h->headless) {
            event = CGEventCreateKeyboardEvent(NULL, e->code, down);
            if (event) CGEventSetFlags(event, e->value & 0xffff0000u);
        }
        break;
    case TELE_IN_SCROLL:
        if (!h->headless) {
            event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, (int)round(e->y / 256.),
                                                  (int)round(e->x / 256.));
            if (event) {
                CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
                CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1, e->y / 256.);
                CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2, e->x / 256.);
            }
        }
        break;
    case TELE_IN_BUTTON:
    case TELE_IN_POINTER_ABS:
    case TELE_IN_POINTER_MOTION: {
        CGEventType type = kCGEventMouseMoved;
        unsigned button = s->buttons ? __builtin_ctz(s->buttons) : 0;
        if (e->kind == TELE_IN_BUTTON) {
            if (e->code > 7) return TELE_HOST_ERR_ARG;
            button = e->code;
            type = button == 0   ? kCGEventLeftMouseDown
                   : button == 1 ? kCGEventRightMouseDown
                                 : kCGEventOtherMouseDown;
            if (!down) type++;
        } else {
            if (e->kind == TELE_IN_POINTER_ABS)
                p = CGPointMake(e->x, e->y);
            else
                p = CGPointMake(p.x + e->dx, p.y + e->dy);
            if (s->buttons)
                type = button == 0   ? kCGEventLeftMouseDragged
                       : button == 1 ? kCGEventRightMouseDragged
                                     : kCGEventOtherMouseDragged;
        }
        if (!h->headless) event = CGEventCreateMouseEvent(NULL, type, p, button);
        break;
    }
    default:
        return TELE_HOST_ERR_UNSUP;
    }
    if (!h->headless) {
        if (!event) return TELE_HOST_ERR_IO;
        CGEventSetIntegerValueField(event, kCGEventSourceUserData, marker);
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
    s->cursor = p;
    if (e->kind == TELE_IN_KEY) {
        uint64_t bit = UINT64_C(1) << (e->code % 64);
        if (down)
            s->keys[e->code / 64] |= bit;
        else
            s->keys[e->code / 64] &= ~bit;
    } else if (e->kind == TELE_IN_BUTTON) {
        if (down)
            s->buttons |= 1u << e->code;
        else
            s->buttons &= ~(1u << e->code);
    }
    return 0;
}

int32_t tele_host_input_inject(uint32_t handle, const TeleHostInputEvent *ev) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!ev) return TELE_HOST_ERR_ARG;
    @synchronized(h->input) {
        return inject(h, ev);
    }
}

static int releaseAll(TeleMacHost *h) {
    TeleInput *s = h->input;
    int result = 0;
    for (unsigned i = 0; i < 264; i++) {
        BOOL pressed =
            i < 256 ? !!(s->keys[i / 64] & (UINT64_C(1) << (i % 64))) : !!(s->buttons & (1u << (i - 256)));
        if (!pressed) continue;
        TeleHostInputEvent e = {.kind = i < 256 ? TELE_IN_KEY : TELE_IN_BUTTON, .code = i % 256};
        int err = inject(h, &e);
        if (err) result = err;
    }
    return result;
}

int32_t tele_host_input_release_all(uint32_t handle) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    @synchronized(h->input) {
        return releaseAll(h);
    }
}

int32_t tele_host_cursor_warp(uint32_t handle, int32_t x, int32_t y, uint8_t visible) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    TeleInput *s = h->input;
    @synchronized(s) {
        CGPoint p = CGPointMake(x, y);
        if (!h->headless && CGWarpMouseCursorPosition(p)) return TELE_HOST_ERR_IO;
        s->cursor = p;
        if (!h->headless && s->hidden == !!visible) {
            CGError err =
                visible ? CGDisplayShowCursor(CGMainDisplayID()) : CGDisplayHideCursor(CGMainDisplayID());
            if (err) return TELE_HOST_ERR_IO;
        }
        s->hidden = !visible;
        return 0;
    }
}

void tele_mac_input_shutdown(TeleMacHost *h) {
    TeleInput *s = h->input;
    stopTap(s);
    releaseAll(h);
    if (s->hidden && !h->headless) CGDisplayShowCursor(CGMainDisplayID());
    h->input = nil;
}
