#ifndef TELE_LINUX_BT_INTERNAL_H
#define TELE_LINUX_BT_INTERNAL_H

#include "host_linux_internal.h"

#define TELE_BT_MAX_PEERS 8
#define TELE_BT_MAX_CLIENTS 4
#define TELE_BT_RX_CAP 256
#define TELE_BT_NOTIFY_CAP 32

#define TELE_BLE_SVC_UUID "74656c65-4B56-4D31-8000-000000000001"
#define TELE_BLE_TX_UUID  "74656c65-4B56-4D31-8000-000000000002"
#define TELE_BLE_RX_UUID  "74656c65-4B56-4D31-8000-000000000003"
#define TELE_BLE_TOK_UUID "74656c65-4B56-4D31-8000-000000000004"

typedef struct sd_bus sd_bus;
typedef struct sd_bus_message sd_bus_message;
typedef struct sd_bus_slot sd_bus_slot;
typedef struct {
    const char *name;
    const char *message;
    int _need_free;
} tele_sd_error;

typedef int (*tele_sd_msg_handler)(sd_bus_message *m, void *userdata, tele_sd_error *ret_error);

typedef struct {
    uint8_t used;
    uint8_t peer_id[32];
    uint32_t peer_lo, peer_hi;
    TeleHostBtPeerConfig cfg;
    TeleHostBtPeerStats stats;
    int client_idx;
} TeleLinuxBtPeer;

typedef struct {
    int fd;
    uint8_t addr[6];
    int peer_idx;
} TeleLinuxL2Client;

typedef struct {
    void *lib;
    sd_bus *bus;
    sd_bus_slot *gatt_slot, *adv_slot, *agent_slot, *owner_slot;
    int (*open_system)(sd_bus **);
    sd_bus *(*flush_close_unref)(sd_bus *);
    sd_bus *(*unref)(sd_bus *);
    int (*add_fallback)(sd_bus *, sd_bus_slot **, const char *, tele_sd_msg_handler, void *);
    int (*add_match)(sd_bus *, sd_bus_slot **, const char *, tele_sd_msg_handler, void *);
    sd_bus_slot *(*slot_unref)(sd_bus_slot *);
    int (*call_method)(sd_bus *, const char *, const char *, const char *, const char *,
                       tele_sd_error *, sd_bus_message **, const char *, ...);
    int (*call_method_async)(sd_bus *, sd_bus_slot **, const char *, const char *, const char *,
                             const char *, tele_sd_msg_handler, void *, const char *, ...);
    int (*set_property)(sd_bus *, const char *, const char *, const char *, const char *,
                        tele_sd_error *, const char *, ...);
    int (*get_prop_str)(sd_bus *, const char *, const char *, const char *, const char *,
                        tele_sd_error *, char **);
    int (*get_prop_triv)(sd_bus *, const char *, const char *, const char *, const char *,
                         tele_sd_error *, char, void *);
    int (*get_fd)(sd_bus *);
    int (*get_events)(sd_bus *);
    int (*process)(sd_bus *, sd_bus_message **);
    int (*send)(sd_bus *, sd_bus_message *, uint64_t *);
    int (*reply_return)(sd_bus_message *, const char *, ...);
    int (*reply_errorf)(sd_bus_message *, const char *, const char *, ...);
    int (*msg_new_return)(sd_bus_message *, sd_bus_message **);
    int (*msg_new_signal)(sd_bus *, sd_bus_message **, const char *, const char *, const char *);
    sd_bus_message *(*msg_unref)(sd_bus_message *);
    int (*msg_open)(sd_bus_message *, char, const char *);
    int (*msg_close)(sd_bus_message *);
    int (*msg_append_basic)(sd_bus_message *, char, const void *);
    int (*msg_append_array)(sd_bus_message *, char, const void *, size_t);
    int (*msg_read_basic)(sd_bus_message *, char, void *);
    int (*msg_read_array)(sd_bus_message *, char, const void **, size_t *);
    int (*msg_is_call)(sd_bus_message *, const char *, const char *);
    int (*msg_is_error)(sd_bus_message *, const char *);
    const char *(*msg_get_path)(sd_bus_message *);
    uint8_t gatt_registered, adv_registered, agent_registered;
    uint8_t reregister_pending, reregister_retries;
    uint64_t reregister_after_us;
    uint8_t ble_notify_active;
    uint64_t last_ble_rx_us;
} TeleLinuxSdBus;

typedef struct TeleLinuxBt {
    pthread_mutex_t mu;
    pthread_t thread;
    uint8_t live, thread_started, stop;
    int wake_rd, wake_wr;
    int l2cap_listen_fd;
    uint16_t l2cap_psm;
    uint8_t local_addr[6];
    uint8_t ble_token[8];
    uint8_t powered;
    TeleLinuxBtPeer peers[TELE_BT_MAX_PEERS];
    TeleLinuxL2Client clients[TELE_BT_MAX_CLIENTS];
    TeleHostBtFrame rx_ring[TELE_BT_RX_CAP];
    size_t rx_head, rx_count;
    uint8_t notify_ring[TELE_BT_NOTIFY_CAP][20];
    size_t notify_head, notify_count;
    uint8_t pair_req_pending;
    uint8_t pair_window_active;
    uint8_t pair_allowed_addr[6];
    int pair_peer_idx;
    uint32_t pair_timeout_sec;
    uint64_t pair_deadline_us;
    uint8_t check_paired_pending;
    TeleLinuxSdBus sd;
} TeleLinuxBt;

void tele_linux_bt_push_rx(TeleLinuxBt *bt, int peer_idx, uint8_t lane, const uint8_t data[20]);
void tele_linux_bt_refresh_lane_locked(TeleLinuxBt *bt, TeleLinuxBtPeer *p);
int tele_linux_bt_parse_addr(const char *s, uint8_t out[6]);
int tele_linux_bt_dbus_init(TeleLinuxBt *bt);
void tele_linux_bt_dbus_shutdown(TeleLinuxBt *bt);
int tele_linux_bt_dbus_fd(TeleLinuxBt *bt, short *out_events);
void tele_linux_bt_dbus_tick(TeleLinuxBt *bt);

#endif
