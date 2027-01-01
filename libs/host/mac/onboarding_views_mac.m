#import "host_mac_internal.h"
#import <QuartzCore/QuartzCore.h>

static NSColor *tint(NSColor *color, CGFloat alpha) {
    return [color colorWithAlphaComponent:alpha];
}

static void edge(CALayer *layer, CGFloat radius, NSColor *color) {
    layer.cornerRadius = radius;
    if (@available(macOS 10.15, *)) layer.cornerCurve = kCACornerCurveContinuous;
    layer.borderWidth = 0.5;
    layer.borderColor = color.CGColor;
}

static CALayer *tile(CALayer *parent, CGRect frame, CGFloat radius, NSColor *fill) {
    CALayer *layer = [CALayer layer];
    layer.frame = frame;
    layer.backgroundColor = fill.CGColor;
    edge(layer, radius, NSColor.clearColor);
    [parent addSublayer:layer];
    return layer;
}

static void loop(CALayer *layer, NSString *key, NSArray *values, NSArray *times,
                 double duration, double offset) {
    CAKeyframeAnimation *motion = [CAKeyframeAnimation animationWithKeyPath:key];
    motion.values = values;
    motion.keyTimes = times;
    motion.duration = duration;
    motion.timeOffset = offset;
    motion.repeatCount = HUGE_VALF;
    NSMutableArray *curves = [NSMutableArray array];
    for (NSUInteger i = 1; i < values.count && values.count < 20; i++)
        [curves addObject:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
    if (values.count < 20) motion.timingFunctions = curves;
    [layer addAnimation:motion forKey:key];
}

static void clearScene(CALayer *layer) {
    for (CALayer *child in layer.sublayers.copy) {
        clearScene(child);
        [child removeAllAnimations];
        [child removeFromSuperlayer];
    }
}

static NSBezierPath *rounded(NSRect frame, CGFloat radius) {
    return [NSBezierPath bezierPathWithRoundedRect:frame xRadius:radius yRadius:radius];
}

NSImage *tele_mac_app_icon_image(CGFloat size) {
    size = MAX(16, size);
    return [NSImage imageWithSize:NSMakeSize(size,size) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        [NSGraphicsContext saveGraphicsState];
        NSAffineTransform *unit = [NSAffineTransform transform];
        [unit scaleBy:bounds.size.width/64];
        [unit concat];
        NSBezierPath *body = [NSBezierPath bezierPath];
        [body moveToPoint:NSMakePoint(32,2)];
        [body curveToPoint:NSMakePoint(62,32) controlPoint1:NSMakePoint(59,2) controlPoint2:NSMakePoint(62,5)];
        [body curveToPoint:NSMakePoint(32,62) controlPoint1:NSMakePoint(62,59) controlPoint2:NSMakePoint(59,62)];
        [body curveToPoint:NSMakePoint(2,32) controlPoint1:NSMakePoint(5,62) controlPoint2:NSMakePoint(2,59)];
        [body curveToPoint:NSMakePoint(32,2) controlPoint1:NSMakePoint(2,5) controlPoint2:NSMakePoint(5,2)];
        [body closePath];
        NSColor *top = [NSColor colorWithSRGBRed:.40 green:.46 blue:.53 alpha:1];
        NSColor *base = [NSColor colorWithSRGBRed:.10 green:.12 blue:.16 alpha:1];
        [[[NSGradient alloc] initWithStartingColor:base endingColor:top] drawInBezierPath:body angle:90];
        [base setStroke];
        body.lineWidth = .75*64/size;
        [body stroke];
        [NSGraphicsContext saveGraphicsState];
        [body addClip];
        NSAffineTransform *inset = [NSAffineTransform transform];
        [inset translateXBy:0 yBy:-1];
        [inset concat];
        [tint(NSColor.whiteColor,.38) setStroke];
        body.lineWidth = .8;
        [body stroke];
        [NSGraphicsContext restoreGraphicsState];
        NSColor *silver = [NSColor colorWithSRGBRed:.88 green:.93 blue:1 alpha:1];
        for (int x = 10; x <= 36; x += 26) {
            NSBezierPath *screen = rounded(NSMakeRect(x,26,18,15),3);
            [tint(base,.32) setFill];
            [screen fill];
            [silver setStroke];
            screen.lineWidth = 1.8;
            [screen stroke];
            [silver setFill];
            [rounded(NSMakeRect(x+4,21,10,1.8),.9) fill];
        }
        [tint(silver,.18) setFill];
        [rounded(NSMakeRect(18,31,28,5),2.5) fill];
        [NSColor.whiteColor setFill];
        [rounded(NSMakeRect(19,32.5,26,2),1) fill];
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
    _capsule = [[NSView alloc] initWithFrame:NSInsetRect(NSMakeRect(0,0,frame.size.width/3,frame.size.height),3,3)];
    _capsule.wantsLayer = YES;
    [self addSubview:_capsule];
    _buttons = [NSMutableArray array];
    for (NSString *name in @[@"1  Your Desk", @"2  Permissions", @"3  Pair & Flow"]) {
        NSButton *button = [NSButton buttonWithTitle:name target:self action:@selector(selectSegment:)];
        button.tag = _buttons.count;
        button.bordered = NO;
        button.frame = NSMakeRect(button.tag*frame.size.width/3,0,frame.size.width/3,frame.size.height);
        [_buttons addObject:button];
        [self addSubview:button];
    }
    [self updateColors];
    return self;
}
- (void)updateColors {
    edge(self.layer,17,NSColor.separatorColor);
    self.layer.backgroundColor = tint(NSColor.labelColor,.045).CGColor;
    edge(_capsule.layer,14,tint(NSColor.whiteColor,.32));
    _capsule.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateColors];
}
- (void)selectSegment:(NSButton *)sender {
    if (self.onSelectStep) self.onSelectStep(sender.tag);
}
- (void)setSelectedStep:(NSInteger)step animated:(BOOL)animated {
    for (NSButton *button in _buttons) {
        BOOL selected = step == button.tag;
        button.font = [NSFont systemFontOfSize:12 weight:selected ? NSFontWeightSemibold : NSFontWeightRegular];
        button.contentTintColor = selected ? NSColor.labelColor : NSColor.secondaryLabelColor;
        button.accessibilitySelected = selected;
    }
    NSPoint origin = NSMakePoint(3+step*self.bounds.size.width/3,3);
    if (!animated) return [_capsule setFrameOrigin:origin];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = .22;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_capsule.animator setFrameOrigin:origin];
    } completionHandler:nil];
}
@end

static CGFloat scalar(id value) {
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
}

static NSRect geometry(NSDictionary *d) {
    return NSMakeRect(scalar(d[@"x"]),scalar(d[@"y"]),scalar(d[@"width"]),scalar(d[@"height"]));
}

static void captions(NSDictionary *d, NSRect frame) {
    NSRect source = geometry(d);
    NSString *resolution = [NSString stringWithFormat:@"%.0f × %.0f",NSWidth(source),NSHeight(source)];
    CGFloat scale = scalar(d[@"scale_milli"])/1000, hz = scalar(d[@"refresh_mhz"])/1000;
    NSArray *badges = @[[NSString stringWithFormat:@"%.3g×",scale ?: 1],
                        hz ? [NSString stringWithFormat:@"%.3g Hz",hz] : @"— Hz"];
    NSDictionary *title = @{NSFontAttributeName:[NSFont systemFontOfSize:14 weight:NSFontWeightSemibold],
                            NSForegroundColorAttributeName:NSColor.labelColor};
    NSDictionary *small = @{NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                            NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
    CGFloat width = 6, labelWidth = [resolution sizeWithAttributes:title].width;
    for (NSString *s in badges) width += [s sizeWithAttributes:small].width+16;
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:NSMidX(frame) yBy:NSMidY(frame)];
    [t scaleBy:MIN(1,MIN(NSWidth(frame)/(MAX(width,labelWidth)+18),NSHeight(frame)/64))];
    [t concat];
    [resolution drawAtPoint:NSMakePoint(-labelWidth/2,-22) withAttributes:title];
    CGFloat x = -width/2;
    for (NSString *s in badges) {
        CGFloat w = [s sizeWithAttributes:small].width+16;
        [tint(NSColor.labelColor,.07) setFill];
        [rounded(NSMakeRect(x,3,w,19),9.5) fill];
        [s drawAtPoint:NSMakePoint(x+8,6) withAttributes:small];
        x += w+6;
    }
    [NSGraphicsContext restoreGraphicsState];
}

@interface TeleOnboardingDeskView : NSView
@property(nonatomic, copy) NSArray *displays;
- (void)setAnimating:(BOOL)animating;
@end

@implementation TeleOnboardingDeskView {
    CALayer *_pulse;
    BOOL _animating;
}
- (BOOL)isFlipped { return YES; }
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.layer.borderColor = NSColor.separatorColor.CGColor;
    self.needsDisplay = YES;
}
- (void)setAnimating:(BOOL)animating {
    _animating = animating;
    if (!animating) {
        [_pulse removeAllAnimations];
        [_pulse removeFromSuperlayer];
        _pulse = nil;
    } else {
        self.wantsLayer = YES;
        edge(self.layer,12,NSColor.separatorColor);
        self.layer.masksToBounds = YES;
        self.needsDisplay = YES;
    }
}
- (void)setDisplays:(NSArray *)displays {
    if ([_displays isEqual:displays]) return;
    _displays = displays.copy;
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    [super drawRect:dirty];
    [tint(NSColor.controlBackgroundColor,.32) setFill];
    NSRectFillUsingOperation(self.bounds,NSCompositingOperationSourceOver);
    [tint(NSColor.labelColor,.12) setFill];
    for (int x = 10; x < NSWidth(self.bounds); x += 14)
        for (int y = 9; y < NSHeight(self.bounds); y += 14)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x,y,1.4,1.4)] fill];
    NSRect extent = NSZeroRect;
    NSDictionary *primary = nil;
    for (NSDictionary *d in _displays) {
        if (NSIsEmptyRect(geometry(d))) continue;
        extent = NSUnionRect(extent,geometry(d));
        if (!primary || scalar(d[@"primary"] ?: d[@"is_primary"])) primary = d;
    }
    if (!primary) {
        [_pulse removeAllAnimations];
        [_pulse removeFromSuperlayer];
        _pulse = nil;
        [@"Waiting for displays…" drawAtPoint:NSMakePoint(NSMidX(self.bounds)-60,NSMidY(self.bounds)-8)
                               withAttributes:@{NSForegroundColorAttributeName:NSColor.secondaryLabelColor}];
        return;
    }
    CGFloat fit = MIN((NSWidth(self.bounds)-36)/NSWidth(extent),(NSHeight(self.bounds)-44)/NSHeight(extent));
    for (NSDictionary *d in _displays) {
        NSRect r = geometry(d);
        if (NSIsEmptyRect(r)) continue;
        r = NSMakeRect(NSMidX(self.bounds)+(NSMinX(r)-NSMidX(extent))*fit,
                       NSMidY(self.bounds)-5+(NSMinY(r)-NSMidY(extent))*fit,NSWidth(r)*fit,NSHeight(r)*fit);
        CGFloat foot = MIN(11,MIN(NSWidth(r),NSHeight(r))*.11);
        [NSColor.tertiaryLabelColor setFill];
        [rounded(NSMakeRect(NSMidX(r)-foot*.32,NSMaxY(r),foot*.64,foot),1) fill];
        [rounded(NSMakeRect(NSMidX(r)-foot*1.6,NSMaxY(r)+foot,foot*3.2,2),1) fill];
        NSColor *tone = d == primary ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
        NSBezierPath *screen = rounded(r,MIN(8,foot));
        [NSColor.controlBackgroundColor setFill];
        [screen fill];
        [tint(tone,.07) setFill];
        [screen fill];
        [tint(tone,.55) setStroke];
        screen.lineWidth = 1.5;
        [screen stroke];
        captions(d,r);
        if (d == primary && _animating) {
            if (!_pulse) {
                _pulse = tile(self.layer,r,8,tint(tone,.05));
                loop(_pulse,@"opacity",@[@.16,@.55,@.16],nil,4,0);
            }
            _pulse.frame = r;
            edge(_pulse,MIN(8,foot),tone);
            _pulse.borderWidth = 1.5;
        }
    }
}
@end

@interface TeleDraggableAppIconView : NSView <NSDraggingSource>
+ (NSURL *)draggableAppURL;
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
    for (NSURL *url = exe.URLByDeletingLastPathComponent; url.path.length > 1; url = url.URLByDeletingLastPathComponent)
        if ([url.pathExtension.lowercaseString isEqual:@"app"]) return url;
    return exe ?: bundle;
}
- (NSRect)dragArea { return NSMakeRect(0,26,NSWidth(self.bounds),NSHeight(self.bounds)-26); }
- (NSView *)hitTest:(NSPoint)p {
    NSView *hit = [super hitTest:p];
    return hit && NSPointInRect([self convertPoint:p fromView:self.superview],self.dragArea) ? self : hit;
}
- (NSRect)iconFrame { return NSMakeRect(NSMidX(self.bounds)-28,49,56,56); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    edge(self.layer,12,NSColor.separatorColor);
    self.layer.backgroundColor = tint(NSColor.controlBackgroundColor,.35).CGColor;
    _icon = tile(self.layer,self.iconFrame,0,nil);
    _icon.contentsScale = 2;
    _icon.contents = [tele_mac_app_icon_image(56) layerContentsForContentsScale:2.0];
    _icon.shadowOffset = CGSizeMake(0,-2);
    _icon.shadowRadius = 4;
    NSTextField *hint = [NSTextField labelWithString:@"Drag Telesthetic into Privacy"];
    hint.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    hint.alignment = NSTextAlignmentCenter;
    hint.frame = NSMakeRect(0,29,frame.size.width,16);
    [self addSubview:hint];
    NSButton *finder = [NSButton buttonWithTitle:@"Show in Finder" target:self action:@selector(reveal:)];
    finder.frame = NSMakeRect(0,5,frame.size.width,22);
    finder.font = [NSFont systemFontOfSize:11];
    finder.bordered = NO;
    finder.contentTintColor = NSColor.secondaryLabelColor;
    [self addSubview:finder];
    _tracking = [[NSTrackingArea alloc] initWithRect:self.dragArea options:NSTrackingMouseEnteredAndExited |
                 NSTrackingActiveAlways | NSTrackingCursorUpdate owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
    return self;
}
- (void)viewDidHide {
    [super viewDidHide];
    _armed = NO;
    [self lift:NO];
    [_icon removeAllAnimations];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    edge(self.layer,12,NSColor.separatorColor);
    self.layer.backgroundColor = tint(NSColor.controlBackgroundColor,.35).CGColor;
}
- (void)reveal:(id)sender {
    (void)sender;
    NSURL *url = self.class.draggableAppURL;
    if (url) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
}
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)cursorUpdate:(NSEvent *)event { (void)event; [(_armed ? NSCursor.closedHandCursor : NSCursor.openHandCursor) set]; }
- (void)lift:(BOOL)hover {
    [CATransaction begin];
    [CATransaction setAnimationDuration:.16];
    _icon.transform = hover ? CATransform3DMakeScale(1.05,1.05,1) : CATransform3DIdentity;
    _icon.shadowOpacity = hover ? .24 : 0;
    [CATransaction commit];
}
- (void)mouseEntered:(NSEvent *)event { [self cursorUpdate:event]; [self lift:YES]; }
- (void)mouseExited:(NSEvent *)event { (void)event; [self lift:NO]; [NSCursor.arrowCursor set]; }
- (void)mouseDown:(NSEvent *)event {
    _start = event.locationInWindow;
    _armed = NSPointInRect([self convertPoint:_start fromView:nil],self.dragArea);
    if (_armed) [NSCursor.closedHandCursor set];
}
- (void)mouseUp:(NSEvent *)event {
    _armed = NO;
    if (NSPointInRect([self convertPoint:event.locationInWindow fromView:nil],self.dragArea))
        [NSCursor.openHandCursor set];
}
- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = event.locationInWindow;
    if (!_armed || hypot(p.x-_start.x,p.y-_start.y) <= 4) return;
    _armed = NO;
    [self lift:NO];
    NSURL *url = self.class.draggableAppURL;
    if (!url) return;
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:url];
    [item setDraggingFrame:self.iconFrame contents:tele_mac_app_icon_image(56)];
    [self beginDraggingSessionWithItems:@[item] event:event source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
 sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    (void)context;
    return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric;
}
@end

static NSValue *point(CGFloat x, CGFloat y) { return [NSValue valueWithPoint:NSMakePoint(x,y)]; }

static CATextLayer *type(CALayer *parent, NSString *text, CGRect rect, NSColor *color) {
    CATextLayer *line = [CATextLayer layer];
    line.frame = rect;
    line.string = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName:color}];
    line.contentsScale = 2;
    [parent addSublayer:line];
    return line;
}

@interface TelePermissionGuideView : NSView
- (void)startAnimating;
- (void)stopAnimating;
@end

@implementation TelePermissionGuideView
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (self.layer.sublayers.count) {
        [self stopAnimating];
        [self startAnimating];
    }
}
- (void)stopAnimating { clearScene(self.layer); }
- (void)startAnimating {
    self.wantsLayer = YES;
    if (self.layer.sublayers.count) return;
    NSColor *muted = NSColor.secondaryLabelColor, *green = NSColor.systemGreenColor;
    CALayer *card = tile(self.layer,CGRectMake(77,8,214,98),12,tint(NSColor.controlBackgroundColor,.55));
    edge(card,12,NSColor.separatorColor);
    for (int i = 0; i < 3; i++) tile(card,CGRectMake(12+9*i,80,6,6),3,NSColor.tertiaryLabelColor);
    type(card,@"Privacy & Security",CGRectMake(55,73,145,17),muted);
    CALayer *list = tile(card,CGRectMake(9,9,196,56),8,tint(NSColor.labelColor,.04));
    tile(list,CGRectMake(10,33,16,16),4,NSColor.tertiaryLabelColor);
    tile(list,CGRectMake(34,39,65,4),2,NSColor.tertiaryLabelColor);
    tile(list,CGRectMake(10,28,176,.5),0,NSColor.separatorColor);
    CALayer *ring = tile(list,list.bounds,8,nil);
    edge(ring,8,NSColor.controlAccentColor);
    ring.borderWidth = 1.4;
    loop(ring,@"opacity",@[@0,@0,@.65,@0,@0],@[@0,@.31,@.51,@.68,@1],3.8,0);
    CALayer *entry = tile(list,CGRectMake(0,0,196,28),0,nil);
    type(entry,@"Telesthetic",CGRectMake(34,5,90,17),NSColor.labelColor);
    CALayer *pill = tile(entry,CGRectMake(159,7,26,15),7.5,NSColor.tertiaryLabelColor);
    CALayer *on = tile(pill,pill.bounds,7.5,green);
    CALayer *knob = tile(pill,CGRectMake(2,2,11,11),5.5,NSColor.whiteColor);
    CALayer *check = type(entry,@"✓",CGRectMake(136,5,14,17),green);
    loop(entry,@"opacity",@[@0,@0,@1,@1,@0],@[@0,@.53,@.61,@.91,@1],3.8,0);
    loop(check,@"transform.scale",@[@0,@0,@1.25,@1,@1],@[@0,@.59,@.65,@.72,@1],3.8,0);
    loop(knob,@"position.x",@[@7.5,@7.5,@18.5,@18.5],@[@0,@.70,@.78,@1],3.8,0);
    loop(on,@"opacity",@[@0,@0,@1,@1],@[@0,@.70,@.78,@1],3.8,0);
    CALayer *icon = tile(self.layer,CGRectMake(16,38,36,36),0,nil);
    icon.contentsScale = 2;
    icon.contents = [tele_mac_app_icon_image(36) layerContentsForContentsScale:2.0];
    icon.shadowOffset = CGSizeMake(0,-3);
    NSArray *times = @[@0,@.18,@.26,@.56,@.61,@.91,@1];
    loop(icon,@"transform.scale",@[@1,@1,@1.12,@.62,@.49,@.49,@1],times,3.8,0);
    loop(icon,@"shadowOpacity",@[@0,@0,@.28,@.15,@0,@0,@0],times,3.8,0);
    loop(icon,@"opacity",@[@1,@1,@0,@0,@1],@[@0,@.9,@.94,@.97,@1],3.8,0);
    NSImage *arrow = NSCursor.arrowCursor.image;
    CALayer *pointer = tile(self.layer,CGRectMake(0,0,arrow.size.width,arrow.size.height),0,nil);
    pointer.contents = arrow;
    pointer.contentsScale = 2;
    // Sample the same quadratic for both layers, keeping the pointer attached during the drag.
    NSMutableArray *keys = [@[@0,@.18,@.26] mutableCopy];
    NSMutableArray *path = [@[point(34,56),point(34,56),point(34,56)] mutableCopy];
    NSMutableArray *cursor = [@[point(68,18),point(46,43),point(46,43)] mutableCopy];
    for (int i = 1; i <= 36; i++) {
        CGFloat u = i/36., t = u*u*(3-2*u);
        CGFloat x = 34+70*t, y = 56-25*t+96*t*(1-t);
        [keys addObject:@(.26+.30*u)];
        [path addObject:point(x,y)];
        [cursor addObject:point(x+12,y-13)];
    }
    for (int i = 0; i <= 12; i++) {
        CGFloat u = i/12.;
        [keys addObject:@(.61+.09*u)];
        [path addObject:point(104,31)];
        [cursor addObject:point(116+152*u*u*(3-2*u),18)];
    }
    [keys addObjectsFromArray:@[@.78,@.94,@.97,@1]];
    [path addObjectsFromArray:@[point(104,31),point(104,31),point(34,56),point(34,56)]];
    [cursor addObjectsFromArray:@[point(268,18),point(68,18),point(68,18),point(68,18)]];
    loop(icon,@"position",path,keys,3.8,0);
    loop(pointer,@"position",cursor,keys,3.8,0);
}
@end

@interface TeleOnboardingRadarView : NSView
- (void)showPeers:(NSArray *)peers;
- (void)stop;
@end

@implementation TeleOnboardingRadarView {
    CALayer *_nodes;
}
- (void)stop {
    clearScene(self.layer);
    _nodes = nil;
}
- (void)showPeers:(NSArray *)peers {
    self.wantsLayer = YES;
    NSColor *accent = NSColor.controlAccentColor;
    CGFloat x = NSMidX(self.bounds), y = NSMidY(self.bounds), r = MIN(x,y)-3;
    if (!_nodes) {
        for (int i = 0; i < 3; i++) {
            CALayer *ring = tile(self.layer,CGRectMake(x-r,y-r,2*r,2*r),r,nil);
            ring.borderColor = accent.CGColor;
            ring.borderWidth = 1;
            loop(ring,@"transform.scale",@[@.08,@1],nil,3.2,i*3.2/3);
            loop(ring,@"opacity",@[@.58,@0],nil,3.2,i*3.2/3);
        }
        _nodes = tile(self.layer,self.bounds,0,nil);
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    clearScene(_nodes);
    tile(_nodes,CGRectMake(x-5,y-5,10,10),5,accent);
    NSUInteger index = 0;
    for (NSDictionary *peer in peers) {
        CGFloat strength = scalar(peer[@"ble_rssi_dbm"]) ?: -75;
        CGFloat radius = 16+(r-22)*MIN(1,MAX(0,(-strength-45)/45));
        CGFloat angle = 1.12+index++*2.39996;
        CALayer *dot = tile(_nodes,CGRectMake(x+radius*cos(angle)-3.5,y+radius*sin(angle)-3.5,7,7),
                            3.5,NSColor.systemGreenColor);
        dot.shadowColor = dot.backgroundColor;
        dot.shadowOffset = CGSizeZero;
        dot.shadowRadius = 4;
        dot.shadowOpacity = .5;
    }
    [CATransaction commit];
}
@end

@interface TelePositionPreview : NSView
@property(nonatomic) BOOL enabled;
- (void)setActive:(BOOL)active;
@end

@implementation TelePositionPreview {
    BOOL _active;
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self render];
}
- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    [self render];
}
- (void)setActive:(BOOL)active {
    _active = active;
    [self render];
}
- (void)render {
    self.wantsLayer = YES;
    clearScene(self.layer);
    NSColor *tone = NSColor.secondaryLabelColor, *accent = NSColor.controlAccentColor;
    CGFloat x = _enabled ? 39 : 9;
    CALayer *mac = tile(self.layer,CGRectMake(x,13,32,21),3,tint(tone,.09));
    edge(mac,3,tone);
    mac.borderWidth = 1;
    tile(self.layer,CGRectMake(x-3,10,38,2),1,tone);
    CALayer *other = tile(self.layer,CGRectMake(73,14,28,19),3,NSColor.controlBackgroundColor);
    edge(other,3,tone);
    other.borderWidth = 1;
    if (!_enabled) {
        CALayer *lock = tile(self.layer,CGRectMake(51,22,8,9),4,nil);
        edge(lock,4,tone);
        lock.borderWidth = 1.5;
        tile(self.layer,CGRectMake(49,16,12,9),2,tone);
        return;
    }
    if (!_active) return;
    for (int i = 0; i < 3; i++) {
        CAShapeLayer *arc = [CAShapeLayer layer];
        arc.position = CGPointMake(55,23);
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddArc(path,NULL,0,0,47,M_PI-.37,M_PI+.37,false);
        arc.path = path;
        CGPathRelease(path);
        arc.strokeColor = accent.CGColor;
        arc.fillColor = nil;
        [self.layer insertSublayer:arc below:mac];
        loop(arc,@"transform.scale",@[@.34,@1,@1],@[@0,@.39,@1],4.2,3.2-i*.34);
        loop(arc,@"opacity",@[@0,@.55,@0,@0],@[@0,@.06,@.39,@1],4.2,3.2-i*.34);
    }
    NSArray *times = @[@0,@.16,@.29,@.57,@.63,@.89,@.95,@1];
    loop(other,@"position",@[point(87,23.5),point(87,23.5),point(83,34),point(20,31),
                             point(24,23.5),point(24,23.5),point(87,23.5),point(87,23.5)],times,4.2,0);
    loop(other,@"opacity",@[@1,@1,@0,@0,@1],@[@0,@.84,@.89,@.95,@1],4.2,0);
    CALayer *seam = tile(self.layer,CGRectMake(37,15,3,17),1.5,accent);
    seam.shadowColor = accent.CGColor;
    seam.shadowOpacity = .65;
    seam.shadowOffset = CGSizeZero;
    loop(seam,@"opacity",@[@0,@0,@.85,@0,@0],@[@0,@.6,@.65,@.84,@1],4.2,0);
}
@end

static void polish(NSView *view, CGFloat radius) {
    view.wantsLayer = YES;
    view.layer.cornerRadius = radius;
    if (@available(macOS 10.15, *)) view.layer.cornerCurve = kCACornerCurveContinuous;
    view.layer.masksToBounds = YES;
    view.layer.borderWidth = .5;
}

@interface TeleSetupCard : NSView
@property(nonatomic, strong) NSColor *tintFill;
@end
@implementation TeleSetupCard
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    polish(self,12);
    [self applyAppearance];
    return self;
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self applyAppearance];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self applyAppearance];
}
- (void)setTintFill:(NSColor *)color {
    _tintFill = color;
    [self applyAppearance];
}
- (void)applyAppearance {
    void (^apply)(void) = ^{
        self.layer.backgroundColor = (self.tintFill ?: tint(NSColor.controlBackgroundColor,.34)).CGColor;
        self.layer.borderColor = NSColor.separatorColor.CGColor;
    };
    if (@available(macOS 11.0, *)) [self.effectiveAppearance performAsCurrentDrawingAppearance:apply];
    else apply();
}
@end

@interface TeleSetupMaterial : NSVisualEffectView
@end
@implementation TeleSetupMaterial
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    polish(self,18);
    [self applyAppearance];
    return self;
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self applyAppearance];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self applyAppearance];
}
- (void)applyAppearance {
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,
                  NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    self.layer.borderColor = tint(NSColor.whiteColor,dark ? .14 : .45).CGColor;
}
@end

@interface TeleOnboardingWindow : NSWindow
@property(copy) void (^escape)(void);
@property(copy) BOOL (^shortcut)(NSString *);
@end

@implementation TeleOnboardingWindow
- (void)cancelOperation:(id)sender { (void)sender; if (self.escape) self.escape(); }
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSString *key = event.charactersIgnoringModifiers;
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                        NSEventModifierFlagShift | NSEventModifierFlagControl);
    if (!flags && [key isEqual:@"\e"]) {
        [self cancelOperation:nil];
        return YES;
    }
    if ((flags == NSEventModifierFlagCommand && [key isEqual:@"c"]) ||
        (!flags && ([key isEqual:@"\r"] || [key isEqual:@"\003"]))) {
        if (self.shortcut && self.shortcut(key)) return YES;
    }
    return [super performKeyEquivalent:event];
}
@end
