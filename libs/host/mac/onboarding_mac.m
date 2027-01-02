#import "host_mac_internal.h"
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>

extern NSImage *teleSfSymbol(NSString *, CGFloat, NSFontWeight, NSColor *);

static NSDictionary *object(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSNumber *number(id v) { return [v isKindOfClass:NSNumber.class] ? v : nil; }
static NSString *text(id v, NSString *fb) { return [v isKindOfClass:NSString.class] ? v : fb; }
static NSString *trim(NSString *s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }
static NSArray *rows(id v) {
    if (![v isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *r = [NSMutableArray array];
    for (id e in v) if (object(e)) [r addObject:e];
    return r;
}
static NSTextField *label(NSView *p, NSRect f, NSString *t, CGFloat sz, NSFontWeight w) {
    NSTextField *fld = [NSTextField labelWithString:t];
    fld.frame = f; fld.font = [NSFont systemFontOfSize:sz weight:w];
    fld.lineBreakMode = NSLineBreakByTruncatingTail;
    [p addSubview:fld];
    return fld;
}
@interface TeleBadgeView : NSView
@property(nonatomic, strong) NSColor *tone;
@end
@implementation TeleBadgeView
- (void)applyTone {
    void (^set)(void) = ^{ self.layer.backgroundColor = [self.tone colorWithAlphaComponent:0.13].CGColor; };
    if (@available(macOS 11.0, *)) [self.effectiveAppearance performAsCurrentDrawingAppearance:set];
    else set();
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self applyTone]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self applyTone]; }
@end

static void addBadgeIcon(NSView *p, NSRect f, NSString *sym, NSColor *bg) {
    TeleBadgeView *tile = [[TeleBadgeView alloc] initWithFrame:f];
    tile.tone = bg;
    tile.wantsLayer = YES;
    tile.layer.cornerRadius = 6;
    if (@available(macOS 10.15, *)) tile.layer.cornerCurve = kCACornerCurveContinuous;
    [tile applyTone];
    NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(4, 4, NSWidth(f) - 8, NSHeight(f) - 8)];
    iv.image = teleSfSymbol(sym, 13, NSFontWeightMedium, bg);
    iv.imageScaling = NSImageScaleProportionallyDown;
    [tile addSubview:iv];
    [p addSubview:tile];
}
static CATransform3D scaleCentered(CGRect b, CGFloat s) {
    CGFloat x = CGRectGetMidX(b), y = CGRectGetMidY(b);
    return CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), s, s, 1), -x, -y, 0);
}

@interface TeleOnboardingStepperView : NSView
@property(copy) void (^onSelectStep)(NSInteger step);
- (void)setSelectedStep:(NSInteger)step animated:(BOOL)animated;
@end
@interface TeleOnboardingDeskView : NSView
@property(nonatomic, copy) NSArray *displays;
- (void)setAnimating:(BOOL)animating;
@end
@interface TeleDraggableAppIconView : NSView <NSDraggingSource>
+ (NSURL *)draggableAppURL;
- (NSDraggingItem *)makeDraggingItem;
@end
@interface TelePermissionGuideView : NSView
- (void)startAnimating;
- (void)stopAnimating;
@end
@interface TeleOnboardingRadarView : NSView
- (void)showPeers:(NSArray *)peers;
- (void)stop;
@end
@interface TelePositionPreview : NSView
@property(nonatomic) BOOL enabled;
- (void)setActive:(BOOL)active;
@end
@interface TeleSetupCard : NSView
@property(nonatomic, strong) NSColor *tintFill;
@end
@interface TeleOnboardingWindow : NSWindow
@property(copy) void (^escape)(void);
@property(copy) BOOL (^shortcut)(NSString *);
@end
@interface TeleSetupMaterial : NSVisualEffectView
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

static TeleSetupCard *card(NSView *p, NSRect f) {
    TeleSetupCard *b = [[TeleSetupCard alloc] initWithFrame:f]; [p addSubview:b]; return b;
}
static void divider(NSView *p, CGFloat x, CGFloat y, CGFloat w) {
    NSBox *l = [[NSBox alloc] initWithFrame:NSMakeRect(x, y, w, .5)]; l.boxType = NSBoxSeparator; [p addSubview:l];
}
static NSTextField *input(NSView *p, NSRect r, NSString *name) {
    NSTextField *f = [[NSTextField alloc] initWithFrame:r];
    f.bezelStyle = NSTextFieldRoundedBezel; f.usesSingleLineMode = YES;
    f.font = [NSFont systemFontOfSize:12.5]; f.accessibilityLabel = f.placeholderString = name;
    [p addSubview:f];
    return f;
}
static TeleHostUiAction peerAction(NSDictionary *peer, uint32_t kind) {
    uint64_t uid = number(peer[@"id"]).unsignedLongLongValue;
    return (TeleHostUiAction){.kind = kind,
        .target_lo = peer[@"id_lo"] ? number(peer[@"id_lo"]).unsignedIntValue : (uint32_t)uid,
        .target_hi = peer[@"id_hi"] ? number(peer[@"id_hi"]).unsignedIntValue : (uint32_t)(uid >> 32)};
}

@interface TeleOnboardingController : NSObject <NSWindowDelegate, NSTextFieldDelegate>
@property TeleMacHost *host;
@property(copy) NSDictionary *state;
@property BOOL manualPresent;
@property(strong) TeleOnboardingWindow *window;
@property(strong) TelePermissionGuideView *guide;
@end

@implementation TeleOnboardingController {
    TeleOnboardingStepperView *_stepper;
    NSArray<NSView *> *_pages;
    NSInteger _step;
    NSUInteger _transition, _readyToken;
    TeleCtaButton *_back, *_next, *_copyButton, *_connectBtn, *_confirmBtn;
    TeleOnboardingDeskView *_desk;
    NSTextField *_name, *_caption, *_meshLabel, *_ticket, *_digits, *_peerName, *_readyTitle, *_readyDetail;
    NSImageView *_meshIcon;
    NSString *_lastName, *_pendingName;
    BOOL _edited, _autoChanged, _menuChanged;
    NSMutableArray<NSTextField *> *_statuses;
    NSMutableArray<NSImageView *> *_checks;
    NSMutableArray<TeleCtaButton *> *_actions;
    TeleSetupCard *_ready, *_guidance;
    NSView *_verify, *_nearby;
    BOOL prevGranted[4], sawLiveDenied[2], hasPolled;
    NSTimer *_poll, *_copied;
    TeleOnboardingRadarView *_radar;
    NSScrollView *_list;
    NSArray *_peers;
    NSSwitch *_toggle, *_menuSwitch;
    NSPopUpButton *_rolePopup, *_edgePopup;
    TelePositionPreview *_preview;
    TeleHostUiAction _confirmation;
}

+ (BOOL)bleStatusIsReady:(id)v { return [v isEqual:@"Ready"] || [v isEqual:@"BleStatus.Ready"]; }
+ (BOOL)shouldPresentForState:(NSDictionary *)state dismissed:(BOOL)dismissed {
    NSNumber *complete = number(object(state)[@"setup_completed"]);
    NSNumber *needed = number(object(object(state)[@"onboarding"])[@"needed"]);
    return !dismissed && complete && !complete.boolValue && (!needed || needed.boolValue);
}
+ (NSString *)privacyURLStringForKind:(uint32_t)kind {
    NSArray *keys = @[ @"Accessibility", @"ScreenCapture", @"Bluetooth", @"Microphone" ];
    if (!kind || kind > keys.count) return nil;
    return [@"x-apple.systempreferences:com.apple.preference.security?Privacy_" stringByAppendingString:keys[kind - 1]];
}
+ (NSURL *)draggableAppURL { return TeleDraggableAppIconView.draggableAppURL; }
+ (NSString *)formatSasDigits:(NSString *)raw {
    if (!text(raw, nil)) return nil;
    NSString *s = [[trim(raw) stringByReplacingOccurrencesOfString:@" " withString:@""] stringByReplacingOccurrencesOfString:@"-" withString:@""];
    if (s.length != 6) return nil;
    for (NSUInteger i = 0; i < 6; i++) if ([s characterAtIndex:i] < '0' || [s characterAtIndex:i] > '9') return nil;
    return [NSString stringWithFormat:@"%@  %@", [s substringToIndex:3], [s substringFromIndex:3]];
}
+ (uint32_t)roleFlags:(id)v {
    if (![v isKindOfClass:NSString.class]) return 0;
    if ([v isEqualToString:@"receive-only"] || [v isEqualToString:@"receive_only"]) return 1;
    if ([v isEqualToString:@"control-only"] || [v isEqualToString:@"control_only"]) return 2;
    return 0;
}

- (TeleCtaButton *)cta:(NSString *)t in:(NSView *)p frame:(NSRect)f style:(TeleCtaStyle)st font:(CGFloat)pt action:(SEL)a {
    TeleCtaButton *b = [[TeleCtaButton alloc] initWithFrame:f];
    b.title = t; b.target = self; b.action = a; b.ctaStyle = st;
    b.cornerRadius = st == TeleCtaLink ? 6 : (NSHeight(f) > 0 && NSHeight(f) <= 24 ? 12 : 8);
    NSFontWeight w = st == TeleCtaPrimary ? NSFontWeightSemibold : st == TeleCtaMuted ? NSFontWeightRegular : NSFontWeightMedium;
    b.font = [NSFont systemFontOfSize:pt weight:w];
    [p addSubview:b]; return b;
}
- (void)sendText:(NSString *)v kind:(uint32_t)k {
    if (!_host || !v.length) return;
    TeleHostUiAction meta = {.kind = k};
    tele_mac_ui_push_text_action(_host, &meta, v.UTF8String, [v lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}

- (void)buildDesk:(NSView *)page {
    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(242, 304, 40, 40)];
    icon.image = tele_mac_app_icon_image(48);
    [page addSubview:icon];
    _caption = label(page, NSMakeRect(0, 274, 524, 26), @"", 20, NSFontWeightBold);
    _caption.alignment = NSTextAlignmentCenter;
    NSTextField *sub = label(page, NSMakeRect(0, 253, 524, 18),
                             @"Share keyboard, pointer, and displays seamlessly across your desk.", 12.5, NSFontWeightRegular);
    sub.textColor = NSColor.secondaryLabelColor; sub.alignment = NSTextAlignmentCenter;
    _desk = [[TeleOnboardingDeskView alloc] initWithFrame:NSMakeRect(0, 102, 524, 140)];
    [page addSubview:_desk];

    TeleSetupCard *box = card(page, NSMakeRect(0, 6, 524, 84));
    label(box, NSMakeRect(16, 53, 120, 18), @"Device Name", 13, NSFontWeightMedium);
    _name = input(box, NSMakeRect(236, 50, 272, 24), @"This Mac");
    _name.delegate = self;
    divider(box, 16, 42, 492);
    label(box, NSMakeRect(16, 12, 120, 18), @"Connection", 13, NSFontWeightMedium);
    _meshIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(306, 13, 16, 16)];
    [box addSubview:_meshIcon];
    _meshLabel = label(box, NSMakeRect(200, 13, 308, 17), @"", 12, NSFontWeightMedium);
    _meshLabel.alignment = NSTextAlignmentRight;
}

- (void)updateCaption {
    NSString *n = trim(_name.stringValue);
    _caption.stringValue = n.length ? [NSString stringWithFormat:@"Welcome to %@", n] : @"Welcome to Telesthetic";
}
- (void)controlTextDidChange:(NSNotification *)n {
    if (n.object == _name) { _edited = YES; [self updateCaption]; }
    else if (n.object == _ticket) [self footer];
}
- (void)saveName {
    if (!_edited) return;
    NSString *n = trim(_name.stringValue);
    if (n.length && ![n isEqual:_lastName]) { [self sendText:n kind:TELE_UI_ACT_RENAME_DEVICE]; _pendingName = _lastName = n; }
    _name.stringValue = _lastName ?: @"My Mac"; _edited = NO;
    [self updateCaption];
}
- (void)controlTextDidEndEditing:(NSNotification *)n { if (n.object == _name) [self saveName]; }

- (void)buildPermissions:(NSView *)page {
    TeleSetupCard *box = card(page, NSMakeRect(0, 152, 524, 192));
    NSArray *names = @[ @"Accessibility", @"Screen Recording", @"Bluetooth", @"Ultrasonic Mic" ];
    NSArray *details = @[ @"Move cursor and keyboard across devices", @"Stream displays and windows remotely",
                          @"Discover nearby devices automatically", @"Inaudible 19 kHz · never records speech" ];
    NSArray *syms = @[ @"accessibility", @"rectangle.dashed.badge.record", @"wave.3.right", @"waveform" ];
    NSArray *tones = @[ NSColor.systemBlueColor, NSColor.systemPurpleColor, NSColor.systemTealColor, NSColor.systemPinkColor ];
    _statuses = [NSMutableArray array]; _checks = [NSMutableArray array]; _actions = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        CGFloat y = 144 - i * 48;
        if (i < 3) divider(box, 52, y, 456);
        addBadgeIcon(box, NSMakeRect(14, y + 11, 26, 26), syms[i], tones[i]);
        label(box, NSMakeRect(52, y + 23, 240, 18), names[i], 13, NSFontWeightMedium);
        label(box, NSMakeRect(52, y + 7, 250, 15), details[i], 11, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
        NSImageView *chk = [[NSImageView alloc] initWithFrame:NSMakeRect(426, y + 16, 16, 16)];
        chk.image = teleSfSymbol(@"checkmark.circle.fill", 14, NSFontWeightSemibold, NSColor.systemGreenColor);
        chk.hidden = YES;
        [box addSubview:chk]; [_checks addObject:chk];
        NSTextField *st = label(box, NSMakeRect(302, y + 17, 102, 14), @"", 11, NSFontWeightMedium);
        st.alignment = NSTextAlignmentRight;
        [_statuses addObject:st];
        TeleCtaButton *btn = [self cta:i == 0 ? @"Open Settings…" : @"Enable" in:box
                                 frame:NSMakeRect(i == 0 ? 388 : 452, y + 12, i == 0 ? 122 : 58, 24)
                                 style:i == 0 ? TeleCtaPrimary : TeleCtaLink font:11.5 action:@selector(openPrivacy:)];
        btn.tag = i + 1; btn.accessibilityLabel = [@"Open settings for " stringByAppendingString:names[i]];
        [_actions addObject:btn];
    }

    _guidance = card(page, NSMakeRect(0, 6, 524, 134));
    label(_guidance, NSMakeRect(16, 106, 492, 17),
          @"1. Click Open Settings above    →    2. Drag Telesthetic.app straight into the list", 11.5,
          NSFontWeightMedium).textColor = NSColor.secondaryLabelColor;
    divider(_guidance, 14, 99, 496);
    [_guidance addSubview:[[TeleDraggableAppIconView alloc] initWithFrame:NSMakeRect(14, 9, 158, 84)]];
    self.guide = [[TelePermissionGuideView alloc] initWithFrame:NSMakeRect(178, 7, 334, 88)];
    [_guidance addSubview:self.guide];

    _ready = card(page, _guidance.frame);
    _ready.hidden = YES; _ready.alphaValue = 0;
    _ready.tintFill = [NSColor.systemGreenColor colorWithAlphaComponent:.065];
    NSImageView *ok = [[NSImageView alloc] initWithFrame:NSMakeRect(244, 78, 36, 36)];
    ok.image = teleSfSymbol(@"checkmark.circle.fill", 28, NSFontWeightMedium, NSColor.systemGreenColor);
    [_ready addSubview:ok];
    _readyTitle = label(_ready, NSMakeRect(16, 48, 492, 22), @"All Permissions Ready", 15, NSFontWeightSemibold);
    _readyTitle.alignment = NSTextAlignmentCenter;
    _readyDetail = label(_ready, NSMakeRect(16, 26, 492, 18), @"Keyboard, pointer, and display streaming are ready to use.", 12, NSFontWeightRegular);
    _readyDetail.alignment = NSTextAlignmentCenter; _readyDetail.textColor = NSColor.secondaryLabelColor;
}

- (void)openPrivacy:(NSButton *)sender {
    uint32_t kind = (uint32_t)sender.tag;
    NSString *url = [self.class privacyURLStringForKind:kind];
    if (!_host || !url) return;
    TeleHostUiAction action = {.kind = TELE_UI_ACT_OPEN_PRIVACY, .flags = kind};
    tele_mac_ui_push_action(_host, &action);
    if (kind == 2) { if (@available(macOS 10.15, *)) CGRequestScreenCaptureAccess(); }
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

- (void)refreshPermissions {
    if (!_host || _step != 1) return;
    BOOL hasState[4] = {NO}, stateVal[4] = {NO};
    for (NSDictionary *row in rows(object(_state[@"onboarding"])[@"permissions"])) {
        BOOL allowed = number(row[@"granted"]).boolValue || [row[@"state"] isEqual:@"granted"];
        NSString *pid = row[@"id"];
        if ([pid isEqual:@"accessibility"]) { hasState[0] = YES; stateVal[0] = allowed; }
        else if ([pid isEqual:@"screen_recording"]) { hasState[1] = YES; stateVal[1] = allowed; }
        else if ([pid isEqual:@"bluetooth"]) { hasState[2] = YES; stateVal[2] = allowed; }
        else if ([pid isEqual:@"microphone"]) { hasState[3] = YES; stateVal[3] = allowed; }
    }
    BOOL live[2] = {AXIsProcessTrusted(), NO};
    if (@available(macOS 10.15, *)) live[1] = CGPreflightScreenCaptureAccess();
    BOOL granted[4];
    for (int i = 0; i < 2; i++) {
        if (!live[i]) sawLiveDenied[i] = YES;
        granted[i] = hasState[i] ? (stateVal[i] || (sawLiveDenied[i] && live[i])) : live[i];
    }
    granted[2] = [self.class bleStatusIsReady:_state[@"ble_status"]] || stateVal[2];
    granted[3] = stateVal[3];

    BOOL ready = granted[0], wasReady = prevGranted[0];
    _window.level = ready ? NSNormalWindowLevel : NSFloatingWindowLevel;
    if (ready) {
        _readyTitle.stringValue = granted[1] ? @"All Permissions Ready" : @"Accessibility Granted";
        _readyDetail.stringValue = granted[1]
            ? @"Keyboard, pointer, and display streaming are ready to use."
            : @"Cursor & keyboard control ready. Enable Screen Recording above to stream displays.";
    }

    for (int i = 0; i < 4; i++) {
        if (hasPolled && granted[i] == prevGranted[i]) continue;
        prevGranted[i] = granted[i];
        NSTextField *st = _statuses[i]; NSImageView *chk = _checks[i]; TeleCtaButton *btn = _actions[i];
        CGFloat y = 144 - i * 48;
        if (granted[i]) {
            chk.hidden = NO; btn.hidden = YES;
            st.frame = NSMakeRect(446, y + 17, 62, 14); st.alignment = NSTextAlignmentLeft;
            st.stringValue = @"Granted"; st.textColor = NSColor.systemGreenColor;
        } else {
            chk.hidden = YES; btn.hidden = NO;
            CGFloat btnX = i == 0 ? 388 : 452;
            st.frame = NSMakeRect(btnX - 96, y + 17, 88, 14); st.alignment = NSTextAlignmentRight;
            st.stringValue = i == 0 ? @"Required" : i == 1 ? @"Recommended" : @"Optional";
            st.textColor = i == 0 ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor;
        }
        [chk.layer removeAnimationForKey:@"grant"];
        if (granted[i] && hasPolled) {
            chk.wantsLayer = YES;
            CASpringAnimation *sp = [CASpringAnimation animationWithKeyPath:@"transform"];
            sp.fromValue = [NSValue valueWithCATransform3D:scaleCentered(chk.bounds, .6)];
            sp.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
            sp.stiffness = 420; sp.damping = 16; sp.duration = sp.settlingDuration;
            [chk.layer addAnimation:sp forKey:@"grant"];
            [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
                                                             performanceTime:NSHapticFeedbackPerformanceTimeNow];
        }
    }
    if (!hasPolled || ready != wasReady) { if (ready) [self.guide stopAnimating]; else [self.guide startAnimating]; }
    if (!hasPolled) {
        _ready.hidden = !ready; _ready.alphaValue = ready ? 1 : 0;
        _guidance.hidden = ready; _guidance.alphaValue = ready ? 0 : 1;
    } else if (ready != wasReady) {
        NSUInteger token = ++_readyToken;
        __weak typeof(self) weakSelf = self;
        NSView *outView = ready ? _guidance : _ready;
        (ready ? _ready : _guidance).hidden = NO;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
            c.duration = .22; _ready.animator.alphaValue = ready ? 1 : 0; _guidance.animator.alphaValue = ready ? 0 : 1;
        } completionHandler:^{ typeof(self) o = weakSelf; if (o && o->_readyToken == token) outView.hidden = YES; }];
    }
    hasPolled = YES;
    [self footer];
}

- (void)buildPairing:(NSView *)page {
    _nearby = card(page, NSMakeRect(0, 212, 524, 132));
    _radar = [[TeleOnboardingRadarView alloc] initWithFrame:NSMakeRect(10, 6, 120, 120)];
    [_nearby addSubview:_radar];
    _list = [[NSScrollView alloc] initWithFrame:NSMakeRect(142, 8, 372, 116)];
    _list.hasVerticalScroller = _list.autohidesScrollers = YES; _list.drawsBackground = NO;
    [_nearby addSubview:_list];

    _verify = card(page, _nearby.frame);
    _peerName = label(_verify, NSMakeRect(18, 92, 488, 22), @"", 15, NSFontWeightSemibold);
    label(_verify, NSMakeRect(18, 70, 270, 17), @"Confirm this code matches on both devices.", 12, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
    _digits = label(_verify, NSMakeRect(18, 16, 266, 46), @"", 32, NSFontWeightMedium);
    _digits.font = [NSFont monospacedDigitSystemFontOfSize:32 weight:NSFontWeightMedium];
    _confirmBtn = [self cta:@"Codes Match — Pair" in:_verify frame:NSMakeRect(318, 52, 188, 30) style:TeleCtaPrimary font:12.5 action:@selector(confirm:)];
    [self cta:@"Cancel" in:_verify frame:NSMakeRect(318, 16, 188, 28) style:TeleCtaSecondary font:12 action:@selector(cancelPair:)];

    _copyButton = [self cta:@"Copy Ticket" in:page frame:NSMakeRect(0, 170, 108, 28) style:TeleCtaSecondary font:12 action:@selector(copyTicket:)];
    _ticket = input(page, NSMakeRect(116, 172, 304, 24), @"Paste pairing ticket…");
    _ticket.delegate = self; _ticket.target = self; _ticket.action = @selector(connect:);
    _connectBtn = [self cta:@"Connect" in:page frame:NSMakeRect(428, 170, 96, 28) style:TeleCtaMuted font:12 action:@selector(connect:)];

    TeleSetupCard *prefs = card(page, NSMakeRect(0, 6, 524, 152));
    _preview = [[TelePositionPreview alloc] initWithFrame:NSMakeRect(10, 106, 78, 38)];
    [prefs addSubview:_preview];
    label(prefs, NSMakeRect(96, 124, 340, 18), @"Auto-Position", 13, NSFontWeightMedium);
    label(prefs, NSMakeRect(96, 108, 340, 15), @"Align displays automatically using nearby sensors", 11, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
    _toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(468, 114, 40, 22)];
    _toggle.controlSize = NSControlSizeSmall; _toggle.accessibilityLabel = @"Auto-Position";
    _toggle.target = self; _toggle.action = @selector(togglePosition:);
    [prefs addSubview:_toggle];

    divider(prefs, 16, 99, 492);
    label(prefs, NSMakeRect(16, 74, 280, 18), @"Device Role", 13, NSFontWeightMedium);
    _rolePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(346, 71, 164, 24) pullsDown:NO];
    _rolePopup.controlSize = NSControlSizeSmall; _rolePopup.font = [NSFont systemFontOfSize:11.5];
    [_rolePopup addItemsWithTitles:@[ @"Both", @"Receive Only", @"Control Only" ]];
    _rolePopup.accessibilityLabel = @"Device Role"; _rolePopup.target = self; _rolePopup.action = @selector(changeRole:);
    [prefs addSubview:_rolePopup];

    divider(prefs, 16, 67, 492);
    label(prefs, NSMakeRect(16, 42, 280, 18), @"Edge Indicator", 13, NSFontWeightMedium);
    _edgePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(346, 39, 164, 24) pullsDown:NO];
    _edgePopup.controlSize = NSControlSizeSmall; _edgePopup.font = _rolePopup.font;
    [_edgePopup addItemsWithTitles:@[@"Bayer Tide", @"Precision Filament", @"Stipple Loom", @"Bezel Vernier", @"Prism Grain", @"Off"]];
    _edgePopup.accessibilityLabel = @"Edge Indicator"; _edgePopup.target = self; _edgePopup.action = @selector(changeEdge:);
    [prefs addSubview:_edgePopup];
    divider(prefs, 16, 35, 492);
    label(prefs, NSMakeRect(16, 9, 340, 18), @"Show Menu Bar Icon", 13, NSFontWeightMedium);
    _menuSwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(468, 7, 40, 22)];
    _menuSwitch.toolTip = @"Turn off to run silently in the background";
    _menuSwitch.controlSize = NSControlSizeSmall; _menuSwitch.accessibilityLabel = @"Show Menu Bar Icon";
    _menuSwitch.target = self; _menuSwitch.action = @selector(toggleMenu:);
    [prefs addSubview:_menuSwitch];
}

- (void)togglePosition:(NSSwitch *)s { _autoChanged = YES; _preview.enabled = s.state == NSControlStateValueOn; }
- (void)changeEdge:(NSPopUpButton *)s {
    if (!_host || s.indexOfSelectedItem < 0) return;
    TeleHostUiAction a = {.kind = TELE_UI_ACT_EDGE_STYLE, .flags = (uint32_t)(s.indexOfSelectedItem + 1) % 6};
    tele_mac_ui_push_action(_host, &a);
}
- (void)changeRole:(NSPopUpButton *)s {
    if (!_host) return;
    NSInteger idx = s.indexOfSelectedItem;
    TeleHostUiAction a = {.kind = TELE_UI_ACT_SWITCH_ROLE, .flags = (idx >= 0 && idx <= 2) ? (uint32_t)idx : 0u};
    tele_mac_ui_push_action(_host, &a);
}
- (void)toggleMenu:(NSSwitch *)s {
    if (!_host) return;
    _menuChanged = YES;
    TeleHostUiAction a = {.kind = TELE_UI_ACT_TOGGLE_MENUBAR, .flags = s.state == NSControlStateValueOn ? 1u : 0u};
    tele_mac_ui_push_action(_host, &a);
    [self footer];
}
- (void)pair:(NSButton *)s {
    if (!_host || (NSUInteger)s.tag >= _peers.count) return;
    TeleHostUiAction a = peerAction(_peers[s.tag], TELE_UI_ACT_PAIR_START);
    tele_mac_ui_push_action(_host, &a);
}
- (void)confirm:(id)s { (void)s; if (_host && !_verify.hidden) tele_mac_ui_push_action(_host, &_confirmation); }
- (void)cancelPair:(id)s {
    (void)s;
    TeleHostUiAction c = {.kind = TELE_UI_ACT_PAIR_CANCEL, .target_lo = _confirmation.target_lo, .target_hi = _confirmation.target_hi};
    if (_host && !_verify.hidden) tele_mac_ui_push_action(_host, &c);
}
- (void)connect:(id)s {
    (void)s;
    NSString *v = trim(_ticket.stringValue);
    if (!v.length || !_host) return;
    if ([v lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >= sizeof _host->ui.text_buf[0]) {
        _ticket.toolTip = @"Pairing tickets can contain up to 511 UTF-8 bytes.";
        [_ticket selectText:nil];
        return;
    }
    _ticket.toolTip = nil; [self sendText:v kind:TELE_UI_ACT_PAIR_TICKET]; _ticket.stringValue = @"";
    [self footer];
}
- (void)copied:(BOOL)ok {
    CATransition *fade = [CATransition animation]; fade.duration = .17;
    _copyButton.wantsLayer = YES; [_copyButton.layer addAnimation:fade forKey:@"feedback"];
    _copyButton.title = ok ? @"Copied ✓" : @"Copy Ticket";
    _copyButton.contentTintColor = ok ? NSColor.systemGreenColor : nil;
}
- (void)copyTicket:(id)s {
    (void)s;
    NSString *t = text(_state[@"ticket"], nil);
    if (!t.length) return;
    NSPasteboard *b = NSPasteboard.generalPasteboard;
    [b clearContents];
    if (![b setString:t forType:NSPasteboardTypeString]) return;
    [self copied:YES]; [_copied invalidate];
    __weak typeof(self) weakSelf = self;
    _copied = [NSTimer scheduledTimerWithTimeInterval:1.6 repeats:NO block:^(NSTimer *tm) { (void)tm; [weakSelf copied:NO]; }];
}
- (BOOL)shortcut:(NSString *)key {
    if (_step != 2 || !_host) return NO;
    if ([key isEqual:@"c"]) { if (_ticket.currentEditor.selectedRange.length || !_copyButton.enabled) return NO; [self copyTicket:nil]; }
    else if (_ticket.currentEditor) [self connect:nil];
    else return NO;
    return YES;
}

- (void)refreshPairing {
    _copyButton.enabled = text(_state[@"ticket"], nil).length > 0;
    NSDictionary *pair = object(_state[@"pairing"]);
    id raw = pair[@"sas"] ?: pair[@"code_num"];
    NSNumber *n = number(raw);
    if (n && CFGetTypeID((__bridge CFTypeRef)n) != CFBooleanGetTypeID() && n.doubleValue == n.intValue && n.intValue >= 0 && n.intValue <= 999999)
        raw = [NSString stringWithFormat:@"%06d", n.intValue];
    NSString *digits = [self.class formatSasDigits:raw];
    _verify.hidden = !digits; _nearby.hidden = digits != nil;
    if (digits) {
        [_radar stop]; _peers = nil;
        _peerName.stringValue = [@"Verify " stringByAppendingString:text(pair[@"name"], @"nearby device")];
        _digits.stringValue = digits;
        _confirmation = peerAction(pair, TELE_UI_ACT_PAIR_ACCEPT);
        _confirmation.code_num = [[digits stringByReplacingOccurrencesOfString:@" " withString:@""] intValue];
        [self footer];
        return;
    }
    [self footer];
    NSArray *peers = rows(_state[@"discovered"]);
    if ([_peers isEqual:peers]) return;
    [_radar showPeers:peers];
    BOOL same = _peers != nil;
    for (NSString *k in @[ @"id", @"id_lo", @"id_hi", @"name" ]) same &= [[_peers valueForKey:k] isEqual:[peers valueForKey:k]];
    _peers = peers;
    if (same) return;
    CGFloat height = MAX(116, 40 * peers.count);
    NSView *list = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 364, height)];
    if (!peers.count) {
        label(list, NSMakeRect(6, 62, 348, 20), @"Looking for nearby devices…", 13.5, NSFontWeightMedium);
        label(list, NSMakeRect(6, 42, 348, 17), @"Or paste a pairing ticket below to connect directly.", 11.5, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
    }
    NSInteger i = 0;
    for (NSDictionary *peer in peers) {
        CGFloat y = height - 40 * (i + 1);
        NSString *name = text(peer[@"name"], @"Nearby device");
        NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(6, y + 11, 18, 18)];
        iv.image = teleSfSymbol([name.lowercaseString containsString:@"ipad"] ? @"ipad.landscape" : @"display", 13, NSFontWeightMedium, NSColor.secondaryLabelColor);
        [list addSubview:iv];
        label(list, NSMakeRect(30, y + 11, 240, 18), name, 13, NSFontWeightMedium);
        TeleCtaButton *btn = [self cta:@"Pair" in:list frame:NSMakeRect(288, y + 8, 64, 24) style:TeleCtaSecondary font:11.5 action:@selector(pair:)];
        btn.tag = i++;
        btn.accessibilityLabel = [@"Pair with " stringByAppendingString:name];
        if (i < (NSInteger)peers.count) divider(list, 30, y, 326);
    }
    _list.documentView = list;
    [list scrollPoint:NSMakePoint(0, height - 116)];
}

- (void)footer {
    _back.hidden = _step == 0;
    BOOL axMissing = _step == 1 && !prevGranted[0];
    BOOL verifying = _step == 2 && !_verify.hidden;
    BOOL hasTicket = _step == 2 && !verifying && trim(_ticket.stringValue).length > 0;
    if (_actions.count) _actions[0].keyEquivalent = axMissing ? @"\r" : @"";
    _confirmBtn.keyEquivalent = verifying ? @"\r" : @"";
    _connectBtn.enabled = hasTicket;
    _connectBtn.ctaStyle = hasTicket ? TeleCtaPrimary : TeleCtaMuted;
    _connectBtn.font = [NSFont systemFontOfSize:12 weight:hasTicket ? NSFontWeightSemibold : NSFontWeightRegular];
    _connectBtn.keyEquivalent = hasTicket ? @"\r" : @"";
    BOOL nextPrimary = !axMissing && !verifying && !hasTicket;
    _next.title = axMissing ? @"Skip for Now"
                : _step < 2 ? @"Continue"
                : (_menuSwitch.state == NSControlStateValueOn ? @"Done" : @"Finish in Background");
    _next.ctaStyle = axMissing ? TeleCtaMuted : (nextPrimary ? TeleCtaPrimary : TeleCtaSecondary);
    _next.font = [NSFont systemFontOfSize:12.5 weight:nextPrimary ? NSFontWeightSemibold : axMissing ? NSFontWeightRegular : NSFontWeightMedium];
    _next.keyEquivalent = nextPrimary ? @"\r" : @"";
    CGFloat nextW = (_step == 2 && _menuSwitch.state != NSControlStateValueOn) ? 168 : (axMissing ? 108 : 104);
    _next.frame = NSMakeRect(552 - nextW, 14, nextW, 28);
    _back.frame = NSMakeRect(NSMinX(_next.frame) - 82, 14, 74, 28);
}

- (void)refresh {
    NSNumber *autoPos = number(_state[@"auto_position_default"]), *menu = number(_state[@"show_menubar_icon"]);
    if (!_autoChanged) _toggle.state = (!autoPos || autoPos.boolValue) ? NSControlStateValueOn : NSControlStateValueOff;
    _preview.enabled = _toggle.state == NSControlStateValueOn;
    if (menu && menu.boolValue == (_menuSwitch.state == NSControlStateValueOn)) _menuChanged = NO;
    if (!_menuChanged) _menuSwitch.state = (!menu || menu.boolValue) ? NSControlStateValueOn : NSControlStateValueOff;
    NSUInteger style = [@[@"bayer", @"filament", @"stipple", @"vernier", @"prism", @"off"] indexOfObject:text(_state[@"edge_indicator_style"], @"bayer")];
    [_edgePopup selectItemAtIndex:style == NSNotFound ? 0 : (NSInteger)style];
    uint32_t roleFlags = [self.class roleFlags:_state[@"role"]];
    if (_rolePopup.indexOfSelectedItem != (NSInteger)roleFlags) [_rolePopup selectItemAtIndex:(NSInteger)roleFlags];
    [self footer];
    if (_step == 1) return [self refreshPermissions];
    if (_step == 2) return [self refreshPairing];
    NSString *name = text(_state[@"device_name"], _lastName ?: @"My Mac");
    if ([_pendingName isEqual:name]) _pendingName = nil;
    if (!_name.currentEditor && !_edited && !_pendingName && ![_lastName isEqual:name]) {
        _lastName = name; _name.stringValue = _lastName; [self updateCaption];
    }
    _desk.displays = rows(_state[@"displays"]);
    BOOL ready = [self.class bleStatusIsReady:_state[@"ble_status"]];
    NSString *statusText = ready ? @"Mesh & Bluetooth Ready" : @"Mesh Ready · Bluetooth Standby";
    _meshLabel.stringValue = statusText;
    _meshLabel.textColor = ready ? NSColor.systemGreenColor : NSColor.secondaryLabelColor;
    CGFloat textW = [statusText sizeWithAttributes:@{NSFontAttributeName : _meshLabel.font}].width;
    _meshIcon.frame = NSMakeRect(508 - ceil(textW) - 22, 13, 16, 16);
    _meshIcon.image = teleSfSymbol(ready ? @"checkmark.circle.fill" : @"dot.radiowaves.left.and.right", 13.5,
                                   NSFontWeightMedium, ready ? NSColor.systemGreenColor : NSColor.secondaryLabelColor);
}

- (void)stopUpdates {
    ++_readyToken;
    [_poll invalidate]; [_copied invalidate];
    if (_copied) [self copied:NO];
    [_ready.layer removeAllAnimations]; [_guidance.layer removeAllAnimations];
    _copied = _poll = nil;
    [_copyButton.layer removeAnimationForKey:@"feedback"];
    for (NSView *chk in _checks) [chk.layer removeAnimationForKey:@"grant"];
    [_desk setAnimating:NO]; [_guide stopAnimating]; [_radar stop]; [_preview setActive:NO];
    _peers = nil; hasPolled = NO;
}

- (void)showStep:(NSInteger)step {
    if (!_host || step == _step || step < 0 || step > 2) return;
    [_window makeFirstResponder:nil];
    if (_step == 0) [self saveName];
    [self stopUpdates];
    NSInteger previous = _step; _step = step;
    if (step != 1) _window.level = NSNormalWindowLevel;
    NSUInteger token = ++_transition;
    [_stepper setSelectedStep:step animated:previous >= 0];
    [self refresh];
    if (!step) [_desk setAnimating:YES];
    __weak typeof(self) weakSelf = self;
    if (step == 1) _poll = [NSTimer scheduledTimerWithTimeInterval:.5 repeats:YES block:^(NSTimer *tm) { (void)tm; [weakSelf refreshPermissions]; }];
    if (step == 2) [_preview setActive:YES];
    NSView *inV = _pages[step], *outV = previous >= 0 ? _pages[previous] : nil;
    CGFloat shift = step > previous ? 20 : -20;
    for (NSView *p in _pages) {
        [p.layer removeAllAnimations];
        p.hidden = p != inV && p != outV;
        p.alphaValue = p == outV || !outV ? 1 : 0;
        [p setFrameOrigin:NSMakePoint(p == inV && outV ? 28 + shift : 28, 60)];
    }
    if (!outV) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = .22; c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        inV.animator.alphaValue = 1; outV.animator.alphaValue = 0;
        [inV.animator setFrameOrigin:NSMakePoint(28, 60)]; [outV.animator setFrameOrigin:NSMakePoint(28 - shift, 60)];
    } completionHandler:^{ typeof(self) o = weakSelf; if (o && o->_transition == token) outV.hidden = YES; }];
}

- (void)showInitialStep:(NSInteger)initialStep {
    _step = -1;
    NSRect frame = NSMakeRect(0, 0, 580, 476);
    _window = [[TeleOnboardingWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView
          backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Telesthetic Settings"; _window.releasedWhenClosed = NO; _window.delegate = self;
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = _window.movableByWindowBackground = _window.hasShadow = YES;
    _window.level = NSNormalWindowLevel;
    TeleSetupMaterial *root = [[TeleSetupMaterial alloc] initWithFrame:frame];
    _window.contentView = root;
    _stepper = [[TeleOnboardingStepperView alloc] initWithFrame:NSMakeRect(86, 422, 408, 32)];
    [root addSubview:_stepper];
    __weak typeof(self) weakSelf = self;
    _stepper.onSelectStep = ^(NSInteger s) { [weakSelf showStep:s]; };
    _window.escape = ^{ [weakSelf finish:NO]; };
    _window.shortcut = ^BOOL(NSString *k) { return [weakSelf shortcut:k]; };
    NSMutableArray *pages = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        NSView *p = [[NSView alloc] initWithFrame:NSMakeRect(28, 60, 524, 348)]; p.wantsLayer = YES;
        [root addSubview:p]; [pages addObject:p];
    }
    _pages = pages;
    [self buildDesk:pages[0]]; [self buildPermissions:pages[1]]; [self buildPairing:pages[2]];
    divider(root, 0, 54, 580);
    TeleCtaButton *skip = [self cta:@"Close" in:root frame:NSMakeRect(22, 14, 62, 28) style:TeleCtaLink font:12 action:@selector(skip:)];
    skip.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    _back = [self cta:@"Back" in:root frame:NSZeroRect style:TeleCtaSecondary font:12.5 action:@selector(back:)];
    _next = [self cta:@"Continue" in:root frame:NSZeroRect style:TeleCtaPrimary font:12.5 action:@selector(advance:)];
    [self showStep:(initialStep >= 0 && initialStep <= 2) ? initialStep : 0];
    [_window center]; _window.alphaValue = 0; [_window makeKeyAndOrderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = .22; c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        _window.animator.alphaValue = 1;
    } completionHandler:nil];
}

- (void)dismissAnimated:(BOOL)animated {
    ++_transition; [self stopUpdates];
    for (NSView *p in _pages) [p.layer removeAllAnimations];
    for (NSView *part in _stepper.subviews) [part.layer removeAllAnimations];
    NSWindow *w = _window; w.delegate = nil; w.ignoresMouseEvents = YES; _host = NULL;
    if (!animated) return [w close];
    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform"];
    scale.fromValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    scale.toValue = [NSValue valueWithCATransform3D:scaleCentered(w.contentView.bounds, .965)];
    scale.fillMode = kCAFillModeForwards; scale.removedOnCompletion = NO; scale.duration = .24;
    [w.contentView.layer addAnimation:scale forKey:@"tuck"];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = .24; c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        w.animator.alphaValue = 0; [w.animator setFrame:NSOffsetRect(w.frame, 0, 14) display:YES];
    } completionHandler:^{ [w close]; }];
}

- (void)finish:(BOOL)tuck {
    TeleMacHost *host = _host;
    if (!host) return;
    [self saveName];
    uint32_t flags = (tuck || _autoChanged) ? (1u | (_preview.enabled ? 2u : 0u)) : 0u;
    TeleHostUiAction action = {.kind = TELE_UI_ACT_COMPLETE_SETUP, .flags = flags};
    host->ui.onboarding_dismissed = 1;
    tele_mac_ui_push_action(host, &action);
    [self dismissAnimated:YES];
    if (tuck && _menuSwitch.state == NSControlStateValueOn) tele_mac_ui_highlight_status_item(host);
    host->ui.onboarding = nil;
}
- (BOOL)windowShouldClose:(NSWindow *)s { (void)s; [self finish:NO]; return NO; }
- (void)skip:(id)s { (void)s; [self finish:NO]; }
- (void)back:(id)s { (void)s; [self showStep:_step - 1]; }
- (void)advance:(id)s { (void)s; if (_step < 2) [self showStep:_step + 1]; else [self finish:YES]; }
@end

static void present(TeleMacHost *h, NSDictionary *state, BOOL manual, NSInteger targetStep) {
    TeleOnboardingController *c = h->ui.onboarding ?: [TeleOnboardingController new];
    c.host = h; c.state = state; c.manualPresent |= manual; h->ui.onboarding = c;
    if (!h->headless && (!c.window || manual)) {
        if (@available(macOS 14.0, *)) [NSApp activate]; else [NSApp activateIgnoringOtherApps:YES];
    }
    if (!c.window) [c showInitialStep:targetStep];
    else {
        [c refresh];
        if (targetStep >= 0 && targetStep <= 2) [c showStep:targetStep];
        if (manual) [c.window makeKeyAndOrderFront:nil];
    }
    h->ui.onboarding_shown = 1;
}
void tele_mac_onboarding_sync(TeleMacHost *h, NSDictionary *state) {
    if (!h || h->headless) return;
    TeleOnboardingController *c = h->ui.onboarding;
    if (c.manualPresent || [TeleOnboardingController shouldPresentForState:state dismissed:h->ui.onboarding_dismissed])
        present(h, state, NO, -1);
    else if (c && number(state[@"setup_completed"]).boolValue) {
        h->ui.onboarding_dismissed = 1; [c dismissAnimated:YES]; h->ui.onboarding = nil;
    }
}
void tele_mac_onboarding_present(TeleMacHost *h) {
    if (!h || h->headless) return;
    tele_mac_main(^{
        os_unfair_lock_lock(&h->lock); NSDictionary *latest = h->ui.parsed; h->ui.onboarding_dismissed = 0; os_unfair_lock_unlock(&h->lock);
        present(h, latest ?: @{}, YES, -1);
    });
}
void tele_mac_onboarding_present_step(TeleMacHost *h, NSInteger step) {
    if (!h || h->headless) return;
    tele_mac_main(^{
        os_unfair_lock_lock(&h->lock); NSDictionary *latest = h->ui.parsed; h->ui.onboarding_dismissed = 0; os_unfair_lock_unlock(&h->lock);
        present(h, latest ?: @{}, YES, step);
    });
}
void tele_mac_onboarding_shutdown(TeleMacHost *h) {
    if (!h || h->headless) return;
    [(TeleOnboardingController *)h->ui.onboarding dismissAnimated:NO];
    h->ui.onboarding = nil;
}
