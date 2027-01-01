#pragma once
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <math.h>
#include <stdint.h>
#include "telesthetic_host.h"

/* Private CoreGraphics fluid / DockControl gesture field indices. */
enum {
    kTeleGestureFieldHIDType = 110,
    kTeleGestureFieldSwipeValue = 115,
    kTeleGestureFieldSwipeMotion = 123,   /* 1 = Horizontal, 2 = Vertical */
    kTeleGestureFieldSwipeProgress = 124, /* fluid swipe progress / delta */
    kTeleGestureFieldSwipeVelX = 129,
    kTeleGestureFieldSwipeVelY = 130,
    kTeleGestureFieldPhase = 132,         /* 1=Began, 2=Changed, 4=Ended, 8=Cancelled */
};

typedef struct TeleGestureState {
    double accX, accY;
    uint64_t lastEmitUs;
    int8_t lastDir;
    BOOL active;
    BOOL beganAfterEmit;
} TeleGestureState;

typedef struct TeleParsedGesture {
    BOOL isSwipe;
    BOOL isDiscrete;
    BOOL emitDirect;
    uint8_t phase; /* 0=none, 1=began, 2=changed, 4=ended, 8=cancelled */
    double dx, dy;
    TeleHostInputEvent direct;
} TeleParsedGesture;

static inline BOOL tele_mac_is_standard_event(unsigned t) {
    switch (t) {
    case kCGEventMouseMoved: case kCGEventLeftMouseDragged: case kCGEventRightMouseDragged:
    case kCGEventOtherMouseDragged: case kCGEventLeftMouseDown: case kCGEventLeftMouseUp:
    case kCGEventRightMouseDown: case kCGEventRightMouseUp: case kCGEventOtherMouseDown:
    case kCGEventOtherMouseUp: case kCGEventScrollWheel: case kCGEventKeyDown:
    case kCGEventKeyUp: case kCGEventFlagsChanged:
        return YES;
    default:
        return NO;
    }
}

static inline int32_t tele_mac_fixed_px(double v) {
    if (!isfinite(v)) return 0;
    return (int32_t)llround(fmax(INT32_MIN, fmin(INT32_MAX, v * 256.0)));
}

static inline double tele_mac_clamp_acc(double v) {
    return fmax(-100.0, fmin(100.0, v));
}

/* Parse gesture metadata OFF queueLock. Never lets an ObjC exception escape. */
static inline TeleParsedGesture tele_mac_parse_gesture(CGEventType type, CGEventRef event, uint64_t nowUs) {
    TeleParsedGesture out = {0};
    int64_t hidType = CGEventGetIntegerValueField(event, (CGEventField)kTeleGestureFieldHIDType);
    int64_t motion = CGEventGetIntegerValueField(event, (CGEventField)kTeleGestureFieldSwipeMotion);
    int64_t rawPhase = CGEventGetIntegerValueField(event, (CGEventField)kTeleGestureFieldPhase);
    double progress = CGEventGetDoubleValueField(event, (CGEventField)kTeleGestureFieldSwipeProgress);
    if (!isfinite(progress) || fabs(progress) <= 1e-4) {
        double sval = CGEventGetDoubleValueField(event, (CGEventField)kTeleGestureFieldSwipeValue);
        if (isfinite(sval) && fabs(sval) > 1e-4) progress = sval;
        else progress = 0.0;
    }
    double vx = CGEventGetDoubleValueField(event, (CGEventField)kTeleGestureFieldSwipeVelX);
    double vy = CGEventGetDoubleValueField(event, (CGEventField)kTeleGestureFieldSwipeVelY);
    BOOL isRawSwipe = (hidType == 23 || hidType == 16 || motion == 1 || motion == 2 || (unsigned)type != 29u);
    if (isRawSwipe && (motion == 1 || motion == 2 || rawPhase != 0)) {
        out.isSwipe = YES;
        out.phase = (uint8_t)(rawPhase & 0xff);
        if (motion == 1) {
            double d = fabs(progress) > 1e-4 ? progress : (isfinite(vx) && fabs(vx) > 1e-4 ? (vx > 0 ? 0.5 : -0.5) : 0.0);
            out.dx = -d; /* Left swipe (progress > 0 / SpaceRight) -> dx < 0; Right -> dx > 0 */
        } else if (motion == 2) {
            double d = fabs(progress) > 1e-4 ? progress : (isfinite(vy) && fabs(vy) > 1e-4 ? (vy > 0 ? 0.5 : -0.5) : 0.0);
            out.dy = d;  /* Up swipe (Mission Control, progress > 0) -> dy > 0; Down -> dy < 0 */
        }
        return out;
    }
    /* Only bridge public CGEventType 29 (NSEventTypeGesture); types 30/31/32+ log or throw. */
    if ((unsigned)type != 29u) return out;
    @autoreleasepool {
        @try {
            NSEvent *n = [NSEvent eventWithCGEvent:event];
            if (!n) return out;
            NSEventPhase np = n.phase;
            if (np & NSEventPhaseCancelled) out.phase = 8;
            else if (np & NSEventPhaseEnded) out.phase = 4;
            else if (np & NSEventPhaseChanged) out.phase = 2;
            else if (np & NSEventPhaseBegan) out.phase = 1;
            switch (n.type) {
            case NSEventTypeSwipe:
                out.isSwipe = YES;
                out.isDiscrete = (np == NSEventPhaseNone);
                out.dx = isfinite(n.deltaX) ? -n.deltaX : 0.0;
                out.dy = isfinite(n.deltaY) ? n.deltaY : 0.0;
                break;
            case NSEventTypeMagnify:
                out.emitDirect = YES;
                out.direct = (TeleHostInputEvent){.kind = TELE_IN_GESTURE, .code = (uint32_t)n.type,
                                                  .dx = tele_mac_fixed_px(n.magnification),
                                                  .value = (uint32_t)np, .timestamp_us = nowUs};
                break;
            case NSEventTypeRotate:
                out.emitDirect = YES;
                out.direct = (TeleHostInputEvent){.kind = TELE_IN_GESTURE, .code = (uint32_t)n.type,
                                                  .dx = tele_mac_fixed_px(n.rotation),
                                                  .value = (uint32_t)np, .timestamp_us = nowUs};
                break;
            default:
                break;
            }
        } @catch (NSException *ex) {
            (void)ex;
        }
    }
    return out;
}

/* Accumulate parsed gesture under queueLock; returns YES if outEvent should be enqueued. */
static inline BOOL tele_mac_accumulate_gesture(TeleGestureState *st, const TeleParsedGesture *g,
                                               uint64_t nowUs, TeleHostInputEvent *outEvent,
                                               BOOL *outEnded) {
    *outEnded = (g->phase == 4 || g->phase == 8);
    if (g->emitDirect) {
        *outEvent = g->direct;
        return YES;
    }
    if (!g->isSwipe && !(st->active && (g->phase == 4 || g->phase == 8))) return NO;
    if (g->phase == 8) {
        st->active = NO;
        st->accX = 0.0;
        st->accY = 0.0;
        return NO;
    }
    if (g->phase == 1) {
        if (!st->active) {
            st->accX = 0.0;
            st->accY = 0.0;
            st->active = YES;
        }
        st->beganAfterEmit = YES;
    }
    if (fabs(g->dx) > 1e-4 || fabs(g->dy) > 1e-4) {
        st->active = YES;
        st->accX = tele_mac_clamp_acc(st->accX + g->dx);
        st->accY = tele_mac_clamp_acc(st->accY + g->dy);
    }
    if (g->phase != 4 && !g->isDiscrete) return NO;
    *outEnded = YES;
    double ax = st->accX, ay = st->accY;
    st->active = NO;
    st->accX = 0.0;
    st->accY = 0.0;
    if (fabs(ax) < 0.05 && fabs(ay) < 0.05) return NO;
    int8_t dir = fabs(ay) >= fabs(ax) ? (ay > 0 ? 1 : 2) : (ax < 0 ? 3 : 4);
    BOOL dup = (nowUs >= st->lastEmitUs && nowUs - st->lastEmitUs < 150000ULL &&
                !st->beganAfterEmit && dir == st->lastDir);
    if (dup) return NO;
    st->lastEmitUs = nowUs;
    st->lastDir = dir;
    st->beganAfterEmit = NO;
    *outEvent = (TeleHostInputEvent){.kind = TELE_IN_GESTURE, .code = (uint32_t)NSEventTypeSwipe,
                                     .dx = tele_mac_fixed_px(ax), .dy = tele_mac_fixed_px(ay),
                                     .value = (uint32_t)NSEventPhaseEnded, .timestamp_us = nowUs};
    return YES;
}
