#ifndef TELESTHETIC_HOST_H
#define TELESTHETIC_HOST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Telesthetic Native OS Host ABI (macOS aarch64/x86_64 & Linux x86_64/armv7)
 * Rules:
 *   - All opaque handles are uint32_t (0 = invalid/error).
 *   - All slice lengths use size_t (32-bit on armv7, 64-bit on 64-bit targets).
 *   - No bare u64/i64 parameters or return values across C FFI (portable with
 *     alistairreay/blood v0.0.28-linux-armv7-neon 32-bit FFI guard).
 *   - Zero external dependencies: OS frameworks (macOS) & libc/dlopen (Linux).
 *   - Zero business logic in C/ObjC shims: pure state lives in Blood.
 * ============================================================================ */

#define TELE_HOST_OK           0
#define TELE_HOST_ERR_UNSUP   -1
#define TELE_HOST_ERR_PERM    -2
#define TELE_HOST_ERR_ARG     -3
#define TELE_HOST_ERR_IO      -4
#define TELE_HOST_ERR_BUSY    -5

/* Platform capabilities bitmask */
#define TELE_CAP_INPUT_CAPTURE   (1u << 0)
#define TELE_CAP_INPUT_EMULATE   (1u << 1)
#define TELE_CAP_SCREEN_CAPTURE  (1u << 2)
#define TELE_CAP_WINDOW_CAPTURE  (1u << 3)
#define TELE_CAP_VIRTUAL_DISPLAY (1u << 4)
#define TELE_CAP_HW_VIDEO_ENC    (1u << 5)
#define TELE_CAP_HW_VIDEO_DEC    (1u << 6)
#define TELE_CAP_ULTRASONIC_IO   (1u << 7)
#define TELE_CAP_IMU_SENSOR      (1u << 8)
#define TELE_CAP_CLIPBOARD       (1u << 9)
#define TELE_CAP_FILE_DND        (1u << 10)
#define TELE_CAP_NATIVE_TRAY     (1u << 11)
#define TELE_CAP_TRACKPAD_GEST   (1u << 12)

/* Input capture edge & mode flags for tele_host_input_set_capture */
#define TELE_CAPTURE_EDGE_LEFT   (1 << 0)
#define TELE_CAPTURE_EDGE_RIGHT  (1 << 1)
#define TELE_CAPTURE_EDGE_TOP    (1 << 2)
#define TELE_CAPTURE_EDGE_BOTTOM (1 << 3)
#define TELE_CAPTURE_SUPPRESS    (1 << 4)

/* Input event kinds */
#define TELE_IN_NONE            0u
#define TELE_IN_POINTER_MOTION  1u
#define TELE_IN_POINTER_ABS     2u
#define TELE_IN_BUTTON          3u
#define TELE_IN_SCROLL          4u
#define TELE_IN_KEY             5u
#define TELE_IN_GESTURE         6u
#define TELE_IN_WINDOW_DRAG     7u
#define TELE_IN_FILE_DRAG       8u
#define TELE_IN_RECLAIM         9u

/* Video codec identifiers */
#define TELE_CODEC_TILE_NEON    1u /* Pure-Blood SIMD/NEON delta-tile codec */
#define TELE_CODEC_H264         2u /* VideoToolbox / VA-API / V4L2 M2M */
#define TELE_CODEC_HEVC         3u /* VideoToolbox / VA-API / V4L2 M2M */

/* Clipboard formats */
#define TELE_CLIP_TEXT          1u
#define TELE_CLIP_HTML          2u
#define TELE_CLIP_RTF           3u
#define TELE_CLIP_PNG           4u

/* Native UI action kinds */
#define TELE_UI_ACT_NONE          0u
#define TELE_UI_ACT_TOGGLE_AUTO   1u
#define TELE_UI_ACT_PAIR_ACCEPT   2u
#define TELE_UI_ACT_PAIR_START    3u
#define TELE_UI_ACT_MOVE_DISPLAY  4u
#define TELE_UI_ACT_OPEN_DISPLAY  5u
#define TELE_UI_ACT_TOGGLE_AWAY   6u
#define TELE_UI_ACT_REVOKE_PEER   7u
#define TELE_UI_ACT_QUIT          8u
#define TELE_UI_ACT_COMPLETE_SETUP 9u
#define TELE_UI_ACT_OPEN_PRIVACY 10u
#define TELE_UI_ACT_PAIR_CANCEL   11u
#define TELE_UI_ACT_OPEN_SETUP    12u
#define TELE_UI_ACT_RENAME_DEVICE 13u
#define TELE_UI_ACT_PAIR_TICKET   14u
#define TELE_UI_ACT_CLOSE_DISPLAY 15u
#define TELE_UI_ACT_TOGGLE_MENUBAR 16u
#define TELE_UI_ACT_SWITCH_ROLE   17u
#define TELE_UI_ACT_FOCUS_PEER    18u
#define TELE_UI_ACT_BT_PAIR       19u
#define TELE_UI_ACT_EDGE_STYLE    20u

/* Direct Bluetooth KVM transport constants (Option 1 Classic L2CAP + Option 2 20B BLE GATT) */
#define TELE_BT_KVM_PSM_DEFAULT    0x1001u
#define TELE_BT_LANE_NONE          0u
#define TELE_BT_LANE_BLE_GATT      1u
#define TELE_BT_LANE_L2CAP         2u

#define TELE_BT_CAP_L2CAP_CLIENT   (1u << 0)
#define TELE_BT_CAP_L2CAP_SERVER   (1u << 1)
#define TELE_BT_CAP_BLE_CENTRAL    (1u << 2)
#define TELE_BT_CAP_BLE_PERIPHERAL (1u << 3)
#define TELE_BT_CAP_SSP_PAIR       (1u << 4)

#define TELE_BT_PAIR_IDLE          0u
#define TELE_BT_PAIR_IN_PROGRESS   1u
#define TELE_BT_PAIR_PAIRED        2u
#define TELE_BT_PAIR_FAILED        3u

typedef struct TeleHostClock {
    uint64_t monotonic_us;
    uint64_t clipboard_gen;
} TeleHostClock;

typedef struct TeleHostDisplayInfo {
    uint32_t display_id;
    int32_t x;
    int32_t y;
    uint32_t width;
    uint32_t height;
    uint32_t scale_milli;     /* 1000 = 1x, 2000 = 2x Retina */
    uint32_t refresh_mhz;     /* 60000 = 60Hz, 120000 = 120Hz */
    uint8_t is_primary;
    uint8_t is_virtual;
    uint8_t _pad[2];
} TeleHostDisplayInfo;

typedef struct TeleHostWindowInfo {
    uint32_t window_id;
    int32_t x;
    int32_t y;
    uint32_t width;
    uint32_t height;
    uint32_t pid;
    uint32_t flags;           /* bit 0 = focused, bit 1 = being_dragged */
    uint32_t _pad;
} TeleHostWindowInfo;

typedef struct TeleHostInputEvent {
    uint32_t kind;            /* TELE_IN_* */
    uint32_t code;            /* key scancode / button / gesture kind */
    int32_t x;                /* pointer x or scroll dx (fixed 1/256) */
    int32_t y;                /* pointer y or scroll dy (fixed 1/256) */
    int32_t dx;               /* relative dx or gesture delta */
    int32_t dy;               /* relative dy */
    uint32_t value;           /* pressed=1/released=0, modifiers bitmask */
    uint32_t target_id;       /* window_id for WINDOW_DRAG */
    uint64_t timestamp_us;
} TeleHostInputEvent;

typedef struct TeleHostSensorSample {
    float accel_x;            /* m/s^2 */
    float accel_y;
    float accel_z;
    float gyro_x;             /* rad/s */
    float gyro_y;
    float gyro_z;
    float lid_angle_deg;      /* < 0 if unavailable */
    uint32_t valid_mask;      /* bit 0=accel, bit 1=gyro, bit 2=lid */
    uint64_t timestamp_us;
} TeleHostSensorSample;

typedef struct TeleHostFrameMeta {
    uint64_t pts_us;
    uint32_t width;
    uint32_t height;
    uint32_t codec;           /* TELE_CODEC_* */
    uint32_t data_len;
    uint8_t is_keyframe;
    uint8_t is_window;
    uint8_t _pad[6];
} TeleHostFrameMeta;

typedef struct TeleHostAudioStamp {
    uint64_t timestamp_us;
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t frames;
    uint32_t _pad;
} TeleHostAudioStamp;

typedef struct TeleHostClipMeta {
    uint32_t format;          /* TELE_CLIP_* */
    uint32_t data_len;
    uint8_t is_private;       /* 1 if concealed/password manager pasteboard */
    uint8_t is_files;         /* 1 if file URLs present */
    uint8_t _pad[6];
    uint64_t change_count;
} TeleHostClipMeta;

typedef struct TeleHostUiAction {
    uint32_t kind;            /* TELE_UI_ACT_* */
    uint32_t flags;
    int32_t arg_x;
    int32_t arg_y;
    uint32_t target_lo;       /* low 32 bits of peer/display id */
    uint32_t target_hi;       /* high 32 bits of peer/display id */
    uint32_t code_num;        /* 6-digit SAS code if PAIR_ACCEPT */
    uint32_t _pad;
} TeleHostUiAction;

typedef struct TeleHostBtLocalInfo {
    uint8_t bt_addr[6];       /* Local BR/EDR BD_ADDR (MSB first) */
    uint16_t l2cap_psm;       /* Listening Classic L2CAP PSM (0 if client-only) */
    uint8_t ble_token[8];     /* 8-byte per-boot BLE GATT service token */
    uint8_t caps;             /* TELE_BT_CAP_* */
    uint8_t powered;          /* 1 if Bluetooth adapter powered on */
    uint8_t authorized;       /* 1 if OS Bluetooth permission granted */
    uint8_t pairing_window;   /* 1 if BlueZ scoped Pairable window active */
    uint8_t _pad[4];
} TeleHostBtLocalInfo;

typedef struct TeleHostBtPeerConfig {
    uint8_t bt_addr[6];       /* Remote BR/EDR BD_ADDR (zero if unknown) */
    uint16_t l2cap_psm;       /* Remote Classic L2CAP PSM */
    uint8_t ble_token[8];     /* Remote 8-byte BLE GATT advertisement token */
    uint8_t caps;             /* Remote TELE_BT_CAP_* */
    uint8_t enable_l2cap;     /* 1 to maintain Classic BT L2CAP link */
    uint8_t enable_ble_gatt;  /* 1 to maintain 20-byte BLE GATT WWR link */
    uint8_t _pad[5];
} TeleHostBtPeerConfig;

typedef struct TeleHostBtFrame {
    uint8_t data[20];         /* Exact 20-byte compact authenticated KVM frame */
    uint8_t len;              /* 20 */
    uint8_t lane;             /* TELE_BT_LANE_BLE_GATT or TELE_BT_LANE_L2CAP */
    uint8_t _pad[2];
    uint32_t peer_lo;         /* Optional peer hint (low 32 bits), 0 if unknown */
    uint32_t peer_hi;         /* Optional peer hint (high 32 bits), 0 if unknown */
    uint64_t timestamp_us;    /* Local monotonic receive timestamp */
} TeleHostBtFrame;

typedef struct TeleHostBtPeerStats {
    uint8_t active_lane;      /* TELE_BT_LANE_* */
    uint8_t l2cap_connected;  /* 0/1 */
    uint8_t ble_connected;    /* 0/1 */
    uint8_t classic_paired;   /* 0/1 (OS-level BR/EDR bonded) */
    uint8_t pairing_state;    /* TELE_BT_PAIR_* */
    uint8_t _pad[3];
    uint32_t tx_frames;
    uint32_t rx_frames;
    uint32_t tx_drops;
    int32_t rssi_dbm;         /* -127 if unavailable */
} TeleHostBtPeerStats;

/* --- Lifecycle & capabilities --- */
uint32_t tele_host_init(uint8_t headless);
int32_t  tele_host_shutdown(uint32_t host);
uint32_t tele_host_capabilities(uint32_t host);
int32_t  tele_host_read_clock(uint32_t host, TeleHostClock *out_clock);

/* --- Display & Window discovery / Virtual displays --- */
int32_t  tele_host_list_displays(uint32_t host, TeleHostDisplayInfo *out_list, size_t max_count);
uint32_t tele_host_create_virtual_display(uint32_t host, uint32_t width, uint32_t height, uint32_t scale_milli, uint32_t refresh_mhz);
int32_t  tele_host_destroy_virtual_display(uint32_t host, uint32_t display_id);
int32_t  tele_host_active_drag_window(uint32_t host, TeleHostWindowInfo *out_win, uint8_t *out_title, size_t title_cap);
int32_t  tele_host_park_window(uint32_t host, uint32_t window_id, uint8_t parked, int32_t restore_x, int32_t restore_y);

/* --- Input capture & emulation --- */
int32_t  tele_host_input_set_capture(uint32_t host, uint8_t active, int32_t barrier_edge_mask);
int32_t  tele_host_input_poll(uint32_t host, TeleHostInputEvent *out_events, size_t max_events);
int32_t  tele_host_input_inject(uint32_t host, const TeleHostInputEvent *ev);
int32_t  tele_host_input_release_all(uint32_t host);
int32_t  tele_host_cursor_warp(uint32_t host, int32_t x, int32_t y, uint8_t visible);

/* --- TailRemote-style capture, HW encode/decode & proxy window presentation --- */
uint32_t tele_host_stream_start_capture(uint32_t host, uint32_t target_id, uint8_t is_window, uint32_t fps, uint32_t bitrate_kbps, uint32_t preferred_codec);
int32_t  tele_host_stream_reconfigure(uint32_t host, uint32_t stream_id, uint32_t fps, uint32_t bitrate_kbps, uint8_t request_idr);
int32_t  tele_host_stream_poll_encoded(uint32_t host, uint32_t stream_id, TeleHostFrameMeta *out_meta, uint8_t *out_data, size_t out_cap);
int32_t  tele_host_stream_stop_capture(uint32_t host, uint32_t stream_id);

uint32_t tele_host_viewer_open(uint32_t host, uint8_t borderless_window, uint8_t fullscreen_space, int32_t x, int32_t y, uint32_t width, uint32_t height, const uint8_t *title, size_t title_len);
int32_t  tele_host_viewer_present_encoded(uint32_t host, uint32_t viewer_id, const TeleHostFrameMeta *meta, const uint8_t *data, size_t data_len);
int32_t  tele_host_viewer_present_rgba(uint32_t host, uint32_t viewer_id, uint32_t width, uint32_t height, const uint8_t *rgba, size_t rgba_len);
int32_t  tele_host_viewer_set_bounds(uint32_t host, uint32_t viewer_id, int32_t x, int32_t y, uint32_t width, uint32_t height);
int32_t  tele_host_viewer_close(uint32_t host, uint32_t viewer_id);

/* --- Ultrasonic audio (48 kHz stereo) & IMU sensors --- */
int32_t  tele_host_sensor_read(uint32_t host, TeleHostSensorSample *out_sample);
int32_t  tele_host_audio_ultrasonic_tx(uint32_t host, const float *mono_48k, size_t frame_count, TeleHostAudioStamp *out_stamp);
int32_t  tele_host_audio_ultrasonic_rx(uint32_t host, float *out_interleaved_stereo_48k, size_t max_frames, TeleHostAudioStamp *out_stamp);

/* --- Clipboard & native File Drag-and-Drop --- */
int32_t  tele_host_clipboard_read(uint32_t host, TeleHostClipMeta *out_meta, uint8_t *out_buf, size_t out_cap);
int32_t  tele_host_clipboard_write(uint32_t host, uint32_t format, const uint8_t *marker, size_t marker_len, const uint8_t *data, size_t data_len);
int32_t  tele_host_dnd_active_files(uint32_t host, uint8_t *out_paths_nul_sep, size_t out_cap);
int32_t  tele_host_dnd_begin_native_drag(uint32_t host, int32_t x, int32_t y, const uint8_t *paths_nul_sep, size_t paths_len);

/* --- Low-profile Native Tray / Menu Bar / Popover / Edge Glow --- */
int32_t  tele_host_ui_update_state_json(uint32_t host, const uint8_t *json, size_t json_len);
/* 0 off, 1 Bayer, 2 filament, 3 stipple, 4 vernier, 5 prism */
int32_t  tele_host_ui_set_edge_style(uint32_t host, uint32_t style);
int32_t  tele_host_ui_show_edge_indicator(uint32_t host, uint32_t edge_mask, float intensity, float pos_norm, float proximity);
int32_t  tele_host_ui_show_edge_glow(uint32_t host, uint32_t edge_mask, float intensity);
int32_t  tele_host_ui_poll_action(uint32_t host, TeleHostUiAction *out_action);
int32_t  tele_host_ui_poll_text(uint32_t host, TeleHostUiAction *out_meta, uint8_t *out_utf8, size_t out_cap);
int32_t  tele_host_ui_pump(uint32_t host, uint32_t timeout_ms);

/* --- Direct Hybrid Bluetooth KVM (Classic BT L2CAP + 20-byte BLE GATT WWR) --- */
int32_t  tele_host_bt_local_info(uint32_t host, TeleHostBtLocalInfo *out_info);
int32_t  tele_host_bt_set_peer(uint32_t host, const uint8_t *peer_id, size_t peer_id_len, const TeleHostBtPeerConfig *cfg);
int32_t  tele_host_bt_request_pair(uint32_t host, const uint8_t *peer_id, size_t peer_id_len, const uint8_t *bt_addr, size_t bt_addr_len, uint32_t timeout_sec);
int32_t  tele_host_bt_send_frame(uint32_t host, const uint8_t *peer_id, size_t peer_id_len, const uint8_t *frame, size_t frame_len);
int32_t  tele_host_bt_poll_frame(uint32_t host, TeleHostBtFrame *out_frames, size_t max_frames);
int32_t  tele_host_bt_peer_stats(uint32_t host, const uint8_t *peer_id, size_t peer_id_len, TeleHostBtPeerStats *out_stats);
int32_t  tele_host_bt_disconnect_peer(uint32_t host, const uint8_t *peer_id, size_t peer_id_len);

#ifdef __cplusplus
}
#endif

#endif /* TELESTHETIC_HOST_H */
