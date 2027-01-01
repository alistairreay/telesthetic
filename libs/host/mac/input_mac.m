#import "gesture_mac.h"
#import "host_mac_internal.h"
#import "keymap_mac.h"
#import <ApplicationServices/ApplicationServices.h>
#include <math.h>
#include <pthread.h>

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
    BOOL headless;
    BOOL suppress;
    BOOL dissociated;
    BOOL hidden;
    BOOL fnDown;
    uint64_t keys[4];
    uint8_t buttons;
    uint64_t localKeys[2];
    uint8_t localButtons;
    CGPoint cursor;
    CGPoint anchor;
    uint64_t lastHealUs;
    unsigned healCount;
    BOOL healPending;
    TeleGestureState swipe;
    id spaceObserver;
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

static void enqueueEventLocked(TeleInput *s, TeleHostInputEvent e) {
    if (s->count == 1024) {
        s->head = (s->head + 1) % 1024;
        s->count--;
    }
    s->events[(s->head + s->count++) % 1024] = e;
}

static void restoreCursorStateLocked(TeleInput *s, BOOL headless) {
    if (headless) {
        s->dissociated = NO;
        s->hidden = NO;
        return;
    }
    if (s->dissociated) {
        CGAssociateMouseAndMouseCursorPosition(true);
        s->dissociated = NO;
        tele_mac_cursor_guard_delta(-1);
    }
    if (s->hidden) {
        (void)tele_mac_cursor_show_all();
        s->hidden = NO;
    }
}

static void healSuppressedCursorLocked(TeleInput *s, BOOL forceWarp) {
    os_unfair_lock_lock(&s->queueLock);
    BOOL active = s->suppress;
    CGPoint anchor = s->anchor;
    s->healPending = NO;
    s->lastHealUs = tele_mac_now_us();
    os_unfair_lock_unlock(&s->queueLock);
    if (!active) return;
    if (s->headless) {
        os_unfair_lock_lock(&s->queueLock);
        s->healCount++;
        os_unfair_lock_unlock(&s->queueLock);
        return;
    }
    BOOL vis = tele_mac_cursor_is_visible() != 0;
    if (!forceWarp && !vis) return;
    os_unfair_lock_lock(&s->queueLock);
    s->healCount++;
    os_unfair_lock_unlock(&s->queueLock);
    if (s->displays > 0 && !CGWarpMouseCursorPosition(anchor)) s->cursor = anchor;
    CGAssociateMouseAndMouseCursorPosition(false);
    if (!s->dissociated) {
        s->dissociated = YES;
        tele_mac_cursor_guard_delta(1);
    }
    if (vis) {
        CGDisplayHideCursor(CGMainDisplayID());
        s->hidden = YES;
    }
}

static void scheduleHeal(TeleInput *s, BOOL forceWarp) {
    if (s->headless) return;
    __weak TeleInput *ws = s;
    dispatch_async(dispatch_get_main_queue(), ^{
        TeleInput *strong = ws;
        if (!strong) return;
        @synchronized(strong) {
            healSuppressedCursorLocked(strong, forceWarp);
        }
    });
}

static void applySuppressLocked(TeleInput *s, BOOL headless, BOOL want) {
    if (!want) {
        os_unfair_lock_lock(&s->queueLock);
        s->suppress = NO;
        s->swipe = (TeleGestureState){0};
        s->healPending = NO;
        os_unfair_lock_unlock(&s->queueLock);
        restoreCursorStateLocked(s, headless);
        return;
    }
    if (s->suppress) {
        if (!headless) healSuppressedCursorLocked(s, NO);
        return;
    }
    CGPoint anchor = s->cursor;
    if (!headless) {
        CGEventRef cur = CGEventCreate(NULL);
        if (cur) {
            anchor = CGEventGetLocation(cur);
            CFRelease(cur);
        }
        if (s->displays > 0) anchor = tele_mac_clamp_anchor(anchor, s->bounds, s->displays);
    }
    os_unfair_lock_lock(&s->queueLock);
    s->suppress = YES;
    s->anchor = anchor;
    s->dragging = NO;
    s->candidate = 0;
    s->sequence++;
    s->swipe = (TeleGestureState){0};
    s->healPending = NO;
    s->lastHealUs = tele_mac_now_us();
    os_unfair_lock_unlock(&s->queueLock);
    if (!headless) {
        if (s->displays > 0 && !CGWarpMouseCursorPosition(anchor)) s->cursor = anchor;
        CGAssociateMouseAndMouseCursorPosition(false);
        if (!s->dissociated) {
            s->dissociated = YES;
            tele_mac_cursor_guard_delta(1);
        }
        if (!s->hidden || tele_mac_cursor_is_visible()) {
            CGDisplayHideCursor(CGMainDisplayID());
            s->hidden = YES;
        }
    }
}

void tele_mac_input_init(TeleMacHost *h) {
    h->input = [TeleInput new];
    h->input->headless = !!h->headless;
    h->input->parked = [NSMutableDictionary dictionary];
    if (!h->headless) {
        CGEventRef event = CGEventCreate(NULL);
        if (event) {
            h->input->cursor = CGEventGetLocation(event);
            CFRelease(event);
        }
        __weak TeleInput *ws = h->input;
        h->input->spaceObserver = [[NSWorkspace sharedWorkspace].notificationCenter
            addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        TeleInput *strong = ws;
                        if (!strong) return;
                        @synchronized(strong) {
                            healSuppressedCursorLocked(strong, YES);
                        }
                    }];
    }
}

uint32_t tele_mac_input_caps(TeleMacHost *h) {
    if (h->headless) return 0;
    uint32_t caps = CGPreflightPostEventAccess() ? TELE_CAP_INPUT_EMULATE : 0;
    if (AXIsProcessTrusted()) caps |= TELE_CAP_INPUT_CAPTURE | TELE_CAP_TRACKPAD_GEST;
    return caps;
}

// Snapshot at press, off the event-tap thread. Reject late results after mouse-up.
static void snapshot(TeleInput *s, CGPoint point, unsigned sequence) {
    if (s->headless) return;
    __weak TeleInput *ws = s;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        TeleInput *strong = ws;
        if (!strong) return;
        for (NSDictionary *w in tele_mac_windows(0)) {
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue]) continue;
            CGRect r = tele_mac_window_frame(w);
            if (!CGRectContainsPoint(r, point)) continue;
            CGWindowID wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            os_unfair_lock_lock(&strong->queueLock);
            if (sequence == strong->sequence) {
                strong->initial = r;
                strong->candidate = wid;
            }
            os_unfair_lock_unlock(&strong->queueLock);
            break;
        }
    });
}

static const int64_t marker = 0x54454c45494e;
static CGEventRef capture(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    (void)proxy;
    TeleInput *s = (__bridge TeleInput *)ctx;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (s->tap) CGEventTapEnable(s->tap, true);
        BOOL disabled = !s->tap || !CGEventTapIsEnabled(s->tap);
        BOOL wasSuppressed = NO;
        if (disabled) {
            os_unfair_lock_lock(&s->queueLock);
            wasSuppressed = s->suppress;
            if (wasSuppressed) {
                s->suppress = NO;
                s->dragging = NO;
                s->candidate = 0;
                s->sequence++;
                s->swipe = (TeleGestureState){0};
                enqueueEventLocked(
                    s, (TeleHostInputEvent){.kind = TELE_IN_RECLAIM, .timestamp_us = tele_mac_now_us()});
            }
            os_unfair_lock_unlock(&s->queueLock);
        }
        if (wasSuppressed && !s->headless) {
            __weak TeleInput *ws = s;
            dispatch_async(dispatch_get_main_queue(), ^{
                TeleInput *strong = ws;
                if (!strong) return;
                @synchronized(strong) {
                    restoreCursorStateLocked(strong, strong->headless);
                }
            });
        }
        return event;
    }
    if (!event) return NULL;
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == marker) return event;
    os_unfair_lock_lock(&s->queueLock);
    BOOL suppressed = s->suppress;
    os_unfair_lock_unlock(&s->queueLock);
    unsigned t = (unsigned)type;
    if (!tele_mac_is_standard_event(t)) {
        if (!suppressed) return event;
        if (t != 29u && t != 30u && t != 31u) return NULL;
        uint64_t gNow = tele_mac_now_us();
        TeleParsedGesture g = tele_mac_parse_gesture(type, event, gNow);
        TeleHostInputEvent ge = {0};
        BOOL gestureEnded = NO, stillSup = NO;
        os_unfair_lock_lock(&s->queueLock);
        stillSup = s->suppress;
        if (stillSup) {
            if (tele_mac_accumulate_gesture(&s->swipe, &g, gNow, &ge, &gestureEnded)) enqueueEventLocked(s, ge);
            if (gestureEnded) {
                s->lastHealUs = gNow;
                if (s->headless) s->healCount++;
                else s->healPending = YES;
            }
        }
        os_unfair_lock_unlock(&s->queueLock);
        if (!stillSup) return event;
        if (gestureEnded && !s->headless) scheduleHeal(s, YES);
        return NULL;
    }
    uint64_t nowUs = tele_mac_now_us();
    CGPoint p = CGEventGetLocation(event);
    TeleHostInputEvent e = {
        .timestamp_us = nowUs, .x = (int32_t)floor(p.x), .y = (int32_t)floor(p.y)};
    uint16_t rawVk = UINT16_MAX;
    BOOL keyDown = NO, capsTap = NO;
    switch (t) {
    case kCGEventMouseMoved:
    case kCGEventLeftMouseDragged:
    case kCGEventRightMouseDragged:
    case kCGEventOtherMouseDragged:
        e.kind = TELE_IN_POINTER_MOTION;
        e.dx = (int32_t)CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
        e.dy = (int32_t)CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
        break;
    case kCGEventLeftMouseDown:
    case kCGEventLeftMouseUp:
    case kCGEventRightMouseDown:
    case kCGEventRightMouseUp:
    case kCGEventOtherMouseDown:
    case kCGEventOtherMouseUp:
        e.kind = TELE_IN_BUTTON;
        e.code = (uint32_t)CGEventGetIntegerValueField(event, kCGMouseEventButtonNumber);
        e.value =
            type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown;
        break;
    case kCGEventScrollWheel:
        e.kind = TELE_IN_SCROLL;
        e.x = tele_mac_fixed_px(CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis2));
        e.y = tele_mac_fixed_px(CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1));
        break;
    case kCGEventKeyDown:
    case kCGEventKeyUp:
    case kCGEventFlagsChanged: {
        uint16_t vk = (uint16_t)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        uint32_t evdev = tele_mac_vk_to_evdev(vk);
        if (!evdev) return suppressed ? NULL : event;
        rawVk = vk;
        e.kind = TELE_IN_KEY;
        e.code = evdev;
        // Low bit is down. Compute from raw vk before evdev translation; preserve Quartz modifiers above bit 15.
        uint32_t flags = (uint32_t)CGEventGetFlags(event);
        BOOL down = type == kCGEventKeyDown;
        if (type == kCGEventFlagsChanged) {
            // vk 54..62: RCmd(16), LCmd(8), LShift(2), Caps(0), LOpt(32), LCtrl(1), RShift(4), ROpt(64), RCtrl(8192)
            static const unsigned masks[] = {16, 8, 2, 0, 32, 1, 4, 64, 8192};
            if (vk == 57) {
                capsTap = YES;
                down = YES;
            } else if (vk == 63) {
                down = !!(flags & kCGEventFlagMaskSecondaryFn);
            } else if (vk >= 54 && vk <= 62) {
                down = !!(flags & masks[vk - 54]);
            }
        }
        keyDown = down;
        e.value = (flags & 0xffff0000u) | (uint32_t)down;
        break;
    }
    default:
        return suppressed ? NULL : event;
    }
    BOOL passThroughLocalUp = NO, triggerHeal = NO, forceHeal = NO;
    os_unfair_lock_lock(&s->queueLock);
    suppressed = s->suppress;
    if (!suppressed) {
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
        if (e.kind == TELE_IN_BUTTON && e.code < 8) {
            if (e.value) s->localButtons |= (uint8_t)(1u << e.code);
            else s->localButtons &= (uint8_t)~(1u << e.code);
        } else if (e.kind == TELE_IN_KEY && rawVk < 128 && !capsTap) {
            uint64_t bit = UINT64_C(1) << (rawVk % 64);
            if (keyDown) s->localKeys[rawVk / 64] |= bit;
            else s->localKeys[rawVk / 64] &= ~bit;
        }
    } else {
        if (e.kind == TELE_IN_BUTTON && !e.value && e.code < 8 && (s->localButtons & (1u << e.code))) {
            s->localButtons &= (uint8_t)~(1u << e.code);
            passThroughLocalUp = YES;
        } else if (e.kind == TELE_IN_KEY && !keyDown && !capsTap && rawVk < 128 &&
                   (s->localKeys[rawVk / 64] & (UINT64_C(1) << (rawVk % 64)))) {
            s->localKeys[rawVk / 64] &= ~(UINT64_C(1) << (rawVk % 64));
            passThroughLocalUp = YES;
        } else if (e.kind == TELE_IN_POINTER_MOTION) {
            BOOL drifted = fabs(p.x - s->anchor.x) > 1.5 || fabs(p.y - s->anchor.y) > 1.5;
            uint64_t elapsed = nowUs >= s->lastHealUs ? nowUs - s->lastHealUs : 0;
            if (drifted && (elapsed >= 50000ULL || !s->healPending)) {
                triggerHeal = YES;
                forceHeal = YES;
            } else if (!s->healPending && elapsed >= 120000ULL) {
                triggerHeal = YES;
            }
            if (triggerHeal) {
                s->lastHealUs = nowUs;
                if (s->headless) {
                    if (forceHeal) s->healCount++;
                } else {
                    s->healPending = YES;
                }
            }
        }
    }
    unsigned seq = s->sequence;
    int mask = suppressed ? 0 : (s->edges & 0xF);
    CGRect r = CGRectNull;
    BOOL insideAny = NO;
    if (mask && e.kind == TELE_IN_POINTER_MOTION) {
        CGPoint previous = CGPointMake(p.x - e.dx, p.y - e.dy);
        for (unsigned i = 0; i < s->displays; i++) {
            if (CGRectContainsPoint(s->bounds[i], p)) {
                insideAny = YES;
                if (CGRectIsNull(r)) r = s->bounds[i];
            }
            if (CGRectContainsPoint(s->bounds[i], previous)) r = s->bounds[i];
        }
    }
    enqueueEventLocked(s, e);
    if (capsTap) {
        TeleHostInputEvent release = e;
        release.value &= ~1u;
        enqueueEventLocked(s, release);
    }
    os_unfair_lock_unlock(&s->queueLock);
    if (suppressed) {
        if (triggerHeal && !s->headless) scheduleHeal(s, forceHeal);
        return passThroughLocalUp ? event : NULL;
    }
    if (type == kCGEventLeftMouseDown) snapshot(s, p, seq);
    if (!CGRectIsNull(r) && !insideAny) {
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

static void stopTap(TeleInput *s, BOOL headless) {
    applySuppressLocked(s, headless, NO);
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
    s->localButtons = 0;
    memset(s->localKeys, 0, sizeof(s->localKeys));
    os_unfair_lock_unlock(&s->queueLock);
}

static int startTap(TeleInput *s) {
    /* Subscribe to all events so private DockControl (30) / Swipe (31) / SmartMagnify (32) gestures are intercepted. */
    for (int i = 0; i < 2 && !s->tap; i++)
        s->tap = CGEventTapCreate(i ? kCGSessionEventTap : kCGHIDEventTap, kCGHeadInsertEventTap,
                                  kCGEventTapOptionDefault, kCGEventMaskForAllEvents, capture,
                                  (__bridge void *)s);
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
            stopTap(s, h->headless);
            return 0;
        }
        BOOL wantSuppress = (mask & TELE_CAPTURE_SUPPRESS) != 0;
        int edgeMask = mask & 0xF;
        // Always release suppression before any fallible display or tap operation.
        if (!wantSuppress) applySuppressLocked(s, h->headless, NO);
        if (h->headless) {
            os_unfair_lock_lock(&s->queueLock);
            s->edges = edgeMask;
            os_unfair_lock_unlock(&s->queueLock);
            if (wantSuppress) applySuppressLocked(s, YES, YES);
            return 0;
        }
        CGDirectDisplayID ids[64];
        uint32_t count = 0;
        CGRect bounds[64];
        if ((edgeMask || wantSuppress) && CGGetActiveDisplayList(64, ids, &count)) return TELE_HOST_ERR_IO;
        for (unsigned i = 0; i < count; i++)
            bounds[i] = CGDisplayBounds(ids[i]);
        os_unfair_lock_lock(&s->queueLock);
        memcpy(s->bounds, bounds, count * sizeof(CGRect));
        s->displays = count;
        s->edges = edgeMask;
        os_unfair_lock_unlock(&s->queueLock);
        int rc = s->tap ? 0 : startTap(s);
        if (rc) {
            applySuppressLocked(s, NO, NO);
            return rc;
        }
        if (wantSuppress) applySuppressLocked(s, NO, YES);
        return 0;
    }
}

CGEventRef tele_mac_input_filter_event(TeleMacHost *h, CGEventType type, CGEventRef event) {
    if (!h || !h->input || !event) return event;
    return capture(NULL, type, event, (__bridge void *)h->input);
}

void tele_mac_input_debug_state(TeleMacHost *h, uint8_t *suppress, uint8_t *dissociated, uint8_t *hidden) {
    if (!h || !h->input) return;
    TeleInput *s = h->input;
    @synchronized(s) {
        os_unfair_lock_lock(&s->queueLock);
        if (suppress) *suppress = s->suppress ? 1 : 0;
        os_unfair_lock_unlock(&s->queueLock);
        if (dissociated) *dissociated = s->dissociated ? 1 : 0;
        if (hidden) *hidden = s->hidden ? 1 : 0;
    }
}

void tele_mac_input_debug_heal(TeleMacHost *h, unsigned *heal_count, double *anchor_x, double *anchor_y) {
    if (!h || !h->input) return;
    TeleInput *s = h->input;
    os_unfair_lock_lock(&s->queueLock);
    if (heal_count) *heal_count = s->healCount;
    if (anchor_x) *anchor_x = s->anchor.x;
    if (anchor_y) *anchor_y = s->anchor.y;
    os_unfair_lock_unlock(&s->queueLock);
}

void tele_mac_input_set_suppress_state(TeleMacHost *h, uint8_t suppress) {
    if (!h || !h->input) return;
    TeleInput *s = h->input;
    @synchronized(s) {
        applySuppressLocked(s, h->headless, !!suppress);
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
        if (!tele_mac_ax_drag_window(wid, initial, a, b, out, title, cap)) return 0;
        os_unfair_lock_lock(&s->queueLock);
        BOOL valid = s->sequence == seq;
        os_unfair_lock_unlock(&s->queueLock);
        if (!valid || !CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, 0)) {
            *out = (TeleHostWindowInfo){0};
            if (cap) title[0] = 0;
            return 0;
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
            if (!h->headless) return tele_mac_ax_park_window(wid, park, p);
            if (park && s->parked.count >= 256 && !s->parked[@(wid)]) return TELE_HOST_ERR_BUSY;
            if (park) s->parked[@(wid)] = [NSValue valueWithPoint:p];
            else [s->parked removeObjectForKey:@(wid)];
            return 0;
        }
    }
}

static int inject(TeleMacHost *h, const TeleHostInputEvent *e) {
    TeleInput *s = h->input;
    CGPoint p = s->cursor;
    int rc = tele_mac_post_input_event(e, &p, s->buttons, h->headless, marker);
    if (rc) return rc;
    BOOL down = e->value & 1;
    s->cursor = p;
    if (e->kind == TELE_IN_KEY) {
        if (e->code == 464) {
            s->fnDown = down;
        } else {
            uint64_t bit = UINT64_C(1) << (e->code % 64);
            if (down) s->keys[e->code / 64] |= bit;
            else s->keys[e->code / 64] &= ~bit;
        }
    } else if (e->kind == TELE_IN_BUTTON) {
        if (down) s->buttons |= (uint8_t)(1u << e->code);
        else s->buttons &= (uint8_t)~(1u << e->code);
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
    if (s->fnDown) {
        TeleHostInputEvent fn = {.kind = TELE_IN_KEY, .code = 464, .value = 0};
        int err = inject(h, &fn);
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
        CGError warpErr = kCGErrorSuccess;
        if (!h->headless) {
            if (!visible && s->displays > 0) p = tele_mac_clamp_anchor(p, s->bounds, s->displays);
            warpErr = CGWarpMouseCursorPosition(p);
            if (!warpErr) CGAssociateMouseAndMouseCursorPosition(!s->dissociated);
        }
        if (!warpErr) {
            s->cursor = p;
            if (!visible) {
                os_unfair_lock_lock(&s->queueLock);
                s->anchor = p;
                os_unfair_lock_unlock(&s->queueLock);
            }
        }
        CGError visErr = kCGErrorSuccess;
        if (!h->headless) {
            if (visible && s->hidden) {
                visErr = tele_mac_cursor_show_all();
                if (!visErr) s->hidden = NO;
            } else if (!visible && (!s->hidden || tele_mac_cursor_is_visible())) {
                visErr = CGDisplayHideCursor(CGMainDisplayID());
                if (!visErr) s->hidden = YES;
            }
        } else {
            s->hidden = !visible;
        }
        return (warpErr || visErr) ? TELE_HOST_ERR_IO : 0;
    }
}

void tele_mac_input_shutdown(TeleMacHost *h) {
    TeleInput *s = h->input;
    if (s->spaceObserver) {
        [[NSWorkspace sharedWorkspace].notificationCenter removeObserver:s->spaceObserver];
        s->spaceObserver = nil;
    }
    stopTap(s, h->headless);
    releaseAll(h);
    restoreCursorStateLocked(s, h->headless);
    h->input = nil;
}
