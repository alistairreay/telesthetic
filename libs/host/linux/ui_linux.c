#define TELE_LINUX_DISPLAY
#include "host_linux_internal.h"
#include "edge_linux.h"
#include <poll.h>
#include <sys/timerfd.h>

void tele_linux_share_pump(TeleLinuxHost *h);

static const char item[] = "org.kde.StatusNotifierItem";
static const char path[] = "/StatusNotifierItem";
static const char watcher[] = "org.kde.StatusNotifierWatcher";

typedef struct DBusConnection Connection;
typedef struct DBusMessage Message;
typedef struct DBusError Error;

static void send_message(TeleLinuxHost *h, Message *message, const char *arg) {
    if (!message) return;
    unsigned (*append)(Message *, int, ...);
    unsigned (*send)(Connection *, Message *, uint32_t *);
    void (*unref)(Message *);
    if (!LOAD(h->dbus, dbus_message_unref, unref)) return;
    if (LOAD(h->dbus, dbus_connection_send, send) &&
        (!arg || (LOAD(h->dbus, dbus_message_append_args, append) &&
                  append(message, 's', &arg, 0)))) send(h->connection, message, NULL);
    unref(message);
}

static void dispatch(TeleLinuxHost *h) {
    unsigned (*pump)(Connection *, int);
    if (h->connection && LOAD(h->dbus, dbus_connection_read_write_dispatch, pump))
        pump(h->connection, 0);
    tele_linux_share_pump(h);
}

typedef struct {
    int complete, visible, away;
    unsigned connected;
    char name[65];
} TrayState;

typedef struct {
    uint32_t handle;
    TrayState state;
    uint8_t tray_visible;
    uint32_t tooltip_updates;
    uint8_t setup_completed, onboarding_pending, onboarding_hint_sent;
    char tooltip_hint[160];
} Onboarding;

static pthread_mutex_t onboarding_mu = PTHREAD_MUTEX_INITIALIZER;
static Onboarding onboarding[16];

int tele_linux_ui_onboarding_state(uint32_t host, uint8_t *out_pending, uint8_t *out_hint_sent,
                                   char *out_tip, size_t tip_cap) {
    pthread_mutex_lock(&onboarding_mu);
    Onboarding *slot = &onboarding[host % COUNT(onboarding)];
    int found = host && slot->handle == host;
    if (found) {
        if (out_pending) *out_pending = slot->onboarding_pending;
        if (out_hint_sent) *out_hint_sent = slot->onboarding_hint_sent;
        if (out_tip && tip_cap) snprintf(out_tip, tip_cap, "%s", slot->tooltip_hint);
    }
    pthread_mutex_unlock(&onboarding_mu);
    return found;
}

int tele_linux_ui_tray_state(uint32_t host, uint8_t *out_visible, uint32_t *out_tip_updates,
                             char *out_tip, size_t tip_cap) {
    pthread_mutex_lock(&onboarding_mu);
    Onboarding *slot = &onboarding[host % COUNT(onboarding)];
    int found = host && slot->handle == host;
    if (found) {
        if (out_visible) *out_visible = slot->tray_visible;
        if (out_tip_updates) *out_tip_updates = slot->tooltip_updates;
        if (out_tip && tip_cap) snprintf(out_tip, tip_cap, "%s", slot->tooltip_hint);
    }
    pthread_mutex_unlock(&onboarding_mu);
    return found;
}

// The host owns a NUL-terminated copy. Scan only direct members of state and peers.
static const char *spaces(const char *p) {
    return p + strspn(p, " \r\n\t");
}

static int hex_quad(const char *p, unsigned *value) {
    *value = 0;
    for (int i = 0; i < 4; ++i) {
        unsigned c = (unsigned char)p[i];
        if (c >= '0' && c <= '9') c -= '0';
        else if ((c | 32) >= 'a' && (c | 32) <= 'f') c = (c | 32) - 'a' + 10;
        else return 0;
        *value = *value * 16 + c;
    }
    return 1;
}

static const char *read_string(const char *p, char out[65]) {
    size_t used = 0;
    ++p;
    while (*p && *p != '"') {
        const char *bytes = p++;
        char decoded[4];
        size_t n = 1;
        if (*bytes == '\\') {
            if (!*p) return NULL;
            if (*p != 'u') {
                static const char escapes[] = "\"\\/bfnrt";
                const char *escape = strchr(escapes, *p++);
                if (!escape) return NULL;
                bytes = &"\"\\/\b\f\n\r\t"[escape - escapes];
            } else {
                unsigned cp;
                if (!hex_quad(++p, &cp)) return NULL;
                p += 4;
                if (cp >= 0xd800 && cp <= 0xdbff) {
                    unsigned low;
                    if (strncmp(p, "\\u", 2) || !hex_quad(p+2, &low) ||
                        low < 0xdc00 || low > 0xdfff) return NULL;
                    cp = 0x10000 + (cp - 0xd800)*1024 + low - 0xdc00;
                    p += 6;
                } else if (cp >= 0xdc00 && cp <= 0xdfff) return NULL;
                n = cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4;
                for (size_t i = n-1; i; --i) {
                    decoded[i] = (char)(0x80 | (cp & 63));
                    cp >>= 6;
                }
                decoded[0] = (char)(cp | (n == 1 ? 0 : n == 2 ? 0xc0 : n == 3 ? 0xe0 : 0xf0));
                bytes = decoded;
            }
        } else {
            while (((unsigned char)*p & 0xc0) == 0x80) ++p;
            n = (size_t)(p - bytes);
        }
        if (out && used + n <= 64) memcpy(out + used, bytes, n);
        else if (out) { out[used] = 0; out = NULL; }
        used += n;
    }
    if (out) out[used] = 0;
    return *p ? p+1 : NULL;
}

static const char *skip_value(const char *p) {
    if (*p != '{' && *p != '[' && *p != '"') {
        size_t n = strcspn(p, ",}] \r\n\t");
        return n ? p+n : NULL;
    }
    unsigned depth = 0;
    do {
        if (!*p) return NULL;
        if (*p == '"') {
            p = read_string(p, NULL);
            if (!p) return NULL;
        } else {
            if (*p == '{' || *p == '[') ++depth;
            if (*p == '}' || *p == ']') --depth;
            ++p;
        }
    } while (depth);
    return p;
}

static const char *read_peers(const char *p, TrayState *state);

static const char *read_object(const char *p, TrayState *state, int peer) {
    int local = 0, online = 0;
    p = spaces(p+1);
    while (*p != '}') {
        char key[65];
        if (*p != '"' || !(p = read_string(p, key))) return NULL;
        p = spaces(p);
        if (*p != ':') return NULL;
        p = spaces(p+1);
        if (!peer && !strcmp(key, "peers") && *p == '[') {
            p = read_peers(p, state);
        } else if (!peer && !strcmp(key, "device_name") && *p == '"') {
            p = read_string(p, state->name);
        } else {
            const char *end = skip_value(p);
            if (!end) return NULL;
            int yes = end-p == 4 && !memcmp(p, "true", 4);
            if (yes || (end-p == 5 && !memcmp(p, "false", 5))) {
                if (peer) {
                    if (!strcmp(key, "is_local")) local = yes;
                    if (!strcmp(key, "online")) online = yes;
                } else if (!strcmp(key, "setup_completed")) state->complete = yes;
                else if (!strcmp(key, "show_menubar_icon")) state->visible = yes;
                else if (!strcmp(key, "away") || !strcmp(key, "away_mode")) state->away |= yes;
            }
            p = end;
        }
        if (!p) return NULL;
        p = spaces(p);
        if (*p == '}') break;
        if (*p != ',') return NULL;
        p = spaces(p+1);
    }
    if (peer && online && !local) ++state->connected;
    return p+1;
}

static const char *read_peers(const char *p, TrayState *state) {
    p = spaces(p+1);
    while (*p != ']') {
        p = *p == '{' ? read_object(p, state, 1) : skip_value(p);
        if (!p) return NULL;
        p = spaces(p);
        if (*p == ']') break;
        if (*p != ',') return NULL;
        p = spaces(p+1);
    }
    return p+1;
}

static void sni_register(TeleLinuxHost *h);
static void sni_unregister(TeleLinuxHost *h);

static void update_tray(TeleLinuxHost *h, const TrayState *json, uint32_t action, int action_flag) {
    pthread_mutex_lock(&onboarding_mu);
    Onboarding *slot = &onboarding[h->handle % COUNT(onboarding)];
    if (slot->handle != h->handle) {
        pthread_mutex_unlock(&onboarding_mu);
        return;
    }
    int was_visible = slot->tray_visible;
    int was_complete = slot->setup_completed;
    if (json) {
        slot->state = *json;
        if (json->complete >= 0) slot->setup_completed = json->complete;
        slot->tray_visible = json->visible;
    }
    if (action == TELE_UI_ACT_COMPLETE_SETUP) slot->setup_completed = 1;
    if (action == TELE_UI_ACT_TOGGLE_MENUBAR) slot->tray_visible = action_flag ? 1 : 0;
    int visible = slot->tray_visible;
    int complete = slot->setup_completed;
    slot->onboarding_pending = !complete;
    char tip[160];
    const TrayState *s = &slot->state;
    if (!complete) strcpy(tip, "Telesthetic · Finish first-run setup");
    else if (s->away) strcpy(tip, "Telesthetic · Away Mode");
    else if (s->connected == 1) strcpy(tip, "Telesthetic · 1 device connected");
    else if (s->connected > 1)
        snprintf(tip, sizeof tip, "Telesthetic · %u devices connected", s->connected);
    else if (*s->name) snprintf(tip, sizeof tip, "Telesthetic · %s · Ready", s->name);
    else strcpy(tip, "Telesthetic · Ready");

    int tip_changed = strcmp(tip, slot->tooltip_hint) != 0;
    int status_changed = !*slot->tooltip_hint || was_visible != visible || was_complete != complete;
    if (tip_changed) {
        strcpy(slot->tooltip_hint, tip);
        ++slot->tooltip_updates;
    }
    pthread_mutex_unlock(&onboarding_mu);

    if (visible && !was_visible && !h->headless && h->dbus && !h->connection) sni_register(h);
    if (!h->connection || (!visible && !was_visible)) return;
    Message *(*signal_new)(const char *, const char *, const char *);
    if ((status_changed || tip_changed) && LOAD(h->dbus, dbus_message_new_signal, signal_new)) {
        if (status_changed) {
            const char *status = !visible ? "Passive" : complete ? "Active" : "NeedsAttention";
            send_message(h, signal_new(path, item, "NewStatus"), status);
            if (visible && !complete) {
                pthread_mutex_lock(&onboarding_mu);
                if (slot->handle == h->handle) slot->onboarding_hint_sent = 1;
                pthread_mutex_unlock(&onboarding_mu);
            }
        }
        if (visible && tip_changed) send_message(h, signal_new(path, item, "NewToolTip"), NULL);
        dispatch(h);
    }
    if (!visible) sni_unregister(h);
}

static void sni_unregister(TeleLinuxHost *h) {
    if (!h->connection) return;
    void (*release)(Connection *);
    if (LOAD(h->dbus, dbus_connection_flush, release)) release(h->connection);
    if (LOAD(h->dbus, dbus_connection_close, release)) release(h->connection);
    if (LOAD(h->dbus, dbus_connection_unref, release)) release(h->connection);
    h->connection = NULL;
    h->caps &= ~TELE_CAP_NATIVE_TRAY;
}

void tele_linux_ui_init(TeleLinuxHost *h) {
    pthread_mutex_lock(&onboarding_mu);
    onboarding[h->handle % COUNT(onboarding)] = (Onboarding){.handle=h->handle, .tray_visible=1};
    pthread_mutex_unlock(&onboarding_mu);
    h->pump_timer_fd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    sni_register(h);
}

static void sni_register(TeleLinuxHost *h) {
    /* host_linux.c loads libdbus only for a desktop with a session bus. */
    void *lib = h->dbus;
    if (h->headless || !lib) return;
    Connection *(*connect_bus)(int, Error *);
    void (*exit_on_disconnect)(Connection *, unsigned);
    int (*request_name)(Connection *, const char *, unsigned, Error *);
    Message *(*call)(const char *, const char *, const char *, const char *);
    void (*no_reply)(Message *, unsigned);
    void (*release)(Connection *);
    void (*unref)(Message *);
    if (!LOAD(lib, dbus_bus_get_private, connect_bus) ||
        !LOAD(lib, dbus_connection_set_exit_on_disconnect, exit_on_disconnect) ||
        !LOAD(lib, dbus_bus_request_name, request_name) ||
        !LOAD(lib, dbus_message_new_method_call, call) ||
        !LOAD(lib, dbus_message_set_no_reply, no_reply) ||
        !LOAD(lib, dbus_connection_close, release) ||
        !LOAD(lib, dbus_connection_unref, release) ||
        !LOAD(lib, dbus_message_unref, unref)) return;
    h->connection = connect_bus(0, NULL);
    if (!h->connection) return;
    exit_on_disconnect(h->connection, 0);
    char name[96];
    snprintf(name, sizeof(name), "%s-%ld-%" PRIu32, item, (long)getpid(), h->handle);
    if (request_name(h->connection, name, 4, NULL) != 1) {
        sni_unregister(h);
        return;
    }
    Message *m = call(watcher, "/StatusNotifierWatcher", watcher, "RegisterStatusNotifierItem");
    if (!m) {
        sni_unregister(h);
        return;
    }
    no_reply(m, 1);
    send_message(h, m, path);
    dispatch(h);
    h->caps |= TELE_CAP_NATIVE_TRAY;
}

void tele_linux_ui_shutdown(TeleLinuxHost *h) {
    stop_edges(h);
    pthread_mutex_lock(&onboarding_mu);
    Onboarding *slot = &onboarding[h->handle % COUNT(onboarding)];
    if (slot->handle == h->handle) *slot = (Onboarding){0};
    pthread_mutex_unlock(&onboarding_mu);
    if (h->pump_timer_fd >= 0) close(h->pump_timer_fd);
    sni_unregister(h);
    free(h->state_json);
}

int32_t tele_host_ui_update_state_json(uint32_t host, const uint8_t *json, size_t n) {
    if ((!json && n) || n > 16*1024*1024) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    if (n+1 > h->state_json_cap) {
        char *p = realloc(h->state_json, n+1);
        if (!p) {
            tele_linux_host_unlock(h);
            return TELE_HOST_ERR_IO;
        }
        h->state_json = p;
        h->state_json_cap = n+1;
    }
    if (n) memcpy(h->state_json, json, n);
    h->state_json[n] = 0;
    h->state_json_len = n;
    TrayState state = {.complete=-1, .visible=1};
    const char *root = spaces(h->state_json);
    const char *end = *root == '{' ? read_object(root, &state, 0) : NULL;
    if (end && !*spaces(end)) update_tray(h, &state, TELE_UI_ACT_NONE, 0);
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_host_ui_set_edge_style(uint32_t host, uint32_t style) {
    if (style > 5) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    h->edge_style = style;
    submit_edges(h);
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_host_ui_show_edge_glow(uint32_t host, uint32_t mask, float intensity) {
    return tele_host_ui_show_edge_indicator(host, mask, intensity, 0.5f, 0.0f);
}

int32_t tele_host_ui_show_edge_indicator(uint32_t host, uint32_t mask, float intensity,
                                         float pos_norm, float proximity) {
    if (!isfinite(intensity) || !isfinite(pos_norm) || !isfinite(proximity)) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    h->glow_edge_mask = intensity > 0 ? mask & 15 : 0;
    h->glow_intensity = h->glow_edge_mask ? fminf(1, intensity) : 0;
    h->glow_pos_norm = fminf(1, fmaxf(0, pos_norm));
    h->glow_proximity = fminf(1, fmaxf(0, proximity));
    submit_edges(h);
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

/* tele_linux_ui_push_action in host_linux.c writes the other end of this FIFO. */
int32_t tele_host_ui_poll_action(uint32_t host, TeleHostUiAction *out) {
    if (!out) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int ready = h->action_count != 0;
    if (ready) {
        *out = h->action_ring[h->action_head];
        h->action_head = (h->action_head+1) % COUNT(h->action_ring);
        --h->action_count;
        if (out->kind == TELE_UI_ACT_COMPLETE_SETUP || out->kind == TELE_UI_ACT_TOGGLE_MENUBAR)
            update_tray(h, NULL, out->kind, out->flags != 0);
    } else *out = (TeleHostUiAction){.kind=TELE_UI_ACT_NONE};
    tele_linux_host_unlock(h);
    return ready;
}

int32_t tele_linux_ui_push_text_action(uint32_t host, const TeleHostUiAction *meta,
                                       const uint8_t *utf8, size_t len) {
    if (!meta || !utf8 || !len || len > 1024) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    if (h->text_action_count == COUNT(h->text_action_meta)) {
        tele_linux_host_unlock(h);
        return TELE_HOST_ERR_BUSY;
    }
    size_t i = h->text_action_tail;
    h->text_action_meta[i] = *meta;
    memcpy(h->text_action_buf[i], utf8, len);
    h->text_action_len[i] = len;
    h->text_action_tail = (i+1) % COUNT(h->text_action_meta);
    ++h->text_action_count;
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_host_ui_poll_text(uint32_t host, TeleHostUiAction *out_meta,
                               uint8_t *out_utf8, size_t out_cap) {
    if (!out_meta || !out_utf8 || !out_cap) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int32_t result = 0;
    if (!h->text_action_count) {
        *out_meta = (TeleHostUiAction){.kind=TELE_UI_ACT_NONE};
    } else {
        size_t i = h->text_action_head;
        size_t len = h->text_action_len[i];
        if (len > out_cap) result = TELE_HOST_ERR_ARG;
        else {
            *out_meta = h->text_action_meta[i];
            memcpy(out_utf8, h->text_action_buf[i], len);
            h->text_action_head = (i+1) % COUNT(h->text_action_meta);
            --h->text_action_count;
            result = (int32_t)len;
        }
    }
    tele_linux_host_unlock(h);
    return result;
}

int32_t tele_host_ui_pump(uint32_t host, uint32_t timeout_ms) {
    if (timeout_ms > 60000) timeout_ms = 60000;
    uint64_t end = tele_linux_now_us() + (uint64_t)timeout_ms*1000;
    for (;;) {
        TeleLinuxHost *h = tele_linux_host_lock(host);
        if (!h) return TELE_HOST_ERR_ARG;
        dispatch(h);
        uint64_t now = tele_linux_now_us();
        if (h->action_count || h->text_action_count || now >= end) {
            tele_linux_host_unlock(h);
            return TELE_HOST_OK;
        }
        /* The producer has no wake fd. Recheck the queue at least every 10 ms.
           Duplicate the timer so shutdown can proceed while poll is asleep. */
        uint64_t us = end-now;
        if (us > 10000) us = 10000;
        int fd = h->pump_timer_fd < 0 ? -1 : fcntl(h->pump_timer_fd, F_DUPFD_CLOEXEC, 3);
        struct itimerspec timer = {.it_value.tv_nsec=(long)us*1000};
        if (fd >= 0 && timerfd_settime(fd, 0, &timer, NULL)) {
            close(fd);
            fd = -1;
        }
        tele_linux_host_unlock(h);
        struct pollfd p = {.fd=fd, .events=POLLIN};
        int rc = poll(&p, 1, (int)((us+999)/1000));
        if (fd >= 0) {
            uint64_t ticks;
            if (rc > 0 && (p.revents & POLLIN)) {
                ssize_t bytes = read(fd, &ticks, sizeof(ticks));
                (void)bytes;
            }
            close(fd);
        }
    }
}
