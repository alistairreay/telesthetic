#include "host_linux_internal.h"
#include <linux/input.h>
#include <linux/uinput.h>
#include <sys/inotify.h>
#include <sys/stat.h>

#define DEVICE_NAME "Telesthetic virtual input"
#ifndef REL_WHEEL_HI_RES
#define REL_WHEEL_HI_RES 0x0b
#endif
#ifndef REL_HWHEEL_HI_RES
#define REL_HWHEEL_HI_RES 0x0c
#endif

static int32_t clamp(int64_t n) {
    return n < INT32_MIN ? INT32_MIN : n > INT32_MAX ? INT32_MAX : (int32_t)n;
}

static void enqueue(TeleLinuxHost *h, TeleHostInputEvent e) {
    if (!e.timestamp_us) e.timestamp_us = tele_linux_now_us();
    if (e.kind == TELE_IN_POINTER_MOTION) {
        h->cursor_x = clamp((int64_t)h->cursor_x + e.dx);
        h->cursor_y = clamp((int64_t)h->cursor_y + e.dy);
    } else if (e.kind == TELE_IN_POINTER_ABS) {
        h->cursor_x = e.x;
        h->cursor_y = e.y;
    } else if (e.kind == TELE_IN_WINDOW_DRAG) {
        h->drag = (TeleHostWindowInfo){.window_id=e.target_id, .x=e.x, .y=e.y,
            .width=e.dx > 0 ? (uint32_t)e.dx : 0, .height=e.dy > 0 ? (uint32_t)e.dy : 0,
            .flags=3};
    }
    if (e.kind == TELE_IN_BUTTON && e.code < 32) {
        if (e.value) h->captured_buttons |= 1u << e.code;
        else h->captured_buttons &= ~(1u << e.code);
    }
    if (h->count == COUNT(h->ring)) {
        h->head = (h->head + 1) % COUNT(h->ring);
        --h->count;
    }
    h->ring[h->tail] = e;
    h->tail = (h->tail + 1) % COUNT(h->ring);
    ++h->count;
}

static uint32_t modifier_bit(uint16_t code) {
    switch (code) {
    case KEY_CAPSLOCK: return 1u << 16;
    case KEY_LEFTSHIFT: case KEY_RIGHTSHIFT: return 1u << 17;
    case KEY_LEFTCTRL: case KEY_RIGHTCTRL: return 1u << 18;
    case KEY_LEFTALT: case KEY_RIGHTALT: return 1u << 19;
    case KEY_LEFTMETA: case KEY_RIGHTMETA: return 1u << 20;
    default: return 0;
    }
}

static void translate(TeleLinuxHost *h, const struct input_event *v) {
    TeleHostInputEvent e = {0};
    int n = v->value;
    if (v->type == EV_KEY) {
        if (v->code >= BTN_MOUSE && v->code < BTN_JOYSTICK) {
            e.kind = TELE_IN_BUTTON;
            e.code = v->code - BTN_MOUSE;
            e.value = n != 0;
        } else {
            e.kind = TELE_IN_KEY;
            e.code = v->code;
            uint32_t mod = modifier_bit(v->code);
            if (mod) {
                if (n) h->captured_modifiers |= mod;
                else h->captured_modifiers &= ~mod;
            }
            e.value = h->captured_modifiers | (uint32_t)(n != 0);
        }
    } else if (v->type == EV_REL) {
        e.kind = TELE_IN_POINTER_MOTION;
        switch (v->code) {
        case REL_X: e.dx = n; break;
        case REL_Y: e.dy = n; break;
        case REL_WHEEL: e.kind = TELE_IN_SCROLL; e.y = clamp((int64_t)n * 256); break;
        case REL_HWHEEL: e.kind = TELE_IN_SCROLL; e.x = clamp((int64_t)n * 256); break;
        default: return;
        }
    } else if (v->type == EV_ABS && (v->code == ABS_X || v->code == ABS_Y)) {
        e.kind = TELE_IN_POINTER_ABS;
        e.x = v->code == ABS_X ? n : h->cursor_x;
        e.y = v->code == ABS_Y ? n : h->cursor_y;
    } else return;
    enqueue(h, e);
}

static size_t device_count(TeleLinuxHost *h) {
    size_t count = 0;
    for (size_t i = 0; i < COUNT(h->evdev); ++i) count += h->evdev[i] >= 0;
    return count;
}

static void set_evdev_grab(TeleLinuxHost *h, int grab) {
    for (size_t i = 0; i < COUNT(h->evdev); ++i)
        if (h->evdev[i] >= 0) ioctl(h->evdev[i], EVIOCGRAB, (void *)(intptr_t)(grab ? 1 : 0));
}

static void scan_devices(TeleLinuxHost *h) {
    DIR *dir = opendir("/dev/input");
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (strncmp(entry->d_name, "event", 5)) continue;
        struct stat st, other;
        int fd = openat(dirfd(dir), entry->d_name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) continue;
        char name[128] = {0};
        size_t slot = COUNT(h->evdev);
        if (!fstat(fd, &st) && S_ISCHR(st.st_mode) &&
            ioctl(fd, EVIOCGNAME(sizeof(name)-1), name) >= 0 && strcmp(name, DEVICE_NAME)) {
            for (size_t i = 0; i < COUNT(h->evdev); ++i) {
                if (h->evdev[i] < 0) slot = i;
                else if (!fstat(h->evdev[i], &other) && st.st_ino == other.st_ino) {
                    slot = COUNT(h->evdev);
                    break;
                }
            }
        }
        if (slot == COUNT(h->evdev)) close(fd);
        else {
            if (h->input_suppressed) ioctl(fd, EVIOCGRAB, (void *)(intptr_t)1);
            h->evdev[slot] = fd;
        }
    }
    closedir(dir);
}

static void pump_devices(TeleLinuxHost *h) {
    char changes[4096];
    int changed = h->inotify_fd >= 0 && read(h->inotify_fd, changes, sizeof(changes)) > 0;
    for (size_t i = 0; i < COUNT(h->evdev); ++i) {
        int fd = h->evdev[i];
        if (fd < 0) continue;
        struct input_event events[32];
        ssize_t n = read(fd, events, sizeof(events));
        if (!n || (n < 0 && errno != EAGAIN && errno != EINTR)) {
            close(fd);
            h->evdev[i] = -1;
            changed = 1;
        } else if (n > 0) {
            for (size_t j = 0; j < (size_t)n / sizeof(*events); ++j) translate(h, events+j);
        }
    }
    if (changed) scan_devices(h);
}

static int valid_uinput_key(uint32_t code) {
    return (code >= 1 && code <= 248) ||
           (code >= 0x160 && code <= 0x240 && (code < 0x220 || code > 0x223));
}

static void setup_uinput(TeleLinuxHost *h) {
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return;
    struct uinput_setup setup = {.name=DEVICE_NAME, .id={BUS_VIRTUAL, 1, 1, 1}};
    int rel[] = {REL_X, REL_Y, REL_WHEEL, REL_HWHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES};
    int btns[] = {BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA};
    if (ioctl(fd, UI_SET_EVBIT, EV_KEY) || ioctl(fd, UI_SET_EVBIT, EV_REL) ||
        ioctl(fd, UI_SET_EVBIT, EV_ABS)) goto fail;
    for (uint32_t i = 1; i <= 0x240; ++i)
        if (valid_uinput_key(i) && ioctl(fd, UI_SET_KEYBIT, (int)i)) goto fail;
    for (size_t i = 0; i < COUNT(btns); ++i)
        if (ioctl(fd, UI_SET_KEYBIT, btns[i])) goto fail;
    for (size_t i = 0; i < COUNT(rel); ++i)
        if (ioctl(fd, UI_SET_RELBIT, rel[i])) goto fail;
    for (int axis = ABS_X; axis <= ABS_Y; ++axis) {
        struct uinput_abs_setup abs = {.code=axis, .absinfo={.minimum=0, .maximum=65535, .resolution=100}};
        if (ioctl(fd, UI_SET_ABSBIT, axis) || ioctl(fd, UI_ABS_SETUP, &abs)) goto fail;
    }
    if (ioctl(fd, UI_DEV_SETUP, &setup) || ioctl(fd, UI_DEV_CREATE)) goto fail;
    h->uinput_fd = fd;
    h->uinput_ready = 1;
    return;
fail:
    close(fd);
}

/* XI2 raw event ABI. The values array is packed in mask-bit order. */
typedef struct {
    int type;
    unsigned long serial;
    int send_event;
    Display *display;
    int extension, evtype;
    unsigned long time;
    int deviceid, sourceid, detail, flags;
    struct { int mask_len; unsigned char *mask; double *values; } valuators;
    double *raw_values;
} RawEvent;

static int xi_select(TeleLinuxHost *h, int enable) {
    TeleX11 *x = &h->x11;
    if (!x->select_events) return 0;
    unsigned char bits[3] = {0};
    if (enable)
        for (int i = 13; i <= 17; ++i) bits[i/8] |= 1u << (i%8);
    XIEventMask mask = {1, sizeof(bits), bits};
    if (x->select_events(x->d, x->root, &mask, 1)) return 0;
    x->flush(x->d);
    h->xi_active = enable;
    return 1;
}

static int bounded_delta(double d) {
    return d >= INT32_MIN && d <= INT32_MAX ? (int)d : 0;
}

static unsigned swap_button(unsigned b) {
    return b == 2 ? 3 : b == 3 ? 2 : b;
}

static void pump_x(TeleLinuxHost *h) {
    TeleX11 *x = &h->x11;
    if (!x->d || !x->pending || !x->next) return;
    for (int i = 0; i < 512 && x->pending(x->d); ++i) {
        XEvent event;
        x->next(x->d, &event);
        if (!h->xi_active || event.type != 35 || event.cookie.extension != x->opcode ||
            !x->cookie(x->d, &event.cookie)) continue;
        RawEvent *r = event.cookie.data;
        TeleHostInputEvent e = {0};
        if (r->evtype == 17 && r->valuators.mask_len > 0 && r->raw_values) {
            int mask = r->valuators.mask[0];
            e.kind = TELE_IN_POINTER_MOTION;
            if (mask & 1) e.dx = bounded_delta(r->raw_values[0]);
            if (mask & 2) e.dy = bounded_delta(r->raw_values[mask & 1]);
        } else if ((r->evtype == 13 || r->evtype == 14) && r->detail >= 8) {
            e.kind = TELE_IN_KEY;
            e.code = r->detail - 8;
            int down = r->evtype == 13;
            uint32_t mod = modifier_bit((uint16_t)e.code);
            if (mod) {
                if (down) h->captured_modifiers |= mod;
                else h->captured_modifiers &= ~mod;
            }
            e.value = h->captured_modifiers | (uint32_t)down;
        } else if (r->evtype == 15 || r->evtype == 16) {
            int b = r->detail;
            if (b >= 4 && b <= 7) {
                if (r->evtype == 15) e.kind = TELE_IN_SCROLL;
                e.y = b == 4 ? 256 : b == 5 ? -256 : 0;
                e.x = b == 6 ? -256 : b == 7 ? 256 : 0;
            } else {
                e.kind = TELE_IN_BUTTON;
                e.code = b >= 8 ? (unsigned)b - 5 : swap_button((unsigned)b)-1;
                e.value = r->evtype == 15;
            }
        }
        if (e.kind) enqueue(h, e);
        x->release(x->d, &event.cookie);
    }
}

static void open_x(TeleLinuxHost *h) {
    TeleX11 *x = &h->x11;
    Display *(*open_display)(const char *);
    Xid (*root)(Display *);
    int (*query)(Display *, const char *, int *, int *, int *);
    int (*version)(Display *, int *, int *);
    x->lib = tele_open("libX11.so.6");
    if (!LOAD(x->lib, XOpenDisplay, open_display) || !LOAD(x->lib, XCloseDisplay, x->close) ||
        !LOAD(x->lib, XDefaultRootWindow, root) || !LOAD(x->lib, XFlush, x->flush) ||
        !LOAD(x->lib, XInternAtom, x->atom) || !LOAD(x->lib, XFree, x->free) ||
        !LOAD(x->lib, XGetGeometry, x->geometry) || !(x->d = open_display(NULL))) return;
    x->root = root(x->d);
    LOAD(x->lib, XWarpPointer, x->warp);
    LOAD(x->lib, XGetWindowProperty, x->property);
    LOAD(x->lib, XMoveWindow, x->move);
    LOAD(x->lib, XFetchName, x->fetch_name);
    LOAD(x->lib, XPending, x->pending);
    LOAD(x->lib, XNextEvent, x->next);
    if (h->session != TELE_SESSION_X11) return;
    x->xtst = tele_open("libXtst.so.6");
    if (LOAD(x->xtst, XTestFakeKeyEvent, x->key) &&
        LOAD(x->xtst, XTestFakeButtonEvent, x->button) &&
        LOAD(x->xtst, XTestFakeMotionEvent, x->motion) &&
        LOAD(x->xtst, XTestFakeRelativeMotionEvent, x->relative))
        h->caps |= TELE_CAP_INPUT_EMULATE;
    x->xi = tele_open("libXi.so.6");
    int first, error, major = 2, minor = 0;
    if (x->pending && x->next && LOAD(x->lib, XQueryExtension, query) &&
        query(x->d, "XInputExtension", &x->opcode, &first, &error) &&
        LOAD(x->xi, XIQueryVersion, version) && !version(x->d, &major, &minor) &&
        LOAD(x->lib, XGetEventData, x->cookie) && LOAD(x->lib, XFreeEventData, x->release) &&
        LOAD(x->xi, XISelectEvents, x->select_events)) h->caps |= TELE_CAP_INPUT_CAPTURE;
}

void tele_linux_input_init(TeleLinuxHost *h) {
    h->cursor_visible = 1;
    h->abs_seeded = 0;
    h->last_abs_x = 0;
    h->last_abs_y = 0;
    h->uinput_fd = h->inotify_fd = -1;
    for (size_t i = 0; i < COUNT(h->evdev); ++i) h->evdev[i] = -1;
    if (h->headless) return;
    if (tele_env("DISPLAY")) open_x(h);
    if (!access("/dev/uinput", W_OK)) setup_uinput(h);
    if (h->uinput_ready) h->caps |= TELE_CAP_INPUT_EMULATE;
    if (!access("/dev/input", R_OK)) {
        scan_devices(h);
        if (device_count(h)) h->caps |= TELE_CAP_INPUT_CAPTURE;
        for (size_t i = 0; i < COUNT(h->evdev); ++i) {
            if (h->evdev[i] >= 0) close(h->evdev[i]);
            h->evdev[i] = -1;
        }
        h->inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
        if (h->inotify_fd >= 0)
            inotify_add_watch(h->inotify_fd, "/dev/input", IN_CREATE | IN_DELETE | IN_ATTRIB | IN_MOVED_TO);
    }
}

int32_t tele_host_input_set_capture(uint32_t host, uint8_t active, int32_t mask) {
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = 0;
    uint8_t want_suppress = active && (mask & TELE_CAPTURE_SUPPRESS) ? 1 : 0;
    h->barrier_edge_mask = mask & 0xF;
    if (!active) {
        if (!h->headless && h->input_suppressed) set_evdev_grab(h, 0);
        h->input_suppressed = 0;
        if (h->xi_active) xi_select(h, 0);
        for (size_t i = 0; i < COUNT(h->evdev); ++i) {
            if (h->evdev[i] >= 0) close(h->evdev[i]);
            h->evdev[i] = -1;
        }
        h->head = h->tail = h->count = 0;
        h->captured_buttons = 0;
        h->captured_modifiers = 0;
    } else if (!h->headless && !h->capture_active) {
        scan_devices(h);
        if (!device_count(h) && !xi_select(h, 1) && h->inotify_fd < 0) rc = TELE_HOST_ERR_PERM;
    }
    if (active && !rc && want_suppress != h->input_suppressed) {
        if (!h->headless) set_evdev_grab(h, want_suppress);
        h->input_suppressed = want_suppress;
    }
    h->capture_active = active && !rc;
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_input_poll(uint32_t host, TeleHostInputEvent *out, size_t max) {
    if (!out && max) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    if (h->capture_active && !h->headless) {
        pump_devices(h);
        if (!!device_count(h) == !!h->xi_active) xi_select(h, !device_count(h));
        pump_x(h);
    }
    size_t n = 0;
    while (n < max && h->count) {
        out[n++] = h->ring[h->head];
        h->head = (h->head + 1) % COUNT(h->ring);
        --h->count;
    }
    tele_linux_host_unlock(h);
    return (int32_t)n;
}

static int emit(int fd, unsigned type, unsigned code, int value) {
    struct input_event event = {.type=type, .code=code, .value=value};
    return write(fd, &event, sizeof(event)) == (ssize_t)sizeof(event);
}

static int scale_abs(int32_t pos, int32_t origin, uint32_t span) {
    if (span <= 1) return pos < 0 ? 0 : pos > 65535 ? 65535 : pos;
    int64_t rel = (int64_t)pos - origin, max = (int64_t)span - 1;
    if (rel < 0) rel = 0;
    if (rel > max) rel = max;
    return (int)((rel * 65535 + max / 2) / max);
}

static int emit_scroll_axis(int fd, int64_t scaled_num, int64_t *acc, int32_t *detent,
                            unsigned hires_code, unsigned legacy_code) {
    *acc += scaled_num;
    int32_t hires = clamp(*acc / 128);
    *acc %= 128;
    if (!hires) return 1;
    if (!emit(fd, EV_REL, hires_code, hires)) return 0;
    int64_t total = (int64_t)*detent + hires;
    int32_t clicks = clamp(total / 120);
    *detent = (int32_t)(total % 120);
    if (clicks && !emit(fd, EV_REL, legacy_code, clicks)) return 0;
    return 1;
}

static int emit_key_chord(int fd, unsigned mod, unsigned key) {
    if (mod && (!emit(fd, EV_KEY, mod, 1) || !emit(fd, EV_SYN, SYN_REPORT, 0))) return 0;
    if (!emit(fd, EV_KEY, key, 1) || !emit(fd, EV_SYN, SYN_REPORT, 0) ||
        !emit(fd, EV_KEY, key, 0)) return 0;
    if (mod && (!emit(fd, EV_SYN, SYN_REPORT, 0) || !emit(fd, EV_KEY, mod, 0))) return 0;
    return 1;
}

/* Map 3-finger swipes (code=31 NSEventTypeSwipe) to labwc key chords; other gestures are clean no-ops (2). */
static int send_gesture_device(int fd, const TeleHostInputEvent *e) {
    if (e->code != 31u) return 2;
    if (e->value != 0u && e->value != 2u && e->value != 8u) return 2;
    int64_t adx = e->dx < 0 ? -(int64_t)e->dx : (int64_t)e->dx;
    int64_t ady = e->dy < 0 ? -(int64_t)e->dy : (int64_t)e->dy;
    if (!adx && !ady) return 2;
    if (ady >= adx)
        return e->dy > 0 ? emit_key_chord(fd, KEY_LEFTMETA, KEY_TAB)
                         : emit_key_chord(fd, 0, KEY_ESC);
    return e->dx < 0 ? emit_key_chord(fd, KEY_LEFTMETA, KEY_RIGHTBRACE)
                     : emit_key_chord(fd, KEY_LEFTMETA, KEY_LEFTBRACE);
}

static int send_device(TeleLinuxHost *h, const TeleHostInputEvent *e) {
    int fd = h->uinput_fd;
    switch (e->kind) {
    case TELE_IN_KEY: return valid_uinput_key(e->code) && emit(fd, EV_KEY, e->code, (int)(e->value & 1u));
    case TELE_IN_BUTTON: return e->code < 5 && emit(fd, EV_KEY, BTN_MOUSE+e->code, (int)(e->value & 1u));
    case TELE_IN_POINTER_MOTION:
        return emit(fd, EV_REL, REL_X, e->dx) && emit(fd, EV_REL, REL_Y, e->dy);
    case TELE_IN_POINTER_ABS: {
        int ax = scale_abs(e->x, h->display_x, h->display_w);
        int ay = scale_abs(e->y, h->display_y, h->display_h);
        if (h->abs_seeded && ax == h->last_abs_x && ay == h->last_abs_y) return 2;
        h->last_abs_x = ax;
        h->last_abs_y = ay;
        h->abs_seeded = 1;
        struct input_event evs[3] = {
            {.type = EV_ABS, .code = ABS_X, .value = ax},
            {.type = EV_ABS, .code = ABS_Y, .value = ay},
            {.type = EV_SYN, .code = SYN_REPORT, .value = 0},
        };
        return write(fd, evs, sizeof(evs)) == (ssize_t)sizeof(evs) ? 2 : 0;
    }
    case TELE_IN_SCROLL:
        // macOS fixed 1/256 px -> Linux v120 (120 / (256*20) = 3/128); negate horizontal axis.
        return emit_scroll_axis(fd, -(int64_t)e->x * 3, &h->scroll_h_acc, &h->scroll_h_detent,
                                REL_HWHEEL_HI_RES, REL_HWHEEL) &&
               emit_scroll_axis(fd, (int64_t)e->y * 3, &h->scroll_v_acc, &h->scroll_v_detent,
                                REL_WHEEL_HI_RES, REL_WHEEL);
    case TELE_IN_GESTURE:
        return send_gesture_device(fd, e);
    default: return 0;
    }
}

static int send_x(TeleX11 *x, const TeleHostInputEvent *e) {
    switch (e->kind) {
    case TELE_IN_KEY: return e->code < 248 && x->key(x->d, e->code+8, (int)(e->value & 1u), 0);
    case TELE_IN_BUTTON:
        return x->button(x->d, e->code >= 3 ? e->code+5 : swap_button(e->code+1), (int)(e->value & 1u), 0);
    case TELE_IN_POINTER_MOTION: return x->relative(x->d, e->dx, e->dy, 0);
    case TELE_IN_POINTER_ABS: return x->motion(x->d, -1, e->x, e->y, 0);
    case TELE_IN_SCROLL:
        for (int axis = 0; axis < 2; ++axis) {
            int n = axis ? e->y : e->x;
            int b = axis ? (n > 0 ? 4 : 5) : (n > 0 ? 6 : 7);
            if (n && (!x->button(x->d, b, 1, 0) || !x->button(x->d, b, 0, 0))) return 0;
        }
        return 1;
    case TELE_IN_GESTURE:
        return 1;
    default: return 0;
    }
}

static int inject(TeleLinuxHost *h, const TeleHostInputEvent *e) {
    if ((e->kind == TELE_IN_KEY && e->code >= 1024) ||
        (e->kind == TELE_IN_BUTTON && e->code >= 32) ||
        !e->kind || e->kind > TELE_IN_RECLAIM) return TELE_HOST_ERR_ARG;
    if (h->headless) enqueue(h, *e);
    else if (h->uinput_ready) {
        int ok = send_device(h, e);
        if (!ok || (ok == 1 && !emit(h->uinput_fd, EV_SYN, SYN_REPORT, 0))) return TELE_HOST_ERR_IO;
    } else if (h->caps & TELE_CAP_INPUT_EMULATE) {
        if (!send_x(&h->x11, e)) return TELE_HOST_ERR_IO;
        h->x11.flush(h->x11.d);
    } else return TELE_HOST_ERR_UNSUP;
    if (e->kind == TELE_IN_KEY) {
        uint64_t *word = &h->pressed_keys[e->code/64];
        uint64_t bit = UINT64_C(1) << (e->code%64);
        if (e->value & 1u) *word |= bit;
        else *word &= ~bit;
    } else if (e->kind == TELE_IN_BUTTON) {
        uint32_t bit = 1u << e->code;
        if (e->value & 1u) h->pressed_buttons |= bit;
        else h->pressed_buttons &= ~bit;
    }
    return 0;
}

int32_t tele_host_input_inject(uint32_t host, const TeleHostInputEvent *e) {
    if (!e) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = inject(h, e);
    tele_linux_host_unlock(h);
    return rc;
}

static int release_all(TeleLinuxHost *h) {
    int rc = 0;
    h->abs_seeded = 0;
    h->scroll_v_acc = h->scroll_h_acc = 0;
    h->scroll_v_detent = h->scroll_h_detent = 0;
    for (unsigned i = 0; i < 1024; ++i)
        if ((h->pressed_keys[i/64] >> (i%64)) & 1)
            if (inject(h, &(TeleHostInputEvent){.kind=TELE_IN_KEY, .code=i})) rc = TELE_HOST_ERR_IO;
    for (unsigned i = 0; i < 32; ++i)
        if ((h->pressed_buttons >> i) & 1)
            if (inject(h, &(TeleHostInputEvent){.kind=TELE_IN_BUTTON, .code=i})) rc = TELE_HOST_ERR_IO;
    return rc;
}

int32_t tele_host_input_release_all(uint32_t host) {
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = release_all(h);
    tele_linux_host_unlock(h);
    return rc;
}

static int dispatch(const char *cmd) {
    char response[256];
    return !tele_linux_hypr_ipc(cmd, response, sizeof(response)) && !strncmp(response, "ok", 2)
        ? 0 : TELE_HOST_ERR_IO;
}

int32_t tele_host_cursor_warp(uint32_t host, int32_t x, int32_t y, uint8_t visible) {
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleX11 *d = &h->x11;
    int rc = 0;
    if (h->session == TELE_SESSION_HYPRLAND) {
        char cmd[96];
        snprintf(cmd, sizeof(cmd), "dispatch movecursor %d %d", x, y);
        rc = dispatch(cmd);
    } else if (h->session == TELE_SESSION_X11 && d->d && d->warp) {
        d->warp(d->d, 0, d->root, 0, 0, 0, 0, x, y);
        d->flush(d->d);
    } else if (h->uinput_ready) {
        int ax = scale_abs(x, h->display_x, h->display_w);
        int ay = scale_abs(y, h->display_y, h->display_h);
        if (ax == h->last_abs_x && ay == h->last_abs_y) {
            int nx = ax > 0 ? ax - 1 : ax + 1;
            emit(h->uinput_fd, EV_ABS, ABS_X, nx);
            emit(h->uinput_fd, EV_SYN, SYN_REPORT, 0);
        }
        h->last_abs_x = ax;
        h->last_abs_y = ay;
        if (!emit(h->uinput_fd, EV_ABS, ABS_X, ax) ||
            !emit(h->uinput_fd, EV_ABS, ABS_Y, ay) ||
            !emit(h->uinput_fd, EV_SYN, SYN_REPORT, 0)) rc = TELE_HOST_ERR_IO;
    } else if (!h->headless) rc = TELE_HOST_ERR_UNSUP;
    h->cursor_x = x;
    h->cursor_y = y;
    h->cursor_visible = !!visible;
    tele_linux_host_unlock(h);
    return rc;
}

static int active_x(TeleX11 *x, TeleHostWindowInfo *w, uint8_t *title, size_t cap) {
    Xid type, root, atom = x->atom(x->d, "_NET_ACTIVE_WINDOW", 0);
    unsigned long count, rest, id = 0;
    unsigned char *data = NULL;
    int format;
    if (!x->property || x->property(x->d, x->root, atom, 0, 1, 0, 33, &type, &format,
                                    &count, &rest, &data)) return 0;
    if (data && count && format == 32) memcpy(&id, data, sizeof(id));
    if (data) x->free(data);
    unsigned border, depth;
    if (!id || !x->geometry(x->d, id, &root, &w->x, &w->y, &w->width, &w->height,
                            &border, &depth)) return 0;
    w->window_id = id;
    w->flags = 1;
    char *name = NULL;
    if (cap && x->fetch_name && x->fetch_name(x->d, id, &name) && name) {
        snprintf((char *)title, cap, "%s", name);
        x->free(name);
    }
    return 1;
}

static int active_hypr(TeleLinuxHost *h, TeleHostWindowInfo *w, uint8_t *title, size_t cap) {
    char buf[16384], address[32];
    if (tele_linux_hypr_ipc("j/activewindow", buf, sizeof(buf)) ||
        sscanf(tele_field(buf, "\"address\""), "\"0x%16[0-9a-fA-F]", address) != 1) return 0;
    size_t i = 0;
    while (i < COUNT(h->hypr_windows) && h->hypr_windows[i].id &&
           strcmp(address, h->hypr_windows[i].address)) ++i;
    if (i == COUNT(h->hypr_windows)) return 0;
    if (!h->hypr_windows[i].id) h->hypr_windows[i].id = ++h->next_id;
    strcpy(h->hypr_windows[i].address, address);
    h->hypr_windows[i].workspace = atoi(tele_field(tele_field(buf, "\"workspace\""), "\"id\""));
    w->window_id = h->hypr_windows[i].id;
    w->flags = 1;
    w->pid = strtoul(tele_field(buf, "\"pid\""), NULL, 10);
    sscanf(tele_field(buf, "\"at\""), "[ %d , %d", &w->x, &w->y);
    sscanf(tele_field(buf, "\"size\""), "[ %u , %u", &w->width, &w->height);
    const char *s = tele_field(buf, "\"title\"");
    if (cap && *s == '"') {
        ++s;
        size_t n = strcspn(s, "\"");
        if (n >= cap) n = cap-1;
        memcpy(title, s, n);
        title[n] = 0;
    }
    return 1;
}

int32_t tele_host_active_drag_window(uint32_t host, TeleHostWindowInfo *w,
                                     uint8_t *title, size_t cap) {
    if (!w || (!title && cap)) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    *w = (TeleHostWindowInfo){0};
    if (cap) title[0] = 0;
    int found = 0;
    if (h->headless) {
        *w = h->drag;
        found = w->window_id != 0;
    } else if (h->session == TELE_SESSION_HYPRLAND) found = active_hypr(h, w, title, cap);
    else if (h->x11.d) found = active_x(&h->x11, w, title, cap);
    if (found && ((h->captured_buttons | h->pressed_buttons) & 1)) w->flags |= 2;
    tele_linux_host_unlock(h);
    return found;
}

static int park(TeleLinuxHost *h, uint32_t id, int parked, int x, int y) {
    TeleHostWindowInfo *slot = NULL;
    for (size_t i = 0; i < COUNT(h->parked); ++i) {
        if (!h->parked[i].window_id) slot = &h->parked[i];
        if (h->parked[i].window_id == id) {
            slot = &h->parked[i];
            break;
        }
    }
    if (!slot) return TELE_HOST_ERR_BUSY;
    if (h->session == TELE_SESSION_HYPRLAND) {
        size_t i = 0;
        while (i < COUNT(h->hypr_windows) && h->hypr_windows[i].id != id) ++i;
        if (i == COUNT(h->hypr_windows)) return TELE_HOST_ERR_ARG;
        char cmd[192], workspace[32];
        snprintf(workspace, sizeof(workspace), "%d", h->hypr_windows[i].workspace);
        snprintf(cmd, sizeof(cmd), "dispatch movetoworkspacesilent %s,address:0x%s",
                 parked ? "special:telesthetic" : workspace, h->hypr_windows[i].address);
        if (dispatch(cmd)) return TELE_HOST_ERR_IO;
        if (!parked) {
            snprintf(cmd, sizeof(cmd), "dispatch movewindowpixel exact %d %d,address:0x%s",
                     x, y, h->hypr_windows[i].address);
            if (dispatch(cmd)) return TELE_HOST_ERR_IO;
        }
    } else if (!h->headless) {
        TeleX11 *d = &h->x11;
        if (!d->d || !d->move) return TELE_HOST_ERR_UNSUP;
        d->move(d->d, id, parked ? -30000 : x, parked ? -30000 : y);
        d->flush(d->d);
    }
    *slot = (TeleHostWindowInfo){.window_id=parked ? id : 0, .x=x, .y=y};
    if (h->drag.window_id == id) {
        h->drag.x = parked ? -30000 : x;
        h->drag.y = parked ? -30000 : y;
    }
    return 0;
}

int32_t tele_host_park_window(uint32_t host, uint32_t id, uint8_t parked, int32_t x, int32_t y) {
    if (!id) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = park(h, id, parked, x, y);
    tele_linux_host_unlock(h);
    return rc;
}

void tele_linux_input_shutdown(TeleLinuxHost *h) {
    if (!h->headless && h->input_suppressed) set_evdev_grab(h, 0);
    h->input_suppressed = 0;
    release_all(h);
    for (size_t i = 0; i < COUNT(h->parked); ++i) {
        TeleHostWindowInfo w = h->parked[i];
        if (w.window_id) park(h, w.window_id, 0, w.x, w.y);
    }
    if (h->uinput_ready) {
        ioctl(h->uinput_fd, UI_DEV_DESTROY);
        close(h->uinput_fd);
    }
    if (h->inotify_fd >= 0) close(h->inotify_fd);
    for (size_t i = 0; i < COUNT(h->evdev); ++i)
        if (h->evdev[i] >= 0) close(h->evdev[i]);
    TeleX11 *x = &h->x11;
    if (x->d) x->close(x->d);
    tele_close(x->randr);
    tele_close(x->ext);
    tele_close(x->composite);
    tele_close(x->xi);
    tele_close(x->xtst);
    tele_close(x->lib);
}
