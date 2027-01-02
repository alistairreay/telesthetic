#import "host_mac_internal.h"
#import <QuartzCore/QuartzCore.h>

static NSNumber *number(id v) { return [v isKindOfClass:NSNumber.class] ? v : @0; }
static NSString *peerName(NSDictionary *p) { return [p[@"name"] isKindOfClass:NSString.class] ? p[@"name"] : @"Display"; }
static BOOL away(NSDictionary *p) { return number(p[@"away"]).boolValue || number(p[@"away_from_desk"]).boolValue; }

extern TeleHostUiAction telePeerAction(NSDictionary *, unsigned);
extern NSColor *telePeerColor(NSDictionary *);
extern NSString *telePeerSymbolName(NSDictionary *);
extern NSString *telePeerEdgeLabel(NSDictionary *, NSDictionary *);
extern NSImage *teleSfSymbol(NSString *, CGFloat, NSFontWeight, NSColor *);

static NSImage *trayImage(void) {
    if (@available(macOS 11.0, *)) {
        NSImage *sym = [NSImage imageWithSystemSymbolName:@"display.2" accessibilityDescription:@"Telesthetic"];
        if (sym) {
            NSImage *cfg = [sym imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightMedium]];
            cfg.template = YES;
            return cfg;
        }
    }
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        [NSColor.blackColor setStroke];
        NSBezierPath *g = [NSBezierPath bezierPath];
        g.lineWidth = 1.3; g.lineCapStyle = NSLineCapStyleRound;
        [g appendBezierPathWithRoundedRect:NSMakeRect(1.5, 5.5, 7, 7) xRadius:1.4 yRadius:1.4];
        [g appendBezierPathWithRoundedRect:NSMakeRect(9.5, 4.5, 7, 9) xRadius:1.4 yRadius:1.4];
        [g stroke];
        return YES;
    }];
    image.template = YES;
    return image;
}

void tele_mac_ui_push_text_action(TeleMacHost *h, const TeleHostUiAction *meta, const char *utf8, size_t len) {
    if (!h || !meta || !utf8 || !len) return;
    if (len > 511) {
        len = 511;
        while (len && (utf8[len] & 0xc0) == 0x80) --len;
        if (!len) return;
    }
    os_unfair_lock_lock(&h->lock);
    if (h->ui.text_count == 16) { h->ui.text_head = (h->ui.text_head + 1) % 16; --h->ui.text_count; }
    unsigned i = (h->ui.text_head + h->ui.text_count++) % 16;
    h->ui.text_meta[i] = *meta;
    memcpy(h->ui.text_buf[i], utf8, len);
    h->ui.text_buf[i][len] = 0;
    h->ui.text_len[i] = len;
    os_unfair_lock_unlock(&h->lock);
}

int32_t tele_host_ui_poll_text(uint32_t handle, TeleHostUiAction *out, uint8_t *bytes, size_t cap) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out || (!bytes && cap) || cap > INT32_MAX) return TELE_HOST_ERR_ARG;
    os_unfair_lock_lock(&h->lock);
    int32_t result = 0;
    *out = (TeleHostUiAction){0};
    if (h->ui.text_count) {
        unsigned i = h->ui.text_head;
        size_t len = h->ui.text_len[i];
        *out = h->ui.text_meta[i];
        if (len > cap || (len && !bytes)) result = TELE_HOST_ERR_ARG;
        else {
            memcpy(bytes, h->ui.text_buf[i], len);
            h->ui.text_head = (i + 1) % 16;
            --h->ui.text_count;
            result = (int32_t)len;
        }
    }
    os_unfair_lock_unlock(&h->lock);
    return result;
}

__attribute__((weak, noinline)) void tele_mac_onboarding_present(TeleMacHost *h) { (void)h; }
__attribute__((weak, noinline)) void tele_mac_onboarding_present_step(TeleMacHost *h, NSInteger s) { (void)s; tele_mac_onboarding_present(h); }
__attribute__((weak, noinline)) NSImage *tele_mac_app_icon_image(CGFloat s) { (void)s; return nil; }
__attribute__((weak, noinline)) void tele_mac_onboarding_sync(TeleMacHost *h, NSDictionary *s) { (void)h; (void)s; }
__attribute__((weak, noinline)) void tele_mac_onboarding_shutdown(TeleMacHost *h) { (void)h; }

static NSString *peerSubtitle(NSDictionary *p, NSDictionary *local) {
    unsigned mask = number(p[@"path_mask"]).unsignedIntValue;
    if (!number(p[@"online"]).boolValue) return @"Offline";
    NSString *edge = telePeerEdgeLabel(p, local), *link = nil;
    NSString *btLane = [p[@"bt_lane"] isKindOfClass:NSString.class] ? p[@"bt_lane"] : @"none";
    BOOL btOn = [btLane isEqualToString:@"l2cap"] || [btLane isEqualToString:@"ble_gatt"];
    double rttUs = number(p[@"rtt_us"]).doubleValue;
    if ((mask & 2) && !(mask & 1)) link = away(p) ? @"Away · Relay" : @"Relay";
    else if (away(p)) link = @"Away";
    else if ((mask & 1) && rttUs > 0 && rttUs < 2500.0) link = @"Direct USB";
    else if (btOn && (mask & 1)) link = @"Bluetooth + Wi-Fi";
    else if (btOn || ((mask & 4) && !(mask & 3))) link = @"Bluetooth";
    else link = (mask & 1) ? @"Wi-Fi" : @"Connected";
    return (edge && !away(p)) ? [NSString stringWithFormat:@"%@ · %@", edge, link] : link;
}

static void sendAction(TeleMacHost *host, NSDictionary *peer, unsigned kind, unsigned flags) {
    TeleHostUiAction a = telePeerAction(peer, kind);
    a.flags = flags;
    tele_mac_ui_push_action(host, &a);
}

@interface TeleSheet : NSView
@end
@implementation TeleSheet
- (BOOL)isFlipped { return YES; }
@end

typedef NS_ENUM(NSInteger, TeleBtnStyle) { TeleBtnLink = 0, TeleBtnPrimary, TeleBtnSecondary, TeleBtnTinted, TeleBtnMuted };
@interface TeleHoverButton : NSButton
@property(nonatomic) TeleBtnStyle style;
@property(nonatomic) CGFloat cornerRadius;
@property(nonatomic, strong) NSColor *restFill, *accentTint;
@end
@implementation TeleHoverButton {
    BOOL _hovered;
    NSTrackingArea *_track;
}
- (instancetype)initWithFrame:(NSRect)f { if ((self = [super initWithFrame:f])) { self.bordered = NO; _cornerRadius = 7; } return self; }
- (void)setStyle:(TeleBtnStyle)s { if (_style != s) { _style = s; self.needsDisplay = YES; } }
- (void)setAccentTint:(NSColor *)c { _accentTint = c; self.needsDisplay = YES; }
- (void)setRestFill:(NSColor *)c { _restFill = c; self.needsDisplay = YES; }
- (void)setTitle:(NSString *)t { [super setTitle:t]; self.needsDisplay = YES; }
- (void)setContentTintColor:(NSColor *)c { [super setContentTintColor:c]; self.needsDisplay = YES; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingInVisibleRect | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)viewWillMoveToWindow:(NSWindow *)w { [super viewWillMoveToWindow:w]; if (_hovered) { _hovered = NO; self.needsDisplay = YES; } }
- (void)viewDidHide { [super viewDidHide]; if (_hovered) { _hovered = NO; self.needsDisplay = YES; } }
- (void)setEnabled:(BOOL)e { [super setEnabled:e]; if (!e) _hovered = NO; self.needsDisplay = YES; }
- (void)mouseEntered:(NSEvent *)e { (void)e; if (self.enabled) { _hovered = YES; self.needsDisplay = YES; } }
- (void)mouseExited:(NSEvent *)e { (void)e; _hovered = NO; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
    BOOL en = self.enabled, hi = _hovered && en, pr = self.isHighlighted && en;
    NSColor *acc = _accentTint ?: NSColor.controlAccentColor, *fill = nil, *stroke = nil, *fg = nil;
    if (_style == TeleBtnPrimary) {
        fill = !en ? [acc colorWithAlphaComponent:.38] : pr ? [acc blendedColorWithFraction:.18 ofColor:NSColor.blackColor]
             : hi  ? [acc blendedColorWithFraction:.10 ofColor:NSColor.whiteColor] : acc;
        fg = NSColor.whiteColor;
    } else if (_style == TeleBtnSecondary) {
        fill = [NSColor.labelColor colorWithAlphaComponent:!en ? .03 : pr ? .14 : hi ? .10 : .06];
        stroke = [NSColor.separatorColor colorWithAlphaComponent:en ? .70 : .35];
        fg = self.contentTintColor ?: [NSColor.labelColor colorWithAlphaComponent:en ? .90 : .38];
    } else if (_style == TeleBtnTinted) {
        fill = [acc colorWithAlphaComponent:pr ? .24 : hi ? .19 : .13]; fg = self.contentTintColor ?: acc;
    } else if (_style == TeleBtnMuted) {
        fill = [NSColor.labelColor colorWithAlphaComponent:.05]; stroke = [NSColor.separatorColor colorWithAlphaComponent:.45];
        fg = self.contentTintColor ?: NSColor.secondaryLabelColor;
    } else {
        fill = pr ? [NSColor.labelColor colorWithAlphaComponent:.13] : hi ? [NSColor.labelColor colorWithAlphaComponent:.09] : _restFill;
        fg = self.contentTintColor ?: (hi ? NSColor.labelColor : NSColor.secondaryLabelColor);
    }
    if (fill) { [fill setFill]; [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:_cornerRadius yRadius:_cornerRadius] fill]; }
    if (stroke) {
        NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, .25, .25) xRadius:MAX(0, _cornerRadius - .25) yRadius:MAX(0, _cornerRadius - .25)];
        [stroke setStroke]; b.lineWidth = .5; [b stroke];
    }
    if (self.imagePosition == NSImageOnly) return [super drawRect:dirty];
    if (!self.title.length) return;
    if (!en && _style != TeleBtnPrimary && _style != TeleBtnMuted) fg = [fg colorWithAlphaComponent:.45];
    NSDictionary *a = @{NSFontAttributeName : self.font ?: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], NSForegroundColorAttributeName : fg};
    NSSize sz = [self.title sizeWithAttributes:a];
    [self.title drawAtPoint:NSMakePoint(floor((NSWidth(self.bounds) - sz.width) / 2), floor((NSHeight(self.bounds) - sz.height) / 2) - (self.isFlipped ? .5 : 0)) withAttributes:a];
}
@end

@interface TeleStatusPill : TeleSheet
@end
@implementation TeleStatusPill {
    NSString *_text;
    NSColor *_tone;
}
- (void)setText:(NSString *)text tone:(NSColor *)tone {
    if ([_text isEqualToString:text] && [_tone isEqual:tone]) return;
    _text = [text copy]; _tone = tone;
    NSSize sz = [text sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium]}];
    [self setFrameSize:NSMakeSize(ceil(sz.width) + 22, 19)]; self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (!_text.length) return;
    NSColor *c = _tone ?: NSColor.secondaryLabelColor;
    [[c colorWithAlphaComponent:.13] setFill]; [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:9.5 yRadius:9.5] fill];
    [c setFill]; [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(7, 6.5, 6, 6)] fill];
    NSDictionary *a = @{NSFontAttributeName : [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium], NSForegroundColorAttributeName : c};
    NSSize sz = [_text sizeWithAttributes:a];
    [_text drawAtPoint:NSMakePoint(16, (NSHeight(self.bounds) - sz.height) / 2 - .5) withAttributes:a];
}
@end

@interface TeleCardBox : TeleSheet
@property(nonatomic, strong) NSColor *tintColor;
@end
@implementation TeleCardBox
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, .25, .25) xRadius:10 yRadius:10];
    [(_tintColor ? [_tintColor colorWithAlphaComponent:.12] : [NSColor.labelColor colorWithAlphaComponent:.04]) setFill]; [p fill];
    [(_tintColor ? [_tintColor colorWithAlphaComponent:.28] : [NSColor.separatorColor colorWithAlphaComponent:.7]) setStroke];
    p.lineWidth = .5; [p stroke];
}
@end

static NSBox *divider(NSView *r, CGFloat x, CGFloat y, CGFloat w) {
    NSBox *b = [[NSBox alloc] initWithFrame:NSMakeRect(x, y, w, .5)]; b.boxType = NSBoxSeparator; [r addSubview:b]; return b;
}
static NSTextField *label(NSView *p, NSRect f, NSString *t, CGFloat sz, NSFontWeight w) {
    NSTextField *fld = [NSTextField labelWithString:t];
    fld.frame = f; fld.font = [NSFont systemFontOfSize:sz weight:w]; fld.lineBreakMode = NSLineBreakByTruncatingTail;
    [p addSubview:fld]; return fld;
}
static TeleHoverButton *iconBtn(NSView *p, NSRect f, NSString *sym, CGFloat pt, NSString *tip, id t, SEL a) {
    TeleHoverButton *b = [[TeleHoverButton alloc] initWithFrame:f];
    b.cornerRadius = NSHeight(f) / 2; b.image = teleSfSymbol(sym, pt, NSFontWeightMedium, NSColor.secondaryLabelColor);
    b.imagePosition = NSImageOnly; b.toolTip = tip; b.target = t; b.action = a;
    [p addSubview:b]; return b;
}
static TeleHoverButton *textBtn(NSView *p, NSRect f, NSString *title, CGFloat pt, NSFontWeight w, TeleBtnStyle st, NSColor *tint, id t, SEL a) {
    TeleHoverButton *b = [[TeleHoverButton alloc] initWithFrame:f];
    b.style = st; b.cornerRadius = st == TeleBtnLink ? 6 : 7; b.title = title;
    b.font = [NSFont systemFontOfSize:pt weight:w]; b.contentTintColor = tint; b.target = t; b.action = a;
    [p addSubview:b]; return b;
}

@interface TeleDisplayCanvasView (Focus)
@property(nonatomic, copy) NSString *activeFocusKey;
+ (BOOL)isPeer:(NSDictionary *)peer focusedForKey:(NSString *)focusKey;
@end

@interface TelePeerRowView : TeleSheet
@property TeleMacHost *host;
@end
@implementation TelePeerRowView {
    NSDictionary *peer;
    NSTextField *name, *sub;
    TeleHoverButton *focusBtn;
    BOOL streaming, focused, receiveOnly, autoPos, showDivider, axBlocked;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        name = label(self, NSMakeRect(42, 8, 154, 17), @"", 13, NSFontWeightMedium);
        sub = label(self, NSMakeRect(42, 26, 154, 15), @"", 11, NSFontWeightRegular);
        sub.textColor = NSColor.secondaryLabelColor;
        focusBtn = textBtn(self, NSMakeRect(202, 13, 72, 24), @"Control", 11.5, NSFontWeightSemibold, TeleBtnTinted, nil, self, @selector(jump));
        focusBtn.cornerRadius = 12;
        iconBtn(self, NSMakeRect(278, 12, 26, 26), @"ellipsis", 12, @"Device Options", self, @selector(showMenu:));
    }
    return self;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BOOL online = number(peer[@"online"]).boolValue;
    NSRect badge = NSMakeRect(4, 10, 30, 30);
    NSColor *base = away(peer) ? NSColor.systemOrangeColor : NSColor.controlAccentColor;
    [(focused ? NSColor.controlAccentColor : online ? [base colorWithAlphaComponent:0.15] : [NSColor.labelColor colorWithAlphaComponent:0.065]) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:badge] fill];
    NSImage *glyph = teleSfSymbol(telePeerSymbolName(peer), 13.5, NSFontWeightMedium, focused ? NSColor.whiteColor : online ? base : NSColor.tertiaryLabelColor);
    if (glyph) {
        NSSize gs = glyph.size;
        [glyph drawInRect:NSMakeRect(NSMidX(badge) - gs.width / 2, NSMidY(badge) - gs.height / 2, gs.width, gs.height)];
    }
    if (showDivider) {
        [[NSColor.separatorColor colorWithAlphaComponent:0.55] setFill];
        NSRectFillUsingOperation(NSMakeRect(42, NSHeight(self.bounds) - .5, NSWidth(self.bounds) - 44, .5), NSCompositingOperationSourceOver);
    }
}
- (void)update:(NSDictionary *)p local:(NSDictionary *)loc active:(BOOL)hasViewer focused:(BOOL)isFocused receiveOnly:(BOOL)isRecv showDivider:(BOOL)div axBlocked:(BOOL)blocked primaryAction:(BOOL)isPrimary {
    peer = p; focused = isFocused; receiveOnly = isRecv; showDivider = div; axBlocked = blocked;
    streaming = hasViewer || number(p[@"active_display"]).boolValue || number(p[@"streaming"]).boolValue || number(p[@"has_viewer"]).boolValue;
    autoPos = number(p[@"auto_position"]).boolValue;
    BOOL online = number(p[@"online"]).boolValue, isAway = away(p);
    name.stringValue = name.toolTip = peerName(p);
    name.textColor = online ? NSColor.labelColor : NSColor.secondaryLabelColor;
    sub.stringValue = peerSubtitle(p, loc);
    focusBtn.hidden = !(online && !isAway && !isRecv);
    focusBtn.title = isFocused ? @"Return" : @"Control";
    focusBtn.enabled = !blocked;
    focusBtn.alphaValue = blocked ? 0.45 : 1.0;
    focusBtn.accentTint = blocked ? nil : NSColor.controlAccentColor;
    focusBtn.style = blocked ? TeleBtnMuted : (isFocused || isPrimary) ? TeleBtnPrimary : TeleBtnTinted;
    focusBtn.contentTintColor = nil;
    focusBtn.toolTip = blocked ? @"Enable Accessibility to control this display"
                     : isFocused ? @"Return keyboard and pointer to this Mac" : @"Move keyboard and pointer to this display";
    self.needsDisplay = YES;
}
- (void)jump { sendAction(_host, peer, TELE_UI_ACT_FOCUS_PEER, 0); }
- (void)boostBt { sendAction(_host, peer, TELE_UI_ACT_BT_PAIR, 0); }
- (void)toggleStream { sendAction(_host, peer, streaming ? TELE_UI_ACT_CLOSE_DISPLAY : TELE_UI_ACT_OPEN_DISPLAY, 0); }
- (void)toggleAuto { sendAction(_host, peer, TELE_UI_ACT_TOGGLE_AUTO, !autoPos); }
- (void)revokePeer { sendAction(_host, peer, TELE_UI_ACT_REVOKE_PEER, 0); }
- (NSMenu *)peerMenu {
    BOOL online = number(peer[@"online"]).boolValue;
    NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
    m.autoenablesItems = NO;
    if (online && !away(peer) && !receiveOnly) {
        NSMenuItem *c = [m addItemWithTitle:focused ? @"Return to This Mac" : @"Control Display" action:@selector(jump) keyEquivalent:@""];
        c.target = self; c.enabled = !axBlocked;
    }
    if (online && number(peer[@"bt_can_pair"]).boolValue && !number(peer[@"bt_l2cap_connected"]).boolValue) {
        [[m addItemWithTitle:@"Boost with Bluetooth" action:@selector(boostBt) keyEquivalent:@""] setTarget:self];
    }
    NSMenuItem *st = [m addItemWithTitle:streaming ? @"Close Display Stream" : @"Stream Display" action:@selector(toggleStream) keyEquivalent:@""];
    st.target = self; st.enabled = online;
    NSMenuItem *ap = [m addItemWithTitle:@"Auto-Position" action:@selector(toggleAuto) keyEquivalent:@""];
    ap.target = self; ap.state = autoPos ? NSControlStateValueOn : NSControlStateValueOff;
    [m addItem:NSMenuItem.separatorItem];
    [[m addItemWithTitle:@"Remove Device" action:@selector(revokePeer) keyEquivalent:@""] setTarget:self];
    return m;
}
- (void)showMenu:(NSButton *)sender {
    [[self peerMenu] popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(sender.bounds) + 4) inView:sender];
}
@end

@interface TeleEffect : NSVisualEffectView
@end
@implementation TeleEffect
- (BOOL)isFlipped { return YES; }
@end

@interface TeleLight : NSPanel
@property NSUInteger generation;
@property BOOL lit;
@end
@implementation TeleLight
@end

@interface TeleTray : NSObject
@property TeleMacHost *host;
@property(strong) NSStatusItem *status;
@property(strong) NSPopover *popover;
@property(strong) TeleDisplayCanvasView *canvas;
@property(strong) NSMutableDictionary<NSNumber *, TeleLight *> *lights;
@end

@implementation TeleTray {
    NSTextField *sectionTitle, *sectionHint, *bannerTitle, *bannerDetail, *sas, *verify, *empty;
    TeleStatusPill *statusPill;
    NSScrollView *scroll;
    NSBox *footerDivider;
    TeleSheet *document, *footer;
    TeleCardBox *banner, *card, *entry;
    TeleHoverButton *pairToggle, *copyButton, *setUpBtn, *accept;
    NSSwitch *awaySwitch;
    NSImageView *awayIcon;
    NSMutableDictionary<id, TelePeerRowView *> *rows;
    NSDictionary *pairing, *lastState;
    NSString *ticket;
    NSUInteger copied;
    uint32_t code;
    BOOL pairExpanded;
}

- (void)show:(NSStatusBarButton *)sender {
    if (_popover.shown) [_popover close];
    else if (_status.visible) [_popover showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
}

- (void)build {
    _lights = [NSMutableDictionary dictionary]; rows = [NSMutableDictionary dictionary];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _status.visible = YES; _status.button.image = trayImage(); _status.button.accessibilityLabel = @"Telesthetic";
    _status.button.target = self; _status.button.action = @selector(show:);
    _popover = [NSPopover new]; _popover.animates = YES; _popover.behavior = NSPopoverBehaviorTransient;

    TeleEffect *root = [[TeleEffect alloc] initWithFrame:NSMakeRect(0, 0, 340, 360)];
    root.material = NSVisualEffectMaterialPopover; root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    NSViewController *vc = [NSViewController new]; vc.view = root; _popover.contentViewController = vc;

    label(root, NSMakeRect(16, 16, 90, 19), @"Telesthetic", 13.5, NSFontWeightSemibold);
    statusPill = [[TeleStatusPill alloc] initWithFrame:NSMakeRect(102, 16, 86, 19)];
    [root addSubview:statusPill];
    pairToggle = iconBtn(root, NSMakeRect(268, 12, 26, 26), @"plus", 13, @"Pair a Device", self, @selector(togglePairBar));
    iconBtn(root, NSMakeRect(298, 12, 26, 26), @"gearshape", 13, @"Settings…", self, @selector(setup));
    divider(root, 16, 46, 308);

    banner = [[TeleCardBox alloc] initWithFrame:NSMakeRect(16, 56, 308, 48)];
    banner.tintColor = NSColor.systemOrangeColor; banner.hidden = YES;
    NSImageView *bi = [[NSImageView alloc] initWithFrame:NSMakeRect(10, 14, 20, 20)];
    bi.image = teleSfSymbol(@"exclamationmark.triangle.fill", 15, NSFontWeightSemibold, NSColor.systemOrangeColor);
    [banner addSubview:bi];
    bannerTitle = label(banner, NSMakeRect(35, 7, 180, 16), @"", 12, NSFontWeightSemibold);
    bannerDetail = label(banner, NSMakeRect(35, 24, 180, 15), @"", 10.5, NSFontWeightRegular);
    bannerDetail.textColor = NSColor.secondaryLabelColor;
    setUpBtn = textBtn(banner, NSMakeRect(220, 12, 78, 24), @"Set Up…", 11.5, NSFontWeightSemibold, TeleBtnPrimary, nil, self, @selector(openPermissions));
    setUpBtn.cornerRadius = 12; setUpBtn.accentTint = NSColor.systemOrangeColor;
    [root addSubview:banner];

    sectionTitle = label(root, NSMakeRect(18, 56, 120, 15), @"Displays", 11, NSFontWeightSemibold);
    sectionTitle.textColor = NSColor.secondaryLabelColor;
    sectionHint = label(root, NSMakeRect(160, 56, 162, 15), @"Drag to arrange", 10.5, NSFontWeightRegular);
    sectionHint.textColor = NSColor.tertiaryLabelColor; sectionHint.alignment = NSTextAlignmentRight;
    self.canvas = [[TeleDisplayCanvasView alloc] initWithFrame:NSMakeRect(16, 75, 308, 136)];
    self.canvas.host = _host;
    [root addSubview:self.canvas];

    scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 220, 308, 50)];
    scroll.drawsBackground = NO; scroll.hasVerticalScroller = scroll.autohidesScrollers = YES; scroll.scrollerStyle = NSScrollerStyleOverlay;
    document = [[TeleSheet alloc] initWithFrame:scroll.bounds]; scroll.documentView = document;
    [root addSubview:scroll];
    empty = label(document, NSMakeRect(0, 14, 308, 18), @"No devices paired yet", 12, NSFontWeightRegular);
    empty.alignment = NSTextAlignmentCenter; empty.textColor = NSColor.secondaryLabelColor;

    card = [[TeleCardBox alloc] initWithFrame:NSMakeRect(16, 0, 308, 42)]; card.tintColor = NSColor.controlAccentColor;
    verify = label(card, NSMakeRect(12, 12, 150, 18), @"", 12.5, NSFontWeightSemibold);
    verify.font = [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightSemibold];
    textBtn(card, NSMakeRect(168, 9, 62, 24), @"Cancel", 11.5, NSFontWeightMedium, TeleBtnSecondary, nil, self, @selector(cancelPair));
    accept = textBtn(card, NSMakeRect(234, 9, 64, 24), @"Accept", 11.5, NSFontWeightSemibold, TeleBtnPrimary, nil, self, @selector(acceptPair));
    [root addSubview:card];

    entry = [[TeleCardBox alloc] initWithFrame:NSMakeRect(16, 0, 308, 66)];
    sas = [[NSTextField alloc] initWithFrame:NSMakeRect(10, 9, 224, 23)];
    sas.placeholderString = @"6-digit code or pairing ticket"; sas.accessibilityLabel = @"Pairing code or ticket";
    sas.bezelStyle = NSTextFieldRoundedBezel; sas.controlSize = NSControlSizeSmall;
    sas.font = [NSFont systemFontOfSize:11.5]; sas.wantsLayer = YES; sas.target = self; sas.action = @selector(pair);
    [entry addSubview:sas];
    textBtn(entry, NSMakeRect(240, 8, 58, 24), @"Pair", 11.5, NSFontWeightMedium, TeleBtnSecondary, nil, self, @selector(pair));
    label(entry, NSMakeRect(12, 40, 170, 15), @"Share this Mac's ticket", 11, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
    copyButton = textBtn(entry, NSMakeRect(204, 36, 94, 22), @"Copy Ticket", 11, NSFontWeightMedium, TeleBtnSecondary, nil, self, @selector(copyTicket));
    [root addSubview:entry];

    footerDivider = divider(root, 16, 0, 308);
    footer = [[TeleSheet alloc] initWithFrame:NSMakeRect(16, 0, 308, 70)];
    awayIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(2, 10, 16, 16)];
    awayIcon.image = teleSfSymbol(@"moon.fill", 12, NSFontWeightMedium, NSColor.secondaryLabelColor);
    [footer addSubview:awayIcon];
    label(footer, NSMakeRect(24, 9, 170, 17), @"Away Mode", 12.5, NSFontWeightMedium);
    awaySwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(268, 7, 40, 22)];
    awaySwitch.controlSize = NSControlSizeSmall; awaySwitch.accessibilityLabel = @"Away Mode";
    awaySwitch.target = self; awaySwitch.action = @selector(changeAway);
    [footer addSubview:awaySwitch];
    divider(footer, 0, 36, 308);
    textBtn(footer, NSMakeRect(-4, 41, 84, 24), @"Settings…", 12, NSFontWeightRegular, TeleBtnLink, NSColor.labelColor, self, @selector(setup));
    textBtn(footer, NSMakeRect(264, 41, 48, 24), @"Quit", 12, NSFontWeightRegular, TeleBtnLink, NSColor.secondaryLabelColor, self, @selector(quit));
    [root addSubview:footer];
}

- (void)detach { for (TelePeerRowView *r in rows.allValues) r.host = NULL; _canvas.host = NULL; _host = NULL; }
- (void)togglePairBar { pairExpanded = !pairExpanded; if (lastState) [self render:lastState]; }
- (void)copyTicket {
    if (!ticket.length) return;
    NSPasteboard *b = NSPasteboard.generalPasteboard; [b clearContents];
    if (![b setString:ticket forType:NSPasteboardTypeString]) return;
    NSUInteger token = ++copied;
    copyButton.title = @"Copied ✓"; copyButton.contentTintColor = NSColor.systemGreenColor;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        TeleTray *t = weakSelf;
        if (t && token == t->copied) { t->copyButton.title = @"Copy Ticket"; t->copyButton.contentTintColor = nil; }
    });
}
- (void)setup { [_popover close]; sendAction(_host, nil, TELE_UI_ACT_OPEN_SETUP, 0); tele_mac_onboarding_present(_host); }
- (void)openPermissions { [_popover close]; sendAction(_host, nil, TELE_UI_ACT_OPEN_SETUP, 0); tele_mac_onboarding_present_step(_host, 1); }
+ (uint32_t)roleFlagsForValue:(id)v {
    if (![v isKindOfClass:NSString.class]) return 0;
    if ([v isEqualToString:@"receive-only"] || [v isEqualToString:@"receive_only"]) return 1;
    if ([v isEqualToString:@"control-only"] || [v isEqualToString:@"control_only"]) return 2;
    return 0;
}
- (void)changeAway { sendAction(_host, nil, TELE_UI_ACT_TOGGLE_AWAY, awaySwitch.state == NSControlStateValueOn); }
- (void)quit { sendAction(_host, nil, TELE_UI_ACT_QUIT, 0); }
- (void)cancelPair { sendAction(_host, pairing, TELE_UI_ACT_PAIR_CANCEL, 0); }
- (void)acceptPair { TeleHostUiAction a = telePeerAction(pairing, TELE_UI_ACT_PAIR_ACCEPT); a.code_num = code; tele_mac_ui_push_action(_host, &a); }
+ (BOOL)parseSasCode:(NSString *)input outCode:(uint32_t *)outCode {
    if (![input isKindOfClass:NSString.class]) return NO;
    uint32_t n = 0, digits = 0;
    for (NSUInteger i = 0; i < input.length; ++i) {
        unichar c = [input characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 0xA0 || c == '-' || c == 0x2013 || c == 0x2014) continue;
        if (c < '0' || c > '9' || ++digits > 6) return NO;
        n = n * 10 + c - '0';
    }
    if (digits != 6) return NO;
    if (outCode) *outCode = n;
    return YES;
}
- (void)pair {
    NSString *s = [sas.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    TeleHostUiAction a = telePeerAction(pairing, TELE_UI_ACT_PAIR_ACCEPT);
    if (!s.length) sendAction(_host, nil, TELE_UI_ACT_PAIR_START, 0);
    else if ([TeleTray parseSasCode:s outCode:&a.code_num]) tele_mac_ui_push_action(_host, &a);
    else if ([s hasPrefix:@"tele1:"] && s.length > 6 && [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 511 &&
             [s rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound) {
        a = telePeerAction(nil, TELE_UI_ACT_PAIR_TICKET);
        tele_mac_ui_push_text_action(_host, &a, s.UTF8String, [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
    } else {
        CAKeyframeAnimation *sh = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        sh.values = @[ @0, @-6, @6, @-4, @4, @-2, @2, @0 ]; sh.duration = .30;
        [sas.layer addAnimation:sh forKey:@"invalid"];
        return;
    }
    sas.stringValue = @"";
}

- (void)render:(NSDictionary *)state {
    lastState = state;
    id visible = state[@"show_menubar_icon"];
    BOOL show = ![visible isKindOfClass:NSNumber.class] || [visible boolValue];
    if (!show && _popover.shown) [_popover close];
    if (_status.visible != show) _status.visible = show;

    BOOL receiveOnly = [TeleTray roleFlagsForValue:state[@"role"]] == 1;
    NSString *focusKey = state[@"active_focus_peer"];
    if (![focusKey isKindOfClass:NSString.class] || !focusKey.length) focusKey = nil;
    self.canvas.activeFocusKey = focusKey;

    BOOL isAway = number(state[@"away"] ?: state[@"away_mode"]).boolValue;
    awaySwitch.state = isAway ? NSControlStateValueOn : NSControlStateValueOff;
    awayIcon.image = teleSfSymbol(@"moon.fill", 12, NSFontWeightMedium, isAway ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor);
    ticket = [state[@"ticket"] isKindOfClass:NSString.class] ? state[@"ticket"] : nil;
    copyButton.enabled = ticket.length > 0;

    BOOL missingAx = NO, missingBle = NO;
    NSDictionary *ob = [state[@"onboarding"] isKindOfClass:NSDictionary.class] ? state[@"onboarding"] : nil;
    if ([ob[@"permissions"] isKindOfClass:NSArray.class]) {
        for (id item in ob[@"permissions"]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            BOOL granted = number(item[@"granted"]).boolValue || [item[@"state"] isEqual:@"granted"];
            if ([item[@"id"] isEqual:@"accessibility"] && !granted) missingAx = YES;
            if ([item[@"id"] isEqual:@"bluetooth"] && [item[@"state"] isEqual:@"missing"] && !granted) missingBle = YES;
        }
    }
    BOOL showBanner = missingAx || missingBle;
    banner.hidden = !showBanner;
    if (missingAx) { bannerTitle.stringValue = @"Accessibility Required"; bannerDetail.stringValue = @"Allow cursor & keyboard control"; }
    else if (missingBle) { bannerTitle.stringValue = @"Bluetooth Unavailable"; bannerDetail.stringValue = @"Turn on Bluetooth for discovery"; }
    setUpBtn.style = missingAx ? TeleBtnPrimary : TeleBtnSecondary;
    setUpBtn.accentTint = missingAx ? NSColor.systemOrangeColor : nil;

    pairing = [state[@"pairing"] isKindOfClass:NSDictionary.class] ? state[@"pairing"] : nil;
    card.hidden = !pairing;
    id raw = pairing[@"sas"] ?: pairing[@"code_num"];
    if ([raw isKindOfClass:NSNumber.class] && [raw doubleValue] == [raw intValue] && [raw intValue] >= 0)
        raw = [NSString stringWithFormat:@"%06d", [raw intValue]];
    accept.enabled = [TeleTray parseSasCode:raw outCode:&code];
    accept.style = accept.enabled ? TeleBtnPrimary : TeleBtnMuted;
    verify.stringValue = accept.enabled ? [NSString stringWithFormat:@"Verify %03u %03u", code / 1000, code % 1000] : @"Waiting for code…";

    NSMutableArray *peers = [NSMutableArray array];
    id list = state[@"peers"] ?: state[@"displays"];
    if ([list isKindOfClass:NSArray.class])
        for (id p in list) if ([p isKindOfClass:NSDictionary.class]) [peers addObject:p];
    [self.canvas updatePeers:peers];

    NSDictionary *local = nil;
    for (NSDictionary *p in peers) if (number(p[@"is_local"]).boolValue) { local = p; break; }
    NSMutableSet *active = [NSMutableSet set];
    if ([state[@"active_displays"] isKindOfClass:NSArray.class])
        for (id item in state[@"active_displays"]) { id k = [item isKindOfClass:NSDictionary.class] ? item[@"peer_key"] : item; if (k) [active addObject:k]; }

    NSMutableArray *remotePeers = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    BOOL online = NO, anyFocused = NO;
    NSUInteger controllable = 0;
    for (NSDictionary *p in peers) {
        if (number(p[@"is_local"]).boolValue) continue;
        BOOL isOn = number(p[@"online"]).boolValue;
        online |= isOn;
        if (isOn && !away(p) && !receiveOnly) controllable++;
        if ([TeleDisplayCanvasView isPeer:p focusedForKey:focusKey]) anyFocused = YES;
        TeleHostUiAction a = telePeerAction(p, 0);
        id key = [p[@"peer_key"] isKindOfClass:NSString.class] ? p[@"peer_key"] : @(((uint64_t)a.target_hi << 32) | a.target_lo);
        if ([seen containsObject:key]) continue;
        [seen addObject:key]; [remotePeers addObject:@[ key, p ]];
    }
    BOOL singlePrimary = !missingAx && !pairing && !anyFocused && controllable == 1;
    for (NSUInteger i = 0; i < remotePeers.count; ++i) {
        id key = remotePeers[i][0]; NSDictionary *p = remotePeers[i][1];
        TelePeerRowView *row = rows[key];
        if (!row) { row = [[TelePeerRowView alloc] initWithFrame:NSMakeRect(0, 0, 308, 50)]; row.host = _host; rows[key] = row; [document addSubview:row]; }
        [row setFrameOrigin:NSMakePoint(0, i * 50)];
        [row update:p local:local active:[active containsObject:key] focused:[TeleDisplayCanvasView isPeer:p focusedForKey:focusKey]
            receiveOnly:receiveOnly showDivider:(i + 1 < remotePeers.count) axBlocked:missingAx primaryAction:singlePrimary];
    }
    for (id key in rows.allKeys)
        if (![seen containsObject:key]) { rows[key].host = NULL; [rows[key] removeFromSuperview]; [rows removeObjectForKey:key]; }

    BOOL bleReady = [state[@"ble_status"] isEqual:@"Ready"] || [state[@"ble_status"] isEqual:@"BleStatus.Ready"];
    if (missingAx) [statusPill setText:@"Setup Needed" tone:NSColor.systemOrangeColor];
    else if (online) [statusPill setText:@"Connected" tone:NSColor.systemGreenColor];
    else if (bleReady) [statusPill setText:@"Ready" tone:NSColor.systemGreenColor];
    else [statusPill setText:@"Idle" tone:NSColor.secondaryLabelColor];

    BOOL showPairBar = pairExpanded || rows.count == 0;
    entry.hidden = !showPairBar;
    pairToggle.restFill = pairExpanded ? [NSColor.labelColor colorWithAlphaComponent:0.10] : nil;
    empty.hidden = rows.count != 0; sectionHint.hidden = rows.count == 0;

    CGFloat y = 56;
    if (showBanner) { [banner setFrameOrigin:NSMakePoint(16, y)]; y += 58; }
    [sectionTitle setFrameOrigin:NSMakePoint(18, y)]; [sectionHint setFrameOrigin:NSMakePoint(160, y)]; y += 19;
    [self.canvas setFrameOrigin:NSMakePoint(16, y)]; y += 146;
    CGFloat contentH = rows.count ? rows.count * 50 : 42, viewportH = MIN(150, contentH);
    [document setFrameSize:NSMakeSize(308, contentH)]; [scroll setFrame:NSMakeRect(16, y, 308, viewportH)]; y += viewportH + 8;
    if (pairing) { [card setFrameOrigin:NSMakePoint(16, y)]; y += 50; }
    if (showPairBar) { [entry setFrameOrigin:NSMakePoint(16, y)]; y += 74; }
    [footerDivider setFrameOrigin:NSMakePoint(16, y)]; [footer setFrameOrigin:NSMakePoint(16, y + 2)];
    CGFloat totalH = y + 74;
    if (_popover.contentSize.width != 340 || _popover.contentSize.height != totalH) _popover.contentSize = NSMakeSize(340, totalH);
}
@end

void tele_mac_ui_init(TeleMacHost *h) {
    if (h->headless) return;
    tele_mac_main(^{ TeleTray *t = [TeleTray new]; t.host = h; [t build]; h->ui.controller = t; [t render:@{}]; });
}
void tele_mac_ui_highlight_status_item(TeleMacHost *h) {
    if (!h || h->headless || !NSThread.isMainThread) return;
    NSStatusItem *s = ((TeleTray *)h->ui.controller).status;
    if (!s.visible) return;
    NSStatusBarButton *b = s.button; b.highlighted = YES;
    __weak NSStatusBarButton *wb = b;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 850 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ wb.highlighted = NO; });
}
void tele_mac_ui_shutdown(TeleMacHost *h) {
    if (!h->headless)
        tele_mac_main(^{
            tele_mac_onboarding_shutdown(h); h->ui.onboarding = nil;
            TeleTray *t = h->ui.controller;
            for (TeleLight *p in t.lights.allValues) { p.generation++; [p orderOut:nil]; }
            [t detach]; [t.popover close]; [NSStatusBar.systemStatusBar removeStatusItem:t.status];
            h->ui.controller = nil;
        });
    h->ui.parsed = nil;
}

static BOOL trailingComma(const uint8_t *json, size_t len) {
    BOOL quoted = NO, comma = NO;
    for (size_t i = 0; i < len; ++i) {
        uint8_t c = json[i];
        if (quoted && c == '\\') { ++i; continue; }
        if (c == '"') quoted = !quoted;
        if (quoted || c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (comma && (c == '}' || c == ']')) return YES;
        comma = c == ',';
    }
    return NO;
}

int32_t tele_host_ui_update_state_json(uint32_t handle, const uint8_t *json, size_t len) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!json || !len || len > INT32_MAX) return TELE_HOST_ERR_ARG;
    @autoreleasepool {
        NSDictionary *state = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:len] options:0 error:nil];
        if (![state isKindOfClass:NSDictionary.class] || trailingComma(json, len)) return TELE_HOST_ERR_ARG;
        os_unfair_lock_lock(&h->lock);
        BOOL changed = ![h->ui.parsed isEqual:state];
        h->ui.parsed = state;
        os_unfair_lock_unlock(&h->lock);
        if (!h->headless && changed)
            tele_mac_main(^{
                os_unfair_lock_lock(&h->lock); NSDictionary *latest = h->ui.parsed; os_unfair_lock_unlock(&h->lock);
                [(TeleTray *)h->ui.controller render:latest];
                tele_mac_onboarding_sync(h, latest);
            });
        return TELE_HOST_OK;
    }
}

static void glow(TeleTray *tray, unsigned edges, float intensity, float pos_norm, float proximity) {
    (void)pos_norm; (void)proximity; // The placeholder gradient is uniform along the edge.
    NSRect r = NSScreen.screens.firstObject.frame;
    if (NSIsEmptyRect(r)) edges = 0;
    NSRect strips[] = {NSMakeRect(NSMinX(r), NSMinY(r), 18, NSHeight(r)), NSMakeRect(NSMaxX(r) - 18, NSMinY(r), 18, NSHeight(r)),
                       NSMakeRect(NSMinX(r), NSMaxY(r) - 18, NSWidth(r), 18), NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 18)};
    CGPoint starts[] = {{0, .5}, {1, .5}, {.5, 1}, {.5, 0}};
    for (unsigned i = 0; i < 4; i++) {
        BOOL on = (edges & (1u << i)) != 0;
        TeleLight *panel = tray.lights[@(i)];
        if (!on && !panel.lit) continue;
        if (!panel) {
            panel = [[TeleLight alloc] initWithContentRect:strips[i]
                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
            panel.opaque = panel.hasShadow = panel.hidesOnDeactivate = NO;
            panel.backgroundColor = NSColor.clearColor; panel.ignoresMouseEvents = YES; panel.level = NSStatusWindowLevel;
            panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
            CAGradientLayer *layer = [CAGradientLayer layer];
            layer.startPoint = starts[i]; layer.endPoint = CGPointMake(1 - starts[i].x, 1 - starts[i].y);
            panel.contentView.layer = layer; panel.contentView.wantsLayer = YES; panel.alphaValue = 0;
            tray.lights[@(i)] = panel;
        }
        if (on) {
            [panel setFrame:strips[i] display:NO];
            CAGradientLayer *layer = (CAGradientLayer *)panel.contentView.layer;
            NSColor *accent = NSColor.controlAccentColor;
            layer.locations = @[ @0, @.18, @.52, @1 ];
            layer.colors = @[(id)[accent colorWithAlphaComponent:.58 * intensity].CGColor,
                             (id)[accent colorWithAlphaComponent:.31 * intensity].CGColor,
                             (id)[accent colorWithAlphaComponent:.09 * intensity].CGColor,
                             (id)[accent colorWithAlphaComponent:0].CGColor];
            if (panel.lit) continue;
            [panel orderFrontRegardless];
        }
        panel.lit = on;
        NSUInteger token = ++panel.generation;
        __weak TeleLight *wp = panel;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
            c.duration = on ? .14 : .22;
            c.timingFunction = [CAMediaTimingFunction functionWithName:on ? kCAMediaTimingFunctionEaseOut : kCAMediaTimingFunctionEaseIn];
            panel.animator.alphaValue = on ? 1 : 0;
        } completionHandler:^{ if (!on && token == wp.generation) [wp orderOut:nil]; }];
    }
}

int32_t tele_host_ui_show_edge_glow(uint32_t handle, uint32_t edges, float intensity) {
    return tele_host_ui_show_edge_indicator(handle, edges, intensity, .5f, 0);
}

int32_t tele_host_ui_show_edge_indicator(uint32_t handle, uint32_t edges, float intensity, float pos_norm, float proximity) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!isfinite(intensity) || !isfinite(pos_norm) || !isfinite(proximity)) return TELE_HOST_ERR_ARG;
    intensity = fminf(1, fmaxf(0, intensity)); edges = intensity > 0 ? edges & 15 : 0;
    os_unfair_lock_lock(&h->lock);
    BOOL redraw = h->ui.edges != edges || h->ui.intensity != intensity;
    h->ui.edges = edges; h->ui.intensity = edges ? intensity : 0;
    h->ui.pos_norm = fminf(1, fmaxf(0, pos_norm)); h->ui.proximity = fminf(1, fmaxf(0, proximity));
    os_unfair_lock_unlock(&h->lock);
    if (!h->headless && redraw)
        tele_mac_main(^{
            os_unfair_lock_lock(&h->lock); unsigned cur = h->ui.edges; float str = h->ui.intensity;
            float pos = h->ui.pos_norm, near = h->ui.proximity; os_unfair_lock_unlock(&h->lock);
            glow(h->ui.controller, cur, str, pos, near);
        });
    return TELE_HOST_OK;
}

int32_t tele_host_ui_pump(uint32_t handle, uint32_t timeout) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!h->headless)
        tele_mac_main(^{
            @autoreleasepool {
                uint64_t end = tele_mac_now_us() + timeout * 1000ULL;
                unsigned dispatched = 0;
                for (unsigned i = 0; i < 64; ++i) {
                    NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
                    if (!ev) break;
                    [NSApp sendEvent:ev];
                    ++dispatched;
                    if (timeout && tele_mac_now_us() >= end) break;
                }
                if (dispatched) [NSApp updateWindows];
            }
        });
    return TELE_HOST_OK;
}
