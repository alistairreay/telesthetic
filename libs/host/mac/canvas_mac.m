#import "host_mac_internal.h"

static NSNumber *number(id value) { return [value isKindOfClass:NSNumber.class] ? value : @0; }
static int value(id n) { return number(n).intValue; }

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

static NSRect localBounds(NSDictionary *p) {
    NSRect u = NSZeroRect;
    if ([p[@"displays"] isKindOfClass:NSArray.class]) {
        for (id d in p[@"displays"]) {
            if (![d isKindOfClass:NSDictionary.class]) continue;
            int dw = value(d[@"width"]), dh = value(d[@"height"]);
            if (dw > 0 && dh > 0) {
                NSRect r = NSMakeRect(value(d[@"x"]), value(d[@"y"]), dw, dh);
                u = NSIsEmptyRect(u) ? r : NSUnionRect(u, r);
            }
        }
    }
    if (!NSIsEmptyRect(u)) return u;
    int w = value(p[@"width"]), h = value(p[@"height"]);
    if (w <= 0 || h <= 0) {
        BOOL local = value(p[@"is_local"]);
        w = local ? 1440 : 1024;
        h = local ? 900 : 768;
    }
    return NSMakeRect(0, 0, MAX(1, w), MAX(1, h));
}

static NSRect displayRect(NSDictionary *p) {
    return NSOffsetRect(localBounds(p), value(p[@"x"]), value(p[@"y"]));
}

NSString *telePeerSymbolName(NSDictionary *p) {
    NSString *name = [p[@"name"] isKindOfClass:NSString.class] ? [p[@"name"] lowercaseString] : @"";
    NSRect r = displayRect(p);
    if ([name containsString:@"ipad"]) return NSHeight(r) > NSWidth(r) ? @"ipad" : @"ipad.landscape";
    if ([name containsString:@"iphone"]) return @"iphone";
    if ([name containsString:@"macbook"] || [name containsString:@"laptop"]) return @"laptopcomputer";
    if ([name containsString:@"imac"] || [name containsString:@"studio"] || [name containsString:@"display"])
        return @"display";
    return value(p[@"is_local"]) ? @"laptopcomputer" : @"display";
}

NSString *telePeerEdgeLabel(NSDictionary *peer, NSDictionary *local) {
    if (!peer || !local) return nil;
    NSRect pr = displayRect(peer), lr = displayRect(local);
    if (NSMaxX(pr) <= NSMinX(lr) + 32) return @"Left edge";
    if (NSMinX(pr) >= NSMaxX(lr) - 32) return @"Right edge";
    if (NSMaxY(pr) <= NSMinY(lr) + 32) return @"Above";
    if (NSMinY(pr) >= NSMaxY(lr) - 32) return @"Below";
    CGFloat dx = NSMidX(pr) - NSMidX(lr), dy = NSMidY(pr) - NSMidY(lr);
    if (fabs(dx) >= fabs(dy)) return dx < 0 ? @"Left edge" : @"Right edge";
    return dy < 0 ? @"Above" : @"Below";
}

static BOOL active(NSDictionary *p) {
    return value(p[@"online"]) && !value(p[@"away"]) && !value(p[@"away_from_desk"]);
}

static BOOL isTablet(NSDictionary *p) {
    NSString *name = [p[@"name"] isKindOfClass:NSString.class] ? [p[@"name"] lowercaseString] : @"";
    return [name containsString:@"ipad"] || [name containsString:@"tablet"];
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

static Snap nearest(NSRect drag, NSArray<NSValue *> *siblings, CGFloat radius, CGFloat alignRadius) {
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
            if (fabs(dy) <= alignRadius) a.origin.y += dy;
            best = (Snap){.origin = oriented(a, axis).origin,
                          .swap = axis,
                          .key = index * 4 + axis * 2 + before,
                          .seam = before ? NSMinX(b) : right,
                          .aligned = fabs(dy) <= alignRadius,
                          .alignment = top ? NSMinY(b) : NSMaxY(b)};
        }
    }
    return best;
}

static NSBezierPath *rounded(NSRect r, CGFloat radius) {
    return [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
}

NSImage *teleSfSymbol(NSString *name, CGFloat pt, NSFontWeight weight, NSColor *tint) {
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
        if (!img) return nil;
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:weight];
        if (@available(macOS 12.0, *)) {
            if (tint)
                cfg = [cfg configurationByApplyingConfiguration:
                               [NSImageSymbolConfiguration configurationWithHierarchicalColor:tint]];
        }
        return [img imageWithSymbolConfiguration:cfg];
    }
    return nil;
}

static void segment(BOOL swap, CGFloat x, CGFloat start, CGFloat end, BOOL guide) {
    NSBezierPath *line = [NSBezierPath bezierPath];
    line.lineCapStyle = NSLineCapStyleRound;
    [line moveToPoint:swap ? NSMakePoint(start, x) : NSMakePoint(x, start)];
    [line lineToPoint:swap ? NSMakePoint(end, x) : NSMakePoint(x, end)];
    if (guide) {
        CGFloat dash[] = {3.5, 3};
        [line setLineDash:dash count:2 phase:0];
        line.lineWidth = 1;
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.80] setStroke];
        [line stroke];
        return;
    }
    line.lineWidth = 5;
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.24] setStroke];
    [line stroke];
    line.lineWidth = 2;
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.95] setStroke];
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
    Snap result = nearest(rect, others, radius, 16);
    if (outSnapped) *outSnapped = result.key != 0;
    return result.origin;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)isDragging { return drag != nil; }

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
    zoom = MAX(0, MIN((NSWidth(self.bounds) - 34) / MAX(1, NSWidth(world)),
                      (NSHeight(self.bounds) - 30) / MAX(1, NSHeight(world))));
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

- (BOOL)isDarkMode {
    return [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
        isEqualToString:NSAppearanceNameDarkAqua];
}

- (void)drawTile:(NSDictionary *)p dark:(BOOL)dark {
    NSRect r = NSInsetRect([self project:[self logical:p]], 1.5, 1.5);
    if (NSIsEmptyRect(r)) return;
    BOOL local = value(p[@"is_local"]), online = value(p[@"online"]);
    BOOL awayPeer = value(p[@"away"]) || value(p[@"away_from_desk"]);
    BOOL focused = [TeleDisplayCanvasView isPeer:p focusedForKey:_activeFocusKey];
    BOOL lifted = p == drag || p == hover;
    CGFloat radius = MIN(6.5, MIN(NSWidth(r), NSHeight(r)) * 0.14);
    NSBezierPath *tile = rounded(r, radius);

    // Grounded Apple Displays elevation shadow
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowBlurRadius = p == drag ? 11 : 5;
    shadow.shadowOffset = NSMakeSize(0, p == drag ? -4 : -1.5);
    shadow.shadowColor = [NSColor.blackColor colorWithAlphaComponent:dark ? (p == drag ? .52 : .34)
                                                                          : (p == drag ? .22 : .11)];
    [shadow set];
    [(dark ? [NSColor colorWithSRGBRed:.18 green:.19 blue:.22 alpha:1] : NSColor.whiteColor) setFill];
    [tile fill];
    [NSGraphicsContext restoreGraphicsState];

    // Subtle Apple screen wallpaper / surface gradient
    NSColor *top, *bottom;
    if (local) {
        top = dark ? [NSColor colorWithSRGBRed:.14 green:.24 blue:.40 alpha:1]
                   : [NSColor colorWithSRGBRed:.93 green:.96 blue:1.00 alpha:1];
        bottom = dark ? [NSColor colorWithSRGBRed:.10 green:.17 blue:.29 alpha:1]
                      : [NSColor colorWithSRGBRed:.85 green:.91 blue:1.00 alpha:1];
    } else if (online) {
        top = dark ? [NSColor colorWithSRGBRed:.22 green:.23 blue:.27 alpha:1]
                   : [NSColor colorWithSRGBRed:1.00 green:1.00 blue:1.00 alpha:1];
        bottom = dark ? [NSColor colorWithSRGBRed:.17 green:.18 blue:.21 alpha:1]
                      : [NSColor colorWithSRGBRed:.95 green:.96 blue:.98 alpha:1];
    } else {
        top = dark ? [NSColor colorWithSRGBRed:.16 green:.17 blue:.19 alpha:.88]
                   : [NSColor colorWithSRGBRed:.95 green:.95 blue:.97 alpha:.92];
        bottom = top;
    }
    [[[NSGradient alloc] initWithStartingColor:top endingColor:bottom] drawInBezierPath:tile angle:90];

    // Interior hardware silhouette details
    [NSGraphicsContext saveGraphicsState];
    [tile addClip];
    if (local && NSHeight(r) >= 24) {
        // Signature macOS System Settings -> Displays menu bar strip
        CGFloat barH = MIN(5.0, MAX(3.5, NSHeight(r) * 0.065));
        [(dark ? [NSColor colorWithWhite:1 alpha:.18] : [NSColor colorWithWhite:1 alpha:.84]) setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), barH), NSCompositingOperationSourceOver);
        [(dark ? [NSColor colorWithWhite:1 alpha:.10] : [NSColor colorWithWhite:0 alpha:.08]) setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMinX(r), NSMinY(r) + barH, NSWidth(r), .5),
                                 NSCompositingOperationSourceOver);
    } else if (isTablet(p) && NSHeight(r) >= 26) {
        // Subtle iPad home indicator bar
        CGFloat indW = MIN(22, MAX(12, NSWidth(r) * 0.24));
        [(dark ? [NSColor colorWithWhite:1 alpha:.24] : [NSColor colorWithWhite:0 alpha:.16]) setFill];
        [rounded(NSMakeRect(NSMidX(r) - indW / 2, NSMaxY(r) - 5, indW, 1.8), .9) fill];
    }

    if (NSWidth(r) >= 40 && NSHeight(r) >= 30) {
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = NSTextAlignmentCenter;
        style.lineBreakMode = NSLineBreakByTruncatingTail;
        NSString *name = [p[@"name"] isKindOfClass:NSString.class] ? p[@"name"] : @"Display";
        BOOL showGlyph = NSHeight(r) >= 48 && NSWidth(r) >= 54;
        BOOL showSub = local && NSHeight(r) >= 68;
        CGFloat blockH = (showGlyph ? 16 : 0) + 14 + (showSub ? 12 : 0);
        CGFloat y = NSMidY(r) - blockH / 2 + (local ? 2 : 0);
        if (showGlyph) {
            NSColor *glyphTone = (local || focused) ? NSColor.controlAccentColor
                                 : online           ? NSColor.secondaryLabelColor
                                                    : NSColor.tertiaryLabelColor;
            NSImage *glyph = teleSfSymbol(telePeerSymbolName(p), 12.5, NSFontWeightMedium, glyphTone);
            if (glyph) {
                NSSize gs = glyph.size;
                [glyph drawInRect:NSMakeRect(NSMidX(r) - gs.width / 2, y + (14 - gs.height) / 2, gs.width, gs.height)];
            }
            y += 16;
        }
        NSRect labelRect = NSMakeRect(NSMinX(r) + 6, y, NSWidth(r) - 12, 14);
        [name drawInRect:labelRect
            withAttributes:@{
                NSFontAttributeName : [NSFont systemFontOfSize:10.5 weight:local ? NSFontWeightSemibold : NSFontWeightMedium],
                NSParagraphStyleAttributeName : style,
                NSForegroundColorAttributeName : (local || online) ? NSColor.labelColor : NSColor.secondaryLabelColor
            }];
        if (showSub) {
            [@"This Mac" drawInRect:NSMakeRect(NSMinX(r) + 6, y + 13, NSWidth(r) - 12, 12)
                     withAttributes:@{
                         NSFontAttributeName : [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular],
                         NSParagraphStyleAttributeName : style,
                         NSForegroundColorAttributeName : NSColor.secondaryLabelColor
                     }];
        }
    }
    [NSGraphicsContext restoreGraphicsState];

    // Bezel outline & focus halo
    if (awayPeer) [tile setLineDash:(CGFloat[]){3, 2.5} count:2 phase:0];
    if (focused) {
        NSColor *accent = NSColor.controlAccentColor;
        NSBezierPath *halo = rounded(NSInsetRect(r, -1.5, -1.5), radius + 1.5);
        [[accent colorWithAlphaComponent:.22] setStroke];
        halo.lineWidth = 3;
        [halo stroke];
        [accent setStroke];
        tile.lineWidth = 1.6;
    } else if (lifted) {
        [NSColor.controlAccentColor setStroke];
        tile.lineWidth = 1.5;
    } else if (local) {
        [[NSColor.controlAccentColor colorWithAlphaComponent:dark ? .70 : .58] setStroke];
        tile.lineWidth = 1.0;
    } else if (awayPeer) {
        [[NSColor.systemOrangeColor colorWithAlphaComponent:.75] setStroke];
        tile.lineWidth = 1.0;
    } else {
        [(dark ? [NSColor colorWithWhite:1 alpha:online ? .20 : .10]
               : [NSColor colorWithWhite:0 alpha:online ? .14 : .08]) setStroke];
        tile.lineWidth = 0.75;
    }
    [tile stroke];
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
                CGFloat inset = MIN(9, NSHeight(line) * 0.22);
                segment(axis, NSMinX(line), NSMinY(line) + inset, NSMaxY(line) - inset, NO);
            }
        }
    }
    if (drag && snap.key) {
        NSRect point = oriented([self project:oriented(NSMakeRect(snap.seam, snap.alignment, 0, 0), snap.swap)],
                                snap.swap);
        NSRect bounds = oriented(self.bounds, snap.swap);
        segment(snap.swap, NSMinX(point), 6, NSHeight(bounds) - 6, YES);
        if (snap.aligned) segment(!snap.swap, NSMinY(point), 6, NSWidth(bounds) - 6, YES);
    }
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [self fit];
    BOOL dark = [self isDarkMode];
    NSBezierPath *well = rounded(NSInsetRect(self.bounds, .5, .5), 10);
    [(dark ? [NSColor colorWithWhite:1 alpha:.045] : [NSColor colorWithWhite:0 alpha:.032]) setFill];
    [well fill];
    [NSGraphicsContext saveGraphicsState];
    [well addClip];
    [(dark ? [NSColor colorWithWhite:1 alpha:.07] : [NSColor colorWithWhite:0 alpha:.065]) setFill];
    for (CGFloat y = 11; y < NSHeight(self.bounds); y += 14)
        for (CGFloat x = 11; x < NSWidth(self.bounds); x += 14)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x, y, 1.1, 1.1)] fill];
    for (NSDictionary *p in _peers)
        if (p != drag) [self drawTile:p dark:dark];
    if (drag) [self drawTile:drag dark:dark];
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
    [(dark ? [NSColor colorWithWhite:1 alpha:.10] : [NSColor colorWithWhite:0 alpha:.09]) setStroke];
    well.lineWidth = .5;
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
- (void)mouseEntered:(NSEvent *)event { [self mouseMoved:event]; }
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
    if (event.clickCount == 2 && active(hover)) {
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
    CGFloat snapR = MAX(24.0, 12.0 / MAX(0.02, zoom));
    CGFloat alignR = MAX(16.0, 8.0 / MAX(0.02, zoom));
    Snap next = nearest(r, siblings, snapR, alignR);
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
        NSPoint localOrigin = localBounds(drag).origin;
        a.arg_x = (int32_t)lround(fmax(INT32_MIN, fmin(INT32_MAX, snap.origin.x - localOrigin.x)));
        a.arg_y = (int32_t)lround(fmax(INT32_MIN, fmin(INT32_MAX, snap.origin.y - localOrigin.y)));
        if (a.arg_x != value(drag[@"x"]) || a.arg_y != value(drag[@"y"]))
            tele_mac_ui_push_action(self.host, &a);
    }
    [NSCursor.arrowCursor set];
    [self finishDrag];
    [self updateHover:p];
}
@end
