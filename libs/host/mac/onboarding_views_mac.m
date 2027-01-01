#import "host_mac_internal.h"
#import <QuartzCore/QuartzCore.h>

static NSColor *tint(NSColor *color, CGFloat alpha) { return [color colorWithAlphaComponent:alpha]; }
static void inAppearance(NSView *v, void (^block)(void)) {
    if (@available(macOS 11.0, *)) [v.effectiveAppearance performAsCurrentDrawingAppearance:block];
    else block();
}
static BOOL isDarkView(NSView *v) {
    return [[v.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
        isEqualToString:NSAppearanceNameDarkAqua];
}
static void edge(CALayer *l, CGFloat r, NSColor *c) {
    l.cornerRadius = r;
    if (@available(macOS 10.15, *)) l.cornerCurve = kCACornerCurveContinuous;
    l.borderWidth = 0.5;
    l.borderColor = c.CGColor;
}
static CALayer *tile(CALayer *p, CGRect f, CGFloat r, NSColor *fill) {
    CALayer *l = [CALayer layer];
    l.frame = f;
    l.backgroundColor = fill.CGColor;
    edge(l, r, NSColor.clearColor);
    [p addSublayer:l];
    return l;
}
static CAShapeLayer *circleRing(CALayer *p, CGPoint c, CGFloat r, CGFloat w, NSColor *stroke) {
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.bounds = CGRectMake(0, 0, r * 2, r * 2);
    ring.position = c;
    CGPathRef path = CGPathCreateWithEllipseInRect(ring.bounds, NULL);
    ring.path = path;
    CGPathRelease(path);
    ring.fillColor = nil;
    ring.strokeColor = stroke.CGColor;
    ring.lineWidth = w;
    [p addSublayer:ring];
    return ring;
}
static void loop(CALayer *l, NSString *k, NSArray *vals, NSArray *times, double dur, double off) {
    CAKeyframeAnimation *m = [CAKeyframeAnimation animationWithKeyPath:k];
    m.values = vals; m.keyTimes = times; m.duration = dur; m.timeOffset = off; m.repeatCount = HUGE_VALF;
    NSMutableArray *curves = [NSMutableArray array];
    for (NSUInteger i = 1; i < vals.count && vals.count < 20; i++)
        [curves addObject:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
    if (vals.count < 20) m.timingFunctions = curves;
    [l addAnimation:m forKey:k];
}
static void clearScene(CALayer *l) {
    for (CALayer *c in l.sublayers.copy) { clearScene(c); [c removeAllAnimations]; [c removeFromSuperlayer]; }
}
static NSBezierPath *rounded(NSRect f, CGFloat r) {
    return [NSBezierPath bezierPathWithRoundedRect:f xRadius:r yRadius:r];
}

NSImage *tele_mac_app_icon_image(CGFloat size) {
    size = MAX(16, size);
    return [NSImage imageWithSize:NSMakeSize(size, size) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        [NSGraphicsContext saveGraphicsState];
        NSAffineTransform *unit = [NSAffineTransform transform];
        [unit scaleBy:bounds.size.width / 64.0];
        [unit concat];
        NSBezierPath *body = [NSBezierPath bezierPath];
        [body moveToPoint:NSMakePoint(32, 3)];
        [body curveToPoint:NSMakePoint(61, 32) controlPoint1:NSMakePoint(56.5, 3) controlPoint2:NSMakePoint(61, 7.5)];
        [body curveToPoint:NSMakePoint(32, 61) controlPoint1:NSMakePoint(61, 56.5) controlPoint2:NSMakePoint(56.5, 61)];
        [body curveToPoint:NSMakePoint(3, 32) controlPoint1:NSMakePoint(7.5, 61) controlPoint2:NSMakePoint(3, 56.5)];
        [body curveToPoint:NSMakePoint(32, 3) controlPoint1:NSMakePoint(3, 7.5) controlPoint2:NSMakePoint(7.5, 3)];
        [body closePath];
        NSColor *top = [NSColor colorWithSRGBRed:.22 green:.48 blue:.96 alpha:1];
        NSColor *mid = [NSColor colorWithSRGBRed:.13 green:.29 blue:.68 alpha:1];
        NSColor *bot = [NSColor colorWithSRGBRed:.08 green:.14 blue:.34 alpha:1];
        [[[NSGradient alloc] initWithColors:@[ bot, mid, top ]] drawInBezierPath:body angle:90];
        [NSGraphicsContext saveGraphicsState];
        [body addClip];
        NSBezierPath *rim = [body copy];
        NSAffineTransform *shift = [NSAffineTransform transform];
        [shift translateXBy:0 yBy:-0.8];
        [rim transformUsingAffineTransform:shift];
        [tint(NSColor.whiteColor, .35) setStroke];
        rim.lineWidth = 1.0;
        [rim stroke];
        [NSGraphicsContext restoreGraphicsState];
        [tint(NSColor.blackColor, .28) setStroke];
        body.lineWidth = 0.75 * 64.0 / size;
        [body stroke];
        NSBezierPath *leftS = rounded(NSMakeRect(11, 24, 18, 16), 3.2), *rightS = rounded(NSMakeRect(33, 20, 20, 24), 3.6);
        [tint(NSColor.whiteColor, .18) setFill]; [leftS fill];
        [tint(NSColor.whiteColor, .26) setFill]; [rightS fill];
        [NSColor.whiteColor setStroke];
        leftS.lineWidth = rightS.lineWidth = 2.0;
        [leftS stroke]; [rightS stroke];
        [tint([NSColor colorWithSRGBRed:.55 green:.88 blue:1 alpha:1], .45) setFill];
        [rounded(NSMakeRect(28.5, 26.5, 5, 11), 2.5) fill];
        [NSColor.whiteColor setFill];
        [rounded(NSMakeRect(30, 28, 2, 8), 1) fill];
        [NSGraphicsContext restoreGraphicsState];
        return YES;
    }];
}

@interface TeleOnboardingStepperView : NSView
@property(copy) void (^onSelectStep)(NSInteger step);
- (void)setSelectedStep:(NSInteger)step animated:(BOOL)animated;
@end
@implementation TeleOnboardingStepperView {
    NSView *_capsule;
    NSMutableArray<NSButton *> *_buttons;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    _capsule = [[NSView alloc] initWithFrame:NSInsetRect(NSMakeRect(0, 0, frame.size.width / 3, frame.size.height), 3, 3)];
    _capsule.wantsLayer = YES;
    [self addSubview:_capsule];
    _buttons = [NSMutableArray array];
    for (NSString *name in @[ @"1  Your Desk", @"2  Permissions", @"3  Pair & Settings" ]) {
        NSButton *b = [NSButton buttonWithTitle:name target:self action:@selector(selectSegment:)];
        b.tag = _buttons.count;
        b.bordered = NO;
        b.frame = NSMakeRect(b.tag * frame.size.width / 3, 0, frame.size.width / 3, frame.size.height);
        [_buttons addObject:b];
        [self addSubview:b];
    }
    [self updateColors];
    return self;
}
- (void)updateColors {
    inAppearance(self, ^{
        BOOL dark = isDarkView(self);
        edge(self.layer, 16, dark ? tint(NSColor.whiteColor, .10) : tint(NSColor.blackColor, .08));
        self.layer.backgroundColor = (dark ? tint(NSColor.whiteColor, .06) : tint(NSColor.blackColor, .05)).CGColor;
        edge(_capsule.layer, 13, dark ? tint(NSColor.whiteColor, .14) : tint(NSColor.blackColor, .06));
        _capsule.layer.backgroundColor = (dark ? [NSColor colorWithWhite:1 alpha:.13] : NSColor.whiteColor).CGColor;
        _capsule.layer.shadowColor = NSColor.blackColor.CGColor;
        _capsule.layer.shadowOpacity = dark ? .25 : .08;
        _capsule.layer.shadowRadius = 2.5;
        _capsule.layer.shadowOffset = CGSizeMake(0, -1);
    });
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateColors]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateColors]; }
- (void)selectSegment:(NSButton *)s { if (self.onSelectStep) self.onSelectStep(s.tag); }
- (void)setSelectedStep:(NSInteger)step animated:(BOOL)animated {
    for (NSButton *b in _buttons) {
        BOOL sel = step == b.tag;
        b.font = [NSFont systemFontOfSize:12 weight:sel ? NSFontWeightSemibold : NSFontWeightRegular];
        b.contentTintColor = sel ? NSColor.labelColor : NSColor.secondaryLabelColor;
        b.accessibilitySelected = sel;
    }
    NSPoint origin = NSMakePoint(3 + step * self.bounds.size.width / 3, 3);
    if (!animated) return [_capsule setFrameOrigin:origin];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = .22;
        c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_capsule.animator setFrameOrigin:origin];
    } completionHandler:nil];
}
@end

static CGFloat scalar(id v) { return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : 0; }
static NSRect geometry(NSDictionary *d) { return NSMakeRect(scalar(d[@"x"]), scalar(d[@"y"]), scalar(d[@"width"]), scalar(d[@"height"])); }

static void captions(NSDictionary *d, NSRect frame, BOOL dark) {
    NSRect src = geometry(d);
    NSString *res = [NSString stringWithFormat:@"%.0f × %.0f", NSWidth(src), NSHeight(src)];
    CGFloat sc = scalar(d[@"scale_milli"]) / 1000.0, hz = scalar(d[@"refresh_mhz"]) / 1000.0;
    if (sc <= 0) sc = 1;
    NSString *scaleBadge = sc > 1.0 ? [NSString stringWithFormat:@"%.3g× Retina", sc]
                                    : [NSString stringWithFormat:@"%.3g×", sc];
    NSArray *badges = @[ scaleBadge, hz ? [NSString stringWithFormat:@"%.3g Hz", hz] : @"60 Hz" ];
    NSDictionary *tAttr = @{NSFontAttributeName : [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold], NSForegroundColorAttributeName : NSColor.labelColor};
    NSDictionary *sAttr = @{NSFontAttributeName : [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium], NSForegroundColorAttributeName : NSColor.secondaryLabelColor};
    CGFloat totalW = -6, labelW = [res sizeWithAttributes:tAttr].width;
    for (NSString *s in badges) totalW += [s sizeWithAttributes:sAttr].width + 20;
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:NSMidX(frame) yBy:NSMidY(frame) + 2];
    [t scaleBy:MIN(1, MIN(NSWidth(frame) / (MAX(totalW, labelW) + 22), NSHeight(frame) / 62))];
    [t concat];
    [res drawAtPoint:NSMakePoint(-labelW / 2, -20) withAttributes:tAttr];
    CGFloat x = -totalW / 2;
    for (NSString *s in badges) {
        NSSize sz = [s sizeWithAttributes:sAttr];
        CGFloat w = sz.width + 14;
        [(dark ? tint(NSColor.whiteColor, .10) : tint(NSColor.blackColor, .06)) setFill];
        [rounded(NSMakeRect(x, 4, w, 18), 9) fill];
        [s drawAtPoint:NSMakePoint(x + 7, 4 + (18 - sz.height) / 2 - 0.5) withAttributes:sAttr];
        x += w + 6;
    }
    [NSGraphicsContext restoreGraphicsState];
}

@interface TeleOnboardingDeskView : NSView
@property(nonatomic, copy) NSArray *displays;
- (void)setAnimating:(BOOL)animating;
@end
@implementation TeleOnboardingDeskView
- (BOOL)isFlipped { return YES; }
- (void)updateBorder {
    inAppearance(self, ^{
        self.wantsLayer = YES;
        edge(self.layer, 12, isDarkView(self) ? tint(NSColor.whiteColor, .09) : tint(NSColor.blackColor, .075));
        self.layer.masksToBounds = YES;
    });
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateBorder]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateBorder]; self.needsDisplay = YES; }
- (void)setAnimating:(BOOL)animating { (void)animating; [self updateBorder]; self.needsDisplay = YES; }
- (void)setDisplays:(NSArray *)displays { if (![_displays isEqual:displays]) { _displays = displays.copy; self.needsDisplay = YES; } }
- (void)drawRect:(NSRect)dirty {
    [super drawRect:dirty];
    BOOL dark = isDarkView(self);
    [(dark ? tint(NSColor.whiteColor, .04) : tint(NSColor.blackColor, .025)) setFill];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    [(dark ? tint(NSColor.whiteColor, .055) : tint(NSColor.blackColor, .05)) setFill];
    for (int x = 12; x < NSWidth(self.bounds); x += 14)
        for (int y = 10; y < NSHeight(self.bounds); y += 14)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x, y, 1.1, 1.1)] fill];
    NSRect extent = NSZeroRect;
    NSDictionary *primary = nil;
    for (NSDictionary *d in _displays) {
        if (NSIsEmptyRect(geometry(d))) continue;
        extent = NSUnionRect(extent, geometry(d));
        if (!primary || scalar(d[@"primary"] ?: d[@"is_primary"])) primary = d;
    }
    if (!primary) {
        NSString *msg = @"Detecting displays…";
        NSDictionary *a = @{NSFontAttributeName : [NSFont systemFontOfSize:12], NSForegroundColorAttributeName : NSColor.secondaryLabelColor};
        NSSize sz = [msg sizeWithAttributes:a];
        [msg drawAtPoint:NSMakePoint(NSMidX(self.bounds) - sz.width / 2, NSMidY(self.bounds) - sz.height / 2) withAttributes:a];
        return;
    }
    CGFloat fit = MIN((NSWidth(self.bounds) - 48) / NSWidth(extent), (NSHeight(self.bounds) - 46) / NSHeight(extent));
    for (NSDictionary *d in _displays) {
        NSRect r = geometry(d);
        if (NSIsEmptyRect(r)) continue;
        r = NSMakeRect(NSMidX(self.bounds) + (NSMinX(r) - NSMidX(extent)) * fit,
                       NSMidY(self.bounds) - 6 + (NSMinY(r) - NSMidY(extent)) * fit, NSWidth(r) * fit, NSHeight(r) * fit);
        CGFloat foot = MIN(11, MIN(NSWidth(r), NSHeight(r)) * .11);
        [(dark ? tint(NSColor.whiteColor, .20) : tint(NSColor.blackColor, .18)) setFill];
        [rounded(NSMakeRect(NSMidX(r) - foot * .36, NSMaxY(r) - 1, foot * .72, foot + 1), 1) fill];
        [rounded(NSMakeRect(NSMidX(r) - foot * 1.9, NSMaxY(r) + foot - 0.5, foot * 3.8, 2.5), 1.2) fill];
        BOOL isPrim = d == primary;
        NSBezierPath *screen = rounded(r, 7);
        [NSGraphicsContext saveGraphicsState];
        NSShadow *sh = [NSShadow new]; sh.shadowBlurRadius = 7; sh.shadowOffset = NSMakeSize(0, -2);
        sh.shadowColor = tint(NSColor.blackColor, dark ? .34 : .10);
        [sh set];
        [(dark ? [NSColor colorWithSRGBRed:.18 green:.19 blue:.22 alpha:1] : NSColor.whiteColor) setFill];
        [screen fill];
        [NSGraphicsContext restoreGraphicsState];
        NSColor *top = isPrim ? (dark ? [NSColor colorWithSRGBRed:.22 green:.235 blue:.265 alpha:1] : NSColor.whiteColor)
                              : (dark ? [NSColor colorWithSRGBRed:.18 green:.19 blue:.215 alpha:1] : [NSColor colorWithSRGBRed:.985 green:.988 blue:.995 alpha:1]);
        NSColor *bot = isPrim ? (dark ? [NSColor colorWithSRGBRed:.16 green:.175 blue:.20 alpha:1] : [NSColor colorWithSRGBRed:.945 green:.955 blue:.97 alpha:1])
                              : (dark ? [NSColor colorWithSRGBRed:.145 green:.15 blue:.175 alpha:1] : [NSColor colorWithSRGBRed:.94 green:.945 blue:.96 alpha:1]);
        [[[NSGradient alloc] initWithStartingColor:top endingColor:bot] drawInBezierPath:screen angle:90];
        [NSGraphicsContext saveGraphicsState];
        [screen addClip];
        if (isPrim) {
            [(dark ? tint(NSColor.whiteColor, .14) : tint(NSColor.whiteColor, .90)) setFill];
            NSRectFillUsingOperation(NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 5.5), NSCompositingOperationSourceOver);
            [(dark ? tint(NSColor.whiteColor, .09) : tint(NSColor.blackColor, .07)) setFill];
            NSRectFillUsingOperation(NSMakeRect(NSMinX(r), NSMinY(r) + 5.5, NSWidth(r), .5), NSCompositingOperationSourceOver);
        }
        captions(d, r, dark);
        [NSGraphicsContext restoreGraphicsState];
        [(isPrim ? (dark ? tint(NSColor.whiteColor, .22) : tint(NSColor.blackColor, .16))
                 : (dark ? tint(NSColor.whiteColor, .13) : tint(NSColor.blackColor, .11))) setStroke];
        screen.lineWidth = isPrim ? 1.0 : .75;
        [screen stroke];
    }
}
@end

@interface TeleDraggableAppIconView : NSView <NSDraggingSource>
+ (NSURL *)draggableAppURL;
- (NSDraggingItem *)makeDraggingItem;
@end
@implementation TeleDraggableAppIconView {
    NSTrackingArea *_tracking;
    CALayer *_icon;
    NSPoint _start;
    BOOL _armed;
}
+ (NSURL *)draggableAppURL {
    NSURL *bundle = NSBundle.mainBundle.bundleURL;
    if ([bundle.pathExtension.lowercaseString isEqual:@"app"]) return bundle;
    NSURL *exe = NSBundle.mainBundle.executableURL;
    for (NSURL *u = exe.URLByDeletingLastPathComponent; u.path.length > 1; u = u.URLByDeletingLastPathComponent)
        if ([u.pathExtension.lowercaseString isEqual:@"app"]) return u;
    NSString *sys = @"/Applications/Telesthetic.app";
    if ([NSFileManager.defaultManager fileExistsAtPath:sys]) return [NSURL fileURLWithPath:sys];
    NSString *usr = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Telesthetic.app"];
    if ([NSFileManager.defaultManager fileExistsAtPath:usr]) return [NSURL fileURLWithPath:usr];
    return exe ?: [NSURL fileURLWithPath:sys];
}
+ (NSImage *)resolvedAppIcon:(CGFloat)size {
    NSURL *u = [self draggableAppURL];
    if (u.isFileURL && [NSFileManager.defaultManager fileExistsAtPath:u.path]) {
        NSBundle *b = [NSBundle bundleWithURL:u];
        if (b.infoDictionary[@"CFBundleIconFile"] || b.infoDictionary[@"CFBundleIconName"]) {
            NSImage *ic = [NSWorkspace.sharedWorkspace iconForFile:u.path];
            if (ic) { ic.size = NSMakeSize(size, size); return ic; }
        }
    }
    return tele_mac_app_icon_image(size);
}
- (NSRect)iconFrame { return NSMakeRect(NSMidX(self.bounds) - 22, 37, 44, 44); }
- (NSDraggingItem *)makeDraggingItem {
    NSURL *u = self.class.draggableAppURL;
    if (!u) return nil;
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:u];
    [item setDraggingFrame:self.iconFrame contents:[self.class resolvedAppIcon:48]];
    return item;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    _icon = tile(self.layer, self.iconFrame, 0, nil);
    _icon.contentsScale = 2;
    _icon.contents = [[self.class resolvedAppIcon:48] layerContentsForContentsScale:2.0];
    _icon.shadowOffset = CGSizeMake(0, -2); _icon.shadowRadius = 4; _icon.shadowOpacity = .18;
    NSTextField *t = [NSTextField labelWithString:@"Telesthetic.app"];
    t.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
    t.alignment = NSTextAlignmentCenter; t.frame = NSMakeRect(4, 19, frame.size.width - 8, 16);
    [self addSubview:t];
    NSTextField *h = [NSTextField labelWithString:@"Drag into Accessibility"];
    h.font = [NSFont systemFontOfSize:10 weight:NSFontWeightRegular];
    h.textColor = NSColor.secondaryLabelColor; h.alignment = NSTextAlignmentCenter;
    h.frame = NSMakeRect(4, 5, frame.size.width - 8, 14);
    [self addSubview:h];
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                             options:NSTrackingInVisibleRect | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingCursorUpdate
                                               owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
    self.toolTip = @"Drag Telesthetic.app straight into System Settings → Privacy & Security → Accessibility";
    [self updateColors];
    return self;
}
- (void)updateColors {
    inAppearance(self, ^{
        BOOL dark = isDarkView(self);
        edge(self.layer, 10, tint(NSColor.controlAccentColor, dark ? .38 : .32));
        self.layer.borderWidth = 1.0;
        self.layer.backgroundColor = tint(NSColor.controlAccentColor, dark ? .08 : .055).CGColor;
    });
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateColors]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateColors]; }
- (void)viewDidHide { [super viewDidHide]; _armed = NO; [self lift:NO]; [_icon removeAllAnimations]; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (NSView *)hitTest:(NSPoint)p { return (!self.hidden && NSPointInRect(p, self.frame)) ? self : nil; }
- (void)cursorUpdate:(NSEvent *)e { (void)e; [(_armed ? NSCursor.closedHandCursor : NSCursor.openHandCursor) set]; }
- (void)lift:(BOOL)hover {
    [CATransaction begin]; [CATransaction setAnimationDuration:.16];
    _icon.transform = hover ? CATransform3DMakeScale(1.07, 1.07, 1) : CATransform3DIdentity;
    _icon.shadowOpacity = hover ? .30 : .18;
    [CATransaction commit];
}
- (void)mouseEntered:(NSEvent *)e { [self cursorUpdate:e]; [self lift:YES]; }
- (void)mouseExited:(NSEvent *)e { (void)e; [self lift:NO]; [NSCursor.arrowCursor set]; }
- (void)mouseDown:(NSEvent *)e { _start = e.locationInWindow; _armed = YES; [NSCursor.closedHandCursor set]; }
- (void)mouseUp:(NSEvent *)e { (void)e; _armed = NO; [NSCursor.openHandCursor set]; }
- (void)mouseDragged:(NSEvent *)e {
    NSPoint p = e.locationInWindow;
    if (!_armed || hypot(p.x - _start.x, p.y - _start.y) <= 3) return;
    _armed = NO; [self lift:NO];
    NSDraggingItem *item = [self makeDraggingItem];
    if (item) [self beginDraggingSessionWithItems:@[ item ] event:e source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c {
    (void)s; (void)c; return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric;
}
@end

static NSValue *point(CGFloat x, CGFloat y) { return [NSValue valueWithPoint:NSMakePoint(x, y)]; }
static CATextLayer *textLayer(CALayer *p, NSString *s, CGRect r, CGFloat sz, NSFontWeight w, NSColor *c) {
    CATextLayer *l = [CATextLayer layer];
    l.frame = r;
    l.string = [[NSAttributedString alloc] initWithString:s attributes:@{
        NSFontAttributeName : [NSFont systemFontOfSize:sz weight:w], NSForegroundColorAttributeName : c}];
    l.contentsScale = 2;
    [p addSublayer:l];
    return l;
}

@interface TelePermissionGuideView : NSView
- (void)startAnimating;
- (void)stopAnimating;
@end
@implementation TelePermissionGuideView {
    BOOL _running;
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (self.window && _running) [self startAnimating]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; if (_running) [self startAnimating]; }
- (void)stopAnimating { _running = NO; clearScene(self.layer); }
- (void)startAnimating {
    _running = YES;
    self.wantsLayer = YES;
    clearScene(self.layer);
    inAppearance(self, ^{
        BOOL dark = isDarkView(self);
        NSColor *ink = dark ? [NSColor colorWithSRGBRed:.93 green:.94 blue:.96 alpha:1]
                            : [NSColor colorWithSRGBRed:.11 green:.12 blue:.14 alpha:1];
        NSColor *green = [NSColor.systemGreenColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace]
                         ?: [NSColor colorWithSRGBRed:.20 green:.78 blue:.35 alpha:1];
        NSColor *winBg = dark ? [NSColor colorWithSRGBRed:.17 green:.18 blue:.20 alpha:1] : NSColor.whiteColor;
        NSColor *listBg = dark ? tint(NSColor.whiteColor, .045) : [NSColor colorWithSRGBRed:.96 green:.965 blue:.978 alpha:1];
        NSColor *border = dark ? tint(NSColor.whiteColor, .14) : tint(NSColor.blackColor, .12);
        NSColor *sep = [NSColor.separatorColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: border;

        // Subtle muted directional chevrons in the gap (x = 18..58)
        for (int i = 0; i < 3; i++) {
            CAShapeLayer *chev = [CAShapeLayer layer];
            CGMutablePathRef path = CGPathCreateMutable();
            CGPathMoveToPoint(path, NULL, 0, 10);
            CGPathAddLineToPoint(path, NULL, 5, 5);
            CGPathAddLineToPoint(path, NULL, 0, 0);
            chev.path = path;
            CGPathRelease(path);
            chev.frame = CGRectMake(18 + i * 16, 39, 8, 10);
            chev.fillColor = nil; chev.strokeColor = tint(ink, dark ? .38 : .34).CGColor;
            chev.lineWidth = 1.5; chev.lineCap = kCALineCapRound; chev.lineJoin = kCALineJoinRound;
            chev.opacity = 0.25 + i * 0.16;
            [self.layer addSublayer:chev];
            loop(chev, @"opacity", @[ @.18, @.58, @.18 ], @[ @0, @.45, @1 ], 2.0, (2 - i) * 0.26);
        }

        // Subtle floating ghost app icon arcing above the chevrons toward the Accessibility list
        CALayer *ghost = tile(self.layer, CGRectMake(28, 56, 20, 20), 0, nil);
        ghost.contentsScale = 2;
        ghost.contents = [tele_mac_app_icon_image(24) layerContentsForContentsScale:2.0];
        ghost.opacity = 0.78;
        ghost.shadowColor = NSColor.blackColor.CGColor;
        ghost.shadowRadius = 4; ghost.shadowOffset = CGSizeMake(0, -2); ghost.shadowOpacity = dark ? .38 : .16;
        loop(ghost, @"position", @[ point(14, 58), point(44, 68), point(114, 34), point(114, 34) ], @[ @0, @.35, @.68, @1 ], 3.2, 1.1);
        loop(ghost, @"opacity", @[ @0, @.82, @.82, @0, @0 ], @[ @0, @.12, @.58, @.72, @1 ], 3.2, 1.1);
        loop(ghost, @"transform.scale", @[ @.9, @1.04, @.72, @.72 ], @[ @0, @.35, @.68, @1 ], 3.2, 1.1);

        // Right miniature System Settings -> Accessibility target window (calm neutral border)
        CALayer *card = tile(self.layer, CGRectMake(84, 2, 244, 84), 10, winBg);
        edge(card, 10, border);
        card.shadowColor = NSColor.blackColor.CGColor;
        card.shadowOpacity = dark ? .24 : .07; card.shadowRadius = 4; card.shadowOffset = CGSizeMake(0, -1);
        NSArray<NSColor *> *dots = @[
            [NSColor colorWithSRGBRed:1 green:.37 blue:.34 alpha:.60],
            [NSColor colorWithSRGBRed:1 green:.74 blue:.18 alpha:.60],
            [NSColor colorWithSRGBRed:.16 green:.79 blue:.25 alpha:.60]
        ];
        for (int i = 0; i < 3; i++) tile(card, CGRectMake(10 + 9 * i, 68, 6, 6), 3, dots[i]);
        NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
        center.alignment = NSTextAlignmentCenter;
        CATextLayer *title = textLayer(card, @"Accessibility", CGRectMake(0, 62, 244, 15), 10.5, NSFontWeightSemibold, ink);
        title.alignmentMode = kCAAlignmentCenter;
        title.string = [[NSAttributedString alloc] initWithString:@"Accessibility" attributes:@{
            NSFontAttributeName : [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName : ink, NSParagraphStyleAttributeName : center}];

        CALayer *list = tile(card, CGRectMake(8, 7, 228, 51), 7, listBg);
        edge(list, 7, tint(sep, dark ? .85 : .75));
        list.borderWidth = 0.75;
        tile(list, CGRectMake(10, 31, 14, 14), 3.5, tint(ink, .14));
        tile(list, CGRectMake(31, 36, 72, 4), 2, tint(ink, .12));
        tile(list, CGRectMake(10, 26, 208, .5), 0, dark ? tint(NSColor.whiteColor, .10) : tint(NSColor.blackColor, .08));

        CALayer *row = tile(list, CGRectMake(0, 0, 228, 25), 0, nil);
        CALayer *miniIcon = tile(row, CGRectMake(10, 5, 15, 15), 0, nil);
        miniIcon.contentsScale = 2;
        miniIcon.contents = [tele_mac_app_icon_image(18) layerContentsForContentsScale:2.0];
        textLayer(row, @"Telesthetic", CGRectMake(31, 4, 110, 16), 10.5, NSFontWeightMedium, ink);
        CALayer *sw = tile(row, CGRectMake(192, 6, 26, 14), 7, tint(green, .85));
        tile(sw, CGRectMake(13, 1.5, 11, 11), 5.5, NSColor.whiteColor);
        textLayer(row, @"✓", CGRectMake(174, 4, 14, 16), 11, NSFontWeightBold, tint(green, .85));
    });
}
@end

@interface TeleOnboardingRadarView : NSView
- (void)showPeers:(NSArray *)peers;
- (void)stop;
@end
@implementation TeleOnboardingRadarView {
    CALayer *_nodes;
    NSArray *_lastPeers;
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (_nodes) { NSArray *p = _lastPeers; [self stop]; [self showPeers:p ?: @[]]; }
}
- (void)stop { clearScene(self.layer); _nodes = nil; }
- (void)showPeers:(NSArray *)peers {
    _lastPeers = peers.copy;
    self.wantsLayer = YES;
    inAppearance(self, ^{
        NSColor *accent = NSColor.controlAccentColor;
        CGPoint center = CGPointMake(NSMidX(self.bounds), NSMidY(self.bounds));
        CGFloat maxR = MIN(center.x, center.y) - 6;
        if (!_nodes) {
            circleRing(self.layer, center, maxR * 0.48, 0.75, tint(accent, .15));
            circleRing(self.layer, center, maxR * 0.92, 0.75, tint(accent, .13));
            for (int i = 0; i < 3; i++) {
                CAShapeLayer *pulse = circleRing(self.layer, center, maxR, 0.85, accent);
                pulse.opacity = 0;
                loop(pulse, @"transform.scale", @[ @.15, @1.0 ], nil, 3.2, i * 1.06);
                loop(pulse, @"opacity", @[ @.28, @0 ], nil, 3.2, i * 1.06);
            }
            _nodes = tile(self.layer, self.bounds, 0, nil);
        }
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        clearScene(_nodes);
        CALayer *dot0 = tile(_nodes, CGRectMake(center.x - 4, center.y - 4, 8, 8), 4, tint(accent, .82));
        dot0.shadowColor = accent.CGColor; dot0.shadowRadius = 3; dot0.shadowOpacity = .25; dot0.shadowOffset = CGSizeZero;
        NSUInteger idx = 0;
        for (NSDictionary *peer in peers) {
            CGFloat str = scalar(peer[@"ble_rssi_dbm"]) ?: -72;
            CGFloat rad = 16 + (maxR - 20) * MIN(1, MAX(0, (-str - 45) / 45));
            CGFloat ang = 1.12 + idx++ * 2.39996;
            CALayer *dot = tile(_nodes, CGRectMake(center.x + rad * cos(ang) - 3.5, center.y + rad * sin(ang) - 3.5, 7, 7),
                                3.5, NSColor.systemGreenColor);
            dot.shadowColor = dot.backgroundColor; dot.shadowOffset = CGSizeZero; dot.shadowRadius = 4; dot.shadowOpacity = .5;
        }
        [CATransaction commit];
    });
}
@end

@interface TelePositionPreview : NSView
@property(nonatomic) BOOL enabled;
- (void)setActive:(BOOL)active;
@end
@implementation TelePositionPreview {
    BOOL _active;
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self render]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self render]; }
- (void)setEnabled:(BOOL)e { if (_enabled != e) { _enabled = e; [self render]; } }
- (void)setActive:(BOOL)a { _active = a; [self render]; }
- (void)render {
    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    clearScene(self.layer);
    inAppearance(self, ^{
        BOOL dark = isDarkView(self);
        NSColor *accent = NSColor.controlAccentColor;
        NSColor *border = dark ? tint(NSColor.whiteColor, .34) : tint(NSColor.blackColor, .28);
        NSColor *fill = dark ? tint(NSColor.whiteColor, .08) : NSColor.whiteColor;
        CALayer *mac = tile(self.layer, CGRectMake(14, 11, 28, 19), 3, fill);
        edge(mac, 3, _enabled ? tint(accent, .52) : border); mac.borderWidth = 1;
        tile(self.layer, CGRectMake(11, 8, 34, 2), 1, border);
        CALayer *ipad = tile(self.layer, CGRectMake(46, 13, 20, 15), 3, fill);
        edge(ipad, 3, border); ipad.borderWidth = 1;
        if (_enabled) {
            CALayer *seam = tile(self.layer, CGRectMake(43, 14, 2, 13), 1, tint(accent, .72));
            seam.shadowColor = accent.CGColor; seam.shadowOpacity = .35; seam.shadowRadius = 2; seam.shadowOffset = CGSizeZero;
            if (_active) loop(seam, @"opacity", @[ @.35, @.90, @.35 ], nil, 2.2, 0);
        }
    });
}
@end

@interface TeleSetupCard : NSView
@property(nonatomic, strong) NSColor *tintFill;
@end
@implementation TeleSetupCard
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 10;
    if (@available(macOS 10.15, *)) self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = .5;
    [self applyAppearance];
    return self;
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self applyAppearance]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self applyAppearance]; }
- (void)setTintFill:(NSColor *)color { _tintFill = color; [self applyAppearance]; }
- (void)applyAppearance {
    inAppearance(self, ^{
        BOOL dark = isDarkView(self);
        self.layer.backgroundColor = (self.tintFill ?: (dark ? tint(NSColor.whiteColor, .05) : tint(NSColor.whiteColor, .78))).CGColor;
        self.layer.borderColor = (dark ? tint(NSColor.whiteColor, .10) : tint(NSColor.blackColor, .09)).CGColor;
    });
}
@end

@interface TeleSetupMaterial : NSVisualEffectView
@end
@implementation TeleSetupMaterial
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.material = NSVisualEffectMaterialWindowBackground;
    self.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    self.state = NSVisualEffectStateActive;
    return self;
}
@end

@interface TeleOnboardingWindow : NSWindow
@property(copy) void (^escape)(void);
@property(copy) BOOL (^shortcut)(NSString *);
@end
@implementation TeleOnboardingWindow
- (void)cancelOperation:(id)s { (void)s; if (self.escape) self.escape(); }
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    NSString *key = e.charactersIgnoringModifiers;
    NSEventModifierFlags f = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                NSEventModifierFlagShift | NSEventModifierFlagControl);
    if (!f && [key isEqual:@"\e"]) { [self cancelOperation:nil]; return YES; }
    if ((f == NSEventModifierFlagCommand && [key isEqual:@"c"]) || (!f && ([key isEqual:@"\r"] || [key isEqual:@"\003"])))
        if (self.shortcut && self.shortcut(key)) return YES;
    return [super performKeyEquivalent:e];
}
@end

typedef NS_ENUM(NSInteger, TeleCtaStyle) {
    TeleCtaPrimary = 0,
    TeleCtaSecondary,
    TeleCtaLink,
    TeleCtaMuted,
};
@interface TeleCtaButton : NSButton
@property(nonatomic) TeleCtaStyle ctaStyle;
@property(nonatomic) CGFloat cornerRadius;
@property(nonatomic, strong) NSColor *accentColor;
@end
@implementation TeleCtaButton {
    BOOL _hovered;
    NSTrackingArea *_track;
}
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) { self.bordered = NO; _cornerRadius = 8; }
    return self;
}
- (void)setCtaStyle:(TeleCtaStyle)s { if (_ctaStyle != s) { _ctaStyle = s; self.needsDisplay = YES; } }
- (void)setCornerRadius:(CGFloat)r { if (_cornerRadius != r) { _cornerRadius = r; self.needsDisplay = YES; } }
- (void)setAccentColor:(NSColor *)c { _accentColor = c; self.needsDisplay = YES; }
- (void)setTitle:(NSString *)t { [super setTitle:t]; self.needsDisplay = YES; }
- (void)setContentTintColor:(NSColor *)c { [super setContentTintColor:c]; self.needsDisplay = YES; }
- (void)setEnabled:(BOOL)e { [super setEnabled:e]; if (!e) _hovered = NO; self.needsDisplay = YES; }
- (void)viewWillMoveToWindow:(NSWindow *)w { [super viewWillMoveToWindow:w]; if (_hovered) { _hovered = NO; self.needsDisplay = YES; } }
- (void)viewDidHide { [super viewDidHide]; if (_hovered) { _hovered = NO; self.needsDisplay = YES; } }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingInVisibleRect | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)mouseEntered:(NSEvent *)e { (void)e; if (self.enabled) { _hovered = YES; self.needsDisplay = YES; } }
- (void)mouseExited:(NSEvent *)e { (void)e; _hovered = NO; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BOOL dark = isDarkView(self), en = self.enabled, hi = _hovered && en, pr = self.isHighlighted && en;
    NSColor *acc = _accentColor ?: NSColor.controlAccentColor, *fill = nil, *stroke = nil, *fg = nil;
    if (_ctaStyle == TeleCtaPrimary) {
        fill = !en ? tint(acc, .38) : pr ? [acc blendedColorWithFraction:.18 ofColor:NSColor.blackColor]
             : hi  ? [acc blendedColorWithFraction:.10 ofColor:NSColor.whiteColor] : acc;
        stroke = dark ? tint(NSColor.whiteColor, .16) : tint(NSColor.blackColor, .10);
        fg = self.contentTintColor ?: (en ? NSColor.whiteColor : tint(NSColor.whiteColor, .75));
    } else if (_ctaStyle == TeleCtaSecondary) {
        fill = dark ? tint(NSColor.whiteColor, !en ? .03 : pr ? .18 : hi ? .13 : .08)
                    : tint(NSColor.blackColor, !en ? .025 : pr ? .13 : hi ? .085 : .05);
        stroke = dark ? tint(NSColor.whiteColor, en ? .14 : .07) : tint(NSColor.blackColor, en ? .12 : .06);
        fg = self.contentTintColor ?: (en ? tint(NSColor.labelColor, .90) : tint(NSColor.labelColor, .36));
    } else if (_ctaStyle == TeleCtaLink) {
        fill = pr ? (dark ? tint(NSColor.whiteColor, .13) : tint(NSColor.blackColor, .095))
             : hi ? (dark ? tint(NSColor.whiteColor, .08) : tint(NSColor.blackColor, .055)) : nil;
        fg = self.contentTintColor ?: (!en ? NSColor.tertiaryLabelColor : hi ? NSColor.labelColor : NSColor.secondaryLabelColor);
    } else {
        fill = dark ? tint(NSColor.whiteColor, !en ? .02 : pr ? .11 : hi ? .075 : .035)
                    : tint(NSColor.blackColor, !en ? .015 : pr ? .085 : hi ? .055 : .025);
        stroke = dark ? tint(NSColor.whiteColor, en ? .09 : .06) : tint(NSColor.blackColor, en ? .08 : .055);
        fg = self.contentTintColor ?: (en ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor);
    }
    if (fill) { [fill setFill]; [rounded(self.bounds, _cornerRadius) fill]; }
    if (stroke) {
        NSBezierPath *b = rounded(NSInsetRect(self.bounds, .25, .25), MAX(0, _cornerRadius - .25));
        [stroke setStroke]; b.lineWidth = .5; [b stroke];
    }
    if (!self.title.length) return;
    NSDictionary *attrs = @{NSFontAttributeName : self.font ?: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                            NSForegroundColorAttributeName : fg};
    NSSize sz = [self.title sizeWithAttributes:attrs];
    CGFloat x = floor((NSWidth(self.bounds) - sz.width) / 2.0);
    CGFloat y = floor((NSHeight(self.bounds) - sz.height) / 2.0) - (self.isFlipped ? 0.5 : 0.0);
    [self.title drawAtPoint:NSMakePoint(x, y) withAttributes:attrs];
}
@end
