#import "host_mac_internal.h"
#import <QuartzCore/QuartzCore.h>

static NSNumber *number(id value) { return [value isKindOfClass:NSNumber.class] ? value : @0; }

extern TeleHostUiAction telePeerAction(NSDictionary *, unsigned);
extern NSColor *telePeerColor(NSDictionary *);

static NSString *peerName(NSDictionary *peer) {
    return [peer[@"name"] isKindOfClass:NSString.class] ? peer[@"name"] : @"Display";
}

static NSImage *trayImage(void) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18)
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect rect) {
                                 (void)rect;
                                 [NSColor.blackColor setStroke];
                                 NSBezierPath *glyph = [NSBezierPath bezierPath];
                                 glyph.lineWidth = 1.25;
                                 glyph.lineCapStyle = NSLineCapStyleRound;
                                 for (int x = 1; x <= 11; x += 10) {
                                     [glyph appendBezierPathWithRoundedRect:NSMakeRect(x, 6, 6, 8)
                                                                    xRadius:1.25
                                                                    yRadius:1.25];
                                     [glyph moveToPoint:NSMakePoint(x + 3, 6)];
                                     [glyph lineToPoint:NSMakePoint(x + 3, 4)];
                                     [glyph moveToPoint:NSMakePoint(x + 1.5, 4)];
                                     [glyph lineToPoint:NSMakePoint(x + 4.5, 4)];
                                 }
                                 [glyph moveToPoint:NSMakePoint(7, 10)];
                                 [glyph lineToPoint:NSMakePoint(11, 10)];
                                 [glyph stroke];
                                 return YES;
                             }];
    image.template = YES;
    return image;
}

void tele_mac_ui_push_text_action(TeleMacHost *h, const TeleHostUiAction *meta, const char *utf8, size_t len) {
    if (!h || !meta || !utf8 || !len) return;
    if (len > 511) {
        len = 511;
        while (len && (utf8[len] & 0xc0) == 0x80)
            --len;
        if (!len) return;
    }
    os_unfair_lock_lock(&h->lock);
    if (h->ui.text_count == 16) {
        h->ui.text_head = (h->ui.text_head + 1) % 16;
        --h->ui.text_count;
    }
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
__attribute__((weak, noinline)) NSImage *tele_mac_app_icon_image(CGFloat size) {
    (void)size;
    return nil;
}

static BOOL away(NSDictionary *p) { return number(p[@"away"]).boolValue || number(p[@"away_from_desk"]).boolValue; }

static NSString *telemetry(NSDictionary *p) {
    unsigned mask = number(p[@"path_mask"]).unsignedIntValue;
    if (!number(p[@"online"]).boolValue) return @"Offline";
    if ((mask & 2) && !(mask & 1)) return away(p) ? @"Away · Relay" : @"Relay";
    if (away(p)) return @"Away";
    if ((mask & 4) && !(mask & 3)) {
        int rssi = number(p[@"ble_rssi_dbm"]).intValue;
        return rssi && rssi > -127 ? [NSString stringWithFormat:@"BLE %d dBm", rssi] : @"BLE";
    }
    double ms = number(p[@"rtt_us"]).doubleValue / 1000;
    return ms > 0 ? [NSString stringWithFormat:@"%.1f ms · LAN", ms] : @"LAN";
}

@interface TeleSheet : NSView
@end
@implementation TeleSheet
- (BOOL)isFlipped { return YES; }
@end

@interface TeleAccentCard : TeleSheet
@end
@implementation TeleAccentCard
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, .25, .25) xRadius:9 yRadius:9];
    [[NSColor.controlAccentColor colorWithAlphaComponent:.10] setFill];
    [path fill];
    [[NSColor.controlAccentColor colorWithAlphaComponent:.22] setStroke];
    path.lineWidth = .5;
    [path stroke];
}
@end

static NSBox *divider(NSView *root, CGFloat y) {
    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(16, y, 388, .5)];
    box.boxType = NSBoxSeparator;
    [root addSubview:box];
    return box;
}

static NSTextField *label(NSView *parent, NSRect frame, NSString *title, CGFloat size) {
    NSTextField *field = [NSTextField labelWithString:title];
    field.frame = frame;
    field.font = [NSFont systemFontOfSize:size];
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    [parent addSubview:field];
    return field;
}

static NSButton *button(NSView *parent, NSRect frame, NSString *title, id target, SEL selector) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:selector];
    b.controlSize = NSControlSizeSmall;
    b.frame = frame;
    [parent addSubview:b];
    return b;
}

static NSSwitch *toggle(NSView *parent, CGFloat x, CGFloat y, NSString *title, id target, SEL selector) {
    NSSwitch *s = [[NSSwitch alloc] initWithFrame:NSMakeRect(x, y, 34, 22)];
    s.controlSize = NSControlSizeSmall;
    s.accessibilityLabel = title;
    s.toolTip = title;
    s.target = target;
    s.action = selector;
    [parent addSubview:s];
    return s;
}

static void sendAction(TeleMacHost *host, NSDictionary *peer, unsigned kind, unsigned flags) {
    TeleHostUiAction a = telePeerAction(peer, kind);
    a.flags = flags;
    tele_mac_ui_push_action(host, &a);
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
    NSTextField *name, *pill;
    NSButton *focus, *stream, *remove;
    NSSwitch *automatic;
    BOOL streaming, confirming, focused, receiveOnly;
    NSUInteger generation;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        name = label(self, NSMakeRect(14, 5, 210, 18), @"", 13);
        pill = label(self, NSMakeRect(229, 5, 147, 17), @"", 11);
        pill.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
        pill.alignment = NSTextAlignmentRight;
        pill.textColor = NSColor.secondaryLabelColor;
        automatic = toggle(self, 0, 25, @"Auto-Position", self, @selector(autoChanged));
        label(self, NSMakeRect(38, 29, 108, 17), @"Auto-Position", 11).textColor = NSColor.secondaryLabelColor;
        focus = button(self, NSMakeRect(150, 24, 70, 26), @"Control", self, @selector(jump));
        stream = button(self, NSMakeRect(222, 24, 72, 26), @"Stream", self, @selector(view));
        remove = button(self, NSMakeRect(296, 24, 84, 26), @"Remove", self, @selector(revoke));
    }
    return self;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [telePeerColor(peer) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(1, 10, 7, 7)] fill];
    [NSColor.quaternaryLabelColor setFill];
    CGFloat width = MIN(145, pill.intrinsicContentSize.width + 12);
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(382 - width, 4, width, 18) xRadius:9 yRadius:9] fill];
    NSRectFill(NSMakeRect(0, NSHeight(self.bounds) - .5, NSWidth(self.bounds), .5));
}
- (void)update:(NSDictionary *)p active:(BOOL)hasViewer focused:(BOOL)isFocused receiveOnly:(BOOL)isReceiveOnly {
    BOOL live = hasViewer || number(p[@"active_display"]).boolValue || number(p[@"streaming"]).boolValue ||
                number(p[@"has_viewer"]).boolValue;
    if ([peer isEqual:p] && streaming == live && focused == isFocused && receiveOnly == isReceiveOnly) return;
    focused = isFocused;
    receiveOnly = isReceiveOnly;
    peer = p;
    name.stringValue = peerName(p);
    name.toolTip = name.stringValue;
    pill.stringValue = telemetry(p);
    automatic.state = number(p[@"auto_position"]).boolValue;
    BOOL canFocus = number(p[@"online"]).boolValue && !isReceiveOnly;
    focus.hidden = !canFocus;
    focus.title = isFocused ? @"Return" : @"Control";
    focus.bezelColor = isFocused ? NSColor.controlAccentColor : nil;
    focus.toolTip = isFocused ? @"Return keyboard and pointer to this Mac" : @"Jump keyboard and pointer to this display";
    streaming = live;
    stream.title = streaming ? @"Close" : @"Stream";
    stream.enabled = number(p[@"online"]).boolValue;
    stream.bezelColor = away(p) && !streaming && stream.enabled ? NSColor.controlAccentColor : nil;
    self.needsDisplay = YES;
}
- (void)autoChanged { sendAction(_host, peer, TELE_UI_ACT_TOGGLE_AUTO, automatic.state == NSControlStateValueOn); }
- (void)jump { sendAction(_host, peer, TELE_UI_ACT_FOCUS_PEER, 0); }
- (void)view { sendAction(_host, peer, streaming ? TELE_UI_ACT_CLOSE_DISPLAY : TELE_UI_ACT_OPEN_DISPLAY, 0); }
- (void)resetRemove {
    confirming = NO;
    remove.title = @"Remove";
    remove.bezelColor = nil;
}
- (void)revoke {
    NSUInteger token = ++generation;
    if (confirming) {
        [self resetRemove];
        sendAction(_host, peer, TELE_UI_ACT_REVOKE_PEER, 0);
        return;
    }
    confirming = YES;
    remove.title = @"Confirm?";
    remove.bezelColor = NSColor.systemRedColor;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        TelePeerRowView *row = weakSelf;
        if (row && token == row->generation) [row resetRemove];
    });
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
    NSTextField *title, *subtitle, *sas, *verify, *empty;
    NSScrollView *scroll;
    NSBox *footerDivider;
    TeleSheet *document, *card, *footer, *entry;
    NSButton *copyButton, *accept;
    NSPopUpButton *rolePopup;
    NSSwitch *awaySwitch, *iconSwitch;
    NSMutableDictionary<id, TelePeerRowView *> *rows;
    NSDictionary *pairing;
    NSString *ticket;
    NSUInteger copied;
    uint32_t code;
}
- (void)show:(NSStatusBarButton *)sender {
    if (_popover.shown) [_popover close];
    else if (_status.visible) [_popover showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
}
- (void)build {
    _lights = [NSMutableDictionary dictionary];
    rows = [NSMutableDictionary dictionary];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _status.button.image = trayImage();
    _status.button.accessibilityLabel = @"Telesthetic";
    _status.button.target = self;
    _status.button.action = @selector(show:);
    _popover = [NSPopover new];
    _popover.animates = YES;
    _popover.behavior = NSPopoverBehaviorTransient;
    TeleEffect *root = [[TeleEffect alloc] initWithFrame:NSMakeRect(0, 0, 420, 360)];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    NSViewController *controller = [NSViewController new];
    controller.view = root;
    _popover.contentViewController = controller;
    NSImageView *icon = [NSImageView imageViewWithImage:tele_mac_app_icon_image(24) ?: trayImage()];
    icon.frame = NSMakeRect(18, 19, 24, 24);
    [root addSubview:icon];
    title = label(root, NSMakeRect(50, 12, 192, 19), @"", 14);
    title.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    subtitle = label(root, NSMakeRect(50, 32, 202, 16), @"", 11);
    subtitle.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    subtitle.textColor = NSColor.secondaryLabelColor;
    copyButton = button(root, NSMakeRect(252, 18, 85, 26), @"Copy Ticket", self, @selector(copyTicket));
    button(root, NSMakeRect(338, 18, 66, 26), @"Setup…", self, @selector(setup));
    divider(root, 53);
    footerDivider = divider(root, 0);
    self.canvas = [[TeleDisplayCanvasView alloc] initWithFrame:NSMakeRect(16, 58, 388, 146)];
    self.canvas.host = _host;
    [root addSubview:self.canvas];
    scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(18, 212, 384, 54)];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    document = [[TeleSheet alloc] initWithFrame:scroll.bounds];
    scroll.documentView = document;
    [root addSubview:scroll];
    empty = label(document, NSMakeRect(0, 16, 384, 20), @"Pair a device to extend your desk.", 12);
    empty.alignment = NSTextAlignmentCenter;
    empty.textColor = NSColor.secondaryLabelColor;
    card = [[TeleAccentCard alloc] initWithFrame:NSMakeRect(16, 0, 388, 40)];
    verify = label(card, NSMakeRect(12, 11, 201, 19), @"", 13);
    verify.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    button(card, NSMakeRect(227, 7, 72, 26), @"Cancel", self, @selector(cancelPair));
    accept = button(card, NSMakeRect(301, 7, 78, 26), @"Accept", self, @selector(acceptPair));
    [root addSubview:card];
    entry = [[TeleSheet alloc] initWithFrame:NSMakeRect(16, 0, 388, 32)];
    sas = [[NSTextField alloc] initWithFrame:NSMakeRect(2, 4, 307, 24)];
    sas.placeholderString = @"Six-digit code or tele1: ticket";
    sas.accessibilityLabel = @"Pairing code or ticket";
    sas.bezelStyle = NSTextFieldRoundedBezel;
    sas.wantsLayer = YES;
    sas.target = self;
    sas.action = @selector(pair);
    [entry addSubview:sas];
    button(entry, NSMakeRect(317, 3, 71, 26), @"Pair", self, @selector(pair));
    [root addSubview:entry];
    footer = [[TeleSheet alloc] initWithFrame:NSMakeRect(16, 0, 388, 72)];
    awaySwitch = toggle(footer, 0, 6, @"Away Mode", self, @selector(changeAway));
    label(footer, NSMakeRect(40, 9, 86, 18), @"Away Mode", 12);
    iconSwitch = toggle(footer, 143, 6, @"Menu Bar Icon", self, @selector(changeIcon));
    iconSwitch.toolTip = @"Can be re-enabled anytime via telesthetic menubar on or relaunching";
    label(footer, NSMakeRect(183, 9, 110, 18), @"Menu Bar Icon", 12);
    label(footer, NSMakeRect(0, 42, 34, 16), @"Role", 12).textColor = NSColor.secondaryLabelColor;
    rolePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(38, 38, 130, 24) pullsDown:NO];
    rolePopup.controlSize = NSControlSizeSmall;
    rolePopup.font = [NSFont systemFontOfSize:11];
    [rolePopup addItemsWithTitles:@[ @"Both", @"Receive Only", @"Control Only" ]];
    rolePopup.accessibilityLabel = @"Device Role";
    rolePopup.toolTip = @"Choose whether this Mac controls others, receives control, or both";
    rolePopup.target = self;
    rolePopup.action = @selector(changeRole);
    [footer addSubview:rolePopup];
    button(footer, NSMakeRect(332, 37, 56, 26), @"Quit", self, @selector(quit));
    [root addSubview:footer];
}
- (void)detach {
    for (TelePeerRowView *row in rows.allValues)
        row.host = NULL;
    _canvas.host = NULL;
    _host = NULL;
}
- (void)copyTicket {
    if (!ticket.length) return;
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    [board clearContents];
    if (![board setString:ticket forType:NSPasteboardTypeString]) return;
    NSUInteger token = ++copied;
    copyButton.title = @"Copied ✓";
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        TeleTray *tray = weakSelf;
        if (tray && token == tray->copied) tray->copyButton.title = @"Copy Ticket";
    });
}
- (void)setup {
    [_popover close];
    sendAction(_host, nil, TELE_UI_ACT_OPEN_SETUP, 0);
    tele_mac_onboarding_present(_host);
}
+ (uint32_t)roleFlagsForValue:(id)value {
    if (![value isKindOfClass:NSString.class]) return 0;
    if ([value isEqualToString:@"receive-only"] || [value isEqualToString:@"receive_only"]) return 1;
    if ([value isEqualToString:@"control-only"] || [value isEqualToString:@"control_only"]) return 2;
    return 0;
}
- (void)changeRole {
    NSInteger index = rolePopup.indexOfSelectedItem;
    sendAction(_host, nil, TELE_UI_ACT_SWITCH_ROLE, index >= 0 && index <= 2 ? (uint32_t)index : 0);
}
- (void)changeAway { sendAction(_host, nil, TELE_UI_ACT_TOGGLE_AWAY, awaySwitch.state == NSControlStateValueOn); }
- (void)changeIcon { sendAction(_host, nil, TELE_UI_ACT_TOGGLE_MENUBAR, iconSwitch.state == NSControlStateValueOn); }
- (void)quit { sendAction(_host, nil, TELE_UI_ACT_QUIT, 0); }
- (void)cancelPair { sendAction(_host, pairing, TELE_UI_ACT_PAIR_CANCEL, 0); }
- (void)acceptPair {
    TeleHostUiAction a = telePeerAction(pairing, TELE_UI_ACT_PAIR_ACCEPT);
    a.code_num = code;
    tele_mac_ui_push_action(_host, &a);
}
+ (BOOL)parseSasCode:(NSString *)input outCode:(uint32_t *)outCode {
    if (![input isKindOfClass:NSString.class]) return NO;
    uint32_t n = 0, digits = 0;
    for (NSUInteger i = 0; i < input.length; ++i) {
        unichar c = [input characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 0xA0 ||
            c == '-' || c == 0x2013 || c == 0x2014) continue;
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
        CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        shake.values = @[ @0, @-6, @6, @-4, @4, @-2, @2, @0 ];
        shake.duration = .30;
        [sas.layer addAnimation:shake forKey:@"invalid"];
        return;
    }
    sas.stringValue = @"";
}

- (void)render:(NSDictionary *)state {
    id visible = state[@"show_menubar_icon"];
    BOOL show = ![visible isKindOfClass:NSNumber.class] || [visible boolValue];
    if (!show && _popover.shown) [_popover close];
    if (_status.visible != show) _status.visible = show;
    iconSwitch.state = show;
    uint32_t roleFlags = [TeleTray roleFlagsForValue:state[@"role"]];
    if (rolePopup.indexOfSelectedItem != (NSInteger)roleFlags) [rolePopup selectItemAtIndex:(NSInteger)roleFlags];
    BOOL receiveOnly = roleFlags == 1;
    NSString *focusKey = state[@"active_focus_peer"];
    if (![focusKey isKindOfClass:NSString.class] || !focusKey.length) focusKey = nil;
    self.canvas.activeFocusKey = focusKey;
    awaySwitch.state = number(state[@"away"] ?: state[@"away_mode"]).boolValue;
    ticket = [state[@"ticket"] isKindOfClass:NSString.class] ? state[@"ticket"] : nil;
    copyButton.enabled = ticket.length > 0;
    NSMutableArray *peers = [NSMutableArray array];
    id list = state[@"peers"] ?: state[@"displays"];
    if ([list isKindOfClass:NSArray.class])
        for (id p in list)
            if ([p isKindOfClass:NSDictionary.class]) [peers addObject:p];
    [self.canvas updatePeers:peers];
    NSMutableSet *seen = [NSMutableSet set];
    NSDictionary *local = nil;
    BOOL online = NO;
    NSMutableSet *active = [NSMutableSet set];
    if ([state[@"active_displays"] isKindOfClass:NSArray.class])
        for (id item in state[@"active_displays"]) {
            id key = [item isKindOfClass:NSDictionary.class] ? item[@"peer_key"] : item;
            if (key) [active addObject:key];
        }
    NSUInteger displays = 0;
    for (NSDictionary *p in peers) {
        displays += [p[@"displays"] isKindOfClass:NSArray.class] ? MAX(1UL, [p[@"displays"] count]) : 1;
        if (number(p[@"is_local"]).boolValue) {
            local = p;
            continue;
        }
        online |= number(p[@"online"]).boolValue;
        TeleHostUiAction a = telePeerAction(p, 0);
        id key = [p[@"peer_key"] isKindOfClass:NSString.class] ? p[@"peer_key"]
                                                               : @(((uint64_t)a.target_hi << 32) | a.target_lo);
        if ([seen containsObject:key]) continue;
        TelePeerRowView *row = rows[key];
        if (!row) {
            row = [[TelePeerRowView alloc] initWithFrame:NSMakeRect(0, 0, 384, 54)];
            row.host = _host;
            rows[key] = row;
            [document addSubview:row];
        }
        [row setFrameOrigin:NSMakePoint(0, seen.count * 54)];
        [row update:p active:[active containsObject:key]
            focused:[TeleDisplayCanvasView isPeer:p focusedForKey:focusKey] receiveOnly:receiveOnly];
        [seen addObject:key];
    }
    for (id key in rows.allKeys)
        if (![seen containsObject:key]) {
            rows[key].host = NULL;
            [rows[key] removeFromSuperview];
            [rows removeObjectForKey:key];
        }
    title.stringValue = [state[@"device_name"] isKindOfClass:NSString.class] ? state[@"device_name"]
                        : local                                              ? peerName(local)
                                                                             : @"This Mac";
    BOOL ready = [state[@"ble_status"] isEqual:@"Ready"] || [state[@"ble_status"] isEqual:@"BleStatus.Ready"];
    if ([state[@"displays"] isKindOfClass:NSArray.class]) displays = MAX(displays, [state[@"displays"] count]);
    subtitle.stringValue =
        [NSString stringWithFormat:@"%lu display%@ · %@%@", (unsigned long)displays, displays == 1 ? @"" : @"s",
                                   online ? @"Mesh Active" : @"Idle", ready ? @" · BLE Ready" : @""];
    pairing = [state[@"pairing"] isKindOfClass:NSDictionary.class] ? state[@"pairing"] : nil;
    card.hidden = !pairing;
    id raw = pairing[@"sas"] ?: pairing[@"code_num"];
    if ([raw isKindOfClass:NSNumber.class] && [raw doubleValue] == [raw intValue] && [raw intValue] >= 0)
        raw = [NSString stringWithFormat:@"%06d", [raw intValue]];
    accept.enabled = [TeleTray parseSasCode:raw outCode:&code];
    verify.stringValue = accept.enabled ? [NSString stringWithFormat:@"Verify %03u %03u", code / 1000, code % 1000]
                                        : @"Waiting for code…";
    empty.hidden = rows.count != 0;
    CGFloat content = MAX(1, rows.count) * 54, extra = pairing ? 48 : 0;
    CGFloat height = MIN(560, MAX(292, 332 + content + extra));
    CGFloat viewport = height - 332 - extra;
    [document setFrameSize:NSMakeSize(384, content)];
    [scroll setFrameSize:NSMakeSize(384, viewport)];
    [card setFrameOrigin:NSMakePoint(16, 220 + viewport)];
    [entry setFrameOrigin:NSMakePoint(16, height - 110)];
    [footerDivider setFrameOrigin:NSMakePoint(16, height - 75)];
    [footer setFrameOrigin:NSMakePoint(16, height - 73)];
    if (_popover.contentSize.height != height) _popover.contentSize = NSMakeSize(420, height);
}
@end

void tele_mac_ui_init(TeleMacHost *h) {
    if (h->headless) return;
    tele_mac_main(^{
        TeleTray *tray = [TeleTray new];
        tray.host = h;
        [tray build];
        h->ui.controller = tray;
        [tray render:@{}];
    });
}
// Legacy host tests link the tray alone.
__attribute__((weak, noinline)) void tele_mac_onboarding_sync(TeleMacHost *h, NSDictionary *state) {
    (void)h;
    (void)state;
}

__attribute__((weak, noinline)) void tele_mac_onboarding_shutdown(TeleMacHost *h) { (void)h; }

void tele_mac_ui_highlight_status_item(TeleMacHost *h) {
    if (!h || h->headless || !NSThread.isMainThread) return;
    NSStatusItem *status = ((TeleTray *)h->ui.controller).status;
    if (!status.visible) return;
    NSStatusBarButton *button = status.button;
    button.highlighted = YES;
    __weak NSStatusBarButton *weakButton = button;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 850 * NSEC_PER_MSEC), dispatch_get_main_queue(),
                   ^{ weakButton.highlighted = NO; });
}

void tele_mac_ui_shutdown(TeleMacHost *h) {
    if (!h->headless)
        tele_mac_main(^{
            tele_mac_onboarding_shutdown(h);
            h->ui.onboarding = nil;
            TeleTray *tray = h->ui.controller;
            for (TeleLight *panel in tray.lights.allValues) {
                panel.generation++;
                [panel orderOut:nil];
            }
            [tray detach];
            [tray.popover close];
            [NSStatusBar.systemStatusBar removeStatusItem:tray.status];
            h->ui.controller = nil;
        });
    h->ui.parsed = nil;
}

// Foundation accepts trailing commas even without JSON5. Reject them outside strings.
static BOOL trailingComma(const uint8_t *json, size_t len) {
    BOOL quoted = NO, comma = NO;
    for (size_t i = 0; i < len; ++i) {
        uint8_t c = json[i];
        if (quoted && c == '\\') {
            ++i;
            continue;
        }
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
        NSData *data = [NSData dataWithBytes:json length:len];
        NSDictionary *state = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![state isKindOfClass:NSDictionary.class] || trailingComma(json, len)) return TELE_HOST_ERR_ARG;
        os_unfair_lock_lock(&h->lock);
        BOOL changed = ![h->ui.parsed isEqual:state];
        h->ui.parsed = state;
        os_unfair_lock_unlock(&h->lock);
        if (!h->headless && changed)
            tele_mac_main(^{
                os_unfair_lock_lock(&h->lock);
                NSDictionary *latest = h->ui.parsed;
                os_unfair_lock_unlock(&h->lock);
                [(TeleTray *)h->ui.controller render:latest];
                tele_mac_onboarding_sync(h, latest);
            });
        return TELE_HOST_OK;
    }
}

static void glow(TeleTray *tray, unsigned edges, float intensity) {
    NSRect r = NSScreen.screens.firstObject.frame;
    if (NSIsEmptyRect(r)) edges = 0;
    NSRect strips[] = {
        NSMakeRect(NSMinX(r), NSMinY(r), 18, NSHeight(r)), NSMakeRect(NSMaxX(r) - 18, NSMinY(r), 18, NSHeight(r)),
        NSMakeRect(NSMinX(r), NSMaxY(r) - 18, NSWidth(r), 18), NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 18)};
    CGPoint starts[] = {{0, .5}, {1, .5}, {.5, 1}, {.5, 0}};
    for (unsigned i = 0; i < 4; i++) {
        BOOL on = (edges & (1u << i)) != 0;
        TeleLight *panel = tray.lights[@(i)];
        if (!on && !panel.lit) continue;
        if (!panel) {
            panel =
                [[TeleLight alloc] initWithContentRect:strips[i]
                                             styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
            panel.opaque = NO;
            panel.backgroundColor = NSColor.clearColor;
            panel.hasShadow = NO;
            panel.ignoresMouseEvents = YES;
            panel.hidesOnDeactivate = NO;
            panel.level = NSStatusWindowLevel;
            panel.collectionBehavior =
                NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
            CAGradientLayer *layer = [CAGradientLayer layer];
            layer.startPoint = starts[i];
            layer.endPoint = CGPointMake(1 - starts[i].x, 1 - starts[i].y);
            panel.contentView.layer = layer;
            panel.contentView.wantsLayer = YES;
            panel.alphaValue = 0;
            tray.lights[@(i)] = panel;
        }
        if (on) {
            [panel setFrame:strips[i] display:NO];
            CAGradientLayer *layer = (CAGradientLayer *)panel.contentView.layer;
            NSColor *accent = NSColor.controlAccentColor;
            layer.locations = @[ @0, @.18, @.52, @1 ];
            layer.colors = @[
                (id)[accent colorWithAlphaComponent:.58 * intensity].CGColor,
                (id)[accent colorWithAlphaComponent:.31 * intensity].CGColor,
                (id)[accent colorWithAlphaComponent:.09 * intensity].CGColor,
                (id)[accent colorWithAlphaComponent:0].CGColor
            ];
            if (panel.lit) continue;
            [panel orderFrontRegardless];
        }
        panel.lit = on;
        NSUInteger token = ++panel.generation;
        __weak TeleLight *weakPanel = panel;
        [NSAnimationContext
            runAnimationGroup:^(NSAnimationContext *context) {
                context.duration = on ? .14 : .22;
                context.timingFunction = [CAMediaTimingFunction
                    functionWithName:on ? kCAMediaTimingFunctionEaseOut : kCAMediaTimingFunctionEaseIn];
                panel.animator.alphaValue = on ? 1 : 0;
            }
            completionHandler:^{
                if (!on && token == weakPanel.generation) [weakPanel orderOut:nil];
            }];
    }
}

int32_t tele_host_ui_show_edge_glow(uint32_t handle, uint32_t edges, float intensity) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!isfinite(intensity)) return TELE_HOST_ERR_ARG;
    intensity = fminf(1, fmaxf(0, intensity));
    edges = intensity > 0 ? edges & 15 : 0;
    os_unfair_lock_lock(&h->lock);
    h->ui.edges = edges;
    h->ui.intensity = edges ? intensity : 0;
    os_unfair_lock_unlock(&h->lock);
    if (!h->headless)
        tele_mac_main(^{
            os_unfair_lock_lock(&h->lock);
            unsigned current = h->ui.edges;
            float strength = h->ui.intensity;
            os_unfair_lock_unlock(&h->lock);
            glow(h->ui.controller, current, strength);
        });
    return TELE_HOST_OK;
}

int32_t tele_host_ui_poll_action(uint32_t handle, TeleHostUiAction *out) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out) return TELE_HOST_ERR_ARG;
    os_unfair_lock_lock(&h->lock);
    int found = h->ui.count != 0;
    *out = (TeleHostUiAction){0};
    if (found) {
        *out = h->ui.actions[h->ui.head];
        h->ui.head = (h->ui.head + 1) % 64;
        h->ui.count--;
    }
    os_unfair_lock_unlock(&h->lock);
    return found;
}

int32_t tele_host_ui_pump(uint32_t handle, uint32_t timeout) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!h->headless)
        tele_mac_main(^{
            @autoreleasepool {
                uint64_t end = tele_mac_now_us() + timeout * 1000ULL;
                do {
                    NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                        untilDate:NSDate.distantPast
                                                           inMode:NSDefaultRunLoopMode
                                                          dequeue:YES];
                    if (!event) break;
                    [NSApp sendEvent:event];
                } while (tele_mac_now_us() < end);
                [NSApp updateWindows];
            }
        });
    return TELE_HOST_OK;
}
