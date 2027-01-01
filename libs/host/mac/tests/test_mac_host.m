#import "../host_mac_internal.h"
#include <assert.h>
#include <unistd.h>

_Static_assert(TELE_UI_ACT_SWITCH_ROLE == 17u, "Switch role ABI");
_Static_assert(TELE_UI_ACT_FOCUS_PEER == 18u, "Focus peer ABI");

#define BAD TELE_HOST_ERR_ARG

@interface ChangingBoard : TeleLocalPasteboard
@property unsigned reads;
@end
@implementation ChangingBoard
- (NSData *)dataForType:(NSPasteboardType)type {
    NSData *old = [super dataForType:type];
    if (++_reads == 1) [self setString:@"new" forType:type];
    return old;
}
@end

static void retryRead(uint32_t host, TeleMacHost *h) {
    ChangingBoard *board = [ChangingBoard new];
    h->share.pasteboard = board;
    [board setString:@"old" forType:NSPasteboardTypeString];
    uint8_t out[3];
    TeleHostClipMeta m;
    assert(tele_host_clipboard_read(host, &m, out, sizeof out) == 3);
    assert(board.reads == 2 && !memcmp(out, "new", 3));
}

static void displays(uint32_t host) {
    TeleHostDisplayInfo list[192];
    assert(tele_host_list_displays(host, NULL, 1) == BAD);
    assert(tele_host_list_displays(host, list, 192) >= 0);
    assert(!tele_host_create_virtual_display(host, 0, 800, 1000, 60000));
    assert(!tele_host_create_virtual_display(host, 1280, 16385, 1000, 60000));
    uint32_t did = tele_host_create_virtual_display(host, 1280, 800, 2000, 60000);
    assert(did);
    int n = tele_host_list_displays(host, list, 192);
    assert(n > 0 && n <= 192);
    TeleHostDisplayInfo last = list[n - 1];
    assert(last.display_id == did && last.is_virtual && last.width == 1280 && last.height == 800);
    assert(last.refresh_mhz == 60000 && last.scale_milli == 2000);
    assert(!tele_host_destroy_virtual_display(host, did));
    assert(tele_host_destroy_virtual_display(host, did) == BAD);
    n = tele_host_list_displays(host, list, 192);
    assert(n >= 0);
    for (int i = 0; i < n; i++)
        assert(list[i].display_id != did);
}

static void input(uint32_t host) {
    TeleHostInputEvent ev;
    assert(!tele_host_input_set_capture(host, 1, 15));
    assert(!tele_host_input_poll(host, &ev, 1));
    for (unsigned kind = TELE_IN_POINTER_MOTION; kind <= TELE_IN_KEY; kind++) {
        ev = (TeleHostInputEvent){.kind = kind, .code = 1, .value = 1, .x = 512, .y = 256, .dx = 2, .dy = -2};
        assert(!tele_host_input_inject(host, &ev));
    }
    ev.code = 256;
    assert(tele_host_input_inject(host, &ev) == BAD);
    ev.kind = TELE_IN_BUTTON;
    ev.code = 8;
    assert(tele_host_input_inject(host, &ev) == BAD);
    assert(!tele_host_input_release_all(host));
    assert(!tele_host_input_set_capture(host, 0, 0));
    assert(!tele_host_cursor_warp(host, -1, 4, 0));
    assert(!tele_host_cursor_warp(host, 0, 0, 1));
    TeleHostWindowInfo win;
    uint8_t title[16];
    assert(!tele_host_active_drag_window(host, &win, title, sizeof title));
    assert(!tele_host_park_window(host, 1, 1, 10, 20));
    assert(!tele_host_park_window(host, 1, 0, 10, 20));
    assert(tele_host_park_window(host, 0, 1, 0, 0) == BAD);
}

static void video(uint32_t host) {
    TeleHostFrameMeta meta = {.width = 64, .height = 64, .is_keyframe = 1};
    uint8_t rgba[64 * 64 * 4] = {0};
    assert(!tele_host_stream_start_capture(host, 1, 0, 60, 4000, TELE_CODEC_H264));
    assert(tele_host_stream_reconfigure(host, 1, 60, 4000, 1) == BAD);
    assert(tele_host_stream_poll_encoded(host, 1, &meta, rgba, sizeof rgba) == BAD);
    assert(tele_host_stream_stop_capture(host, 1) == BAD);
    // Headless presentation checks Annex-B framing and parameter set ordering without decoding.
    const uint8_t avc[] = {0, 0,    0,    1,    0x67, 0x42, 0xc0, 0x0a, 0xda, 0x10, 0x9b, 0x20, 0,    0,
                           1, 0x68, 0xce, 0x0f, 0xc8, 0,    0,    1,    0x65, 0x88, 0x84, 0x3a, 0x26, 0x28};
    const uint8_t hevc[] = {
        0,    0,    0,    1,    0x40, 1,    0x0c, 1,    0xff, 0xff, 1,    0x60, 0,    0,    3,    0,
        0x90, 0,    0,    3,    0,    0,    3,    0,    0x1e, 0x95, 0x98, 9,    0,    0,    1,    0x42,
        1,    1,    1,    0x60, 0,    0,    3,    0,    0x90, 0,    0,    3,    0,    0,    3,    0,
        0x1e, 0xa0, 0x20, 0x81, 5,    0x96, 0x56, 0x69, 0x24, 0xca, 0xe0, 0x10, 0,    0,    1,    0x44,
        1,    0xc1, 0x72, 0xb4, 0x22, 0x40, 0,    0,    1,    0x28, 1,    0xaf, 0x78, 0xeb, 0x02, 0x60};
    for (int fullscreen = 0; fullscreen <= 1; fullscreen++) {
        uint32_t v = tele_host_viewer_open(host, !fullscreen, fullscreen, 0, 0, 64, 64, NULL, 0);
        assert(v);
        assert(!tele_host_viewer_present_rgba(host, v, 64, 64, rgba, sizeof rgba));
        assert(tele_host_viewer_present_rgba(host, v, 64, 64, rgba, sizeof rgba - 1) == BAD);
        meta.codec = TELE_CODEC_H264;
        meta.data_len = sizeof avc;
        assert(!tele_host_viewer_present_encoded(host, v, &meta, avc, sizeof avc));
        meta.codec = TELE_CODEC_HEVC;
        meta.data_len = sizeof hevc;
        assert(!tele_host_viewer_present_encoded(host, v, &meta, hevc, sizeof hevc));
        meta.data_len = 5;
        assert(tele_host_viewer_present_encoded(host, v, &meta, hevc, 5) == BAD);
        assert(tele_host_viewer_present_encoded(host, v, &meta, rgba, 5) == BAD);
        assert(!tele_host_viewer_set_bounds(host, v, 5, 6, 128, 128));
        assert(!tele_host_viewer_close(host, v));
        assert(tele_host_viewer_close(host, v) == BAD);
    }
}

static void viewerLifetime(uint32_t host, TeleMacHost *h) {
    __weak id released;
    @autoreleasepool {
        uint32_t vid = tele_host_viewer_open(host, 0, 0, 0, 0, 640, 480, NULL, 0);
        assert(vid && !NSApp);
        NSDictionary *slots = [(id)h->viewer valueForKey:@"slots"];
        released = slots[@(vid)];
        assert(released);
        assert(!tele_host_viewer_close(host, vid) && !slots[@(vid)]);
        TeleHostUiAction action;
        assert(!tele_host_ui_poll_action(host, &action));
    }
    assert(!released && !NSApp);
}

static void audio(uint32_t host) {
    TeleHostSensorSample sample;
    assert(!tele_host_sensor_read(host, &sample));
    assert(sample.timestamp_us && !(sample.valid_mask & ~7u));
    assert((sample.valid_mask & 4) ? sample.lid_angle_deg >= 0 : sample.lid_angle_deg == -1);
    assert(tele_host_sensor_read(host, NULL) == BAD);
    float data[8] = {0.25};
    TeleHostAudioStamp stamp;
    assert(!tele_host_audio_ultrasonic_tx(host, data, 8, &stamp));
    assert(stamp.timestamp_us && stamp.sample_rate == 48000 && stamp.channels == 1 && stamp.frames == 8);
    assert(!tele_host_audio_ultrasonic_tx(host, NULL, 0, NULL));
    assert(tele_host_audio_ultrasonic_tx(host, NULL, 1, NULL) == BAD);
    assert(tele_host_audio_ultrasonic_tx(host, data, 480001, NULL) == BAD);
    assert(!tele_host_audio_ultrasonic_rx(host, data, 4, &stamp));
    assert(stamp.timestamp_us && stamp.sample_rate == 48000 && stamp.channels == 2 && !stamp.frames);
    assert(data[0] == 0.25 && tele_host_audio_ultrasonic_rx(host, NULL, 1, NULL) == BAD);
    assert(tele_host_audio_ultrasonic_rx(0, data, 4, NULL) == BAD);
    assert(tele_host_audio_ultrasonic_tx(0, data, 4, NULL) == BAD);
}

static void share(uint32_t host, id<TelePasteboard> board) {
    uint8_t payload[] = {'a', 0, 'b', 0xff}, marker[] = {3, 2, 1}, out[32];
    TeleHostClipMeta m;
    TeleHostClock before, after;
    assert(!tele_host_read_clock(host, &before));
    for (unsigned f = TELE_CLIP_TEXT; f <= TELE_CLIP_PNG; f++) {
        assert(!tele_host_clipboard_write(host, f, marker, sizeof marker, payload, sizeof payload));
        assert([[board dataForType:@"io.telesthetic.remote"] isEqual:[NSData dataWithBytes:marker
                                                                                    length:sizeof marker]]);
        assert(!tele_host_clipboard_read(host, &m, NULL, 0));
        assert(m.format == f && m.data_len == sizeof payload && !m.is_private);
        assert(tele_host_clipboard_read(host, &m, out, 1) == BAD && m.data_len == sizeof payload);
        assert(tele_host_clipboard_read(host, &m, out, sizeof out) == sizeof payload);
        assert(!memcmp(out, payload, sizeof payload));
    }
    assert(!tele_host_read_clock(host, &after));
    assert(after.clipboard_gen != before.clipboard_gen && after.clipboard_gen == m.change_count);
    assert(!tele_host_clipboard_write(host, TELE_CLIP_TEXT, marker, 0, payload, sizeof payload));
    assert([board dataForType:@"io.telesthetic.remote"] != nil);
    assert([board setData:NSData.data forType:NSPasteboardTypeFileURL]);
    assert(!tele_host_clipboard_read(host, &m, NULL, 0) && m.is_files);
    assert(!tele_mac_pasteboard_types_are_private(board.types));
    for (NSString *type in @[
             @"org.nspasteboard.ConcealedType", @"org.nspasteboard.TransientType",
             @"org.nspasteboard.AutoGeneratedType", @"com.agilebits.onepassword", @"com.agilebits.clip",
             @"com.1password.data", @"com.bitwarden.data", @"com.lastpass.clip", @"org.keepassxc.clip",
             @"de.petermaurer.TransientPasteboardType", @"com.typeit4me.clipping",
             @"Pasteboard generator type", @"com.dashlane.clip"
         ]) {
        assert(tele_mac_pasteboard_types_are_private(@[ type ]));
        [board clearContents];
        assert([board setString:@"secret" forType:NSPasteboardTypeString]);
        assert([board setData:NSData.data forType:type]);
        out[0] = 42;
        assert(!tele_host_clipboard_read(host, &m, out, sizeof out));
        assert(m.is_private && !m.data_len && out[0] == 42 && m.change_count == (uint64_t)board.changeCount);
    }
    assert(tele_host_clipboard_write(host, 99, NULL, 0, payload, 4) == BAD);
    assert(tele_host_clipboard_write(host, 1, NULL, 1, payload, 4) == BAD);
    assert(tele_host_clipboard_write(host, 1, NULL, 0, NULL, 4) == BAD);
    assert(tele_host_clipboard_read(host, &m, NULL, 4) == BAD);
    assert(!tele_host_dnd_active_files(host, out, sizeof out));
    assert(tele_host_dnd_active_files(host, NULL, 2) == BAD);
    const uint8_t paths[] = "/tmp/file\0/tmp/é";
    assert(!tele_host_dnd_begin_native_drag(host, 1, 2, paths, sizeof paths));
    assert(tele_host_dnd_begin_native_drag(host, 1, 2, NULL, 1) == BAD);
    assert(tele_host_dnd_begin_native_drag(host, 1, 2, paths, 0) == BAD);
    assert(tele_host_dnd_begin_native_drag(host, 1, 2, payload + 1, 1) == BAD);
    assert(tele_host_dnd_begin_native_drag(host, 1, 2, payload + 3, 1) == BAD);
}

static void exportedSymbols(void) {
    typedef void (*Symbol)(void);
    static Symbol const volatile exports[] = {
        (Symbol)tele_host_init,
        (Symbol)tele_host_shutdown,
        (Symbol)tele_host_capabilities,
        (Symbol)tele_host_read_clock,
        (Symbol)tele_host_list_displays,
        (Symbol)tele_host_create_virtual_display,
        (Symbol)tele_host_destroy_virtual_display,
        (Symbol)tele_host_active_drag_window,
        (Symbol)tele_host_park_window,
        (Symbol)tele_host_input_set_capture,
        (Symbol)tele_host_input_poll,
        (Symbol)tele_host_input_inject,
        (Symbol)tele_host_input_release_all,
        (Symbol)tele_host_cursor_warp,
        (Symbol)tele_host_stream_start_capture,
        (Symbol)tele_host_stream_reconfigure,
        (Symbol)tele_host_stream_poll_encoded,
        (Symbol)tele_host_stream_stop_capture,
        (Symbol)tele_host_viewer_open,
        (Symbol)tele_host_viewer_present_encoded,
        (Symbol)tele_host_viewer_present_rgba,
        (Symbol)tele_host_viewer_set_bounds,
        (Symbol)tele_host_viewer_close,
        (Symbol)tele_host_sensor_read,
        (Symbol)tele_host_audio_ultrasonic_tx,
        (Symbol)tele_host_audio_ultrasonic_rx,
        (Symbol)tele_host_clipboard_read,
        (Symbol)tele_host_clipboard_write,
        (Symbol)tele_host_dnd_active_files,
        (Symbol)tele_host_dnd_begin_native_drag,
        (Symbol)tele_host_ui_update_state_json,
        (Symbol)tele_host_ui_show_edge_glow,
        (Symbol)tele_host_ui_poll_action,
        (Symbol)tele_host_ui_poll_text,
        (Symbol)tele_host_ui_pump,
    };
    _Static_assert(sizeof exports / sizeof *exports == 35, "macOS host ABI");
    for (size_t i = 0; i < 35; ++i)
        assert(exports[i]);
}

extern TeleHostUiAction telePeerAction(NSDictionary *, unsigned);
@interface TeleTray : NSObject
+ (uint32_t)roleFlagsForValue:(id)value;
+ (BOOL)parseSasCode:(NSString *)input outCode:(uint32_t *)outCode;
@end
@interface TeleDisplayCanvasView (Testing)
+ (BOOL)isPeer:(NSDictionary *)peer focusedForKey:(NSString *)focusKey;
+ (NSPoint)snappedOriginForRect:(NSRect)rect
                       siblings:(NSArray<NSValue *> *)siblings
                         radius:(CGFloat)radius
                        didSnap:(BOOL *)outSnapped;
@end

static void pairingAndLayout(void) {
    assert(!NSApp);
    uint32_t code;
    for (NSString *s in @[ @"123456", @"123 456", @" 123-456 ", @"12-34-56",
                           @"123\t456", @"123\n456", @"123\u2013456", @"123\u00A0456", @"123\u2014456" ])
        assert([TeleTray parseSasCode:s outCode:&code] && code == 123456);
    assert([TeleTray parseSasCode:@"001234" outCode:&code] && code == 1234);
    assert([TeleTray parseSasCode:@"000000" outCode:&code] && code == 0);
    for (NSString *s in @[ @"12345", @"1234567", @"abcdef", @"12a456", @"", @"１２３４５６" ])
        assert(![TeleTray parseSasCode:s outCode:&code]);
    assert(![TeleTray parseSasCode:nil outCode:&code]);
    assert(!NSApp);
    NSArray *siblings = @[ [NSValue valueWithRect:NSMakeRect(0, 0, 200, 160)] ];
    const struct {
        CGFloat x, y, expectedX, expectedY;
        BOOL snapped;
    } cases[] = {{224, 16, 200, 0, YES}, {225, 0, 225, 0, NO},       {-114, 17, -100, 17, YES},
                 {10, 141, 0, 160, YES}, {114, -104, 100, -80, YES}, {201, 161, 201, 161, NO},
                 {50, 45, 50, 45, NO},   {181, 82, 200, 80, YES}};
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        BOOL snapped = !cases[i].snapped;
        NSPoint p = [TeleDisplayCanvasView snappedOriginForRect:NSMakeRect(cases[i].x, cases[i].y, 100, 80)
                                                       siblings:siblings
                                                         radius:24
                                                        didSnap:&snapped];
        assert(snapped == cases[i].snapped && p.x == cases[i].expectedX && p.y == cases[i].expectedY);
        assert(!NSApp);
    }
}

static void textActions(uint32_t host, TeleMacHost *h) {
    uint8_t out[512];
    TeleHostUiAction rename = {.kind = TELE_UI_ACT_RENAME_DEVICE, .target_hi = 17};
    TeleHostUiAction ticket = {.kind = TELE_UI_ACT_PAIR_TICKET, .flags = 9};
    TeleHostUiAction meta = ticket, zero = {0};
    tele_mac_ui_push_text_action(NULL, &rename, "x", 1);
    tele_mac_ui_push_text_action(h, NULL, "x", 1);
    tele_mac_ui_push_text_action(h, &rename, NULL, 1);
    tele_mac_ui_push_text_action(h, &rename, "", 0);
    assert(tele_host_ui_poll_text(0, &meta, out, sizeof out) == BAD);
    assert(tele_host_ui_poll_text(host, NULL, out, sizeof out) == BAD);
    assert(tele_host_ui_poll_text(host, &meta, NULL, 1) == BAD);
    assert(tele_host_ui_poll_text(host, &meta, out, (size_t)INT32_MAX + 1) == BAD);
    assert(!tele_host_ui_poll_text(host, &meta, NULL, 0) && !memcmp(&meta, &zero, sizeof meta));
    const char name[] = "Café 🖥", paste[] = "tele1:東京";
    tele_mac_ui_push_text_action(h, &rename, name, sizeof name - 1);
    tele_mac_ui_push_text_action(h, &ticket, paste, sizeof paste - 1);
    assert(tele_host_ui_poll_text(host, &meta, NULL, 0) == BAD && meta.kind == rename.kind);
    assert(tele_host_ui_poll_text(host, &meta, out, 2) == BAD && meta.target_hi == 17);
    assert(tele_host_ui_poll_text(host, &meta, out, sizeof name - 1) == sizeof name - 1);
    assert(!memcmp(&meta, &rename, sizeof meta) && !memcmp(out, name, sizeof name - 1));
    assert(tele_host_ui_poll_text(host, &meta, out, sizeof out) == sizeof paste - 1);
    assert(!memcmp(&meta, &ticket, sizeof meta) && !memcmp(out, paste, sizeof paste - 1));
    for (unsigned i = 0; i < 39; ++i) {
        rename.flags = i;
        char c = 'A' + i;
        tele_mac_ui_push_text_action(h, &rename, &c, 1);
    }
    for (unsigned i = 23; i < 39; ++i) {
        assert(tele_host_ui_poll_text(host, &meta, out, 1) == 1);
        assert(meta.flags == i && out[0] == 'A' + i);
    }
    assert(!tele_host_ui_poll_text(host, &meta, out, sizeof out));
    for (size_t start = 507; start <= 511; ++start) {
        char bytes[516];
        memset(bytes, 'x', sizeof bytes);
        memcpy(bytes + start, "🌙", 4);
        tele_mac_ui_push_text_action(h, &rename, bytes, sizeof bytes);
        size_t expected = start == 507 ? 511 : start;
        assert(h->ui.text_buf[h->ui.text_head][expected] == 0);
        assert(tele_host_ui_poll_text(host, &meta, out, sizeof out) == (int32_t)expected);
        assert(!memcmp(out, bytes, expected));
    }
    assert(!tele_host_ui_poll_text(host, &meta, out, sizeof out) && !NSApp);
}

@protocol OnboardingTests <NSObject>
+ (NSURL *)draggableAppURL;
+ (NSString *)formatSasDigits:(NSString *)raw;
+ (BOOL)bleStatusIsReady:(id)value;
+ (BOOL)shouldPresentForState:(NSDictionary *)state dismissed:(BOOL)dismissed;
+ (NSString *)privacyURLStringForKind:(uint32_t)kind;
@end

static void roleAndFocus(uint32_t host, TeleMacHost *h) {
    assert(!NSApp);
    assert([TeleTray roleFlagsForValue:@"receive-only"] == 1);
    assert([TeleTray roleFlagsForValue:@"receive_only"] == 1);
    assert([TeleTray roleFlagsForValue:@"control-only"] == 2);
    assert([TeleTray roleFlagsForValue:@"control_only"] == 2);
    assert([TeleTray roleFlagsForValue:@"bidirectional"] == 0);
    assert([TeleTray roleFlagsForValue:@"unknown"] == 0);
    assert([TeleTray roleFlagsForValue:nil] == 0);
    assert([TeleTray roleFlagsForValue:@1] == 0);
    NSDictionary *peer = h->ui.parsed[@"peers"][0];
    assert([TeleDisplayCanvasView isPeer:peer focusedForKey:h->ui.parsed[@"active_focus_peer"]]);
    assert(![TeleDisplayCanvasView isPeer:peer focusedForKey:@"other"]);
    assert(![TeleDisplayCanvasView isPeer:peer focusedForKey:nil]);
    assert(![TeleDisplayCanvasView isPeer:peer focusedForKey:(id)NSNull.null]);
    assert(![TeleDisplayCanvasView isPeer:@{@"peer_key": @""} focusedForKey:@""]);
    assert(![TeleDisplayCanvasView isPeer:@{@"peer_key": @1} focusedForKey:@"1"]);

    TeleHostUiAction out;
    for (uint32_t flags = 0; flags <= 2; flags++) {
        TeleHostUiAction role = {.kind = TELE_UI_ACT_SWITCH_ROLE, .flags = flags};
        tele_mac_ui_push_action(h, &role);
        assert(tele_host_ui_poll_action(host, &out) == 1);
        assert(out.kind == TELE_UI_ACT_SWITCH_ROLE && out.flags == flags);
    }
    TeleHostUiAction focus = telePeerAction(peer, TELE_UI_ACT_FOCUS_PEER);
    tele_mac_ui_push_action(h, &focus);
    assert(tele_host_ui_poll_action(host, &out) == 1);
    assert(out.kind == TELE_UI_ACT_FOCUS_PEER && out.target_lo == 12 && out.target_hi == 3);
    assert(!NSApp);
}

static void ui(uint32_t host, TeleMacHost *h) {
    textActions(host, h);
    for (NSString *state in @[ @"{\"show_menubar_icon\":false}", @"{\"show_menubar_icon\":true}" ]) {
        NSData *json = [state dataUsingEncoding:NSUTF8StringEncoding];
        assert(!tele_host_ui_update_state_json(host, json.bytes, json.length));
        assert([h->ui.parsed[@"show_menubar_icon"] boolValue] == [state containsString:@"true"]);
        assert(!h->ui.controller && !NSApp);
    }
    const uint8_t welcome[] = "{\"setup_completed\":false,\"onboarding\":{\"needed\":true,"
                              "\"step\":\"welcome_desk\",\"permissions\":[]}}";
    assert(!tele_host_ui_update_state_json(host, welcome, sizeof welcome - 1));
    assert(!h->ui.onboarding && !h->ui.onboarding_shown && !NSApp);
    Class<OnboardingTests> controller = NSClassFromString(@"TeleOnboardingController");
#ifdef TELE_TEST_WITH_ONBOARDING
    assert([controller respondsToSelector:@selector(draggableAppURL)]);
    assert([controller respondsToSelector:@selector(formatSasDigits:)]);
    assert([controller draggableAppURL].isFileURL);
    NSString *sas = [controller formatSasDigits:@"001-234"];
    assert([[sas stringByReplacingOccurrencesOfString:@" " withString:@""] isEqual:@"001234"]);
    assert(![controller formatSasDigits:@"12a456"]);
    assert(!NSApp);
#endif
    if (controller) {
        assert([controller bleStatusIsReady:@"Ready"]);
        assert([controller bleStatusIsReady:@"BleStatus.Ready"]);
        assert(![controller bleStatusIsReady:@"BleStatus.Off"]);
        assert(![controller bleStatusIsReady:@"Off"]);
        assert(![controller bleStatusIsReady:nil]);
        assert(![controller bleStatusIsReady:@1]);
        assert([controller shouldPresentForState:h->ui.parsed dismissed:NO]);
        assert([controller shouldPresentForState:@{@"setup_completed": @NO} dismissed:NO]);
        assert(![controller shouldPresentForState:@{@"setup_completed": @YES} dismissed:NO]);
        assert(![controller shouldPresentForState:h->ui.parsed dismissed:YES]);
        assert(![controller shouldPresentForState:@{} dismissed:NO]);
        assert(![controller shouldPresentForState:@{@"setup_completed": @"false"} dismissed:NO]);
        NSDictionary *off = @{@"setup_completed": @NO, @"onboarding": @{@"needed": @NO}};
        assert(![controller shouldPresentForState:off dismissed:NO]);
        NSArray *keys = @[@"Accessibility", @"ScreenCapture", @"Bluetooth", @"Microphone"];
        NSString *base = @"x-apple.systempreferences:com.apple.preference.security?Privacy_";
        for (uint32_t i = 1; i <= 4; ++i)
            assert([[controller privacyURLStringForKind:i] isEqual:[base stringByAppendingString:keys[i-1]]]);
        assert(![controller privacyURLStringForKind:0] && ![controller privacyURLStringForKind:5]);
        assert(!NSApp);
    }
    assert(TELE_UI_ACT_COMPLETE_SETUP == 9 && TELE_UI_ACT_OPEN_PRIVACY == 10);
    const uint8_t json[] =
        "{\"role\":\"receive-only\",\"active_focus_peer\":\"desk\",\"peers\":[{\"peer_key\":\"desk\","
        "\"id_lo\":12,\"id_hi\":3,\"name\":\"Desk\",\"online\":true,\"auto_position\":true,"
        "        \"away\":false,\"x\":-1920,\"y\":0,\"width\":1920,\"height\":1080,\"scale_milli\":1000},"
        "        "
        "{\"id\":4294967297,\"name\":\"Laptop\",\"online\":false}],\"pairing\":{\"sas\":\"001234\"},\"away\":"
        "true}";
    assert(!tele_host_ui_update_state_json(host, json, sizeof json - 1));
    NSDictionary *state = h->ui.parsed;
    assert([state[@"peers"] count] == 2);
    assert([h->ui.parsed[@"role"] isEqualToString:@"receive-only"]);
    assert([h->ui.parsed[@"active_focus_peer"] isEqualToString:@"desk"]);
    assert(TELE_UI_ACT_SWITCH_ROLE == 17 && TELE_UI_ACT_FOCUS_PEER == 18);
    roleAndFocus(host, h);
    assert(tele_host_ui_update_state_json(host, json, 5) == BAD);
    assert(tele_host_ui_update_state_json(host, (const uint8_t *)"[]", 2) == BAD);
    const uint8_t trailing[] = "{\"x\":[1,]}";
    assert(tele_host_ui_update_state_json(host, trailing, sizeof trailing - 1) == BAD);
    assert(h->ui.parsed == state && !h->ui.controller);
    assert(!tele_host_ui_show_edge_glow(host, 15, 2));
    assert(h->ui.edges == 15 && h->ui.intensity == 1);
    assert(tele_host_ui_show_edge_glow(host, 1, NAN) == BAD);
    assert(!tele_host_ui_show_edge_glow(host, 4, -1) && !h->ui.edges);
    assert(TELE_UI_ACT_PAIR_CANCEL == 11 && TELE_UI_ACT_OPEN_SETUP == 12 &&
           TELE_UI_ACT_RENAME_DEVICE == 13 && TELE_UI_ACT_PAIR_TICKET == 14 &&
           TELE_UI_ACT_CLOSE_DISPLAY == 15 && TELE_UI_ACT_TOGGLE_MENUBAR == 16);
    TeleHostUiAction action;
    assert(!tele_host_ui_poll_action(host,&action));
    for (unsigned kind = 1; kind <= TELE_UI_ACT_FOCUS_PEER; kind++) {
        action = (TeleHostUiAction){.kind = kind, .flags = 3, .target_lo = 42, .code_num = 1234};
        tele_mac_ui_push_action(h, &action);
    }
    for (unsigned kind = 1; kind <= TELE_UI_ACT_FOCUS_PEER; kind++) {
        assert(tele_host_ui_poll_action(host, &action) == 1);
        assert(action.kind == kind && action.flags == 3 && action.target_lo == 42 && action.code_num == 1234);
    }
    assert(!tele_host_ui_poll_action(host, &action) && action.kind == TELE_UI_ACT_NONE);
    assert(tele_host_ui_poll_action(host, NULL) == BAD);
    assert(!tele_host_ui_pump(host, 10));
}

int main(void) {
    __weak id inputState, viewerState, displayState, clipboard, parsed;
    assert(!NSApp);
    @autoreleasepool {
        exportedSymbols();
        pairingAndLayout();
        uint32_t host = tele_host_init(1);
        assert(host && !NSApp);
        assert(tele_host_capabilities(host) == (TELE_CAP_CLIPBOARD | TELE_CAP_VIRTUAL_DISPLAY));
        TeleHostClock first, second;
        assert(tele_host_read_clock(0, &first) == BAD);
        assert(!tele_host_read_clock(host, &first));
        usleep(1000);
        assert(!tele_host_read_clock(host, &second) && second.monotonic_us > first.monotonic_us);
        displays(host);
        input(host);
        video(host);
        audio(host);
        TeleMacHost *h = tele_mac_host_acquire(host);
        assert(h && h->headless && !h->audio_sensor);
        viewerLifetime(host,h);
        share(host, h->share.pasteboard);
        ui(host, h);
        retryRead(host, h);
        clipboard = h->share.pasteboard;
        parsed = h->ui.parsed;
        inputState = h->input;
        viewerState = h->viewer;
        displayState = h->display;
        assert(clipboard && parsed && inputState && viewerState && displayState);
        tele_mac_host_release(h);
        assert(!tele_host_shutdown(host));
        assert(tele_host_shutdown(host) == BAD);
        uint32_t next = tele_host_init(1);
        assert(next && next != host && !tele_host_capabilities(host));
        assert(tele_host_read_clock(host, &first) == BAD);
        assert(!tele_host_shutdown(next));
    }
    assert(!NSApp);
    assert(!clipboard && !parsed && !inputState && !viewerState && !displayState);
    puts("All headless macOS host tests passed");
}
