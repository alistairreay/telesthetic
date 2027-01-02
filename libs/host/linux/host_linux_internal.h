#ifndef TELE_HOST_LINUX_INTERNAL_H
#define TELE_HOST_LINUX_INTERNAL_H

#include "../include/telesthetic_host.h"
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define LOAD(dl, name, fn) tele_linux_dlsym_fn(dl, #name, &(fn))

typedef enum {
    TELE_SESSION_HEADLESS, TELE_SESSION_WAYLAND, TELE_SESSION_HYPRLAND, TELE_SESSION_X11
} TeleLinuxSessionKind;

typedef struct _XDisplay Display;
typedef unsigned long Xid;
typedef struct _XImage XImage;
typedef struct _XGC *GC;
typedef struct {
    int type;
    unsigned long serial;
    int send_event;
    Display *display;
    int extension, evtype;
    unsigned cookie;
    void *data;
} XCookie;
typedef union _XEvent { int type; XCookie cookie; long pad[24]; } XEvent;
typedef struct { int deviceid, mask_len; unsigned char *mask; } XIEventMask;
typedef struct {
    void *lib, *xtst, *xi, *randr, *ext, *composite;
    Display *d;
    Xid root;
    int opcode;
    int (*close)(Display *);
    int (*flush)(Display *);
    int (*pending)(Display *);
    int (*next)(Display *, XEvent *);
    int (*cookie)(Display *, XCookie *);
    void (*release)(Display *, XCookie *);
    int (*select_events)(Display *, Xid, XIEventMask *, int);
    int (*key)(Display *, unsigned, int, unsigned long);
    int (*button)(Display *, unsigned, int, unsigned long);
    int (*motion)(Display *, int, int, int, unsigned long);
    int (*relative)(Display *, int, int, unsigned long);
    int (*warp)(Display *, Xid, Xid, int, int, unsigned, unsigned, int, int);
    Xid (*atom)(Display *, const char *, int);
    int (*property)(Display *, Xid, Xid, long, long, int, Xid, Xid *, int *,
                    unsigned long *, unsigned long *, unsigned char **);
    int (*geometry)(Display *, Xid, Xid *, int *, int *, unsigned *, unsigned *, unsigned *, unsigned *);
    int (*move)(Display *, Xid, int, int);
    int (*fetch_name)(Display *, Xid, char **);
    int (*free)(void *);
} TeleX11;

typedef struct {
    uint32_t id, target_id, fps, bitrate_kbps, preferred_codec, active_codec;
    uint8_t is_window, idr_requested;
    uint64_t frame_seq, last_frame_us;
    uint32_t width, height;
    int32_t x, y;
    int v4l2_fd;
    void *va_handle;
    uint8_t *capture_buf;
    size_t capture_cap;
    Xid drawable;
} TeleLinuxStream;

typedef struct {
    uint32_t id;
    uint8_t borderless, fullscreen;
    int32_t x, y;
    uint32_t width, height;
    char title[128];
    uint8_t *bgra_buf;
    size_t bgra_cap;
    uint32_t surface_w, surface_h;
    uint64_t frames_presented, last_pts_us;
    uint32_t last_codec;
    Xid window;
    void *wl_surface, *wl_window;
} TeleLinuxViewer;

typedef struct {
    TeleHostDisplayInfo info;
    char name[48];
} TeleLinuxOutput;

typedef struct TeleLinuxHost {
    pthread_mutex_t mu;
    uint32_t handle;
    uint8_t active, headless;
    TeleLinuxSessionKind session;
    uint32_t caps, next_id;
    uint64_t clipboard_gen;
    uint8_t capture_active, uinput_ready, xi_active, input_suppressed, has_iio;
    int32_t barrier_edge_mask;
    int evdev[32], inotify_fd, uinput_fd;
    TeleX11 x11;
    TeleHostInputEvent ring[512];
    size_t head, tail, count;
    uint64_t pressed_keys[16];
    uint32_t pressed_buttons, captured_buttons, captured_modifiers;
    int32_t cursor_x, cursor_y, last_abs_x, last_abs_y;
    int64_t scroll_v_acc, scroll_h_acc;
    int32_t scroll_v_detent, scroll_h_detent;
    uint8_t cursor_visible, abs_seeded;
    int32_t display_x, display_y;
    uint32_t display_w, display_h;
    TeleHostWindowInfo parked[16], drag;
    struct { uint32_t id; char address[32]; int workspace; } hypr_windows[32];

    TeleLinuxOutput virtuals[8];
    TeleLinuxStream streams[8];
    TeleLinuxViewer viewers[8];
    void *wayland, *va, *pipewire;
    uint8_t has_shm, has_composite, has_screencopy, has_m2m, has_pipewire;
    char iio_root[256];
    int accel_evdev_fd;
    void *alsa, *pulse;
    struct _snd_pcm *pcm_in, *pcm_out;
    struct pa_simple *pulse_in, *pulse_out;
    int (*pcm_open)(struct _snd_pcm **, const char *, int, int);
    int (*pcm_close)(struct _snd_pcm *);
    long (*pcm_readi)(struct _snd_pcm *, void *, unsigned long);
    long (*pcm_writei)(struct _snd_pcm *, const void *, unsigned long);
    int (*pcm_params)(struct _snd_pcm *, int, int, unsigned, unsigned, int, unsigned);
    int (*pcm_prepare)(struct _snd_pcm *);
    int (*pcm_recover)(struct _snd_pcm *, int, int);
    int (*pulse_read)(struct pa_simple *, void *, size_t, int *);
    int (*pulse_write)(struct pa_simple *, const void *, size_t, int *);
    void (*pulse_free)(struct pa_simple *);

    struct {
        uint32_t format;
        uint8_t *data;
        size_t data_len, data_cap;
        uint8_t marker[128];
        size_t marker_len;
        uint8_t is_private;
        uint64_t change_count;
    } clipboard;
    uint8_t *paths;
    size_t paths_len, paths_cap;
    uint8_t drag_active;
    int32_t drag_x, drag_y;
    void *clip_x11, *clip_display;
    Xid clip_window, clip_atoms[12];

    void *dbus, *connection;
    void *bt;
    char *state_json;
    size_t state_json_len, state_json_cap;
    struct EdgeWorker *edge_worker;
    uint32_t glow_edge_mask, edge_style;
    float glow_intensity;
    float glow_pos_norm;
    float glow_proximity;
    int pump_timer_fd;
    TeleHostUiAction action_ring[64];
    size_t action_head, action_tail, action_count;
    TeleHostUiAction text_action_meta[16];
    char text_action_buf[16][1024];
    size_t text_action_len[16];
    size_t text_action_head, text_action_tail, text_action_count;
} TeleLinuxHost;

uint64_t tele_linux_now_us(void);
TeleLinuxHost *tele_linux_host_lock(uint32_t handle);
void tele_linux_host_unlock(TeleLinuxHost *h);
int tele_linux_hypr_ipc(const char *cmd, char *out_buf, size_t out_cap);
int tele_linux_dlsym_fn(void *dl, const char *sym, void *out_fn_ptr);
void tele_linux_blit_rgba_to_bgra(uint8_t *, size_t, const uint8_t *, size_t, uint32_t, uint32_t);
int32_t tele_linux_ui_push_text_action(uint32_t host, const TeleHostUiAction *meta,
                                       const uint8_t *utf8, size_t len);
int tele_linux_ui_tray_state(uint32_t host, uint8_t *out_visible, uint32_t *out_tip_updates,
                             char *out_tip, size_t tip_cap);
int32_t tele_linux_ui_push_action(uint32_t host, const TeleHostUiAction *action);
void tele_linux_input_init(TeleLinuxHost *);
void tele_linux_input_shutdown(TeleLinuxHost *);
void tele_linux_display_init(TeleLinuxHost *);
void tele_linux_display_shutdown(TeleLinuxHost *);
void tele_linux_audio_sensor_init(TeleLinuxHost *);
void tele_linux_audio_sensor_shutdown(TeleLinuxHost *);
void tele_linux_share_init(TeleLinuxHost *);
void tele_linux_share_shutdown(TeleLinuxHost *);
void tele_linux_ui_init(TeleLinuxHost *);
void tele_linux_ui_shutdown(TeleLinuxHost *);
void tele_linux_bt_init(TeleLinuxHost *);
void tele_linux_bt_shutdown(TeleLinuxHost *);

static inline void *tele_open(const char *name) {
    return dlopen(name, RTLD_NOW | RTLD_LOCAL);
}
static inline void tele_close(void *lib) {
    if (lib) dlclose(lib);
}
static inline const char *tele_env(const char *name) {
    const char *s = getenv(name);
    return s && *s ? s : NULL;
}
static inline const char *tele_field(const char *json, const char *key) {
    const char *p = strstr(json, key);
    if (!p || !(p = strchr(p + strlen(key), ':'))) return "";
    return p + 1 + strspn(p + 1, " \t\r\n");
}

#ifdef TELE_LINUX_DISPLAY
/* Wayland core ABI and the v1 subset of xdg-shell used by the viewer.
 * Each viewer owns its event queue via a dedicated display connection. */
typedef struct wl_proxy WProxy;
typedef struct wl_display WDisplay;
typedef struct wl_interface WInterface;
typedef struct wl_message {
    const char *name, *signature;
    const WInterface **types;
} WMessage;
struct wl_interface {
    const char *name;
    int version, method_count;
    const WMessage *methods;
    int event_count;
    const WMessage *events;
};
typedef union wl_argument {
    int32_t i;
    uint32_t u;
    const char *s;
    void *object;
} WArg;
typedef int (*WDispatch)(const void *, void *, uint32_t, const WMessage *, WArg *);
typedef struct {
    WDisplay *display;
    WProxy *registry, *compositor, *shm, *shell, *surface, *role, *top;
    const WInterface *compositor_type, *shm_type, *surface_type, *pool_type, *buffer_type;
    WProxy *(*send)(WProxy *, uint32_t, const WInterface *, uint32_t, uint32_t, ...);
    int (*listen)(WProxy *, WDispatch, const void *, void *);
    int (*roundtrip)(WDisplay *);
    void (*disconnect)(WDisplay *);
    void (*destroy)(WProxy *);
    int configured, closed, screencopy;
    uint32_t layer_shell;
    TeleLinuxViewer *viewer;
} TeleWayland;

static const WInterface tele_top_type;
static const WInterface tele_role_type;
static const WInterface *tele_wl_null_types[] = { NULL, NULL, NULL, NULL };
static const WInterface *tele_wl_new_top_types[] = { &tele_top_type };
static const WInterface *tele_wl_new_role_types[] = { &tele_role_type, NULL };

static const WInterface tele_top_type = {
    "xdg_toplevel", 1, 13, (const WMessage[]){
        {"destroy","",tele_wl_null_types}, {"set_parent","?o",tele_wl_null_types},
        {"set_title","s",tele_wl_null_types}, {"set_app_id","s",tele_wl_null_types},
        {"show_window_menu","ouii",tele_wl_null_types}, {"move","ou",tele_wl_null_types},
        {"resize","ouu",tele_wl_null_types}, {"set_max_size","ii",tele_wl_null_types},
        {"set_min_size","ii",tele_wl_null_types}, {"set_maximized","",tele_wl_null_types},
        {"unset_maximized","",tele_wl_null_types}, {"set_fullscreen","?o",tele_wl_null_types},
        {"unset_fullscreen","",tele_wl_null_types}},
    2, (const WMessage[]){{"configure","iia",tele_wl_null_types}, {"close","",tele_wl_null_types}}
};
static const WInterface tele_role_type = {
    "xdg_surface", 1, 5, (const WMessage[]){
        {"destroy","",tele_wl_null_types}, {"get_toplevel","n",tele_wl_new_top_types},
        {"get_popup","n?oo",tele_wl_null_types}, {"set_window_geometry","iiii",tele_wl_null_types},
        {"ack_configure","u",tele_wl_null_types}},
    1, (const WMessage[]){{"configure","u",tele_wl_null_types}}
};
static const WInterface tele_shell_type = {
    "xdg_wm_base", 1, 4, (const WMessage[]){
        {"destroy","",tele_wl_null_types}, {"create_positioner","n",tele_wl_null_types},
        {"get_xdg_surface","no",tele_wl_new_role_types}, {"pong","u",tele_wl_null_types}},
    1, (const WMessage[]){{"ping","u",tele_wl_null_types}}
};

static inline int tele_wl_dispatch(const void *context, void *proxy, uint32_t op,
                                   const WMessage *message, WArg *args) {
    (void)message;
    TeleWayland *w = (TeleWayland *)context;
    if (proxy == w->registry && !op) {
        const char *name = args[1].s;
        const WInterface *type = NULL;
        WProxy **slot = NULL;
        if (!strcmp(name, "zwlr_layer_shell_v1")) w->layer_shell = args[0].u;
        if (!strcmp(name, "zwlr_screencopy_manager_v1")) w->screencopy = 1;
        if (!strcmp(name, "wl_compositor")) {
            type = w->compositor_type;
            slot = &w->compositor;
        } else if (!strcmp(name, "wl_shm")) {
            type = w->shm_type;
            slot = &w->shm;
        } else if (!strcmp(name, "xdg_wm_base")) {
            type = &tele_shell_type;
            slot = &w->shell;
        }
        if (slot && !*slot) {
            *slot = w->send(w->registry, 0, type, 1, 0, args[0].u, name, 1u, NULL);
            if (*slot == w->shell && w->shell)
                w->listen(w->shell, tele_wl_dispatch, w, NULL);
        }
    } else if (proxy == w->shell) {
        w->send(w->shell, 3, NULL, 1, 0, args[0].u);
    } else if (proxy == w->role) {
        w->send(w->role, 4, NULL, 1, 0, args[0].u);
        w->configured = 1;
    } else if (proxy == w->top && op == 1) w->closed = 1;
    else if (proxy == w->top && !op && args[0].i > 0 && args[1].i > 0 &&
             args[0].i <= 16384 && args[1].i <= 16384 && args[0].i*args[1].i <= 33554432) {
        w->viewer->width = args[0].i;
        w->viewer->height = args[1].i;
    }
    return 0;
}

static inline void tele_wl_close(TeleWayland *w) {
    if (!w) return;
    if (w->display) {
        WProxy *objects[] = {w->top,w->role,w->surface,w->shell,w->shm,w->compositor,w->registry};
        for (size_t i = 0; i < COUNT(objects); ++i)
            if (objects[i]) w->destroy(objects[i]);
        w->disconnect(w->display);
    }
    free(w);
}

static inline TeleWayland *tele_wl_connect(void *dl) {
    WDisplay *(*connect_display)(const char *);
    if (!dl) return NULL;
    TeleWayland *w = calloc(1, sizeof(*w));
    if (!w) return NULL;
    const WInterface *registry = dlsym(dl, "wl_registry_interface");
    w->compositor_type = dlsym(dl, "wl_compositor_interface");
    w->shm_type = dlsym(dl, "wl_shm_interface");
    w->surface_type = dlsym(dl, "wl_surface_interface");
    w->pool_type = dlsym(dl, "wl_shm_pool_interface");
    w->buffer_type = dlsym(dl, "wl_buffer_interface");
    if (registry && w->compositor_type && w->shm_type && w->surface_type && w->pool_type &&
        w->buffer_type && LOAD(dl, wl_display_connect, connect_display) &&
        LOAD(dl, wl_display_disconnect, w->disconnect) && LOAD(dl, wl_display_roundtrip, w->roundtrip) &&
        LOAD(dl, wl_proxy_marshal_flags, w->send) && LOAD(dl, wl_proxy_add_dispatcher, w->listen) &&
        LOAD(dl, wl_proxy_destroy, w->destroy) && (w->display = connect_display(NULL))) {
        w->registry = w->send((WProxy *)w->display, 1, registry, 1, 0, NULL);
        if (w->registry && !w->listen(w->registry, tele_wl_dispatch, w, NULL) &&
            w->roundtrip(w->display) >= 0) return w;
    }
    tele_wl_close(w);
    return NULL;
}

static inline int tele_wl_open(void *dl, TeleLinuxViewer *v) {
    TeleWayland *w = tele_wl_connect(dl);
    if (!w || !w->shm || !w->shell || !w->compositor) goto fail;
    w->viewer = v;
    w->surface = w->send(w->compositor, 0, w->surface_type, 1, 0, NULL);
    if (!w->surface) goto fail;
    w->role = w->send(w->shell, 2, &tele_role_type, 1, 0, NULL, w->surface);
    if (!w->role || w->listen(w->role, tele_wl_dispatch, w, NULL)) goto fail;
    w->top = w->send(w->role, 1, &tele_top_type, 1, 0, NULL);
    if (!w->top || w->listen(w->top, tele_wl_dispatch, w, NULL)) goto fail;
    w->send(w->top, 2, NULL, 1, 0, v->title);
    if (v->fullscreen) w->send(w->top, 11, NULL, 1, 0, NULL);
    w->send(w->surface, 6, NULL, 1, 0);
    if (w->roundtrip(w->display) < 0 || !w->configured || w->closed) goto fail;
    v->wl_window = w;
    v->wl_surface = w->surface;
    return 1;
fail:
    tele_wl_close(w);
    return 0;
}

/* The compositor retains the backing store after buffer destruction.
 * Never reuse its pages while the compositor may still be reading them. */
static inline int tele_wl_paint_format(TeleLinuxViewer *v, unsigned format) {
    TeleWayland *w = v->wl_window;
    if (w->closed) return 0;
    int fd = memfd_create("telesthetic", MFD_CLOEXEC);
    if (fd < 0) return 0;
    int width = v->width, height = v->height, bytes = width*height*4;
    int ok = 0;
    if (!ftruncate(fd, bytes)) {
        void *map = mmap(NULL, bytes, PROT_WRITE, MAP_SHARED, fd, 0);
        if (map != MAP_FAILED) {
            if (v->surface_w == v->width && v->surface_h == v->height) {
                memcpy(map, v->bgra_buf, bytes);
            } else {
                uint8_t *dst = map;
                for (unsigned y = 0; y < v->height; ++y) {
                    unsigned row = y*v->surface_h/v->height;
                    for (unsigned x = 0; x < v->width; ++x) {
                        unsigned col = x*v->surface_w/v->width;
                        memcpy(dst, v->bgra_buf + 4*(row*v->surface_w+col), 4);
                        dst += 4;
                    }
                }
            }
            munmap(map, bytes);
            WProxy *pool = w->send(w->shm, 0, w->pool_type, 1, 0, NULL, fd, bytes);
            if (pool) {
                WProxy *buffer = w->send(pool, 0, w->buffer_type, 1, 0, NULL, 0,
                                         width, height, width*4, format);
                w->send(pool, 1, NULL, 1, 1);
                if (buffer) {
                    w->send(w->surface, 1, NULL, 1, 0, buffer, 0, 0);
                    w->send(w->surface, 2, NULL, 1, 0, 0, 0, width, height);
                    w->send(w->surface, 6, NULL, 1, 0);
                    w->send(buffer, 0, NULL, 1, 1);
                    ok = w->roundtrip(w->display) >= 0 && !w->closed;
                }
            }
        }
    }
    close(fd);
    return ok;
}

static inline int tele_wl_paint(TeleLinuxViewer *v) {
    return tele_wl_paint_format(v, 1); // XRGB8888
}

typedef struct {
    WProxy *proxy;
    int32_t x, y, width, height, refresh, scale, transform;
    int has_mode;
} TeleWlOutput;

typedef struct {
    WDisplay *display;
    WProxy *registry;
    const WInterface *output_type;
    WProxy *(*send)(WProxy *, uint32_t, const WInterface *, uint32_t, uint32_t, ...);
    int (*listen)(WProxy *, WDispatch, const void *, void *);
    int (*roundtrip)(WDisplay *);
    void (*disconnect)(WDisplay *);
    void (*destroy)(WProxy *);
    TeleWlOutput outputs[16];
    size_t count;
} TeleWlOutputs;

static inline int tele_wl_output_dispatch(const void *context, void *proxy, uint32_t op,
                                          const WMessage *message, WArg *args) {
    (void)message;
    TeleWlOutputs *o = (TeleWlOutputs *)context;
    if (proxy == o->registry) {
        if (!op && !strcmp(args[1].s, "wl_output") && o->count < COUNT(o->outputs)) {
            uint32_t ver = args[2].u >= 2u ? 2u : 1u;
            WProxy *out = o->send(o->registry, 0, o->output_type, ver, 0,
                                  args[0].u, args[1].s, ver, NULL);
            if (out) {
                TeleWlOutput *slot = &o->outputs[o->count++];
                *slot = (TeleWlOutput){.proxy = out, .scale = 1, .refresh = 60000};
                o->listen(out, tele_wl_output_dispatch, o, NULL);
            }
        }
        return 0;
    }
    for (size_t i = 0; i < o->count; ++i) {
        TeleWlOutput *slot = &o->outputs[i];
        if (proxy != slot->proxy) continue;
        if (op == 0) {
            slot->x = args[0].i;
            slot->y = args[1].i;
            slot->transform = args[7].i;
        } else if (op == 1) {
            if ((args[0].u & 1u) || !slot->has_mode) {
                slot->width = args[1].i;
                slot->height = args[2].i;
                slot->refresh = args[3].i;
                slot->has_mode = 1;
            }
        } else if (op == 3 && args[0].i > 0) {
            slot->scale = args[0].i;
        }
        break;
    }
    return 0;
}

static inline size_t tele_wl_list_outputs(void *dl, TeleHostDisplayInfo *out, size_t cap) {
    WDisplay *(*connect_display)(const char *);
    if (!dl || !out || !cap) return 0;
    TeleWlOutputs o = {0};
    const WInterface *registry = dlsym(dl, "wl_registry_interface");
    o.output_type = dlsym(dl, "wl_output_interface");
    if (!registry || !o.output_type || !LOAD(dl, wl_display_connect, connect_display) ||
        !LOAD(dl, wl_display_disconnect, o.disconnect) ||
        !LOAD(dl, wl_display_roundtrip, o.roundtrip) ||
        !LOAD(dl, wl_proxy_marshal_flags, o.send) ||
        !LOAD(dl, wl_proxy_add_dispatcher, o.listen) ||
        !LOAD(dl, wl_proxy_destroy, o.destroy) || !(o.display = connect_display(NULL))) return 0;
    size_t n = 0;
    o.registry = o.send((WProxy *)o.display, 1, registry, 1, 0, NULL);
    if (o.registry && !o.listen(o.registry, tele_wl_output_dispatch, &o, NULL) &&
        o.roundtrip(o.display) >= 0 && o.roundtrip(o.display) >= 0) {
        for (size_t i = 0; i < o.count && n < cap; ++i) {
            TeleWlOutput *s = &o.outputs[i];
            if (!s->has_mode || s->width <= 0 || s->height <= 0) continue;
            int32_t pw = (s->transform & 1) ? s->height : s->width;
            int32_t ph = (s->transform & 1) ? s->width : s->height;
            int32_t sc = s->scale > 0 && s->scale <= 16 ? s->scale : 1;
            uint32_t w = (uint32_t)((pw + sc / 2) / sc);
            uint32_t h = (uint32_t)((ph + sc / 2) / sc);
            if (!w || !h || w > 16384 || h > 16384 || (uint64_t)w * h > 33554432u) continue;
            out[n] = (TeleHostDisplayInfo){
                .display_id = (uint32_t)(n + 1), .x = s->x, .y = s->y, .width = w, .height = h,
                .scale_milli = (uint32_t)sc * 1000u,
                .refresh_mhz = s->refresh > 0 ? (uint32_t)s->refresh : 60000u,
                .is_primary = !n
            };
            ++n;
        }
    }
    for (size_t i = 0; i < o.count; ++i)
        if (o.outputs[i].proxy) o.destroy(o.outputs[i].proxy);
    if (o.registry) o.destroy(o.registry);
    o.disconnect(o.display);
    return n;
}
#endif
#endif
