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
        uint32_t edges;
        float intensity;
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
