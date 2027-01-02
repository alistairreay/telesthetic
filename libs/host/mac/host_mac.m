#import "host_mac_internal.h"
#import "keymap_mac.h"
#import <ApplicationServices/ApplicationServices.h>
#include <math.h>
#include <dlfcn.h>
#import <mach/mach_time.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>

static _Atomic int gSuppressedCount = 0;

uint8_t tele_mac_cursor_is_visible(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return CGCursorIsVisible() ? 1 : 0;
#pragma clang diagnostic pop
}

CGError tele_mac_cursor_show_all(void) {
    CGError err = kCGErrorSuccess;
    unsigned tries = 0;
    do {
        err = CGDisplayShowCursor(CGMainDisplayID());
    } while (!err && !tele_mac_cursor_is_visible() && ++tries < 8);
    return err;
}

CGPoint tele_mac_clamp_anchor(CGPoint p, const CGRect *bounds, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        if (CGRectContainsPoint(bounds[i], p)) {
            CGFloat minX = CGRectGetMinX(bounds[i]) + 1, maxX = CGRectGetMaxX(bounds[i]) - 2;
            CGFloat minY = CGRectGetMinY(bounds[i]) + 1, maxY = CGRectGetMaxY(bounds[i]) - 2;
            if (maxX >= minX) p.x = fmax(minX, fmin(maxX, p.x));
            if (maxY >= minY) p.y = fmax(minY, fmin(maxY, p.y));
            return p;
        }
    }
    return p;
}

static void restoreCursorEmergency(void) {
    if (atomic_exchange(&gSuppressedCount, 0) > 0) {
        CGAssociateMouseAndMouseCursorPosition(true);
        (void)tele_mac_cursor_show_all();
    }
}

static dispatch_source_t gSigTermSrc, gSigIntSrc;

static dispatch_source_t installSignalSource(int sig) {
    signal(sig, SIG_IGN);
    dispatch_source_t src =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
    if (src) {
        dispatch_source_set_event_handler(src, ^{
            restoreCursorEmergency();
            signal(sig, SIG_DFL);
            raise(sig);
        });
        dispatch_resume(src);
    }
    return src;
}

void tele_mac_cursor_guard_delta(int delta) {
    if (delta > 0) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            atexit(restoreCursorEmergency);
            gSigTermSrc = installSignalSource(SIGTERM);
            gSigIntSrc = installSignalSource(SIGINT);
        });
        atomic_fetch_add(&gSuppressedCount, delta);
    } else if (delta < 0) {
        int cur = atomic_load(&gSuppressedCount);
        while (cur > 0 && !atomic_compare_exchange_weak(&gSuppressedCount, &cur, cur + delta > 0 ? cur + delta : 0)) {
        }
    }
}

NSArray *tele_mac_windows(CGWindowID wid) {
    CGWindowListOption options = wid ? kCGWindowListOptionIncludingWindow
                                     : kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;
    return CFBridgingRelease(CGWindowListCopyWindowInfo(options, wid));
}

CGRect tele_mac_window_frame(NSDictionary *info) {
    CGRect r = CGRectZero;
    NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
    if (bounds) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &r);
    return r;
}

static id axAttr(AXUIElementRef elem, CFStringRef name) {
    CFTypeRef result = NULL;
    AXUIElementCopyAttributeValue(elem, name, &result);
    return CFBridgingRelease(result);
}

id tele_mac_match_window(NSDictionary *info) {
    pid_t pid = [info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
    CGWindowID wid = [info[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
    if (!pid || !wid || !AXIsProcessTrusted()) return nil;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    NSArray *list = axAttr(app, kAXWindowsAttribute);
    CFRelease(app);
    AXError (*getID)(AXUIElementRef, CGWindowID *) = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
    CGRect r = tele_mac_window_frame(info);
    id match = nil;
    for (id item in list) {
        AXUIElementRef elem = (__bridge AXUIElementRef)item;
        CGWindowID actual = 0;
        if (getID && getID(elem, &actual) == kAXErrorSuccess && actual) {
            if (actual == wid) return item;
            continue;
        }
        id pos = axAttr(elem, kAXPositionAttribute), size = axAttr(elem, kAXSizeAttribute);
        CGRect a;
        if (pos && size && AXValueGetValue((__bridge AXValueRef)pos, kAXValueCGPointType, &a.origin) &&
            AXValueGetValue((__bridge AXValueRef)size, kAXValueCGSizeType, &a.size) && CGRectEqualToRect(r, a)) {
            if (match) return nil;
            match = item;
        }
    }
    return match;
}

int32_t tele_mac_ax_drag_window(CGWindowID wid, CGRect initial, CGPoint a, CGPoint b,
                                TeleHostWindowInfo *out, uint8_t *title, size_t cap) {
    NSDictionary *info = tele_mac_windows(wid).firstObject;
    CGRect r = tele_mac_window_frame(info);
    double dx = r.origin.x - initial.origin.x, dy = r.origin.y - initial.origin.y;
    if (hypot(dx, dy) < 2 || fabs(dx - b.x + a.x) > 32 || fabs(dy - b.y + a.y) > 32 ||
        !CGSizeEqualToSize(initial.size, r.size))
        return 0;
    id item = tele_mac_match_window(info);
    if (!item) return 0;
    AXUIElementRef elem = (__bridge AXUIElementRef)item;
    NSString *name = axAttr(elem, kAXTitleAttribute) ?: info[(__bridge NSString *)kCGWindowName];
    BOOL focused = [axAttr(elem, kAXFocusedAttribute) boolValue];
    *out = (TeleHostWindowInfo){.window_id = wid, .x = r.origin.x, .y = r.origin.y,
                                .width = r.size.width, .height = r.size.height, .flags = 2u | focused,
                                .pid = [info[(__bridge NSString *)kCGWindowOwnerPID] unsignedIntValue]};
    if (cap && name) {
        NSUInteger n = 0;
        [name getBytes:title maxLength:cap - 1 usedLength:&n encoding:NSUTF8StringEncoding options:0
                 range:NSMakeRange(0, name.length) remainingRange:NULL];
        title[n] = 0;
    }
    return 1;
}

int32_t tele_mac_ax_park_window(uint32_t wid, uint8_t park, CGPoint p) {
    if (!AXIsProcessTrusted()) return TELE_HOST_ERR_PERM;
    NSDictionary *info = tele_mac_windows(wid).firstObject;
    id item = tele_mac_match_window(info);
    if (!item) return TELE_HOST_ERR_ARG;
    if (park) {
        CGDirectDisplayID ids[64];
        uint32_t n = 0;
        if (CGGetActiveDisplayList(64, ids, &n)) return TELE_HOST_ERR_IO;
        p = tele_mac_window_frame(info).origin;
        for (unsigned i = 0; i < n; i++)
            p.x = MAX(p.x, CGRectGetMaxX(CGDisplayBounds(ids[i])) + 1);
    }
    AXValueRef pos = AXValueCreate(kAXValueCGPointType, &p);
    if (!pos) return TELE_HOST_ERR_IO;
    AXError err = AXUIElementSetAttributeValue((__bridge AXUIElementRef)item, kAXPositionAttribute, pos);
    CFRelease(pos);
    return err ? TELE_HOST_ERR_IO : 0;
}

int32_t tele_mac_post_input_event(const TeleHostInputEvent *e, CGPoint *ioCursor, uint8_t buttons,
                                  BOOL headless, int64_t marker) {
    BOOL down = e->value & 1;
    CGEventRef event = NULL;
    CGPoint p = *ioCursor;
    if (!headless && !CGPreflightPostEventAccess()) return TELE_HOST_ERR_PERM;
    switch (e->kind) {
    case TELE_IN_KEY: {
        if (e->code >= 256 && e->code != 464) return TELE_HOST_ERR_ARG;
        int32_t vk = tele_evdev_to_mac_vk(e->code);
        if (!headless && vk >= 0) {
            event = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)vk, down);
            if (event) CGEventSetFlags(event, e->value & 0xffff0000u);
        } else if (!headless && vk < 0) {
            return 0;
        }
        break;
    }
    case TELE_IN_SCROLL:
        if (!headless) {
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
        unsigned button = buttons ? __builtin_ctz(buttons) : 0;
        if (e->kind == TELE_IN_BUTTON) {
            if (e->code > 7) return TELE_HOST_ERR_ARG;
            button = e->code;
            type = button == 0 ? kCGEventLeftMouseDown
                 : button == 1 ? kCGEventRightMouseDown
                               : kCGEventOtherMouseDown;
            if (!down) type++;
        } else {
            p = e->kind == TELE_IN_POINTER_ABS ? CGPointMake(e->x, e->y) : CGPointMake(p.x + e->dx, p.y + e->dy);
            if (buttons)
                type = button == 0 ? kCGEventLeftMouseDragged
                     : button == 1 ? kCGEventRightMouseDragged
                                   : kCGEventOtherMouseDragged;
        }
        if (!headless) event = CGEventCreateMouseEvent(NULL, type, p, button);
        break;
    }
    default:
        return TELE_HOST_ERR_UNSUP;
    }
    if (!headless) {
        if (!event) return TELE_HOST_ERR_IO;
        CGEventSetIntegerValueField(event, kCGEventSourceUserData, marker);
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
    *ioCursor = p;
    return 0;
}

static void enableBackgroundCursor(void) {
    typedef uint32_t (*MainConnFn)(void);
    typedef CGError (*SetPropFn)(uint32_t, uint32_t, CFStringRef, CFTypeRef);
    MainConnFn mainConn = (MainConnFn)dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
    SetPropFn setProp = (SetPropFn)dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty");
    if (mainConn && setProp) {
        uint32_t cid = mainConn();
        if (cid) setProp(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
    }
}

typedef struct {
    TeleMacHost host;
    uint32_t generation, refs;
} Slot;

static Slot slots[16];
static os_unfair_lock registry = OS_UNFAIR_LOCK_INIT;

uint64_t tele_mac_now_us(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info(&timebase);
    });
    return (__uint128_t)mach_absolute_time() * timebase.numer / timebase.denom / 1000;
}

static TeleMacHost *lookup(uint32_t handle) {
    Slot *slot = &slots[handle & 15];
    if (!slot->host.active || slot->host.handle != handle) return NULL;
    return &slot->host;
}

TeleMacHost *tele_mac_host_acquire(uint32_t handle) {
    os_unfair_lock_lock(&registry);
    TeleMacHost *h = lookup(handle);
    if (h) slots[handle & 15].refs++;
    os_unfair_lock_unlock(&registry);
    return h;
}

// Shutdown drops the owner's reference. Never block the main thread waiting
// for an in-flight call that might itself need the main queue.
void tele_mac_host_release(TeleMacHost *h) {
    Slot *slot = &slots[h->handle & 15];
    os_unfair_lock_lock(&registry);
    if (--slot->refs) {
        os_unfair_lock_unlock(&registry);
        return;
    }
    os_unfair_lock_unlock(&registry);
    @autoreleasepool {
        tele_mac_bt_shutdown(h);
        tele_mac_ui_shutdown(h);
        tele_mac_share_shutdown(h);
        tele_mac_audio_sensor_shutdown(h);
        tele_mac_viewer_shutdown(h);
        tele_mac_display_shutdown(h);
        tele_mac_input_shutdown(h);
    }
    os_unfair_lock_lock(&registry);
    *h = (TeleMacHost){0};
    os_unfair_lock_unlock(&registry);
}

uint32_t tele_host_init(uint8_t headless) {
    if (!headless) {
        CFDictionaryRef session = CGSessionCopyCurrentDictionary();
        if (!session) headless = 1;
        else CFRelease(session);
    }
    TeleMacHost *h = NULL;
    os_unfair_lock_lock(&registry);
    for (unsigned i = 0; i < 16; i++) {
        Slot *s = &slots[i];
        if (s->host.handle || s->generation == 0xfffffff) continue;
        h = &s->host;
        h->handle = (++s->generation << 4) | i;
        h->headless = !!headless;
        h->ui.pos_norm = .5f;
        s->refs = 1;
        break;
    }
    os_unfair_lock_unlock(&registry);
    if (!h) return 0;
    @autoreleasepool {
        if (!headless) {
            tele_mac_main(^{
                NSApplication *app = [NSApplication sharedApplication];
                [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
                static dispatch_once_t launched;
                dispatch_once(&launched, ^{
                    [app finishLaunching];
                });
            });
            enableBackgroundCursor();
        }
        tele_mac_input_init(h);
        tele_mac_display_init(h);
        tele_mac_viewer_init(h);
        tele_mac_audio_sensor_init(h);
        tele_mac_share_init(h);
        tele_mac_ui_init(h);
        tele_mac_bt_init(h);
    }
    os_unfair_lock_lock(&registry);
    h->active = 1;
    uint32_t handle = h->handle;
    os_unfair_lock_unlock(&registry);
    return handle;
}

int32_t tele_host_shutdown(uint32_t handle) {
    os_unfair_lock_lock(&registry);
    TeleMacHost *h = lookup(handle);
    if (h) h->active = 0;
    os_unfair_lock_unlock(&registry);
    if (!h) return TELE_HOST_ERR_ARG;
    tele_mac_host_release(h);
    return 0;
}

uint32_t tele_host_capabilities(uint32_t handle) {
    TELE_HOST_PIN(handle, 0);
    @autoreleasepool {
        uint32_t caps = tele_mac_input_caps(h) | tele_mac_display_caps(h);
        caps |= tele_mac_audio_sensor_caps(h);
        if (h->share.pasteboard) caps |= TELE_CAP_CLIPBOARD;
        if (!h->headless) caps |= TELE_CAP_FILE_DND;
        if (!h->headless) caps |= TELE_CAP_NATIVE_TRAY;
        return caps;
    }
}

int32_t tele_host_read_clock(uint32_t handle, TeleHostClock *out) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out) return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        out->monotonic_us = tele_mac_now_us();
        out->clipboard_gen = h->share.pasteboard.changeCount;
    }
    return 0;
}

void tele_mac_ui_push_action(TeleMacHost *h, const TeleHostUiAction *act) {
    if (!h || !act) return;
    os_unfair_lock_lock(&h->lock);
    if (h->ui.count == 64) {
        h->ui.head = (h->ui.head + 1) % 64;
        h->ui.count--;
    }
    h->ui.actions[(h->ui.head + h->ui.count++) % 64] = *act;
    os_unfair_lock_unlock(&h->lock);
}

int32_t tele_host_ui_poll_action(uint32_t handle, TeleHostUiAction *out) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out) return TELE_HOST_ERR_ARG;
    os_unfair_lock_lock(&h->lock);
    int found = h->ui.count != 0; *out = (TeleHostUiAction){0};
    if (found) { *out = h->ui.actions[h->ui.head]; h->ui.head = (h->ui.head + 1) % 64; h->ui.count--; }
    os_unfair_lock_unlock(&h->lock);
    return found;
}

uint8_t tele_mac_pasteboard_types_are_private(NSArray<NSString *> *types) {
    for (NSString *type in types) {
        NSString *s = type.lowercaseString;
        if ([s containsString:@"concealed"] || [s containsString:@"transient"] ||
            [s containsString:@"autogenerated"] || [s containsString:@"password"] ||
            [s containsString:@"keepass"] || [s containsString:@"bitwarden"] ||
            [s containsString:@"agilebits"] || [s containsString:@"typeit4me"] ||
            [s containsString:@"pasteboard generator"] || [s containsString:@"lastpass"] ||
            [s containsString:@"dashlane"])
            return 1;
    }
    return 0;
}
