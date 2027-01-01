#include "../host_linux_internal.h"
#include <sys/stat.h>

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
    uint32_t id = tele_host_create_virtual_display(host, 800, 600, 1250, 60000);
    CHECK(id && id != primary);
    CHECK(tele_host_list_displays(host, d, COUNT(d)) == 2);
    CHECK(d[1].display_id == id && d[1].is_virtual);
    CHECK(d[1].width == 800 && d[1].height == 600 && d[1].scale_milli == 1250);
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
    OK(tele_host_input_set_capture(host, 1, 3));
    for (size_t i = 0; i < COUNT(in); ++i) OK(tele_host_input_inject(host, &in[i]));
    OK(tele_host_input_release_all(host));
    CHECK(tele_host_input_poll(host, events, COUNT(events)) == 5);
    for (size_t i = 0; i < COUNT(in); ++i) {
        CHECK(events[i].kind == in[i].kind && events[i].value == in[i].value);
        CHECK(events[i].timestamp_us && events[i].code == in[i].code);
    }
    CHECK(events[2].dx == -4 && events[2].dy == 8);
    CHECK(events[3].kind == TELE_IN_KEY && events[3].code == 65 && !events[3].value);
    CHECK(events[4].kind == TELE_IN_BUTTON && events[4].code == 1 && !events[4].value);
    OK(tele_host_input_release_all(host));
    CHECK(!tele_host_input_poll(host, events, COUNT(events)));
    OK(tele_host_cursor_warp(host, 88, 99, 1));
    OK(tele_host_input_set_capture(host, 0, 0));
    puts("PASS capture, injection, release, poll and warp");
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
    CHECK(!close(fd) && !rmdir(dir) && !rmdir(root) && !unsetenv("TELE_LINUX_IIO_ROOT"));
    puts("PASS synthetic IIO accelerometer, gyro, lid, offsets and removal");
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
    CHECK(h->glow_edge_mask == 5 && h->glow_intensity == 1);
    tele_linux_host_unlock(h);
    OK(tele_host_ui_show_edge_glow(host, 0, -1));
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

int main(void) {
    non_headless_probe();
    uint32_t host = tele_host_init(1);
    CHECK(host);
    lifecycle(host);
    displays(host);
    windows(host);
    input(host);
    blit();
    video(host);
    sensors();
    audio(host);
    sharing(host);
    ui(host);
    text_actions(host);
    tray(host);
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
    puts("PASS shutdown and stale handle rejection. All 35 host exports exercised.");
    return 0;
}
