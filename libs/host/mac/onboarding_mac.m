#import "host_mac_internal.h"
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>

static NSDictionary *object(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
static NSArray *rows(id value) {
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *result = [NSMutableArray array];
    for (id entry in value) if (object(entry)) [result addObject:entry];
    return result;
}
static NSNumber *number(id value) {
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}
static NSString *text(id value, NSString *fallback) {
    return [value isKindOfClass:NSString.class] ? value : fallback;
}
static NSTextField *label(NSView *parent, NSRect frame, NSString *title, CGFloat size) {
    NSTextField *field = [NSTextField labelWithString:title];
    field.frame = frame;
    field.font = [NSFont systemFontOfSize:size weight:NSFontWeightMedium];
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    [parent addSubview:field];
    return field;
}

static void pill(NSTextField *field, NSString *title, NSColor *color) {
    field.stringValue = title;
    field.alignment = NSTextAlignmentCenter;
    field.textColor = color;
    field.wantsLayer = YES;
    field.layer.cornerRadius = 10;
    field.layer.masksToBounds = YES;
    field.layer.backgroundColor = [color colorWithAlphaComponent:0.12].CGColor;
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

static NSString *trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
static CATransform3D scaleCentered(CGRect b, CGFloat s) {
    CGFloat x = CGRectGetMidX(b), y = CGRectGetMidY(b);
    CATransform3D t = CATransform3DMakeTranslation(x,y,0);
    return CATransform3DTranslate(CATransform3DScale(t,s,s,1),-x,-y,0);
}

@interface TeleSetupCard : NSView
@property(nonatomic, strong) NSColor *tintFill;
@end
static TeleSetupCard *card(NSView *parent, NSRect frame) {
    TeleSetupCard *box = [[TeleSetupCard alloc] initWithFrame:frame];
    [parent addSubview:box];
    return box;
}
static void divider(NSView *parent, CGFloat y) {
    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(14,y,NSWidth(parent.bounds)-28,.5)];
    line.boxType = NSBoxSeparator;
    [parent addSubview:line];
}
static NSTextField *input(NSView *parent, NSRect rect, NSString *name) {
    NSTextField *field = [[NSTextField alloc] initWithFrame:rect];
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.usesSingleLineMode = YES;
    field.accessibilityLabel = name;
    field.placeholderString = name;
    [parent addSubview:field];
    return field;
}

static TeleHostUiAction peerAction(NSDictionary *peer, uint32_t kind) {
    uint64_t uid = number(peer[@"id"]).unsignedLongLongValue;
    return (TeleHostUiAction){.kind=kind,
        .target_lo=peer[@"id_lo"] ? number(peer[@"id_lo"]).unsignedIntValue : (uint32_t)uid,
        .target_hi=peer[@"id_hi"] ? number(peer[@"id_hi"]).unsignedIntValue : (uint32_t)(uid>>32)};
}

@interface TeleOnboardingWindow : NSWindow
@property(copy) void (^escape)(void);
@property(copy) BOOL (^shortcut)(NSString *);
@end
@interface TeleSetupMaterial : NSVisualEffectView
@end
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
    NSButton *_back, *_next, *_menu, *_copyButton;
    TeleOnboardingDeskView *_desk;
    NSTextField *_name, *_caption, *_mesh, *_ticket, *_digits, *_peerName;
    NSString *_lastName, *_pendingName;
    BOOL _edited, _autoChanged, _menuChanged;
    NSMutableArray<NSTextField *> *_badges;
    NSMutableArray<NSButton *> *_actions;
    TeleSetupCard *_ready;
    NSView *_guidance, *_verify, *_nearby;
    BOOL prevGranted[4], hasPolled;
    NSTimer *_poll, *_copied;
    TeleOnboardingRadarView *_radar;
    NSScrollView *_list;
    NSArray *_peers;
    NSSwitch *_toggle;
    TelePositionPreview *_preview;
    TeleHostUiAction _confirmation;
}

+ (BOOL)bleStatusIsReady:(id)value {
    return [value isEqual:@"Ready"] || [value isEqual:@"BleStatus.Ready"];
}
+ (BOOL)shouldPresentForState:(NSDictionary *)state dismissed:(BOOL)dismissed {
    NSNumber *complete = number(object(state)[@"setup_completed"]);
    NSNumber *needed = number(object(object(state)[@"onboarding"])[@"needed"]);
    return !dismissed && complete && !complete.boolValue && (!needed || needed.boolValue);
}
+ (NSString *)privacyURLStringForKind:(uint32_t)kind {
    NSArray *keys = @[@"Accessibility",@"ScreenCapture",@"Bluetooth",@"Microphone"];
    if (!kind || kind > keys.count) return nil;
    return [@"x-apple.systempreferences:com.apple.preference.security?Privacy_" stringByAppendingString:keys[kind-1]];
}
+ (NSURL *)draggableAppURL { return TeleDraggableAppIconView.draggableAppURL; }
+ (NSString *)formatSasDigits:(NSString *)raw {
    if (!text(raw,nil)) return nil;
    NSString *s = [[trim(raw) stringByReplacingOccurrencesOfString:@" " withString:@""]
                   stringByReplacingOccurrencesOfString:@"-" withString:@""];
    if (s.length != 6) return nil;
    for (NSUInteger i = 0; i < 6; i++)
        if ([s characterAtIndex:i] < '0' || [s characterAtIndex:i] > '9') return nil;
    return [NSString stringWithFormat:@"%@  %@",[s substringToIndex:3],[s substringFromIndex:3]];
}
- (NSButton *)button:(NSString *)title in:(NSView *)parent frame:(NSRect)frame action:(SEL)action {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.frame = frame;
    [parent addSubview:button];
    return button;
}
- (void)sendText:(NSString *)value kind:(uint32_t)kind {
    if (!_host || !value.length) return;
    TeleHostUiAction meta = {.kind=kind};
    tele_mac_ui_push_text_action(_host,&meta,value.UTF8String,[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}
- (void)buildDesk:(NSView *)page {
    _caption = label(page,NSMakeRect(0,294,504,31),@"",23);
    _caption.font = [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold];
    _caption.alignment = NSTextAlignmentCenter;
    NSTextField *subtitle = label(page,NSMakeRect(0,270,504,20),
                                  @"Quietly spans your desk — invisible once set up.",13);
    subtitle.textColor = NSColor.secondaryLabelColor;
    subtitle.alignment = NSTextAlignmentCenter;
    _desk = [[TeleOnboardingDeskView alloc] initWithFrame:NSMakeRect(0,90,504,166)];
    [page addSubview:_desk];
    label(page,NSMakeRect(66,50,96,20),@"Device Name",13);
    _name = input(page,NSMakeRect(163,48,275,25),@"Device Name");
    _name.delegate = self;
    _mesh = label(page,NSMakeRect(136,9,232,20),@"",12);
}
- (void)updateCaption {
    NSString *name = trim(_name.stringValue);
    _caption.stringValue = [@"Welcome to " stringByAppendingString:name.length ? name : @"your desk"];
}
- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == _name) {
        _edited = YES;
        [self updateCaption];
    }
}
- (void)saveName {
    if (!_edited) return;
    NSString *name = trim(_name.stringValue);
    if (name.length && ![name isEqual:_lastName]) {
        [self sendText:name kind:TELE_UI_ACT_RENAME_DEVICE];
        _pendingName = _lastName = name;
    }
    _name.stringValue = _lastName ?: @"My Mac";
    _edited = NO;
    [self updateCaption];
}
- (void)controlTextDidEndEditing:(NSNotification *)note {
    if (note.object == _name) [self saveName];
}
- (void)buildPermissions:(NSView *)page {
    NSView *box = card(page,NSMakeRect(0,128,504,196));
    NSArray *names = @[@"Accessibility",@"Screen Recording",@"Bluetooth",@"Ultrasonic Mic"];
    NSArray *details = @[@"Share keyboard and pointer",@"Stream displays and windows",
                         @"Discover nearby devices",@"Inaudible 19 kHz · never records speech"];
    _badges = [NSMutableArray array];
    _actions = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        CGFloat y = 147-i*49;
        if (i < 3) divider(box,y);
        label(box,NSMakeRect(16,y+23,258,19),names[i],13);
        label(box,NSMakeRect(16,y+6,258,16),details[i],11).textColor = NSColor.secondaryLabelColor;
        [_badges addObject:label(box,NSMakeRect(280,y+14,112,20),@"",11)];
        NSButton *button = [self button:i < 2 ? @"Enable" : @"Open" in:box
                                frame:NSMakeRect(400,y+9,94,31) action:@selector(openPrivacy:)];
        button.tag = i+1;
        button.accessibilityLabel = [@"Open settings for " stringByAppendingString:names[i]];
        [_actions addObject:button];
    }
    _guidance = [[NSView alloc] initWithFrame:NSMakeRect(0,4,504,112)];
    _guidance.wantsLayer = YES;
    [page addSubview:_guidance];
    [_guidance addSubview:[[TeleDraggableAppIconView alloc] initWithFrame:NSMakeRect(0,0,196,112)]];
    self.guide = [[TelePermissionGuideView alloc] initWithFrame:NSMakeRect(204,0,300,112)];
    [_guidance addSubview:self.guide];
    _ready = card(page,_guidance.frame);
    _ready.hidden = YES;
    _ready.alphaValue = 0;
    _ready.tintFill = [NSColor.systemGreenColor colorWithAlphaComponent:.08];
    NSTextField *title = label(_ready,NSMakeRect(0,57,504,25),@"All permissions ready ✓",17);
    title.alignment = NSTextAlignmentCenter;
    title.textColor = NSColor.systemGreenColor;
    NSTextField *hint = label(_ready,NSMakeRect(0,32,504,19),@"Keyboard, pointer, and display streaming are ready.",12);
    hint.alignment = NSTextAlignmentCenter;
    hint.textColor = NSColor.secondaryLabelColor;
}
- (void)openPrivacy:(NSButton *)sender {
    uint32_t kind = (uint32_t)sender.tag;
    NSString *url = [self.class privacyURLStringForKind:kind];
    if (!_host || !url) return;
    TeleHostUiAction action = {.kind=TELE_UI_ACT_OPEN_PRIVACY,.flags=kind};
    tele_mac_ui_push_action(_host,&action);
    if (kind == 1)
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt:@YES});
    if (kind == 2) {
        if (@available(macOS 10.15, *)) CGRequestScreenCaptureAccess();
    }
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}
- (void)refreshPermissions {
    if (!_host || _step != 1) return;
    BOOL granted[] = {AXIsProcessTrusted(),NO,[self.class bleStatusIsReady:_state[@"ble_status"]],NO};
    if (@available(macOS 10.15, *)) granted[1] = CGPreflightScreenCaptureAccess();
    for (NSDictionary *row in rows(object(_state[@"onboarding"])[@"permissions"])) {
        BOOL allowed = number(row[@"granted"]).boolValue || [row[@"state"] isEqual:@"granted"];
        if ([row[@"id"] isEqual:@"bluetooth"]) granted[2] |= allowed;
        if ([row[@"id"] isEqual:@"microphone"]) granted[3] |= allowed;
    }
    BOOL ready = granted[0] && granted[1], wasReady = prevGranted[0] && prevGranted[1];
    for (int i = 0; i < 4; i++) {
        if (hasPolled && granted[i] == prevGranted[i]) continue;
        prevGranted[i] = granted[i];
        NSTextField *badge = _badges[i];
        NSString *status = i == 0 ? @"Required" : i == 1 ? @"Recommended" : @"Optional";
        pill(badge,granted[i] ? @"✓ Granted" : status,granted[i] ? NSColor.systemGreenColor : NSColor.secondaryLabelColor);
        _actions[i].hidden = granted[i];
        [badge.layer removeAnimationForKey:@"grant"];
        if (granted[i] && hasPolled) {
            CASpringAnimation *spring = [CASpringAnimation animationWithKeyPath:@"transform"];
            spring.fromValue = [NSValue valueWithCATransform3D:scaleCentered(badge.bounds,.78)];
            spring.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
            spring.stiffness = 420;
            spring.damping = 16;
            spring.duration = spring.settlingDuration;
            [badge.layer addAnimation:spring forKey:@"grant"];
            [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
                                                          performanceTime:NSHapticFeedbackPerformanceTimeNow];
        }
    }
    if (!hasPolled || ready != wasReady) {
        if (ready) [self.guide stopAnimating];
        else [self.guide startAnimating];
    }
    if (!hasPolled) {
        _ready.hidden = !ready;
        _ready.alphaValue = ready;
        _guidance.hidden = ready;
        _guidance.alphaValue = !ready;
    } else if (ready != wasReady) {
        NSUInteger token = ++_readyToken;
        __weak typeof(self) weakSelf = self;
        NSView *outgoing = ready ? _guidance : _ready;
        (ready ? _ready : _guidance).hidden = NO;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = .22;
            _ready.animator.alphaValue = ready;
            _guidance.animator.alphaValue = !ready;
        } completionHandler:^{
            typeof(self) owner = weakSelf;
            if (owner && owner->_readyToken == token) outgoing.hidden = YES;
        }];
    }
    hasPolled = YES;
}
- (void)buildPairing:(NSView *)page {
    _nearby = card(page,NSMakeRect(0,194,504,130));
    _radar = [[TeleOnboardingRadarView alloc] initWithFrame:NSMakeRect(6,3,124,124)];
    [_nearby addSubview:_radar];
    _list = [[NSScrollView alloc] initWithFrame:NSMakeRect(138,5,360,120)];
    _list.hasVerticalScroller = YES;
    _list.drawsBackground = NO;
    [_nearby addSubview:_list];
    _verify = card(page,_nearby.frame);
    _peerName = label(_verify,NSMakeRect(18,88,468,23),@"",15);
    label(_verify,NSMakeRect(18,65,270,18),@"Check this code on both devices.",12).textColor = NSColor.secondaryLabelColor;
    _digits = label(_verify,NSMakeRect(18,14,266,47),@"",33);
    _digits.font = [NSFont monospacedDigitSystemFontOfSize:34 weight:NSFontWeightMedium];
    NSButton *accept = [self button:@"Codes Match — Pair" in:_verify frame:NSMakeRect(302,49,186,34)
                            action:@selector(confirm:)];
    accept.bezelColor = NSColor.controlAccentColor;
    [self button:@"Cancel" in:_verify frame:NSMakeRect(302,14,186,32) action:@selector(cancelPair:)];
    _copyButton = [self button:@"Copy Ticket" in:page frame:NSMakeRect(-4,151,121,32) action:@selector(copyTicket:)];
    _ticket = input(page,NSMakeRect(123,154,274,25),@"Paste pairing ticket…");
    _ticket.target = self;
    _ticket.action = @selector(connect:);
    [self button:@"Connect" in:page frame:NSMakeRect(403,151,105,32) action:@selector(connect:)];
    NSView *prefs = card(page,NSMakeRect(0,5,504,133));
    _preview = [[TelePositionPreview alloc] initWithFrame:NSMakeRect(5,77,110,48)];
    [prefs addSubview:_preview];
    label(prefs,NSMakeRect(124,100,300,20),@"Auto-Position",14);
    label(prefs,NSMakeRect(124,81,300,17),@"Sensors + inaudible ultrasonic alignment",12).textColor = NSColor.secondaryLabelColor;
    _toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(439,86,50,30)];
    _toggle.accessibilityLabel = @"Auto-Position";
    _toggle.target = self;
    _toggle.action = @selector(togglePosition:);
    [prefs addSubview:_toggle];
    divider(prefs,69);
    _menu = [NSButton checkboxWithTitle:@"Show monochrome menu bar icon" target:self action:@selector(toggleMenu:)];
    _menu.frame = NSMakeRect(16,37,450,22);
    [prefs addSubview:_menu];
    label(prefs,NSMakeRect(36,15,465,17),@"Uncheck to run completely hidden (re-open via app launch or telesthetic menubar on)",
          11).textColor = NSColor.secondaryLabelColor;
}
- (void)togglePosition:(NSSwitch *)sender {
    _autoChanged = YES;
    _preview.enabled = sender.state == NSControlStateValueOn;
}
- (void)toggleMenu:(NSButton *)sender {
    if (!_host) return;
    _menuChanged = YES;
    TeleHostUiAction action = {.kind=TELE_UI_ACT_TOGGLE_MENUBAR,.flags=sender.state ? 1u : 0u};
    tele_mac_ui_push_action(_host,&action);
    [self footer];
}
- (void)pair:(NSButton *)sender {
    if (!_host || (NSUInteger)sender.tag >= _peers.count) return;
    TeleHostUiAction action = peerAction(_peers[sender.tag],TELE_UI_ACT_PAIR_START);
    tele_mac_ui_push_action(_host,&action);
}
- (void)confirm:(id)sender {
    (void)sender;
    if (_host && !_verify.hidden) tele_mac_ui_push_action(_host,&_confirmation);
}
- (void)cancelPair:(id)sender {
    (void)sender;
    TeleHostUiAction cancel = {.kind=TELE_UI_ACT_PAIR_CANCEL,.target_lo=_confirmation.target_lo,
                               .target_hi=_confirmation.target_hi};
    if (_host && !_verify.hidden) tele_mac_ui_push_action(_host,&cancel);
}
- (void)connect:(id)sender {
    (void)sender;
    NSString *value = trim(_ticket.stringValue);
    if (!value.length || !_host) return;
    if ([value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >= sizeof _host->ui.text_buf[0]) {
        _ticket.toolTip = @"Pairing tickets can contain up to 511 UTF-8 bytes.";
        [_ticket selectText:nil];
        return;
    }
    _ticket.toolTip = nil;
    [self sendText:value kind:TELE_UI_ACT_PAIR_TICKET];
    _ticket.stringValue = @"";
}
- (void)copied:(BOOL)success {
    CATransition *fade = [CATransition animation];
    fade.duration = .17;
    _copyButton.wantsLayer = YES;
    [_copyButton.layer addAnimation:fade forKey:@"feedback"];
    _copyButton.title = success ? @"Copied ✓" : @"Copy Ticket";
    _copyButton.contentTintColor = success ? NSColor.systemGreenColor : nil;
}
- (void)copyTicket:(id)sender {
    (void)sender;
    NSString *ticket = text(_state[@"ticket"],nil);
    if (!ticket.length) return;
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    [board clearContents];
    if (![board setString:ticket forType:NSPasteboardTypeString]) return;
    [self copied:YES];
    [_copied invalidate];
    __weak typeof(self) weakSelf = self;
    _copied = [NSTimer scheduledTimerWithTimeInterval:1.6 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf copied:NO];
    }];
}
- (BOOL)shortcut:(NSString *)key {
    if (_step != 2 || !_host) return NO;
    if ([key isEqual:@"c"]) {
        if (_ticket.currentEditor.selectedRange.length || !_copyButton.enabled) return NO;
        [self copyTicket:nil];
    } else if (_ticket.currentEditor) [self connect:nil];
    else return NO;
    return YES;
}
- (void)refreshPairing {
    _copyButton.enabled = text(_state[@"ticket"],nil).length > 0;
    NSDictionary *pair = object(_state[@"pairing"]);
    id raw = pair[@"sas"] ?: pair[@"code_num"];
    NSNumber *n = number(raw);
    if (n && CFGetTypeID((__bridge CFTypeRef)n) != CFBooleanGetTypeID() &&
        n.doubleValue == n.intValue && n.intValue >= 0 && n.intValue <= 999999)
        raw = [NSString stringWithFormat:@"%06d",n.intValue];
    NSString *digits = [self.class formatSasDigits:raw];
    _verify.hidden = !digits;
    _nearby.hidden = digits != nil;
    if (digits) {
        [_radar stop];
        _peers = nil;
        _peerName.stringValue = [@"Verify " stringByAppendingString:text(pair[@"name"],@"nearby device")];
        _digits.stringValue = digits;
        _confirmation = peerAction(pair,TELE_UI_ACT_PAIR_ACCEPT);
        _confirmation.code_num = [[digits stringByReplacingOccurrencesOfString:@" " withString:@""] intValue];
        return;
    }
    NSArray *peers = rows(_state[@"discovered"]);
    if ([_peers isEqual:peers]) return;
    [_radar showPeers:peers];
    BOOL same = _peers != nil;
    for (NSString *key in @[@"id",@"id_lo",@"id_hi",@"name"])
        same &= [[_peers valueForKey:key] isEqual:[peers valueForKey:key]];
    _peers = peers;
    if (same) return;
    CGFloat height = MAX(120,40*peers.count);
    NSView *list = [[NSView alloc] initWithFrame:NSMakeRect(0,0,338,height)];
    if (!peers.count) {
        label(list,NSMakeRect(8,63,320,21),@"Looking for nearby devices…",14);
        label(list,NSMakeRect(8,40,320,19),@"You can also connect with a pairing ticket.",12).textColor = NSColor.secondaryLabelColor;
    }
    NSInteger i = 0;
    for (NSDictionary *peer in peers) {
        CGFloat y = height-40*(i+1);
        NSString *name = text(peer[@"name"],@"Nearby device");
        label(list,NSMakeRect(8,y+9,230,21),name,13);
        NSButton *button = [self button:@"Pair" in:list frame:NSMakeRect(250,y+4,88,32) action:@selector(pair:)];
        button.tag = i++;
        button.accessibilityLabel = [@"Pair with " stringByAppendingString:name];
    }
    _list.documentView = list;
    [list scrollPoint:NSMakePoint(0,height-120)];
}
- (void)footer {
    _back.hidden = _step == 0;
    _next.title = _step < 2 ? @"Next" : _menu.state ? @"Tuck into Menu Bar" : @"Finish in Background";
    _next.frame = _step == 2 ? NSMakeRect(340,13,198,34) : NSMakeRect(434,13,104,34);
    _back.frame = NSMakeRect(NSMinX(_next.frame)-91,13,86,34);
}
- (void)refresh {
    NSNumber *autoPos = number(_state[@"auto_position_default"]), *menu = number(_state[@"show_menubar_icon"]);
    if (!_autoChanged) _toggle.state = !autoPos || autoPos.boolValue;
    _preview.enabled = _toggle.state == NSControlStateValueOn;
    if (menu && menu.boolValue == !!_menu.state) _menuChanged = NO;
    if (!_menuChanged) _menu.state = !menu || menu.boolValue;
    [self footer];
    if (_step == 1) return [self refreshPermissions];
    if (_step == 2) return [self refreshPairing];
    NSString *name = text(_state[@"device_name"],_lastName ?: @"My Mac");
    if ([_pendingName isEqual:name]) _pendingName = nil;
    if (!_name.currentEditor && !_edited && !_pendingName && ![_lastName isEqual:name]) {
        _lastName = name;
        _name.stringValue = _lastName;
        [self updateCaption];
    }
    _desk.displays = rows(_state[@"displays"]);
    BOOL ready = [self.class bleStatusIsReady:_state[@"ble_status"]];
    pill(_mesh,ready ? @"●  Iroh + BLE Mesh Ready" : @"●  Iroh Mesh Ready · BLE Standby",
         ready ? NSColor.systemGreenColor : NSColor.systemBlueColor);
}
- (void)stopUpdates {
    ++_readyToken;
    [_poll invalidate];
    [_copied invalidate];
    if (_copied) [self copied:NO];
    [_ready.layer removeAllAnimations];
    [_guidance.layer removeAllAnimations];
    _copied = _poll = nil;
    [_copyButton.layer removeAnimationForKey:@"feedback"];
    for (NSView *badge in _badges) [badge.layer removeAnimationForKey:@"grant"];
    [_desk setAnimating:NO];
    [_guide stopAnimating];
    [_radar stop];
    [_preview setActive:NO];
    _peers = nil;
    hasPolled = NO;
}
- (void)showStep:(NSInteger)step {
    if (!_host || step == _step || step < 0 || step > 2) return;
    [_window makeFirstResponder:nil];
    if (_step == 0) [self saveName];
    [self stopUpdates];
    NSInteger previous = _step;
    _step = step;
    NSUInteger token = ++_transition;
    [_stepper setSelectedStep:step animated:previous >= 0];
    [self refresh];
    if (!step) [_desk setAnimating:YES];
    __weak typeof(self) weakSelf = self;
    if (step == 1) {
        _poll = [NSTimer scheduledTimerWithTimeInterval:.5 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf refreshPermissions];
        }];
    }
    if (step == 2) [_preview setActive:YES];
    NSView *incoming = _pages[step], *outgoing = previous >= 0 ? _pages[previous] : nil;
    CGFloat shift = step > previous ? 22 : -22;
    for (NSView *page in _pages) {
        [page.layer removeAllAnimations];
        page.hidden = page != incoming && page != outgoing;
        page.alphaValue = page == outgoing || !outgoing;
        [page setFrameOrigin:NSMakePoint(page == incoming && outgoing ? 28+shift : 28,63)];
    }
    if (!outgoing) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = .24;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        incoming.animator.alphaValue = 1;
        outgoing.animator.alphaValue = 0;
        [incoming.animator setFrameOrigin:NSMakePoint(28,63)];
        [outgoing.animator setFrameOrigin:NSMakePoint(28-shift,63)];
    } completionHandler:^{
        typeof(self) owner = weakSelf;
        if (owner && owner->_transition == token) outgoing.hidden = YES;
    }];
}
- (void)show {
    _step = -1;
    NSRect frame = NSMakeRect(0,0,560,460);
    _window = [[TeleOnboardingWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskTitled |
        NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Welcome to Telesthetic";
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = _window.movableByWindowBackground = _window.hasShadow = YES;
    _window.level = NSFloatingWindowLevel;
    _window.opaque = NO;
    _window.backgroundColor = NSColor.clearColor;
    TeleSetupMaterial *root = [[TeleSetupMaterial alloc] initWithFrame:frame];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    _window.contentView = root;
    _stepper = [[TeleOnboardingStepperView alloc] initWithFrame:NSMakeRect(64,403,432,34)];
    [root addSubview:_stepper];
    __weak typeof(self) weakSelf = self;
    _stepper.onSelectStep = ^(NSInteger step) { [weakSelf showStep:step]; };
    _window.escape = ^{ [weakSelf finish:NO]; };
    _window.shortcut = ^BOOL(NSString *key) { return [weakSelf shortcut:key]; };
    NSMutableArray *pages = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        NSView *page = [[NSView alloc] initWithFrame:NSMakeRect(28,63,504,330)];
        page.wantsLayer = YES;
        [root addSubview:page];
        [pages addObject:page];
    }
    _pages = pages;
    [self buildDesk:pages[0]];
    [self buildPermissions:pages[1]];
    [self buildPairing:pages[2]];
    divider(root,60);
    [self button:@"Skip" in:root frame:NSMakeRect(21,13,62,34) action:@selector(skip:)].bordered = NO;
    _back = [self button:@"Back" in:root frame:NSZeroRect action:@selector(back:)];
    _next = [self button:@"Next" in:root frame:NSZeroRect action:@selector(advance:)];
    _next.keyEquivalent = @"\r";
    [self showStep:0];
    [_window center];
    _window.alphaValue = 0;
    [_window makeKeyAndOrderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = .22;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        _window.animator.alphaValue = 1;
    } completionHandler:nil];
}
- (void)dismissAnimated:(BOOL)animated {
    ++_transition;
    [self stopUpdates];
    for (NSView *page in _pages) [page.layer removeAllAnimations];
    for (NSView *part in _stepper.subviews) [part.layer removeAllAnimations];
    NSWindow *window = _window;
    window.delegate = nil;
    window.ignoresMouseEvents = YES;
    _host = NULL;
    if (!animated) return [window close];
    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform"];
    scale.fromValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    scale.toValue = [NSValue valueWithCATransform3D:scaleCentered(window.contentView.bounds,.965)];
    scale.fillMode = kCAFillModeForwards;
    scale.removedOnCompletion = NO;
    scale.duration = .24;
    [window.contentView.layer addAnimation:scale forKey:@"tuck"];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = .24;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        window.animator.alphaValue = 0;
        [window.animator setFrame:NSOffsetRect(window.frame,0,18) display:YES];
    } completionHandler:^{ [window close]; }];
}
- (void)finish:(BOOL)tuck {
    TeleMacHost *host = _host;
    if (!host) return;
    [self saveName];
    TeleHostUiAction action = {.kind=TELE_UI_ACT_COMPLETE_SETUP,.flags=tuck ? 1u | (_preview.enabled ? 2u : 0u) : 0u};
    host->ui.onboarding_dismissed = 1;
    tele_mac_ui_push_action(host,&action);
    [self dismissAnimated:YES];
    if (tuck && _menu.state) tele_mac_ui_highlight_status_item(host);
    host->ui.onboarding = nil;
}
- (BOOL)windowShouldClose:(NSWindow *)sender { (void)sender; [self finish:NO]; return NO; }
- (void)skip:(id)sender { (void)sender; [self finish:NO]; }
- (void)back:(id)sender { (void)sender; [self showStep:_step-1]; }
- (void)advance:(id)sender {
    (void)sender;
    if (_step < 2) [self showStep:_step+1];
    else [self finish:YES];
}
@end

static void present(TeleMacHost *h, NSDictionary *state, BOOL manual) {
    TeleOnboardingController *controller = h->ui.onboarding ?: [TeleOnboardingController new];
    controller.host = h;
    controller.state = state;
    controller.manualPresent |= manual;
    h->ui.onboarding = controller;
    if (!h->headless && (!controller.window || manual)) {
        if (@available(macOS 14.0, *)) [NSApp activate];
        else [NSApp activateIgnoringOtherApps:YES];
    }
    if (!controller.window) [controller show];
    else {
        [controller refresh];
        if (manual) [controller.window makeKeyAndOrderFront:nil];
    }
    h->ui.onboarding_shown = 1;
}
void tele_mac_onboarding_sync(TeleMacHost *h, NSDictionary *state) {
    if (!h || h->headless) return;
    TeleOnboardingController *controller = h->ui.onboarding;
    if (controller.manualPresent || [TeleOnboardingController shouldPresentForState:state dismissed:h->ui.onboarding_dismissed])
        present(h,state,NO);
    else if (controller && number(state[@"setup_completed"]).boolValue) {
        h->ui.onboarding_dismissed = 1;
        [controller dismissAnimated:YES];
        h->ui.onboarding = nil;
    }
}
void tele_mac_onboarding_present(TeleMacHost *h) {
    if (!h || h->headless) return;
    tele_mac_main(^{
        os_unfair_lock_lock(&h->lock);
        NSDictionary *latest = h->ui.parsed;
        h->ui.onboarding_dismissed = 0;
        os_unfair_lock_unlock(&h->lock);
        present(h,latest ?: @{},YES);
    });
}
void tele_mac_onboarding_shutdown(TeleMacHost *h) {
    if (!h || h->headless) return;
    [(TeleOnboardingController *)h->ui.onboarding dismissAnimated:NO];
    h->ui.onboarding = nil;
}
