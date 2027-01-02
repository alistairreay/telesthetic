#pragma once
#import <AppKit/AppKit.h>
#import <os/lock.h>
#include "telesthetic_host.h"

// Common subset of NSPasteboard and the serverless headless fallback.
@protocol TelePasteboard <NSObject>
@property(readonly) NSPasteboardName name;
@property(readonly) NSInteger changeCount;
@property(readonly) NSArray<NSPasteboardType> *types;
- (oneway void)releaseGlobally;
- (NSInteger)clearContents;
- (BOOL)setData:(NSData *)data forType:(NSPasteboardType)type;
- (NSData *)dataForType:(NSPasteboardType)type;
- (BOOL)setString:(NSString *)string forType:(NSPasteboardType)type;
- (NSString *)stringForType:(NSPasteboardType)type;
@end

@interface TeleLocalPasteboard : NSObject <TelePasteboard>
@end

@class TeleInput, TeleDisplays, TeleViewers;
typedef struct TeleMacHost {
    uint32_t handle;
    uint8_t active, headless;
    os_unfair_lock lock;
    TeleInput *input;
    TeleDisplays *display;
    TeleViewers *viewer;
    id audio_sensor;
    id bt;
    struct {
        id<TelePasteboard> pasteboard;
        id state;
    } share;
    struct {
        TeleHostUiAction actions[64];
        unsigned head, count;
        TeleHostUiAction text_meta[16];
        char text_buf[16][512];
        size_t text_len[16];
        unsigned text_head, text_count;
        NSDictionary *parsed;
        uint32_t edges, edge_style;
        float intensity, pos_norm, proximity;
        id controller;
        id onboarding;
        uint8_t onboarding_shown, onboarding_dismissed;
    } ui;
} TeleMacHost;

uint64_t tele_mac_now_us(void);
TeleMacHost *tele_mac_host_acquire(uint32_t handle);
void tele_mac_host_release(TeleMacHost *host);
void tele_mac_ui_push_action(TeleMacHost *host, const TeleHostUiAction *act);
void tele_mac_ui_push_text_action(TeleMacHost *host, const TeleHostUiAction *meta, const char *utf8, size_t len);
uint8_t tele_mac_pasteboard_types_are_private(NSArray<NSString *> *types);

void tele_mac_input_init(TeleMacHost *);
void tele_mac_input_shutdown(TeleMacHost *);
void tele_mac_cursor_guard_delta(int delta);
uint8_t tele_mac_cursor_is_visible(void);
CGError tele_mac_cursor_show_all(void);
CGPoint tele_mac_clamp_anchor(CGPoint p, const CGRect *bounds, unsigned count);
int32_t tele_mac_ax_park_window(uint32_t wid, uint8_t park, CGPoint p);
int32_t tele_mac_ax_drag_window(CGWindowID wid, CGRect initial, CGPoint a, CGPoint b,
                                TeleHostWindowInfo *out, uint8_t *title, size_t cap);
int32_t tele_mac_post_input_event(const TeleHostInputEvent *e, CGPoint *ioCursor, uint8_t buttons,
                                  BOOL headless, int64_t marker);
NSArray *tele_mac_windows(CGWindowID wid);
CGRect tele_mac_window_frame(NSDictionary *info);
id tele_mac_match_window(NSDictionary *info);
CGEventRef tele_mac_input_filter_event(TeleMacHost *host, CGEventType type, CGEventRef event);
void tele_mac_input_debug_state(TeleMacHost *host, uint8_t *suppress, uint8_t *dissociated, uint8_t *hidden);
void tele_mac_input_debug_heal(TeleMacHost *host, unsigned *heal_count, double *anchor_x, double *anchor_y);
void tele_mac_input_set_suppress_state(TeleMacHost *host, uint8_t suppress);
void tele_mac_display_init(TeleMacHost *);
void tele_mac_display_shutdown(TeleMacHost *);
void tele_mac_viewer_init(TeleMacHost *);
void tele_mac_viewer_shutdown(TeleMacHost *);
void tele_mac_audio_sensor_init(TeleMacHost *);
void tele_mac_audio_sensor_shutdown(TeleMacHost *);
void tele_mac_share_init(TeleMacHost *);
void tele_mac_share_shutdown(TeleMacHost *);
void tele_mac_onboarding_sync(TeleMacHost *host, NSDictionary *state);
void tele_mac_onboarding_present(TeleMacHost *host);
void tele_mac_onboarding_shutdown(TeleMacHost *host);
void tele_mac_ui_highlight_status_item(TeleMacHost *host);
NSImage *tele_mac_app_icon_image(CGFloat size);
@interface TeleDisplayCanvasView : NSView
@property TeleMacHost *host;
@property(copy) NSArray<NSDictionary *> *peers;
@property(readonly) BOOL isDragging;
- (void)updatePeers:(NSArray<NSDictionary *> *)peers;
@end
void tele_mac_ui_init(TeleMacHost *);
void tele_mac_ui_shutdown(TeleMacHost *);
void tele_mac_bt_init(TeleMacHost *);
void tele_mac_bt_shutdown(TeleMacHost *);
uint32_t tele_mac_audio_sensor_caps(TeleMacHost *);
uint32_t tele_mac_display_caps(TeleMacHost *);
uint32_t tele_mac_input_caps(TeleMacHost *);

static inline void tele_mac_main(dispatch_block_t block) {
    if (NSThread.isMainThread)
        block();
    else
        dispatch_sync(dispatch_get_main_queue(), block);
}

static inline void tele_mac_drop(TeleMacHost **host) {
    if (*host) tele_mac_host_release(*host);
}

// Pin each ABI call until scope exit, including early returns.
#define TELE_HOST_PIN(handle, failure)                                                                       \
    TeleMacHost *h __attribute__((cleanup(tele_mac_drop))) = tele_mac_host_acquire(handle);                  \
    if (!h) return failure
