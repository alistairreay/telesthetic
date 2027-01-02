#include "../host_linux_internal.h"
#include <linux/input.h>
#include <math.h>
#include <sys/stat.h>

#ifndef REL_WHEEL_HI_RES
#define REL_WHEEL_HI_RES 0x0b
#endif
#ifndef REL_HWHEEL_HI_RES
#define REL_HWHEEL_HI_RES 0x0c
#endif

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: failed: %s\n", __FILE__, __LINE__, #expr); \
    exit(EXIT_FAILURE); \
} } while (0)
#define OK(expr) CHECK((expr) == TELE_HOST_OK)
#define BAD(expr) CHECK((expr) == TELE_HOST_ERR_ARG)

static TeleHostClock clock_of(uint32_t host) {
    TeleHostClock c;
    OK(tele_host_read_clock(host, &c));
    return c;
}

static void lifecycle(uint32_t host) {
    TeleHostClock c = clock_of(host);
    CHECK(c.monotonic_us && !c.clipboard_gen);
    CHECK(tele_host_capabilities(host) & TELE_CAP_CLIPBOARD);
    CHECK(!tele_host_capabilities(0));
    BAD(tele_host_read_clock(0, &c));
    BAD(tele_host_read_clock(host, NULL));
    BAD(tele_host_shutdown(0));
    BAD(tele_host_input_release_all(0));
    BAD(tele_host_ui_pump(0, 0));
    OK(tele_host_ui_pump(host, 2));
    CHECK(clock_of(host).monotonic_us > c.monotonic_us);
    puts("PASS lifecycle, monotonic clock and invalid handles");
}

static void displays(uint32_t host) {
    TeleHostDisplayInfo d[10];
    CHECK(tele_host_list_displays(host, d, COUNT(d)) == 1);
    CHECK(d[0].is_primary && d[0].display_id);
    uint32_t primary = d[0].display_id;
    uint32_t id = tele_host_create_virtual_display(host, 3840, 2160, 1250, 60000);
    CHECK(id && id != primary);
    CHECK(tele_host_list_displays(host, d, COUNT(d)) == 2);
    CHECK(d[1].display_id == id && d[1].is_virtual);
    CHECK(d[1].width == 3840 && d[1].height == 2160 && d[1].scale_milli == 1250);
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->display_w == 1920 && h->display_h == 1080);
    tele_linux_host_unlock(h);
    OK(tele_host_destroy_virtual_display(host, id));
    CHECK(tele_host_list_displays(host, d, COUNT(d)) == 1 && d[0].display_id == primary);
    puts("PASS virtual display creation, enumeration and removal");
}

static void windows(uint32_t host) {
    TeleHostWindowInfo w;
    uint8_t title[64];
    CHECK(tele_host_active_drag_window(host, &w, title, sizeof(title)) == 0);
    TeleHostInputEvent event = {.kind=TELE_IN_WINDOW_DRAG, .target_id=42,
        .x=12, .y=34, .dx=640, .dy=480};
    OK(tele_host_input_inject(host, &event));
    CHECK(tele_host_input_poll(host, &event, 1) == 1);
    CHECK(tele_host_active_drag_window(host, &w, title, sizeof(title)) == 1);
    CHECK(w.window_id == 42 && w.width == 640 && (w.flags & 2));
    OK(tele_host_park_window(host, 42, 1, 12, 34));
    CHECK(tele_host_active_drag_window(host, &w, NULL, 0) == 1 && w.x < 0 && w.y < 0);
    OK(tele_host_park_window(host, 42, 0, 55, 66));
    CHECK(tele_host_active_drag_window(host, &w, NULL, 0) == 1 && w.x == 55 && w.y == 66);
    puts("PASS window drag, park and restore");
}

static void input(uint32_t host) {
    TeleHostInputEvent events[8], in[] = {
        {.kind=TELE_IN_KEY, .code=65, .value=1},
        {.kind=TELE_IN_BUTTON, .code=1, .value=1},
        {.kind=TELE_IN_POINTER_MOTION, .dx=-4, .dy=8}
    };
    OK(tele_host_input_set_capture(host, 1, 3 | TELE_CAPTURE_SUPPRESS));
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->barrier_edge_mask == 3 && h->input_suppressed == 1);
    tele_linux_host_unlock(h);
    OK(tele_host_input_set_capture(host, 1, 3));
    h = tele_linux_host_lock(host);
    CHECK(h && h->barrier_edge_mask == 3 && h->input_suppressed == 0);
    tele_linux_host_unlock(h);
    for (size_t i = 0; i < COUNT(in); ++i) OK(tele_host_input_inject(host, &in[i]));
    TeleHostInputEvent abs_ev = {.kind=TELE_IN_POINTER_ABS, .x=512, .y=384, .target_id=1};
    OK(tele_host_input_inject(host, &abs_ev));
    OK(tele_host_input_release_all(host));
    CHECK(tele_host_input_poll(host, events, COUNT(events)) == 6);
    for (size_t i = 0; i < COUNT(in); ++i) {
        CHECK(events[i].kind == in[i].kind && events[i].value == in[i].value);
        CHECK(events[i].timestamp_us && events[i].code == in[i].code);
    }
    CHECK(events[2].dx == -4 && events[2].dy == 8);
    CHECK(events[3].kind == TELE_IN_POINTER_ABS && events[3].x == 512 && events[3].y == 384);
    CHECK(events[4].kind == TELE_IN_KEY && events[4].code == 65 && !events[4].value);
    CHECK(events[5].kind == TELE_IN_BUTTON && events[5].code == 1 && !events[5].value);
    OK(tele_host_input_release_all(host));
    CHECK(!tele_host_input_poll(host, events, COUNT(events)));
    OK(tele_host_cursor_warp(host, 88, 99, 1));
    OK(tele_host_input_set_capture(host, 0, 0));
    puts("PASS capture, suppression, EV_ABS, injection, release, poll and warp");
}

static int g_xwarp_calls;
static int fake_xwarp(Display *d, Xid s, Xid dst, int sx, int sy, unsigned sw, unsigned sh, int x, int y) {
    (void)d; (void)s; (void)dst; (void)sx; (void)sy; (void)sw; (void)sh; (void)x; (void)y;
    return ++g_xwarp_calls;
}

static size_t drain_evdev(int fd, struct input_event *out, size_t cap) {
    size_t n = 0;
    while (n < cap && read(fd, &out[n], sizeof(out[n])) == (ssize_t)sizeof(out[n])) ++n;
    return n;
}

static void uinput_key_scroll_and_warp(uint32_t host) {
    int fds[2];
    CHECK(!pipe(fds));
    CHECK(!fcntl(fds[0], F_SETFL, O_NONBLOCK));
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->last_abs_x == 0 && h->last_abs_y == 0);
    h->headless = 0;
    h->uinput_ready = 1;
    h->uinput_fd = fds[1];
    h->session = TELE_SESSION_WAYLAND;
    h->x11.d = (Display *)(uintptr_t)1;
    h->x11.warp = fake_xwarp;
    h->display_x = 0; h->display_y = 0; h->display_w = 1024; h->display_h = 768;
    tele_linux_host_unlock(h);

    struct input_event evs[16];
    // P0-2: KeyUp carrying high modifier flags (Shift=0x00020000, Arrow NumPad+Fn=0x00A00000) must release!
    const struct { uint32_t code, mods; } cases[] = {{30, 0x00020000u}, {105, 0x00A00000u}};
    for (size_t i = 0; i < COUNT(cases); ++i) {
        TeleHostInputEvent dn = {.kind=TELE_IN_KEY, .code=cases[i].code, .value=cases[i].mods | 1u};
        TeleHostInputEvent up = {.kind=TELE_IN_KEY, .code=cases[i].code, .value=cases[i].mods};
        OK(tele_host_input_inject(host, &dn));
        h = tele_linux_host_lock(host);
        CHECK((h->pressed_keys[cases[i].code / 64] >> (cases[i].code % 64)) & 1u);
        tele_linux_host_unlock(h);
        size_t n = drain_evdev(fds[0], evs, COUNT(evs));
        CHECK(n == 2 && evs[0].type == EV_KEY && evs[0].code == cases[i].code && evs[0].value == 1);
        OK(tele_host_input_inject(host, &up));
        h = tele_linux_host_lock(host);
        CHECK(!((h->pressed_keys[cases[i].code / 64] >> (cases[i].code % 64)) & 1u));
        tele_linux_host_unlock(h);
        n = drain_evdev(fds[0], evs, COUNT(evs));
        CHECK(n == 2 && evs[0].type == EV_KEY && evs[0].code == cases[i].code && evs[0].value == 0);
    }

    // P0-4: Hi-res v120 scroll + legacy detent threshold + horizontal sign inversion.
    TeleHostInputEvent sv = {.kind=TELE_IN_SCROLL, .y=10 * 256};
    OK(tele_host_input_inject(host, &sv));
    size_t n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 2 && evs[0].type == EV_REL && evs[0].code == REL_WHEEL_HI_RES && evs[0].value == 60);
    OK(tele_host_input_inject(host, &sv));
    n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 3 && evs[0].code == REL_WHEEL_HI_RES && evs[0].value == 60 &&
          evs[1].code == REL_WHEEL && evs[1].value == 1);
    TeleHostInputEvent sh = {.kind=TELE_IN_SCROLL, .x=10 * 256};
    OK(tele_host_input_inject(host, &sh));
    n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 2 && evs[0].type == EV_REL && evs[0].code == REL_HWHEEL_HI_RES && evs[0].value == -60);
    OK(tele_host_input_inject(host, &sh));
    n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 3 && evs[0].code == REL_HWHEEL_HI_RES && evs[0].value == -60 &&
          evs[1].code == REL_HWHEEL && evs[1].value == -1);
    TeleHostInputEvent stiny = {.kind=TELE_IN_SCROLL, .y=128};
    OK(tele_host_input_inject(host, &stiny));
    n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 2 && evs[0].code == REL_WHEEL_HI_RES && evs[0].value == 3);
    OK(tele_host_input_release_all(host));
    h = tele_linux_host_lock(host);
    CHECK(!h->scroll_v_acc && !h->scroll_h_acc && !h->scroll_v_detent && !h->scroll_h_detent);
    tele_linux_host_unlock(h);

    // P1-4: Wayland+XWayland must use uinput (not XWarpPointer) and nudge initial (0,0) warp.
    g_xwarp_calls = 0;
    OK(tele_host_cursor_warp(host, 0, 0, 1));
    CHECK(g_xwarp_calls == 0);
    n = drain_evdev(fds[0], evs, COUNT(evs));
    CHECK(n == 5 && evs[0].type == EV_ABS && evs[0].code == ABS_X && evs[0].value == 1 &&
          evs[2].code == ABS_X && evs[2].value == 0 && evs[3].code == ABS_Y && evs[3].value == 0);

    h = tele_linux_host_lock(host);
    h->headless = 1; h->uinput_ready = 0; h->uinput_fd = -1;
    h->session = TELE_SESSION_HEADLESS; h->x11.d = NULL; h->x11.warp = NULL;
    tele_linux_host_unlock(h);
    CHECK(!close(fds[0]) && !close(fds[1]));
    puts("PASS uinput modifier KeyUp, hi-res scroll, horizontal sign, and Wayland warp");
}

static void check_chord(int rfd, unsigned mod, unsigned key) {
    struct input_event evs[16];
    size_t n = drain_evdev(rfd, evs, COUNT(evs));
    if (mod) {
        CHECK(n == 8);
        CHECK(evs[0].type == EV_KEY && evs[0].code == mod && evs[0].value == 1);
        CHECK(evs[1].type == EV_SYN && evs[1].code == SYN_REPORT);
        CHECK(evs[2].type == EV_KEY && evs[2].code == key && evs[2].value == 1);
        CHECK(evs[3].type == EV_SYN && evs[3].code == SYN_REPORT);
        CHECK(evs[4].type == EV_KEY && evs[4].code == key && evs[4].value == 0);
        CHECK(evs[5].type == EV_SYN && evs[5].code == SYN_REPORT);
        CHECK(evs[6].type == EV_KEY && evs[6].code == mod && evs[6].value == 0);
        CHECK(evs[7].type == EV_SYN && evs[7].code == SYN_REPORT);
    } else {
        CHECK(n == 4);
        CHECK(evs[0].type == EV_KEY && evs[0].code == key && evs[0].value == 1);
        CHECK(evs[1].type == EV_SYN && evs[1].code == SYN_REPORT);
        CHECK(evs[2].type == EV_KEY && evs[2].code == key && evs[2].value == 0);
        CHECK(evs[3].type == EV_SYN && evs[3].code == SYN_REPORT);
    }
}

static void uinput_gestures(uint32_t host) {
    int fds[2];
    CHECK(!pipe(fds));
    CHECK(!fcntl(fds[0], F_SETFL, O_NONBLOCK));
    TeleLinuxHost *h = tele_linux_host_lock(host);
    h->headless = 0; h->uinput_ready = 1; h->uinput_fd = fds[1];
    tele_linux_host_unlock(h);

    const struct { int32_t dx, dy; uint32_t phase; unsigned mod, key; } swipes[] = {
        {0, 256, 8, KEY_LEFTMETA, KEY_TAB},        /* Swipe Up -> Super+Tab */
        {0, -256, 8, 0, KEY_ESC},                  /* Swipe Down -> Esc */
        {-256, 0, 8, KEY_LEFTMETA, KEY_RIGHTBRACE},/* Swipe Left -> Super+] */
        {256, 0, 8, KEY_LEFTMETA, KEY_LEFTBRACE},  /* Swipe Right -> Super+[ */
        {0, 512, 2, KEY_LEFTMETA, KEY_TAB},        /* PHASE_END (2) also accepted */
        {-512, 0, 0, KEY_LEFTMETA, KEY_RIGHTBRACE},/* Discrete (0) also accepted */
    };
    for (size_t i = 0; i < COUNT(swipes); ++i) {
        TeleHostInputEvent g = {.kind=TELE_IN_GESTURE, .code=31, .value=swipes[i].phase,
                                .dx=swipes[i].dx, .dy=swipes[i].dy};
        OK(tele_host_input_inject(host, &g));
        check_chord(fds[0], swipes[i].mod, swipes[i].key);
    }
    const TeleHostInputEvent noops[] = {
        {.kind=TELE_IN_GESTURE, .code=30, .value=8, .dx=128},  /* Magnify */
        {.kind=TELE_IN_GESTURE, .code=18, .value=8, .dx=128},  /* Rotate */
        {.kind=TELE_IN_GESTURE, .code=29, .value=8, .dy=128},  /* Generic Gesture */
        {.kind=TELE_IN_GESTURE, .code=31, .value=1, .dy=256},  /* Swipe Began */
        {.kind=TELE_IN_GESTURE, .code=31, .value=4, .dy=256},  /* Swipe Changed */
        {.kind=TELE_IN_GESTURE, .code=31, .value=16, .dy=256}, /* Swipe Cancelled */
        {.kind=TELE_IN_GESTURE, .code=31, .value=8, .dx=0, .dy=0}, /* Zero delta */
    };
    struct input_event evs[8];
    for (size_t i = 0; i < COUNT(noops); ++i) {
        OK(tele_host_input_inject(host, &noops[i]));
        CHECK(drain_evdev(fds[0], evs, COUNT(evs)) == 0);
    }
    h = tele_linux_host_lock(host);
    h->headless = 1; h->uinput_ready = 0; h->uinput_fd = -1;
    tele_linux_host_unlock(h);
    CHECK(!close(fds[0]) && !close(fds[1]));
    puts("PASS uinput TELE_IN_GESTURE swipe chords and clean no-ops");
}

static int g_pcm_open_mode = -1;
static int mock_pcm_open(struct _snd_pcm **p, const char *name, int stream, int mode) {
    (void)name; (void)stream;
    g_pcm_open_mode = mode;
    *p = (struct _snd_pcm *)(uintptr_t)1;
    return 0;
}
static int mock_pcm_close(struct _snd_pcm *p) { (void)p; return 0; }
static int mock_pcm_params(struct _snd_pcm *p, int a, int b, unsigned c, unsigned d, int e, unsigned f) {
    (void)p; (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return 0;
}
static int mock_pcm_prepare(struct _snd_pcm *p) { (void)p; return 0; }
static int mock_pcm_recover(struct _snd_pcm *p, int err, int silent) { (void)p; (void)err; (void)silent; return -1; }
static long mock_pcm_readi(struct _snd_pcm *p, void *buf, unsigned long n) {
    (void)p; (void)buf; (void)n; return -EAGAIN;
}
static long mock_pcm_writei(struct _snd_pcm *p, const void *buf, unsigned long n) {
    (void)p; (void)buf; return (long)n;
}

static void alsa_nonblock_rx(uint32_t host) {
    TeleLinuxHost *h = tele_linux_host_lock(host);
    h->headless = 0;
    h->pcm_open = mock_pcm_open; h->pcm_close = mock_pcm_close;
    h->pcm_params = mock_pcm_params; h->pcm_prepare = mock_pcm_prepare;
    h->pcm_recover = mock_pcm_recover; h->pcm_readi = mock_pcm_readi;
    h->pcm_writei = mock_pcm_writei;
    tele_linux_host_unlock(h);
    float stereo[128];
    TeleHostAudioStamp stamp = {0};
    g_pcm_open_mode = -1;
    CHECK(tele_host_audio_ultrasonic_rx(host, stereo, 64, &stamp) == 0);
    CHECK(g_pcm_open_mode == 1 && stamp.frames == 0 && stamp.channels == 2);
    h = tele_linux_host_lock(host);
    h->pcm_in = NULL; h->headless = 1;
    h->pcm_open = NULL; h->pcm_close = NULL; h->pcm_params = NULL;
    h->pcm_prepare = NULL; h->pcm_recover = NULL; h->pcm_readi = NULL; h->pcm_writei = NULL;
    tele_linux_host_unlock(h);
    puts("PASS ALSA SND_PCM_NONBLOCK capture returns 0 on -EAGAIN");
}

enum { W=37, H=19, SRC=W*4+7, DST=W*4+13 };
static void blit(void) {
    uint8_t src[H*SRC], dst[H*DST];
    for (size_t i = 0; i < sizeof(src); ++i) src[i] = (uint8_t)(i*37);
    memset(dst, 0xba, sizeof(dst));
    tele_linux_blit_rgba_to_bgra(dst, DST, src, SRC, W, H);
    for (size_t y = 0; y < H; ++y) {
        for (size_t x = 0; x < W; ++x) {
            const uint8_t *s = src+y*SRC+x*4, *d = dst+y*DST+x*4;
            CHECK(d[0] == s[2] && d[1] == s[1] && d[2] == s[0] && d[3] == s[3]);
        }
        for (size_t i = W*4; i < DST; ++i) CHECK(dst[y*DST+i] == 0xba);
    }
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    puts("PASS padded 37x19 blit (__ARM_NEON enabled, vector and scalar tail)");
#else
    puts("PASS padded 37x19 blit (__ARM_NEON disabled, scalar)");
#endif
}

static void video(uint32_t host) {
    uint8_t rgba[W*H*4], encoded[8192];
    for (size_t i = 0; i < sizeof(rgba); ++i) rgba[i] = (uint8_t)i;
    uint32_t v = tele_host_viewer_open(host, 1, 0, 0, 0, W, H, (const uint8_t *)"Test", 4);
    CHECK(v);
    OK(tele_host_viewer_present_rgba(host, v, W, H, rgba, sizeof(rgba)));
    uint32_t s = tele_host_stream_start_capture(host, v, 1, 30, 800, TELE_CODEC_TILE_NEON);
    CHECK(s);
    TeleHostFrameMeta m;
    CHECK(tele_host_stream_poll_encoded(host, s, &m, encoded, sizeof(encoded)) > 0);
    OK(tele_host_stream_reconfigure(host, s, 60, 1200, 1));
    int n = tele_host_stream_poll_encoded(host, s, &m, encoded, sizeof(encoded));
    CHECK(n > 13 && m.data_len == (uint32_t)n && m.is_keyframe && m.is_window);
    CHECK(m.codec == TELE_CODEC_TILE_NEON && m.width == W && m.height == H);
    OK(tele_host_viewer_present_encoded(host, v, &m, encoded, (size_t)n));
    OK(tele_host_stream_stop_capture(host, s));
    OK(tele_host_viewer_set_bounds(host, v, 5, 6, 100, 80));
    OK(tele_host_viewer_close(host, v));
    puts("PASS viewer RGBA, tile capture, forced IDR, decode and resize");
}

static int near_value(float a, float b) {
    return a-b < 0.0001f && b-a < 0.0001f;
}

static void sensors(void) {
    const struct { const char *file, *value; } attrs[] = {
        {"in_accel_x_raw","100"}, {"in_accel_y_raw","-20"}, {"in_accel_z_raw","981"},
        {"in_accel_scale","0.01"}, {"in_anglvel_x_raw","7"}, {"in_anglvel_y_raw","-8"},
        {"in_anglvel_z_raw","9"}, {"in_anglvel_scale","0.25"},
        {"in_angl_raw","945"}, {"in_angl_scale","0.1"},
        {"in_accel_x_offset","2"}, {"in_accel_y_scale","0.02"},
        {"in_anglvel_offset","1"}, {"in_anglvel_z_scale","0.5"}
    };
    char root[] = "/tmp/tele-iio-XXXXXX", dir[128];
    CHECK(mkdtemp(root));
    snprintf(dir, sizeof(dir), "%s/iio:device0", root);
    CHECK(!mkdir(dir, 0700));
    int fd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(fd >= 0);
    for (size_t i = 0; i < COUNT(attrs); ++i) {
        int f = openat(fd, attrs[i].file, O_CREAT | O_EXCL | O_WRONLY, 0600);
        CHECK(f >= 0 && dprintf(f, "%s\n", attrs[i].value) > 0 && !close(f));
    }
    CHECK(!setenv("TELE_LINUX_IIO_ROOT", root, 1));
    uint32_t host = tele_host_init(1);
    CHECK(host && (tele_host_capabilities(host) & TELE_CAP_IMU_SENSOR));
    TeleHostSensorSample s;
    BAD(tele_host_sensor_read(0, &s));
    BAD(tele_host_sensor_read(host, NULL));
    OK(tele_host_sensor_read(host, &s));
    CHECK(s.timestamp_us && s.valid_mask == 7);
    CHECK(near_value(s.accel_x, 1.02f) && near_value(s.accel_y, -0.4f));
    CHECK(near_value(s.accel_z, 9.81f) && near_value(s.lid_angle_deg, 94.5f));
    CHECK(near_value(s.gyro_x, 2) && near_value(s.gyro_y, -1.75f) && near_value(s.gyro_z, 5));
    for (size_t i = 0; i < COUNT(attrs); ++i) CHECK(!unlinkat(fd, attrs[i].file, 0));
    OK(tele_host_sensor_read(host, &s));
    CHECK(!s.valid_mask && s.lid_angle_deg == -1 && !s.accel_x && !s.gyro_x);
    OK(tele_host_shutdown(host));
    CHECK(!close(fd) && !rmdir(dir));
    /* Empty IIO root caches has_iio = 0 so sensor_read skips directory scanning. */
    uint32_t empty_host = tele_host_init(1);
    CHECK(empty_host && !(tele_host_capabilities(empty_host) & TELE_CAP_IMU_SENSOR));
    TeleLinuxHost *eh = tele_linux_host_lock(empty_host);
    CHECK(eh && eh->has_iio == 0);
    tele_linux_host_unlock(eh);
    OK(tele_host_sensor_read(empty_host, &s));
    CHECK(!s.valid_mask && s.lid_angle_deg == -1);
    OK(tele_host_shutdown(empty_host));
    CHECK(!rmdir(root) && !unsetenv("TELE_LINUX_IIO_ROOT"));
    puts("PASS synthetic IIO accelerometer, gyro, lid, offsets, removal and cached empty root");
}

static void audio(uint32_t host) {
    float mono[127] = {0.75f}, stereo[254];
    for (size_t i = 0; i < COUNT(stereo); ++i) stereo[i] = 1;
    TeleHostAudioStamp t;
    BAD(tele_host_audio_ultrasonic_tx(host, NULL, 1, NULL));
    BAD(tele_host_audio_ultrasonic_rx(host, NULL, 1, NULL));
    BAD(tele_host_audio_ultrasonic_rx(host, stereo, SIZE_MAX, NULL));
    OK(tele_host_audio_ultrasonic_tx(host, mono, COUNT(mono), &t));
    CHECK(t.timestamp_us && t.frames == 127 && t.channels == 1 && t.sample_rate == 48000);
    CHECK(tele_host_audio_ultrasonic_rx(host, stereo, 127, &t) == 127);
    CHECK(t.timestamp_us && t.frames == 127 && t.channels == 2 && t.sample_rate == 48000);
    for (size_t i = 0; i < COUNT(stereo); ++i) CHECK(stereo[i] == 0);
    OK(tele_host_audio_ultrasonic_tx(host, NULL, 0, NULL));
    OK(tele_host_audio_ultrasonic_rx(host, NULL, 0, NULL));
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->headless && !h->alsa && !h->pulse && h->accel_evdev_fd == -1);
    tele_linux_host_unlock(h);
    puts("PASS headless 48 kHz TX/RX stamps and stereo silence");
}

static void sharing(uint32_t host) {
    const uint8_t payload[] = {1, 0, 255, 8}, marker[140] = {7};
    uint8_t out[128];
    TeleHostClipMeta m;
    uint64_t gen = clock_of(host).clipboard_gen;
    BAD(tele_host_clipboard_write(host, 99, NULL, 0, payload, sizeof(payload)));
    for (uint32_t f = TELE_CLIP_TEXT; f <= TELE_CLIP_PNG; ++f) {
        OK(tele_host_clipboard_write(host, f, marker, sizeof(marker), payload, sizeof(payload)));
        ++gen;
        CHECK(clock_of(host).clipboard_gen == gen);
        CHECK(tele_host_clipboard_read(host, &m, out, 2) == 2);
        CHECK(m.format == f && m.data_len == sizeof(payload) && m.change_count == gen);
        CHECK(!m.is_private && !m.is_files && !memcmp(out, payload, 2));
        CHECK(tele_host_clipboard_read(host, &m, out, sizeof(out)) == 4);
        CHECK(!memcmp(out, payload, sizeof(payload)));
    }
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->clipboard.marker_len == 128 && h->clipboard.marker[0] == 7);
    h->clipboard.is_private = 1;
    tele_linux_host_unlock(h);
    out[0] = 42;
    CHECK(!tele_host_clipboard_read(host, &m, out, sizeof(out)));
    CHECK(m.is_private && !m.data_len && out[0] == 42);
    const uint8_t paths[] = "/tmp/a b\0/tmp/second";
    CHECK(!tele_host_dnd_active_files(host, out, sizeof(out)));
    const uint8_t empty[] = "\0", middle[] = "/a\0\0/b", leading[] = "\0/a";
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, NULL, 1));
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, paths, 0));
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, paths, SIZE_MAX));
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, empty, sizeof(empty)-1));
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, middle, sizeof(middle)-1));
    BAD(tele_host_dnd_begin_native_drag(host, 0, 0, leading, sizeof(leading)-1));
    for (size_t n = sizeof(paths)-1; n <= sizeof(paths); ++n) {
        OK(tele_host_dnd_begin_native_drag(host, 1, 2, paths, n));
        memset(out, 0xff, sizeof(out));
        CHECK(tele_host_dnd_active_files(host, out, sizeof(out)) == (int)n);
        CHECK(!memcmp(out, paths, n));
    }
    puts("PASS clipboard formats, privacy, generation and NUL-separated file drag");
}

int tele_linux_ui_onboarding_state(uint32_t host, uint8_t *out_pending, uint8_t *out_hint_sent,
                                   char *out_tip, size_t tip_cap);

static void text_actions(uint32_t host) {
    TeleHostUiAction rename = {.kind=TELE_UI_ACT_RENAME_DEVICE, .flags=7};
    TeleHostUiAction ticket = {.kind=TELE_UI_ACT_PAIR_TICKET, .target_lo=42};
    TeleHostUiAction out = rename;
    uint8_t buf[1024], payload[1025];
    memset(payload, 'A', sizeof payload);
    BAD(tele_linux_ui_push_text_action(0, &rename, payload, 1));
    BAD(tele_linux_ui_push_text_action(host, NULL, payload, 1));
    BAD(tele_linux_ui_push_text_action(host, &rename, NULL, 1));
    BAD(tele_linux_ui_push_text_action(host, &rename, payload, 0));
    BAD(tele_linux_ui_push_text_action(host, &rename, payload, sizeof payload));
    BAD(tele_host_ui_poll_text(0, &out, buf, sizeof buf));
    BAD(tele_host_ui_poll_text(host, NULL, buf, sizeof buf));
    BAD(tele_host_ui_poll_text(host, &out, NULL, sizeof buf));
    BAD(tele_host_ui_poll_text(host, &out, buf, 0));
    CHECK(!tele_host_ui_poll_text(host, &out, buf, sizeof buf));
    CHECK(out.kind == TELE_UI_ACT_NONE && !out.flags);

    const uint8_t name[] = "Café";
    OK(tele_linux_ui_push_text_action(host, &rename, name, sizeof name-1));
    OK(tele_linux_ui_push_text_action(host, &ticket, (const uint8_t *)"code", 4));
    OK(tele_host_ui_pump(host, 5));
    BAD(tele_host_ui_poll_text(host, &out, buf, sizeof name-2));
    CHECK(tele_host_ui_poll_text(host, &out, buf, sizeof name-1) == (int32_t)sizeof name-1);
    CHECK(out.kind == rename.kind && out.flags == 7 && !memcmp(buf, name, sizeof name-1));
    CHECK(tele_host_ui_poll_text(host, &out, buf, sizeof buf) == 4);
    CHECK(out.kind == ticket.kind && out.target_lo == 42 && !memcmp(buf, "code", 4));

    for (unsigned i = 0; i < 16; ++i) {
        ticket.flags = i;
        payload[0] = 'a'+i;
        OK(tele_linux_ui_push_text_action(host, &ticket, payload, 1024));
    }
    CHECK(tele_linux_ui_push_text_action(host, &rename, name, sizeof name-1) == TELE_HOST_ERR_BUSY);
    for (unsigned i = 0; i < 16; ++i) {
        CHECK(tele_host_ui_poll_text(host, &out, buf, sizeof buf) == 1024);
        CHECK(out.flags == i && buf[0] == 'a'+i && buf[1023] == 'A');
    }
    CHECK(!tele_host_ui_poll_text(host, &out, buf, sizeof buf) && !out.target_lo);
}

static uint32_t check_tray(uint32_t host, const char *json, int visible, const char *expected) {
    if (json) OK(tele_host_ui_update_state_json(host, (const uint8_t *)json, strlen(json)));
    uint8_t shown;
    uint32_t updates;
    char tip[160];
    CHECK(tele_linux_ui_tray_state(host, &shown, &updates, tip, sizeof tip));
    CHECK(shown == visible && !strcmp(tip, expected));
    return updates;
}

static void tray(uint32_t host) {
    const char *ready = "Telesthetic · Ready";
    const char *away = "Telesthetic · Away Mode";
    const char *one = "{\"setup_completed\":true,\"peers\":[{\"online\":true,\"is_local\":true},"
                      "{\"online\":false},{\"nested\":{\"online\":true}},"
                      "{\"online\":true,\"nested\":{\"is_local\":true}}]}";
    check_tray(host, "{\"setup_completed\":false,\"away\":true}", 1,
               "Telesthetic · Finish first-run setup");
    check_tray(host, "{\"setup_completed\":true,\"device_name\":\"Caf\\u00e9 \\\"A\\\"\","
               "\"ignored\":{\"away\":true,\"peers\":[{\"online\":true}],"
               "\"show_menubar_icon\":false},\"text\":\"\\\"away\\\":true\"}",
               1, "Telesthetic · Café \"A\" · Ready");
    uint32_t updates = check_tray(host, one, 1, "Telesthetic · 1 device connected");
    CHECK(check_tray(host, one, 1, "Telesthetic · 1 device connected") == updates);
    CHECK(check_tray(host, "{\"setup_completed\":true,\"peers\":[{\"online\":true},"
                     "{\"is_local\":false,\"online\":true}]}", 1,
                     "Telesthetic · 2 devices connected") == updates+1);
    updates = check_tray(host, "{\"setup_completed\":true,\"away_mode\":true,"
                         "\"peers\":[{\"online\":true}]}", 1, away);
    CHECK(check_tray(host, "{\"setup_completed\":true,\"away\":true}", 1, away) == updates);
    updates = check_tray(host, "{\"setup_completed\":true,\"show_menubar_icon\":false}", 0, ready);
    CHECK(check_tray(host, "{\"setup_completed\":true,\"show_menubar_icon\":true}", 1, ready) == updates);
    TeleHostUiAction toggle = {.kind=TELE_UI_ACT_TOGGLE_MENUBAR, .flags=0};
    OK(tele_linux_ui_push_action(host, &toggle));
    CHECK(tele_host_ui_poll_action(host, &toggle) == 1);
    CHECK(check_tray(host, NULL, 0, ready) == updates);
    toggle = (TeleHostUiAction){.kind=TELE_UI_ACT_TOGGLE_MENUBAR, .flags=1};
    OK(tele_linux_ui_push_action(host, &toggle));
    CHECK(tele_host_ui_poll_action(host, &toggle) == 1);
    CHECK(check_tray(host, NULL, 1, ready) == updates);
    CHECK(check_tray(host, "{\"setup_completed\":true}", 1, ready) == updates);
}

static void ui(uint32_t host) {
    const uint8_t json[] = "{\"active\":true}";
    OK(tele_host_ui_update_state_json(host, json, sizeof(json)-1));
    OK(tele_host_ui_show_edge_glow(host, 5, 1.5f));
    TeleLinuxHost *h = tele_linux_host_lock(host);
    CHECK(h && h->pump_timer_fd >= 0 && !h->connection);
    CHECK(h->state_json_len == sizeof(json)-1 && !memcmp(h->state_json, json, sizeof(json)));
    CHECK(h->edge_style == 1);
    CHECK(h->glow_edge_mask == 5 && h->glow_intensity == 1);
    tele_linux_host_unlock(h);
    for (unsigned i = 0; i <= 5; ++i) {
        OK(tele_host_ui_set_edge_style(host, i));
        h = tele_linux_host_lock(host);
        CHECK(h->edge_style == i);
        tele_linux_host_unlock(h);
    }
    BAD(tele_host_ui_set_edge_style(host, 6));
    OK(tele_host_ui_show_edge_indicator(host, 18, 0.28f, 0.25f, 0.75f));
    BAD(tele_host_ui_show_edge_glow(host, 1, NAN));
    BAD(tele_host_ui_show_edge_indicator(host, 1, INFINITY, 0, 0));
    BAD(tele_host_ui_show_edge_indicator(host, 1, 1, NAN, 0));
    BAD(tele_host_ui_show_edge_indicator(host, 1, 1, 0, -INFINITY));
    h = tele_linux_host_lock(host);
    CHECK(h->glow_edge_mask == 2 && h->glow_intensity == 0.28f);
    CHECK(h->glow_pos_norm == 0.25f && h->glow_proximity == 0.75f);
    tele_linux_host_unlock(h);
    OK(tele_host_ui_show_edge_indicator(host, 4, 1, -1, 2));
    h = tele_linux_host_lock(host);
    CHECK(h->glow_pos_norm == 0 && h->glow_proximity == 1);
    tele_linux_host_unlock(h);
    OK(tele_host_ui_show_edge_glow(host, 4, -1));
    h = tele_linux_host_lock(host);
    CHECK(!h->glow_edge_mask && !h->glow_intensity);
    CHECK(h->glow_pos_norm == 0.5f && h->glow_proximity == 0);
    tele_linux_host_unlock(h);
    TeleHostUiAction a;
    const uint8_t pending[] = "{\"setup_completed\":false}";
    const uint8_t done[] = "{\"setup_completed\" : true }";
    const uint8_t unrelated[] = "{\"text\":\"\\\"setup_completed\\\":true\",\"nested\":{\"setup_completed\":true}}";
    uint8_t waiting, sent;
    char tip[160];
    OK(tele_host_ui_update_state_json(host, pending, sizeof pending - 1));
    CHECK(tele_linux_ui_onboarding_state(host, &waiting, &sent, tip, sizeof tip));
    CHECK(waiting && !sent && strstr(tip, "setup"));
    OK(tele_host_ui_update_state_json(host, unrelated, sizeof unrelated - 1));
    CHECK(tele_linux_ui_onboarding_state(host, &waiting, NULL, NULL, 0) && waiting);
    OK(tele_host_ui_update_state_json(host, done, sizeof done - 1));
    CHECK(tele_linux_ui_onboarding_state(host, &waiting, &sent, tip, sizeof tip));
    CHECK(!waiting && !sent && strstr(tip, "Ready"));
    OK(tele_host_ui_update_state_json(host, pending, sizeof pending - 1));
    CHECK(tele_linux_ui_onboarding_state(host, &waiting, NULL, NULL, 0) && waiting);
    a = (TeleHostUiAction){.kind=TELE_UI_ACT_COMPLETE_SETUP, .flags=3};
    OK(tele_linux_ui_push_action(host, &a));
    CHECK(tele_host_ui_poll_action(host, &a) == 1 && a.kind == TELE_UI_ACT_COMPLETE_SETUP && a.flags == 3);
    CHECK(tele_linux_ui_onboarding_state(host, &waiting, &sent, tip, sizeof tip));
    CHECK(!waiting && !sent && strstr(tip, "Ready"));
    a = (TeleHostUiAction){.kind=TELE_UI_ACT_OPEN_PRIVACY, .flags=4};
    OK(tele_linux_ui_push_action(host, &a));
    CHECK(tele_host_ui_poll_action(host, &a) == 1 && a.kind == TELE_UI_ACT_OPEN_PRIVACY && a.flags == 4);
    BAD(tele_linux_ui_push_action(host, NULL));
    BAD(tele_host_ui_poll_action(host, NULL));
    for (uint32_t i = 0; i < 64; ++i) {
        a = (TeleHostUiAction){.kind=TELE_UI_ACT_MOVE_DISPLAY, .target_lo=i};
        OK(tele_linux_ui_push_action(host, &a));
    }
    CHECK(tele_linux_ui_push_action(host, &a) == TELE_HOST_ERR_BUSY);
    OK(tele_host_ui_pump(host, 5));
    for (uint32_t i = 0; i < 64; ++i) {
        CHECK(tele_host_ui_poll_action(host, &a) == 1);
        CHECK(a.kind == TELE_UI_ACT_MOVE_DISPLAY && a.target_lo == i);
    }
    CHECK(!tele_host_ui_poll_action(host, &a) && a.kind == TELE_UI_ACT_NONE && !a.target_lo);
    OK(tele_host_ui_pump(host, 0));
    uint64_t start = clock_of(host).monotonic_us;
    OK(tele_host_ui_pump(host, 5));
    CHECK(clock_of(host).monotonic_us >= start+5000);
    puts("PASS UI state, glow, bounded FIFO and timer pump");
}

static void non_headless_probe(void) {
    const char *vars[] = {"DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET",
                          "HYPRLAND_INSTANCE_SIGNATURE", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR"};
    char *saved[COUNT(vars)] = {0};
    for (size_t i = 0; i < COUNT(vars); ++i) {
        const char *value = getenv(vars[i]);
        if (value) {
            saved[i] = strdup(value);
            CHECK(saved[i]);
        }
        CHECK(!unsetenv(vars[i]));
    }
    CHECK(!setenv("XDG_RUNTIME_DIR", "/dev/null", 1));
    for (int bogus = 0; bogus < 2; ++bogus) {
        if (bogus) {
            CHECK(!setenv("DISPLAY", ":99", 1));
            CHECK(!setenv("HYPRLAND_INSTANCE_SIGNATURE", "nonexistent", 1));
        }
        uint32_t h = tele_host_init(0);
        CHECK(h && (tele_host_capabilities(h) & TELE_CAP_CLIPBOARD));
        TeleHostDisplayInfo d;
        int32_t count = tele_host_list_displays(h, &d, 1);
        CHECK(count == 1 || (bogus && count == 0));
        if (!bogus) CHECK(d.is_virtual);
        TeleHostSensorSample sample;
        OK(tele_host_sensor_read(h, &sample));
        OK(tele_host_ui_pump(h, 0));
        OK(tele_host_shutdown(h));
    }
    for (size_t i = 0; i < COUNT(vars); ++i) {
        if (saved[i]) CHECK(!setenv(vars[i], saved[i], 1));
        else CHECK(!unsetenv(vars[i]));
        free(saved[i]);
    }
    puts("PASS desktop probe with missing and bogus display settings");
}

static void bt_kvm(uint32_t host) {
    TeleHostBtLocalInfo info = {0};
    OK(tele_host_bt_local_info(host, &info));
    CHECK(!info.powered);
    BAD(tele_host_bt_local_info(host, NULL));
    uint8_t pid[32] = {0x42}, addr[6] = {0x80, 0xa9, 0x97, 0x33, 0x90, 0x60}, zero[6] = {0}, fr[20] = {0xb2};
    TeleHostBtPeerConfig cfg = {.l2cap_psm = TELE_BT_KVM_PSM_DEFAULT, .enable_l2cap = 1, .enable_ble_gatt = 1};
    memcpy(cfg.bt_addr, addr, 6);
    BAD(tele_host_bt_set_peer(host, pid, 31, &cfg));
    OK(tele_host_bt_set_peer(host, pid, 32, &cfg));
    BAD(tele_host_bt_request_pair(host, pid, 32, zero, 6, 30));
    OK(tele_host_bt_request_pair(host, pid, 32, addr, 6, 30));
    BAD(tele_host_bt_send_frame(host, pid, 32, fr, 19));
    CHECK(tele_host_bt_send_frame(host, pid, 32, fr, 20) == TELE_BT_LANE_NONE);
    TeleHostBtFrame out[4];
    CHECK(tele_host_bt_poll_frame(host, out, 4) == 0);
    TeleHostBtPeerStats st = {0};
    OK(tele_host_bt_peer_stats(host, pid, 32, &st));
    CHECK(st.active_lane == TELE_BT_LANE_NONE && st.pairing_state == TELE_BT_PAIR_IN_PROGRESS);
    OK(tele_host_bt_disconnect_peer(host, pid, 32));
    puts("PASS BT KVM ABI validation and lifecycle");
}

int main(void) {
    non_headless_probe();
    uint32_t host = tele_host_init(1);
    CHECK(host);
    lifecycle(host);
    displays(host);
    windows(host);
    input(host);
    uinput_key_scroll_and_warp(host);
    uinput_gestures(host);
    blit();
    video(host);
    sensors();
    audio(host);
    alsa_nonblock_rx(host);
    sharing(host);
    ui(host);
    text_actions(host);
    tray(host);
    bt_kvm(host);
    OK(tele_host_shutdown(host));
    CHECK(!tele_linux_ui_onboarding_state(host, NULL, NULL, NULL, 0));
    BAD(tele_host_shutdown(host));
    CHECK(!tele_host_capabilities(host));
    BAD(tele_host_ui_pump(host, 0));
    CHECK(!tele_linux_ui_tray_state(host, NULL, NULL, NULL, 0));
    TeleHostUiAction meta = {0};
    uint8_t byte = 'a';
    BAD(tele_host_ui_poll_text(host, &meta, &byte, 1));
    BAD(tele_linux_ui_push_text_action(host, &meta, &byte, 1));
    puts("PASS shutdown and stale handle rejection. Linux host tests passed.");
    return 0;
}
