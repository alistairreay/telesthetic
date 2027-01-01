#include "bt_linux_internal.h"

#define BT_APP_PATH   "/org/telesthetic/btkvm/app"
#define BT_SVC_PATH   "/org/telesthetic/btkvm/app/svc0"
#define BT_TX_PATH    "/org/telesthetic/btkvm/app/svc0/tx"
#define BT_RX_PATH    "/org/telesthetic/btkvm/app/svc0/rx"
#define BT_TOK_PATH   "/org/telesthetic/btkvm/app/svc0/tok"
#define BT_ADV_PATH   "/org/telesthetic/btkvm/adv0"
#define BT_AGENT_PATH "/org/telesthetic/btkvm/agent"
#define BLUEZ_SVC     "org.bluez"
#define BLUEZ_ADAPTER "/org/bluez/hci0"

static int append_prop_str(TeleLinuxSdBus *s, sd_bus_message *m, const char *key, const char *val) {
    if (s->msg_open(m, 'e', "sv") < 0 || s->msg_append_basic(m, 's', key) < 0 ||
        s->msg_open(m, 'v', "s") < 0 || s->msg_append_basic(m, 's', val) < 0 ||
        s->msg_close(m) < 0 || s->msg_close(m) < 0) return -1;
    return 0;
}

static int append_prop_obj(TeleLinuxSdBus *s, sd_bus_message *m, const char *key, const char *obj) {
    if (s->msg_open(m, 'e', "sv") < 0 || s->msg_append_basic(m, 's', key) < 0 ||
        s->msg_open(m, 'v', "o") < 0 || s->msg_append_basic(m, 'o', obj) < 0 ||
        s->msg_close(m) < 0 || s->msg_close(m) < 0) return -1;
    return 0;
}

static int append_prop_bool(TeleLinuxSdBus *s, sd_bus_message *m, const char *key, int val) {
    if (s->msg_open(m, 'e', "sv") < 0 || s->msg_append_basic(m, 's', key) < 0 ||
        s->msg_open(m, 'v', "b") < 0 || s->msg_append_basic(m, 'b', &val) < 0 ||
        s->msg_close(m) < 0 || s->msg_close(m) < 0) return -1;
    return 0;
}

static int append_prop_strv(TeleLinuxSdBus *s, sd_bus_message *m, const char *key,
                            const char *const *vals, size_t n) {
    if (s->msg_open(m, 'e', "sv") < 0 || s->msg_append_basic(m, 's', key) < 0 ||
        s->msg_open(m, 'v', "as") < 0 || s->msg_open(m, 'a', "s") < 0) return -1;
    for (size_t i = 0; i < n; ++i)
        if (s->msg_append_basic(m, 's', vals[i]) < 0) return -1;
    if (s->msg_close(m) < 0 || s->msg_close(m) < 0 || s->msg_close(m) < 0) return -1;
    return 0;
}

static int append_char_obj(TeleLinuxSdBus *s, sd_bus_message *m, const char *obj, const char *uuid,
                           const char *const *flags, size_t nflags, int add_notifying, int notifying) {
    if (s->msg_open(m, 'e', "oa{sa{sv}}") < 0 || s->msg_append_basic(m, 'o', obj) < 0 ||
        s->msg_open(m, 'a', "{sa{sv}}") < 0 || s->msg_open(m, 'e', "sa{sv}") < 0 ||
        s->msg_append_basic(m, 's', "org.bluez.GattCharacteristic1") < 0 ||
        s->msg_open(m, 'a', "{sv}") < 0 ||
        append_prop_str(s, m, "UUID", uuid) < 0 ||
        append_prop_obj(s, m, "Service", BT_SVC_PATH) < 0 ||
        append_prop_strv(s, m, "Flags", flags, nflags) < 0 ||
        (add_notifying && append_prop_bool(s, m, "Notifying", notifying) < 0) ||
        s->msg_close(m) < 0 || s->msg_close(m) < 0 || s->msg_close(m) < 0 || s->msg_close(m) < 0)
        return -1;
    return 0;
}

static int handle_get_managed_objects(TeleLinuxBt *bt, sd_bus_message *m) {
    TeleLinuxSdBus *s = &bt->sd;
    sd_bus_message *reply = NULL;
    if (s->msg_new_return(m, &reply) < 0) return -ENOMEM;
    const char *tx_flags[] = {"write-without-response"};
    const char *rx_flags[] = {"notify"};
    const char *tok_flags[] = {"read"};
    int ok = s->msg_open(reply, 'a', "{oa{sa{sv}}}") >= 0 &&
             /* Service object */
             s->msg_open(reply, 'e', "oa{sa{sv}}") >= 0 &&
             s->msg_append_basic(reply, 'o', BT_SVC_PATH) >= 0 &&
             s->msg_open(reply, 'a', "{sa{sv}}") >= 0 &&
             s->msg_open(reply, 'e', "sa{sv}") >= 0 &&
             s->msg_append_basic(reply, 's', "org.bluez.GattService1") >= 0 &&
             s->msg_open(reply, 'a', "{sv}") >= 0 &&
             append_prop_str(s, reply, "UUID", TELE_BLE_SVC_UUID) == 0 &&
             append_prop_bool(s, reply, "Primary", 1) == 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0 &&
             /* Characteristics */
             append_char_obj(s, reply, BT_TX_PATH, TELE_BLE_TX_UUID, tx_flags, 1, 0, 0) == 0 &&
             append_char_obj(s, reply, BT_RX_PATH, TELE_BLE_RX_UUID, rx_flags, 1, 1, s->ble_notify_active) == 0 &&
             append_char_obj(s, reply, BT_TOK_PATH, TELE_BLE_TOK_UUID, tok_flags, 1, 0, 0) == 0 &&
             s->msg_close(reply) >= 0;
    if (ok) (void)s->send(s->bus, reply, NULL);
    s->msg_unref(reply);
    return ok ? 1 : -ENOMEM;
}

static int handle_adv_get_all(TeleLinuxBt *bt, sd_bus_message *m) {
    TeleLinuxSdBus *s = &bt->sd;
    sd_bus_message *reply = NULL;
    if (s->msg_new_return(m, &reply) < 0) return -ENOMEM;
    const char *uuids[] = {TELE_BLE_SVC_UUID};
    uint16_t company_id = 0xFFFFu;
    /* 3B flags (Discoverable) + 18B 128-bit UUID + 8B MfgData (2+2+4B token) = 29B <= 31B BT 4.0 MaxAdvLen. */
    /* Omit MinInterval/MaxInterval: BT 4.0 controllers without ext-adv reject them with Invalid Parameters (0x0d). */
    int ok = s->msg_open(reply, 'a', "{sv}") >= 0 &&
             append_prop_str(s, reply, "Type", "peripheral") == 0 &&
             append_prop_bool(s, reply, "Discoverable", 1) == 0 &&
             append_prop_strv(s, reply, "ServiceUUIDs", uuids, 1) == 0 &&
             s->msg_open(reply, 'e', "sv") >= 0 &&
             s->msg_append_basic(reply, 's', "ManufacturerData") >= 0 &&
             s->msg_open(reply, 'v', "a{qv}") >= 0 &&
             s->msg_open(reply, 'a', "{qv}") >= 0 &&
             s->msg_open(reply, 'e', "qv") >= 0 &&
             s->msg_append_basic(reply, 'q', &company_id) >= 0 &&
             s->msg_open(reply, 'v', "ay") >= 0 &&
             s->msg_append_array(reply, 'y', bt->ble_token, 4) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0;
    if (ok) (void)s->send(s->bus, reply, NULL);
    s->msg_unref(reply);
    return ok ? 1 : -ENOMEM;
}

static int parse_dev_path_addr(const char *path, uint8_t out[6]) {
    if (!path) return 0;
    const char *p = strstr(path, "/dev_");
    return p ? tele_linux_bt_parse_addr(p + 5, out) : 0;
}

static int gatt_handler(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    TeleLinuxSdBus *s = &bt->sd;
    const char *path = s->msg_get_path(m);
    if (!path) return 0;
    if (!strcmp(path, BT_APP_PATH) &&
        s->msg_is_call(m, "org.freedesktop.DBus.ObjectManager", "GetManagedObjects"))
        return handle_get_managed_objects(bt, m);
    if (!strcmp(path, BT_TX_PATH) && s->msg_is_call(m, "org.bluez.GattCharacteristic1", "WriteValue")) {
        const void *ptr = NULL;
        size_t len = 0;
        if (s->msg_read_array(m, 'y', &ptr, &len) >= 0 && ptr && len == 20) {
            pthread_mutex_lock(&bt->mu);
            s->last_ble_rx_us = tele_linux_now_us();
            pthread_mutex_unlock(&bt->mu);
            tele_linux_bt_push_rx(bt, -1, TELE_BT_LANE_BLE_GATT, (const uint8_t *)ptr);
        }
        (void)s->reply_return(m, "");
        return 1;
    }
    if (!strcmp(path, BT_RX_PATH) && s->msg_is_call(m, "org.bluez.GattCharacteristic1", "StartNotify")) {
        pthread_mutex_lock(&bt->mu);
        s->ble_notify_active = 1;
        for (int i = 0; i < TELE_BT_MAX_PEERS; ++i)
            if (bt->peers[i].used) tele_linux_bt_refresh_lane_locked(bt, &bt->peers[i]);
        pthread_mutex_unlock(&bt->mu);
        (void)s->reply_return(m, "");
        return 1;
    }
    if (!strcmp(path, BT_RX_PATH) && s->msg_is_call(m, "org.bluez.GattCharacteristic1", "StopNotify")) {
        pthread_mutex_lock(&bt->mu);
        s->ble_notify_active = 0;
        for (int i = 0; i < TELE_BT_MAX_PEERS; ++i)
            if (bt->peers[i].used) tele_linux_bt_refresh_lane_locked(bt, &bt->peers[i]);
        pthread_mutex_unlock(&bt->mu);
        (void)s->reply_return(m, "");
        return 1;
    }
    if (!strcmp(path, BT_TOK_PATH) && s->msg_is_call(m, "org.bluez.GattCharacteristic1", "ReadValue")) {
        sd_bus_message *reply = NULL;
        if (s->msg_new_return(m, &reply) >= 0) {
            if (s->msg_append_array(reply, 'y', bt->ble_token, 8) >= 0)
                (void)s->send(s->bus, reply, NULL);
            s->msg_unref(reply);
        }
        return 1;
    }
    return 0;
}

static int handle_adv_get(TeleLinuxBt *bt, sd_bus_message *m) {
    TeleLinuxSdBus *s = &bt->sd;
    const char *iface = NULL, *prop = NULL;
    if (s->msg_read_basic(m, 's', &iface) < 0 || s->msg_read_basic(m, 's', &prop) < 0 || !prop)
        return -EINVAL;
    sd_bus_message *reply = NULL;
    if (s->msg_new_return(m, &reply) < 0) return -ENOMEM;
    int ok = 0;
    if (!strcmp(prop, "Type")) {
        ok = s->msg_open(reply, 'v', "s") >= 0 && s->msg_append_basic(reply, 's', "peripheral") >= 0 &&
             s->msg_close(reply) >= 0;
    } else if (!strcmp(prop, "Discoverable")) {
        int on = 1;
        ok = s->msg_open(reply, 'v', "b") >= 0 && s->msg_append_basic(reply, 'b', &on) >= 0 &&
             s->msg_close(reply) >= 0;
    } else if (!strcmp(prop, "ServiceUUIDs")) {
        ok = s->msg_open(reply, 'v', "as") >= 0 && s->msg_open(reply, 'a', "s") >= 0 &&
             s->msg_append_basic(reply, 's', TELE_BLE_SVC_UUID) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0;
    } else if (!strcmp(prop, "ManufacturerData")) {
        uint16_t cid = 0xFFFFu;
        ok = s->msg_open(reply, 'v', "a{qv}") >= 0 && s->msg_open(reply, 'a', "{qv}") >= 0 &&
             s->msg_open(reply, 'e', "qv") >= 0 && s->msg_append_basic(reply, 'q', &cid) >= 0 &&
             s->msg_open(reply, 'v', "ay") >= 0 && s->msg_append_array(reply, 'y', bt->ble_token, 4) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0 &&
             s->msg_close(reply) >= 0 && s->msg_close(reply) >= 0;
    }
    if (ok) (void)s->send(s->bus, reply, NULL);
    else (void)s->reply_errorf(m, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property");
    s->msg_unref(reply);
    return 1;
}

static int adv_handler(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    TeleLinuxSdBus *s = &bt->sd;
    if (s->msg_is_call(m, "org.freedesktop.DBus.Properties", "GetAll"))
        return handle_adv_get_all(bt, m);
    if (s->msg_is_call(m, "org.freedesktop.DBus.Properties", "Get"))
        return handle_adv_get(bt, m);
    if (s->msg_is_call(m, "org.bluez.LEAdvertisement1", "Release")) {
        s->adv_registered = 0;
        s->reregister_pending = 1;
        s->reregister_after_us = tele_linux_now_us() + 2000000ULL;
        (void)s->reply_return(m, "");
        return 1;
    }
    return 0;
}

static int agent_handler(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    TeleLinuxSdBus *s = &bt->sd;
    if (s->msg_is_call(m, "org.bluez.Agent1", "Release") ||
        s->msg_is_call(m, "org.bluez.Agent1", "Cancel")) {
        (void)s->reply_return(m, "");
        return 1;
    }
    if (s->msg_is_call(m, "org.bluez.Agent1", "RequestConfirmation") ||
        s->msg_is_call(m, "org.bluez.Agent1", "RequestAuthorization") ||
        s->msg_is_call(m, "org.bluez.Agent1", "AuthorizeService")) {
        const char *dev_path = NULL;
        uint8_t dev_addr[6] = {0};
        int allow = 0;
        if (s->msg_read_basic(m, 'o', &dev_path) >= 0 && parse_dev_path_addr(dev_path, dev_addr)) {
            uint64_t now = tele_linux_now_us();
            pthread_mutex_lock(&bt->mu);
            if (bt->pair_window_active && now <= bt->pair_deadline_us &&
                memcmp(dev_addr, bt->pair_allowed_addr, 6) == 0) {
                allow = 1;
                if (bt->pair_peer_idx >= 0 && bt->pair_peer_idx < TELE_BT_MAX_PEERS &&
                    bt->peers[bt->pair_peer_idx].used) {
                    bt->peers[bt->pair_peer_idx].stats.classic_paired = 1;
                    bt->peers[bt->pair_peer_idx].stats.pairing_state = TELE_BT_PAIR_PAIRED;
                }
                /* Shrink remaining pairing window to 5s after confirmation so radio locks down promptly. */
                if (bt->pair_deadline_us > now + 5000000ULL) bt->pair_deadline_us = now + 5000000ULL;
            }
            pthread_mutex_unlock(&bt->mu);
        }
        if (allow) {
            int yes = 1;
            (void)s->set_property(s->bus, BLUEZ_SVC, dev_path, "org.bluez.Device1", "Trusted", NULL, "b", yes);
            (void)s->reply_return(m, "");
        } else {
            (void)s->reply_errorf(m, "org.bluez.Error.Rejected", "Unauthorized Bluetooth peer");
        }
        return 1;
    }
    return 0;
}

static int reg_gatt_cb(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    if (bt->sd.msg_is_error(m, NULL)) {
        uint64_t delay_us = bt->sd.reregister_retries < 5 ? 2000000ULL : 10000000ULL;
        if (bt->sd.reregister_retries < 255) bt->sd.reregister_retries++;
        bt->sd.reregister_pending = 1;
        bt->sd.reregister_after_us = tele_linux_now_us() + delay_us;
        return 0;
    }
    bt->sd.gatt_registered = 1;
    bt->sd.reregister_retries = 0;
    return 0;
}

static int reg_adv_cb(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    if (bt->sd.msg_is_error(m, NULL)) {
        uint64_t delay_us = bt->sd.reregister_retries < 5 ? 2000000ULL : 10000000ULL;
        if (bt->sd.reregister_retries < 255) bt->sd.reregister_retries++;
        bt->sd.reregister_pending = 1;
        bt->sd.reregister_after_us = tele_linux_now_us() + delay_us;
        return 0;
    }
    bt->sd.adv_registered = 1;
    bt->sd.reregister_retries = 0;
    return 0;
}

static void register_bluez_objects(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return;
    char *addr_str = NULL;
    if (s->get_prop_str(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Address", NULL, &addr_str) >= 0 && addr_str) {
        pthread_mutex_lock(&bt->mu);
        tele_linux_bt_parse_addr(addr_str, bt->local_addr);
        pthread_mutex_unlock(&bt->mu);
        free(addr_str);
    }
    int pwr = 0;
    if (s->get_prop_triv(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Powered", NULL, 'b', &pwr) >= 0) {
        pthread_mutex_lock(&bt->mu);
        bt->powered = pwr ? 1 : 0;
        pthread_mutex_unlock(&bt->mu);
    }
    if (!s->gatt_registered)
        (void)s->call_method_async(s->bus, NULL, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.GattManager1",
                                   "RegisterApplication", reg_gatt_cb, bt, "oa{sv}", BT_APP_PATH, 0);
    if (!s->adv_registered)
        (void)s->call_method_async(s->bus, NULL, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.LEAdvertisingManager1",
                                   "RegisterAdvertisement", reg_adv_cb, bt, "oa{sv}", BT_ADV_PATH, 0);
}

static int bluez_owner_changed_handler(sd_bus_message *m, void *userdata, tele_sd_error *err) {
    (void)err;
    TeleLinuxBt *bt = (TeleLinuxBt *)userdata;
    TeleLinuxSdBus *s = &bt->sd;
    const char *name = NULL, *old_owner = NULL, *new_owner = NULL;
    if (s->msg_read_basic(m, 's', &name) < 0 || s->msg_read_basic(m, 's', &old_owner) < 0 ||
        s->msg_read_basic(m, 's', &new_owner) < 0)
        return 0;
    if (!name || strcmp(name, BLUEZ_SVC) != 0) return 0;
    s->gatt_registered = 0;
    s->adv_registered = 0;
    s->agent_registered = 0;
    pthread_mutex_lock(&bt->mu);
    s->ble_notify_active = 0;
    bt->pair_window_active = 0;
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i)
        if (bt->peers[i].used) tele_linux_bt_refresh_lane_locked(bt, &bt->peers[i]);
    pthread_mutex_unlock(&bt->mu);
    if (new_owner && new_owner[0] != '\0') {
        s->reregister_retries = 0;
        s->reregister_pending = 1;
        s->reregister_after_us = tele_linux_now_us() + 1500000ULL;
    }
    return 0;
}

static void stop_pair_window(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return;
    int off = 0;
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Discoverable", NULL, "b", off);
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Pairable", NULL, "b", off);
    if (s->agent_registered) {
        (void)s->call_method(s->bus, BLUEZ_SVC, "/org/bluez", "org.bluez.AgentManager1",
                             "UnregisterAgent", NULL, NULL, "o", BT_AGENT_PATH);
        s->agent_registered = 0;
    }
    pthread_mutex_lock(&bt->mu);
    bt->pair_window_active = 0;
    memset(bt->pair_allowed_addr, 0, 6);
    if (bt->pair_peer_idx >= 0 && bt->pair_peer_idx < TELE_BT_MAX_PEERS &&
        bt->peers[bt->pair_peer_idx].stats.pairing_state == TELE_BT_PAIR_IN_PROGRESS)
        bt->peers[bt->pair_peer_idx].stats.pairing_state = TELE_BT_PAIR_IDLE;
    bt->pair_peer_idx = -1;
    pthread_mutex_unlock(&bt->mu);
}

static void start_pair_window(TeleLinuxBt *bt, uint32_t timeout_sec) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return;
    if (!s->agent_registered) {
        if (s->call_method(s->bus, BLUEZ_SVC, "/org/bluez", "org.bluez.AgentManager1",
                           "RegisterAgent", NULL, NULL, "os", BT_AGENT_PATH, "DisplayYesNo") >= 0) {
            s->agent_registered = 1;
            (void)s->call_method(s->bus, BLUEZ_SVC, "/org/bluez", "org.bluez.AgentManager1",
                                 "RequestDefaultAgent", NULL, NULL, "o", BT_AGENT_PATH);
        }
    }
    int on = 1;
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "PairableTimeout", NULL, "u", timeout_sec);
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "DiscoverableTimeout", NULL, "u", timeout_sec);
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Pairable", NULL, "b", on);
    (void)s->set_property(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.Adapter1", "Discoverable", NULL, "b", on);
    pthread_mutex_lock(&bt->mu);
    bt->pair_window_active = 1;
    bt->pair_deadline_us = tele_linux_now_us() + (uint64_t)timeout_sec * 1000000ULL;
    pthread_mutex_unlock(&bt->mu);
}

static void emit_ble_notify(TeleLinuxBt *bt, const uint8_t frame[20]) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus || !s->ble_notify_active) return;
    sd_bus_message *sig = NULL;
    if (s->msg_new_signal(s->bus, &sig, BT_RX_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged") < 0)
        return;
    int ok = s->msg_append_basic(sig, 's', "org.bluez.GattCharacteristic1") >= 0 &&
             s->msg_open(sig, 'a', "{sv}") >= 0 &&
             s->msg_open(sig, 'e', "sv") >= 0 &&
             s->msg_append_basic(sig, 's', "Value") >= 0 &&
             s->msg_open(sig, 'v', "ay") >= 0 &&
             s->msg_append_array(sig, 'y', frame, 20) >= 0 &&
             s->msg_close(sig) >= 0 && s->msg_close(sig) >= 0 && s->msg_close(sig) >= 0 &&
             s->msg_open(sig, 'a', "s") >= 0 && s->msg_close(sig) >= 0;
    if (ok) (void)s->send(s->bus, sig, NULL);
    s->msg_unref(sig);
}

static void refresh_paired_flags(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return;
    uint8_t addrs[TELE_BT_MAX_PEERS][6];
    uint8_t used[TELE_BT_MAX_PEERS] = {0};
    pthread_mutex_lock(&bt->mu);
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i) {
        if (!bt->peers[i].used) continue;
        memcpy(addrs[i], bt->peers[i].cfg.bt_addr, 6);
        if (addrs[i][0] | addrs[i][1] | addrs[i][2] | addrs[i][3] | addrs[i][4] | addrs[i][5])
            used[i] = 1;
    }
    pthread_mutex_unlock(&bt->mu);
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i) {
        if (!used[i]) continue;
        char path[64];
        snprintf(path, sizeof(path), BLUEZ_ADAPTER "/dev_%02X_%02X_%02X_%02X_%02X_%02X",
                 addrs[i][0], addrs[i][1], addrs[i][2], addrs[i][3], addrs[i][4], addrs[i][5]);
        int paired = 0;
        if (s->get_prop_triv(s->bus, BLUEZ_SVC, path, "org.bluez.Device1", "Paired", NULL, 'b', &paired) >= 0) {
            pthread_mutex_lock(&bt->mu);
            if (bt->peers[i].used) bt->peers[i].stats.classic_paired = paired ? 1 : 0;
            pthread_mutex_unlock(&bt->mu);
        }
    }
}

int tele_linux_bt_dbus_init(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    s->lib = tele_open("libsystemd.so.0");
    if (!s->lib) return -1;
    if (!LOAD(s->lib, sd_bus_open_system, s->open_system) ||
        !LOAD(s->lib, sd_bus_flush_close_unref, s->flush_close_unref) ||
        !LOAD(s->lib, sd_bus_unref, s->unref) ||
        !LOAD(s->lib, sd_bus_add_fallback, s->add_fallback) ||
        !LOAD(s->lib, sd_bus_add_match, s->add_match) ||
        !LOAD(s->lib, sd_bus_slot_unref, s->slot_unref) ||
        !LOAD(s->lib, sd_bus_call_method, s->call_method) ||
        !LOAD(s->lib, sd_bus_call_method_async, s->call_method_async) ||
        !LOAD(s->lib, sd_bus_set_property, s->set_property) ||
        !LOAD(s->lib, sd_bus_get_property_string, s->get_prop_str) ||
        !LOAD(s->lib, sd_bus_get_property_trivial, s->get_prop_triv) ||
        !LOAD(s->lib, sd_bus_get_fd, s->get_fd) ||
        !LOAD(s->lib, sd_bus_get_events, s->get_events) ||
        !LOAD(s->lib, sd_bus_process, s->process) ||
        !LOAD(s->lib, sd_bus_send, s->send) ||
        !LOAD(s->lib, sd_bus_reply_method_return, s->reply_return) ||
        !LOAD(s->lib, sd_bus_reply_method_errorf, s->reply_errorf) ||
        !LOAD(s->lib, sd_bus_message_new_method_return, s->msg_new_return) ||
        !LOAD(s->lib, sd_bus_message_new_signal, s->msg_new_signal) ||
        !LOAD(s->lib, sd_bus_message_unref, s->msg_unref) ||
        !LOAD(s->lib, sd_bus_message_open_container, s->msg_open) ||
        !LOAD(s->lib, sd_bus_message_close_container, s->msg_close) ||
        !LOAD(s->lib, sd_bus_message_append_basic, s->msg_append_basic) ||
        !LOAD(s->lib, sd_bus_message_append_array, s->msg_append_array) ||
        !LOAD(s->lib, sd_bus_message_read_basic, s->msg_read_basic) ||
        !LOAD(s->lib, sd_bus_message_read_array, s->msg_read_array) ||
        !LOAD(s->lib, sd_bus_message_is_method_call, s->msg_is_call) ||
        !LOAD(s->lib, sd_bus_message_is_method_error, s->msg_is_error) ||
        !LOAD(s->lib, sd_bus_message_get_path, s->msg_get_path)) {
        tele_close(s->lib);
        s->lib = NULL;
        return -1;
    }
    if (s->open_system(&s->bus) < 0 || !s->bus) {
        tele_close(s->lib);
        s->lib = NULL;
        return -1;
    }
    (void)s->add_fallback(s->bus, &s->gatt_slot, BT_APP_PATH, gatt_handler, bt);
    (void)s->add_fallback(s->bus, &s->adv_slot, BT_ADV_PATH, adv_handler, bt);
    (void)s->add_fallback(s->bus, &s->agent_slot, BT_AGENT_PATH, agent_handler, bt);
    (void)s->add_match(
        s->bus, &s->owner_slot,
        "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',"
        "member='NameOwnerChanged',arg0='org.bluez'",
        bluez_owner_changed_handler, bt);

    /* Register GATT application & LE advertisement asynchronously so BlueZ callbacks do not deadlock. */
    register_bluez_objects(bt);
    return 0;
}

int tele_linux_bt_dbus_fd(TeleLinuxBt *bt, short *out_events) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return -1;
    int ev = s->get_events(s->bus);
    if (out_events) *out_events = (short)ev;
    return s->get_fd(s->bus);
}

void tele_linux_bt_dbus_tick(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) return;
    for (int i = 0; i < 64; ++i) {
        int r = s->process(s->bus, NULL);
        if (r <= 0) break;
    }
    uint8_t do_pair = 0, do_check = 0, expired = 0;
    uint32_t timeout_sec = 30;
    uint64_t now = tele_linux_now_us();
    pthread_mutex_lock(&bt->mu);
    if (bt->pair_req_pending) {
        do_pair = 1;
        bt->pair_req_pending = 0;
        timeout_sec = bt->pair_timeout_sec;
    }
    if (bt->pair_window_active && now >= bt->pair_deadline_us) expired = 1;
    if (bt->check_paired_pending) { do_check = 1; bt->check_paired_pending = 0; }
    pthread_mutex_unlock(&bt->mu);

    if (do_pair) start_pair_window(bt, timeout_sec);
    else if (expired) stop_pair_window(bt);
    if (do_check) refresh_paired_flags(bt);
    if (s->reregister_pending && now >= s->reregister_after_us) {
        s->reregister_pending = 0;
        register_bluez_objects(bt);
    }

    for (int i = 0; i < 16; ++i) {
        uint8_t frame[20];
        int have = 0;
        pthread_mutex_lock(&bt->mu);
        if (bt->notify_count) {
            memcpy(frame, bt->notify_ring[bt->notify_head], 20);
            bt->notify_head = (bt->notify_head + 1) % TELE_BT_NOTIFY_CAP;
            --bt->notify_count;
            have = 1;
        }
        pthread_mutex_unlock(&bt->mu);
        if (!have) break;
        emit_ble_notify(bt, frame);
    }
    for (int i = 0; i < 16; ++i) {
        if (s->process(s->bus, NULL) <= 0) break;
    }
}

void tele_linux_bt_dbus_shutdown(TeleLinuxBt *bt) {
    TeleLinuxSdBus *s = &bt->sd;
    if (!s->bus) {
        tele_close(s->lib);
        s->lib = NULL;
        return;
    }
    if (bt->pair_window_active || s->agent_registered) stop_pair_window(bt);
    if (s->adv_registered) {
        (void)s->call_method(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.LEAdvertisingManager1",
                             "UnregisterAdvertisement", NULL, NULL, "o", BT_ADV_PATH);
        s->adv_registered = 0;
    }
    if (s->gatt_registered) {
        (void)s->call_method(s->bus, BLUEZ_SVC, BLUEZ_ADAPTER, "org.bluez.GattManager1",
                             "UnregisterApplication", NULL, NULL, "o", BT_APP_PATH);
        s->gatt_registered = 0;
    }
    if (s->owner_slot) s->slot_unref(s->owner_slot);
    if (s->gatt_slot) s->slot_unref(s->gatt_slot);
    if (s->adv_slot) s->slot_unref(s->adv_slot);
    if (s->agent_slot) s->slot_unref(s->agent_slot);
    s->flush_close_unref(s->bus);
    s->bus = NULL;
    tele_close(s->lib);
    s->lib = NULL;
}
