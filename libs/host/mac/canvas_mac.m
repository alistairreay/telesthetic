#import "host_mac_internal.h"

static NSNumber *number(id value) { return [value isKindOfClass:NSNumber.class] ? value : @0; }

TeleHostUiAction telePeerAction(NSDictionary *peer, unsigned kind) {
    uint64_t uid = number(peer[@"id"]).unsignedLongLongValue;
    return (TeleHostUiAction){
        .kind = kind,
        .target_lo = peer[@"id_lo"] ? number(peer[@"id_lo"]).unsignedIntValue : (uint32_t)uid,
        .target_hi = peer[@"id_hi"] ? number(peer[@"id_hi"]).unsignedIntValue : (uint32_t)(uid >> 32)};
}

NSColor *telePeerColor(NSDictionary *p) {
    unsigned mask = number(p[@"path_mask"]).unsignedIntValue;
    if (!number(p[@"online"]).boolValue) return NSColor.tertiaryLabelColor;
    if (number(p[@"away"]).boolValue || number(p[@"away_from_desk"]).boolValue || ((mask & 2) && !(mask & 1)))
        return NSColor.systemOrangeColor;
    if ((mask & 4) && !(mask & 3)) return NSColor.systemBlueColor;
    return NSColor.systemGreenColor;
}

static int value(id n) { return number(n).intValue; }
static BOOL active(NSDictionary *p) {
    return value(p[@"online"]) && !value(p[@"away"]) && !value(p[@"away_from_desk"]);
}

static NSRect displayRect(NSDictionary *p) {
    return NSMakeRect(value(p[@"x"]), value(p[@"y"]), MAX(1, value(p[@"width"])), MAX(1, value(p[@"height"])));
}

// Express both vertical and horizontal joins as left/right joins.
static NSRect oriented(NSRect r, BOOL swap) {
    return swap ? NSMakeRect(r.origin.y, r.origin.x, r.size.height, r.size.width) : r;
}

typedef struct {
    NSPoint origin;
    NSUInteger key;
    BOOL swap;
    CGFloat seam, alignment;
    BOOL aligned;
} Snap;

static Snap nearest(NSRect drag, NSArray<NSValue *> *siblings, CGFloat radius) {
    Snap best = {.origin = drag.origin};
    CGFloat limit = radius;
    NSUInteger index = 0;
    for (NSValue *box in siblings) {
        ++index;
        for (int axis = 0; axis < 2; ++axis) {
            NSRect a = oriented(drag, axis), b = oriented(box.rectValue, axis);
            if (NSMinY(a) >= NSMaxY(b) || NSMaxY(a) <= NSMinY(b)) continue;
            CGFloat left = NSMinX(b) - NSWidth(a), right = NSMaxX(b);
            BOOL before = fabs(left - NSMinX(a)) < fabs(right - NSMinX(a));
            CGFloat x = before ? left : right;
            CGFloat distance = fabs(x - NSMinX(a));
            if (distance > limit || (best.key && distance == limit)) continue;
            limit = distance;
            CGFloat start = NSMinY(b) - NSMinY(a), end = NSMaxY(b) - NSMaxY(a);
            BOOL top = fabs(start) <= fabs(end);
            CGFloat dy = top ? start : end;
            a.origin.x = x;
            if (fabs(dy) <= 16) a.origin.y += dy;
            best = (Snap){.origin = oriented(a, axis).origin,
                          .swap = axis,
                          .key = index * 4 + axis * 2 + before,
                          .seam = before ? NSMinX(b) : right,
                          .aligned = fabs(dy) <= 16,
                          .alignment = top ? NSMinY(b) : NSMaxY(b)};
        }
    }
    return best;
}

static NSBezierPath *rounded(NSRect r, CGFloat radius) {
    return [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
}

static void segment(BOOL swap, CGFloat x, CGFloat start, CGFloat end, BOOL guide) {
    NSBezierPath *line = [NSBezierPath bezierPath];
    [line moveToPoint:swap ? NSMakePoint(start, x) : NSMakePoint(x, start)];
    [line lineToPoint:swap ? NSMakePoint(end, x) : NSMakePoint(x, end)];
    if (guide) {
        CGFloat dash[] = {4, 3};
        [line setLineDash:dash count:2 phase:0];
        line.lineWidth = 1;
    } else {
        line.lineWidth = 5;
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.16] setStroke];
        [line stroke];
        line.lineWidth = 1.5;
    }
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.85] setStroke];
    [line stroke];
}

@interface TeleDisplayCanvasView ()
@property(nonatomic, copy) NSString *activeFocusKey;
@end

@implementation TeleDisplayCanvasView {
    NSRect world;
    CGFloat zoom;
    NSDictionary *drag, *hover;
    NSPoint anchor;
    Snap snap;
    NSArray *pending, *siblings;
    NSTrackingArea *tracking;
}
+ (BOOL)isPeer:(NSDictionary *)peer focusedForKey:(NSString *)focusKey {
    return [focusKey isKindOfClass:NSString.class] && focusKey.length &&
           [peer[@"peer_key"] isKindOfClass:NSString.class] && [focusKey isEqualToString:peer[@"peer_key"]];
}

- (void)setActiveFocusKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class] || !key.length) key = nil;
    if (_activeFocusKey == key || [_activeFocusKey isEqualToString:key]) return;
    _activeFocusKey = [key copy];
    self.needsDisplay = YES;
}

+ (NSPoint)snappedOriginForRect:(NSRect)rect
                       siblings:(NSArray<NSValue *> *)others
                         radius:(CGFloat)radius
                        didSnap:(BOOL *)outSnapped {
    Snap result = nearest(rect, others, radius);
    if (outSnapped) *outSnapped = result.key != 0;
    return result.origin;
}

- (BOOL)isFlipped {
    return YES;
}
- (BOOL)isDragging {
    return drag != nil;
}

- (void)updatePeers:(NSArray<NSDictionary *> *)peers {
    if (drag) {
        pending = [peers copy];
        return;
    }
    if ([_peers isEqual:peers]) return;
    self.peers = peers;
    self.needsDisplay = YES;
    if (self.window)
        [self updateHover:[self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil]];
}

- (void)fit {
    if (drag) return;
    world = NSZeroRect;
    for (NSDictionary *p in _peers)
        world = NSUnionRect(world, displayRect(p));
    zoom = MAX(0, MIN((NSWidth(self.bounds) - 28) / MAX(1, NSWidth(world)),
                      (NSHeight(self.bounds) - 28) / MAX(1, NSHeight(world))));
}

- (NSRect)logical:(NSDictionary *)p {
    NSRect r = displayRect(p);
    if (p == drag) r.origin = snap.origin;
    return r;
}

- (NSRect)project:(NSRect)r {
    return NSMakeRect((NSMinX(r) - NSMidX(world)) * zoom + NSMidX(self.bounds),
                      (NSMinY(r) - NSMidY(world)) * zoom + NSMidY(self.bounds), NSWidth(r) * zoom,
                      NSHeight(r) * zoom);
}

- (void)drawTile:(NSDictionary *)p {
    NSRect r = NSInsetRect([self project:[self logical:p]], 1, 1);
    if (NSIsEmptyRect(r)) return;
    BOOL local = value(p[@"is_local"]), lifted = p == drag || p == hover;
    NSBezierPath *tile = rounded(r, 8);
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowBlurRadius = p == drag ? 8 : 4;
    shadow.shadowOffset = NSMakeSize(0, p == drag ? -3 : -1);
    shadow.shadowColor = [NSColor.shadowColor colorWithAlphaComponent:p == drag ? .24 : .13];
    [shadow set];
    [NSColor.controlBackgroundColor setFill];
    [tile fill];
    [NSGraphicsContext restoreGraphicsState];
    NSColor *border = NSColor.separatorColor;
    if (local) {
        [[NSColor.controlAccentColor colorWithAlphaComponent:.06] setFill];
        [tile fill];
        border = [NSColor.controlAccentColor colorWithAlphaComponent:.45];
    }
    if (value(p[@"away"]) || value(p[@"away_from_desk"]))
        [tile setLineDash:(CGFloat[]){3, 2} count:2 phase:0];
    if ([TeleDisplayCanvasView isPeer:p focusedForKey:_activeFocusKey]) {
        NSColor *accent = NSColor.controlAccentColor;
        NSBezierPath *halo = rounded(NSInsetRect(r, -1.5, -1.5), 9.5);
        [[accent colorWithAlphaComponent:.16] setStroke];
        halo.lineWidth = 3;
        [halo stroke];
        if (!local) {
            [[accent colorWithAlphaComponent:.05] setFill];
            [tile fill];
        }
        [[accent colorWithAlphaComponent:.80] setStroke];
        tile.lineWidth = lifted ? 1.5 : 1.35;
    } else {
        [(lifted ? NSColor.controlAccentColor : border) setStroke];
        tile.lineWidth = lifted ? 1.25 : local ? 1 : .5;
    }
    [tile stroke];
    if (NSWidth(r) < 14 || NSHeight(r) < 12) return;
    [NSGraphicsContext saveGraphicsState];
    [tile addClip];
    if (!local) {
        [telePeerColor(p) setFill];
        [rounded(NSMakeRect(NSMinX(r) + 5, NSMinY(r) + 5, 5, 5), 2.5) fill];
    }
    if (NSWidth(r) > 36 && NSHeight(r) > 23) {
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = NSTextAlignmentCenter;
        style.lineBreakMode = NSLineBreakByTruncatingTail;
        NSString *subtitle = nil;
        if (local && NSHeight(r) >= 38) subtitle = @"This Mac";
        int width = value(p[@"width"]), height = value(p[@"height"]);
        if (!local && NSHeight(r) >= 40 && NSWidth(r) >= 72 && width > 0 && height > 0)
            subtitle = [NSString stringWithFormat:@"%d×%d", width, height];
        NSString *name = [p[@"name"] isKindOfClass:NSString.class] ? p[@"name"] : @"Display";
        NSRect label = NSMakeRect(NSMinX(r) + 6, NSMidY(r) - (subtitle ? 14 : 7), NSWidth(r) - 12, 14);
        if (!local && NSHeight(r) < 36) label = NSInsetRect(label, 6, 0);
        [name drawInRect:label
            withAttributes:@{
                NSFontAttributeName : [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                NSParagraphStyleAttributeName : style,
                NSForegroundColorAttributeName : value(p[@"online"]) ? NSColor.labelColor : NSColor.secondaryLabelColor
            }];
        if (subtitle) {
            NSFont *font = local ? [NSFont systemFontOfSize:10]
                                 : [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightRegular];
            [subtitle drawInRect:NSOffsetRect(label, 0, 15)
                     withAttributes:@{
                         NSFontAttributeName : font,
                         NSParagraphStyleAttributeName : style,
                         NSForegroundColorAttributeName : local ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor
                     }];
        }
    }
    [NSGraphicsContext restoreGraphicsState];
}

- (void)drawJoins {
    for (NSDictionary *p in _peers) {
        if (!active(p)) continue;
        for (NSDictionary *q in _peers) {
            if (p == q || !active(q)) continue;
            for (int axis = 0; axis < 2; axis++) {
                NSRect a = oriented([self logical:p], axis), b = oriented([self logical:q], axis);
                if (fabs(NSMaxX(a) - NSMinX(b)) > 2) continue;
                CGFloat start = MAX(NSMinY(a), NSMinY(b)), end = MIN(NSMaxY(a), NSMaxY(b));
                if (end <= start) continue;
                NSRect join = NSMakeRect((NSMaxX(a) + NSMinX(b)) / 2, start, 0, end - start);
                NSRect line = oriented([self project:oriented(join, axis)], axis);
                CGFloat inset = MIN(6, NSHeight(line) / 4);
                segment(axis, NSMinX(line), NSMinY(line) + inset, NSMaxY(line) - inset, NO);
            }
        }
    }
    if (drag && snap.key) {
        NSRect point = oriented([self project:oriented(NSMakeRect(snap.seam, snap.alignment, 0, 0), snap.swap)],
                                snap.swap);
        NSRect bounds = oriented(self.bounds, snap.swap);
        segment(snap.swap, NSMinX(point), 5, NSHeight(bounds) - 5, YES);
        if (snap.aligned) segment(!snap.swap, NSMinY(point), 5, NSWidth(bounds) - 5, YES);
    }
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [self fit];
    NSBezierPath *well = rounded(NSInsetRect(self.bounds, .5, .5), 12);
    [[NSColor.quaternaryLabelColor colorWithAlphaComponent:.055] setFill];
    [well fill];
    [NSGraphicsContext saveGraphicsState];
    [well addClip];
    [[NSColor.separatorColor colorWithAlphaComponent:.22] setFill];
    for (CGFloat y = 10; y < NSHeight(self.bounds); y += 14)
        for (CGFloat x = 10; x < NSWidth(self.bounds); x += 14)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x, y, 1.4, 1.4)] fill];
    for (NSDictionary *p in _peers)
        if (p != drag) [self drawTile:p];
    if (drag) [self drawTile:drag];
    [self drawJoins];
    if (!_peers.count) {
        NSString *message = @"Waiting for displays…";
        NSDictionary *attrs = @{NSFontAttributeName : [NSFont systemFontOfSize:12],
                                NSForegroundColorAttributeName : NSColor.secondaryLabelColor};
        NSSize size = [message sizeWithAttributes:attrs];
        [message drawAtPoint:NSMakePoint(NSMidX(self.bounds) - size.width / 2, NSMidY(self.bounds) - size.height / 2)
              withAttributes:attrs];
    }
    [NSGraphicsContext restoreGraphicsState];
    [NSColor.quaternaryLabelColor setStroke];
    well.lineWidth = 1;
    [well stroke];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (tracking) [self removeTrackingArea:tracking];
    tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                            options:NSTrackingInVisibleRect | NSTrackingMouseEnteredAndExited |
                                                    NSTrackingMouseMoved | NSTrackingActiveAlways
                                              owner:self
                                           userInfo:nil];
    [self addTrackingArea:tracking];
}

- (void)updateHover:(NSPoint)p {
    if (drag) return;
    [self fit];
    NSDictionary *hit = nil;
    for (NSDictionary *peer in _peers.reverseObjectEnumerator) {
        if (NSPointInRect(p, [self project:displayRect(peer)])) {
            if (!value(peer[@"is_local"])) hit = peer;
            break;
        }
    }
    if (hit != hover) {
        hover = hit;
        self.toolTip = hover ? @"Drag to arrange · Double-click to control" : nil;
        self.needsDisplay = YES;
        [(hover ? NSCursor.openHandCursor : NSCursor.arrowCursor) set];
    }
}
- (void)mouseMoved:(NSEvent *)event {
    [self updateHover:[self convertPoint:event.locationInWindow fromView:nil]];
}
- (void)mouseEntered:(NSEvent *)event {
    [self mouseMoved:event];
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.toolTip = nil;
    if (!drag && hover) {
        hover = nil;
        [NSCursor.arrowCursor set];
        self.needsDisplay = YES;
    }
}
- (void)mouseDown:(NSEvent *)event {
    anchor = [self convertPoint:event.locationInWindow fromView:nil];
    [self updateHover:anchor];
    if (!hover || zoom <= 0) return;
    if (event.clickCount == 2 && value(hover[@"online"])) {
        TeleHostUiAction a = telePeerAction(hover, TELE_UI_ACT_FOCUS_PEER);
        tele_mac_ui_push_action(self.host, &a);
        [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
                                                         performanceTime:NSHapticFeedbackPerformanceTimeNow];
        return;
    }
    self.toolTip = nil;
    drag = hover;
    snap = (Snap){.origin = displayRect(drag).origin};
    NSMutableArray *boxes = [NSMutableArray array];
    for (NSDictionary *peer in _peers)
        if (peer != drag && active(peer)) [boxes addObject:[NSValue valueWithRect:displayRect(peer)]];
    siblings = boxes;
    [NSCursor.closedHandCursor set];
    self.needsDisplay = YES;
}
- (void)mouseDragged:(NSEvent *)event {
    if (!drag) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect r = NSOffsetRect(displayRect(drag), (p.x - anchor.x) / zoom, (p.y - anchor.y) / zoom);
    Snap next = nearest(r, siblings, 24);
    if (next.key && (next.key != snap.key || (next.aligned && (!snap.aligned || next.alignment != snap.alignment))))
        [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternAlignment
                                                         performanceTime:NSHapticFeedbackPerformanceTimeNow];
    snap = next;
    self.needsDisplay = YES;
}
- (void)finishDrag {
    self.toolTip = nil;
    drag = hover = nil;
    siblings = nil;
    if (pending) [self updatePeers:pending];
    pending = nil;
    self.needsDisplay = YES;
}
- (void)viewWillMoveToWindow:(NSWindow *)window {
    if (!window && (drag || hover)) {
        [self finishDrag];
        [NSCursor.arrowCursor set];
    }
    [super viewWillMoveToWindow:window];
}
- (void)mouseUp:(NSEvent *)event {
    if (!drag) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!NSEqualPoints(anchor, p)) {
        [self mouseDragged:event];
        TeleHostUiAction a = telePeerAction(drag, TELE_UI_ACT_MOVE_DISPLAY);
        a.arg_x = lround(fmax(INT32_MIN, fmin(INT32_MAX, snap.origin.x)));
        a.arg_y = lround(fmax(INT32_MIN, fmin(INT32_MAX, snap.origin.y)));
        if (!NSEqualPoints(displayRect(drag).origin, NSMakePoint(a.arg_x, a.arg_y)))
            tele_mac_ui_push_action(self.host, &a);
    }
    [NSCursor.arrowCursor set];
    [self finishDrag];
    [self updateHover:p];
}
@end
