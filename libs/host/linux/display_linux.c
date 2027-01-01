#define TELE_LINUX_DISPLAY
#include "host_linux_internal.h"
#include <linux/videodev2.h>
#include <glob.h>
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#endif

static int dimensions(uint32_t w, uint32_t h) {
    return w && h && w <= 16384 && h <= 16384 && w*h <= 33554432;
}

void tele_linux_blit_rgba_to_bgra(uint8_t *dst, size_t ds, const uint8_t *src, size_t ss,
                                  uint32_t width, uint32_t height) {
    if (!dst || !src || !height || !width || SIZE_MAX / width < 4) return;
    size_t row = (size_t)width * 4;
    if (ds < row || ss < row || (height-1) > (SIZE_MAX-row)/ds ||
        (height-1) > (SIZE_MAX-row)/ss) return;
    for (uint32_t y = 0; y < height; ++y) {
        const uint8_t *s = src + y*ss;
        uint8_t *d = dst + y*ds;
        uint32_t x = 0;
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
        for (; width-x >= 16; x += 16, d += 64, s += 64) {
            uint8x16x4_t p = vld4q_u8(s);
            uint8x16_t r = p.val[0];
            p.val[0] = p.val[2];
            p.val[2] = r;
            vst4q_u8(d, p);
        }
#endif
        for (; x < width; ++x, s += 4, d += 4) {
            uint8_t r = s[0];
            d[0] = s[2];
            d[1] = s[1];
            d[2] = r;
            d[3] = s[3];
        }
    }
}

static int probe_video(void) {
    glob_t paths = {0};
    int found = 0;
    if (!glob("/dev/video*", 0, NULL, &paths)) {
        for (size_t i = 0; !found && i < paths.gl_pathc; ++i) {
            int fd = open(paths.gl_pathv[i], O_RDWR | O_NONBLOCK | O_CLOEXEC);
            if (fd < 0) continue;
            struct v4l2_capability c = {0};
            if (!ioctl(fd, VIDIOC_QUERYCAP, &c)) {
                uint32_t flags = c.capabilities & V4L2_CAP_DEVICE_CAPS ? c.device_caps : c.capabilities;
                if (flags & (V4L2_CAP_VIDEO_M2M_MPLANE | V4L2_CAP_VIDEO_M2M)) {
                    struct v4l2_fmtdesc f = {.type = flags & V4L2_CAP_VIDEO_M2M_MPLANE ?
                        V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE : V4L2_BUF_TYPE_VIDEO_CAPTURE};
                    for (; f.index < 256 && !ioctl(fd, VIDIOC_ENUM_FMT, &f); ++f.index)
                        if (f.pixelformat == V4L2_PIX_FMT_H264 ||
                            f.pixelformat == v4l2_fourcc('H','E','V','C')) found = 1;
                }
            }
            close(fd);
        }
    }
    globfree(&paths);
    return found;
}

static size_t list(TeleLinuxHost *h, TeleHostDisplayInfo *out, size_t cap);

void tele_linux_display_init(TeleLinuxHost *h) {
    for (size_t i = 0; i < COUNT(h->streams); ++i) h->streams[i].v4l2_fd = -1;
    if (h->headless) {
        h->caps |= TELE_CAP_SCREEN_CAPTURE | TELE_CAP_WINDOW_CAPTURE;
        return;
    }
    h->va = tele_open("libva.so.2");
    h->has_m2m = probe_video();
    if (h->session != TELE_SESSION_X11) {
        h->wayland = tele_open("libwayland-client.so.0");
        TeleWayland *probe = tele_wl_connect(h->wayland);
        h->has_screencopy = probe && probe->screencopy;
        tele_wl_close(probe);
        h->pipewire = tele_open("libpipewire-0.3.so.0");
        const char *(*version)(void);
        h->has_pipewire = LOAD(h->pipewire, pw_get_library_version, version) && version();
    }
    TeleX11 *x = &h->x11;
    if (x->d) {
        x->randr = tele_open("libXrandr.so.2");
        x->ext = tele_open("libXext.so.6");
        x->composite = tele_open("libXcomposite.so.1");
        int (*shm)(Display *), (*composite)(Display *, int *, int *);
        int a, b;
        h->has_shm = LOAD(x->ext, XShmQueryExtension, shm) && shm(x->d);
        h->has_composite = LOAD(x->composite, XCompositeQueryExtension, composite) &&
                           composite(x->d, &a, &b);
        if (h->session == TELE_SESSION_X11) h->caps |= TELE_CAP_SCREEN_CAPTURE | TELE_CAP_WINDOW_CAPTURE;
    }
    TeleHostDisplayInfo initial[16];
    list(h, initial, COUNT(initial));
}

typedef struct {
    Xid name;
    int primary, automatic, noutput, x, y, width, height, mwidth, mheight;
    Xid *outputs;
} Monitor;

static size_t randr_list(TeleX11 *x, TeleHostDisplayInfo *out, size_t cap) {
    Monitor *(*get)(Display *, Xid, int, int *);
    void (*release)(Monitor *);
    int (*version)(Display *, int *, int *);
    int major, minor, count = 0;
    size_t n = 0;
    if (!x->d || !LOAD(x->randr, XRRQueryVersion, version) || !version(x->d, &major, &minor) ||
        (major == 1 && minor < 5) || !LOAD(x->randr, XRRGetMonitors, get) ||
        !LOAD(x->randr, XRRFreeMonitors, release)) return 0;
    Monitor *m = get(x->d, x->root, 1, &count);
    if (!m) return 0;
    for (int i = 0; i < count && n < cap; ++i) {
        out[n++] = (TeleHostDisplayInfo){.display_id=m[i].name, .x=m[i].x, .y=m[i].y,
            .width=m[i].width, .height=m[i].height, .is_primary=!!m[i].primary,
            .scale_milli=1000, .refresh_mhz=60000};
    }
    release(m);
    return n;
}

static size_t drm_list(TeleHostDisplayInfo *out, size_t cap) {
    glob_t paths = {0};
    size_t n = 0;
    int x = 0;
    char card[32] = {0};
    if (!glob("/sys/class/drm/card*-*/status", 0, NULL, &paths)) {
        for (size_t i = 0; i < paths.gl_pathc && n < cap; ++i) {
            char *path = paths.gl_pathv[i], state[32];
            const char *name = path + 15, *dash = strchr(name, '-');
            size_t clen = dash ? (size_t)(dash - name) : 0;
            if (!clen || clen >= sizeof(card)) continue;
            if (card[0] && (strlen(card) != clen || memcmp(card, name, clen))) continue;
            FILE *file = fopen(path, "re");
            if (!file) continue;
            int connected = fgets(state, sizeof(state), file) && !strcmp(state, "connected\n");
            fclose(file);
            if (!connected) continue;
            strcpy(strrchr(path, '/')+1, "modes");
            file = fopen(path, "re");
            if (!file) continue;
            unsigned w, height;
            if (fscanf(file, "%ux%u", &w, &height) == 2 && dimensions(w, height)) {
                if (!card[0]) { memcpy(card, name, clen); card[clen] = 0; }
                out[n] = (TeleHostDisplayInfo){.display_id=(uint32_t)(n+1), .width=w, .height=height,
                    .scale_milli=1000, .refresh_mhz=60000, .x=x, .is_primary=!n};
                ++n;
                x += (int)w;
            }
            fclose(file);
        }
    }
    globfree(&paths);
    return n;
}

static size_t hypr_list(TeleLinuxHost *h, TeleHostDisplayInfo *out, size_t cap) {
    char buf[65536];
    if (tele_linux_hypr_ipc("j/monitors", buf, sizeof(buf))) return 0;
    size_t n = 0;
    char *p = buf;
    while (n < cap && (p = strstr(p, "\"id\""))) {
        char *next = strstr(p+4, "\"id\"");
        if (next) *next = 0;
        int own = 0;
        for (size_t i = 0; i < COUNT(h->virtuals); ++i)
            if (h->virtuals[i].name[0] && strstr(p, h->virtuals[i].name)) own = 1;
        unsigned rw = strtoul(tele_field(p, "\"width\""), NULL, 10), rh = strtoul(tele_field(p, "\"height\""), NULL, 10);
        int tr = atoi(tele_field(p, "\"transform\""));
        double scale = atof(tele_field(p, "\"scale\"")), hz = atof(tele_field(p, "\"refreshRate\""));
        double sc = scale > 0 && scale < 100 ? scale : 1.0;
        unsigned w = (unsigned)(((tr & 1) ? rh : rw) / sc + 0.5), height = (unsigned)(((tr & 1) ? rw : rh) / sc + 0.5);
        if (!own && dimensions(w, height))
            out[n++] = (TeleHostDisplayInfo){.display_id=1u+strtoul(tele_field(p, "\"id\""), NULL, 10),
                .width=w, .height=height, .x=atoi(tele_field(p, "\"x\"")), .y=atoi(tele_field(p, "\"y\"")),
                .scale_milli=(unsigned)(sc*1000 + 0.5), .refresh_mhz=hz > 0 && hz < 10000 ? (unsigned)(hz*1000) : 60000,
                .is_primary=!strncmp(tele_field(p, "\"focused\""), "true", 4)};
        if (!next) break;
        *next = '"';
        p = next;
    }
    return n;
}

static size_t list(TeleLinuxHost *h, TeleHostDisplayInfo *out, size_t cap) {
    if (!cap) return 0;
    size_t n = 0;
    if (h->headless) {
        out[n++] = (TeleHostDisplayInfo){.display_id=1, .width=1920, .height=1080,
            .scale_milli=1000, .refresh_mhz=60000, .is_primary=1, .is_virtual=1};
    } else {
        if (h->session == TELE_SESSION_HYPRLAND) n = hypr_list(h, out, cap);
        if (!n && h->session == TELE_SESSION_WAYLAND) n = tele_wl_list_outputs(h->wayland, out, cap);
        if (!n) n = randr_list(&h->x11, out, cap);
        if (!n && h->session == TELE_SESSION_X11 && h->x11.d) {
            Xid root;
            unsigned border, depth;
            TeleHostDisplayInfo d = {.display_id=1, .is_primary=1, .scale_milli=1000, .refresh_mhz=60000};
            if (h->x11.geometry(h->x11.d, h->x11.root, &root, &d.x, &d.y, &d.width,
                                &d.height, &border, &depth)) out[n++] = d;
        }
        if (!n) n = drm_list(out, cap);
        int primary = 0;
        for (size_t i = 0; i < n; ++i) primary |= out[i].is_primary;
        if (n && !primary) out[0].is_primary = 1;
    }
    size_t phys = n;
    for (size_t i = 0; i < COUNT(h->virtuals) && n < cap; ++i)
        if (h->virtuals[i].info.display_id) out[n++] = h->virtuals[i].info;
    if (phys) {
        int32_t x0 = out[0].x, y0 = out[0].y;
        int64_t x1 = (int64_t)x0 + out[0].width, y1 = (int64_t)y0 + out[0].height;
        for (size_t i = 1; i < phys; ++i) {
            if (out[i].x < x0) x0 = out[i].x;
            if (out[i].y < y0) y0 = out[i].y;
            if ((int64_t)out[i].x + out[i].width > x1) x1 = (int64_t)out[i].x + out[i].width;
            if ((int64_t)out[i].y + out[i].height > y1) y1 = (int64_t)out[i].y + out[i].height;
        }
        h->display_x = x0;
        h->display_y = y0;
        h->display_w = x1 > x0 ? (uint32_t)(x1 - x0) : 1;
        h->display_h = y1 > y0 ? (uint32_t)(y1 - y0) : 1;
    }
    return n;
}

int32_t tele_host_list_displays(uint32_t host, TeleHostDisplayInfo *out, size_t cap) {
    if (!out && cap) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int32_t n = list(h, out, cap);
    tele_linux_host_unlock(h);
    return n;
}

static int output_cmd(const char *op, const char *name) {
    char cmd[128], reply[512];
    snprintf(cmd, sizeof(cmd), "output %s %s", op, name);
    return !tele_linux_hypr_ipc(cmd, reply, sizeof(reply)) && !strncmp(reply, "ok", 2);
}

uint32_t tele_host_create_virtual_display(uint32_t host, uint32_t w, uint32_t height,
                                          uint32_t scale, uint32_t refresh) {
    if (!dimensions(w, height) || !scale || !refresh) return 0;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return 0;
    uint32_t id = 0;
    for (size_t i = 0; i < COUNT(h->virtuals); ++i) {
        TeleLinuxOutput *o = &h->virtuals[i];
        if (o->info.display_id || o->name[0]) continue;
        uint32_t candidate = ++h->next_id;
        if (h->session == TELE_SESSION_HYPRLAND) {
            snprintf(o->name, sizeof(o->name), "TELE-%d-%u-%u", getpid(), host, candidate);
            if (!output_cmd("create headless", o->name)) {
                o->name[0] = 0;
                break;
            }
            char cmd[192], reply[256];
            snprintf(cmd, sizeof(cmd), "keyword monitor %s,%ux%u@%u.%03u,auto,%u.%03u",
                     o->name, w, height, refresh/1000, refresh%1000, scale/1000, scale%1000);
            if (tele_linux_hypr_ipc(cmd, reply, sizeof(reply)) || strncmp(reply, "ok", 2)) {
                if (output_cmd("remove", o->name)) o->name[0] = 0;
                break;
            }
        }
        id = candidate;
        o->info = (TeleHostDisplayInfo){.display_id=id, .width=w, .height=height,
            .scale_milli=scale, .refresh_mhz=refresh, .is_virtual=1};
        break;
    }
    tele_linux_host_unlock(h);
    return id;
}

static int remove_output(TeleLinuxOutput *o) {
    if (o->name[0] && !output_cmd("remove", o->name)) return TELE_HOST_ERR_IO;
    *o = (TeleLinuxOutput){0};
    return 0;
}

int32_t tele_host_destroy_virtual_display(uint32_t host, uint32_t id) {
    if (!id) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = TELE_HOST_ERR_ARG;
    for (size_t i = 0; i < COUNT(h->virtuals); ++i)
        if (h->virtuals[i].info.display_id == id) rc = remove_output(&h->virtuals[i]);
    tele_linux_host_unlock(h);
    return rc;
}

static TeleLinuxStream *stream(TeleLinuxHost *h, uint32_t id) {
    for (size_t i = 0; i < COUNT(h->streams); ++i)
        if (h->streams[i].id == id) return &h->streams[i];
    return NULL;
}

static TeleLinuxViewer *viewer(TeleLinuxHost *h, uint32_t id);

static int source(TeleLinuxHost *h, TeleLinuxStream *s) {
    TeleX11 *x = &h->x11;
    if (s->is_window) {
        if (h->headless) {
            TeleLinuxViewer *v = s->target_id ? viewer(h, s->target_id) : NULL;
            if (v) {
                s->width = v->surface_w ? v->surface_w : v->width;
                s->height = v->surface_h ? v->surface_h : v->height;
                return 1;
            }
            s->width = h->drag.width ? h->drag.width : 1280;
            s->height = h->drag.height ? h->drag.height : 720;
            return dimensions(s->width, s->height);
        }
        Xid root;
        int left, top;
        unsigned border, depth;
        s->drawable = s->target_id;
        return h->session == TELE_SESSION_X11 && x->d && s->drawable &&
            x->geometry(x->d, s->drawable, &root, &left, &top, &s->width, &s->height,
                        &border, &depth) && dimensions(s->width, s->height);
    }
    TeleHostDisplayInfo displays[64];
    size_t n = list(h, displays, COUNT(displays));
    for (size_t i = 0; i < n; ++i) {
        TeleHostDisplayInfo d = displays[i];
        if (s->target_id ? d.display_id != s->target_id : !d.is_primary) continue;
        s->width = d.width;
        s->height = d.height;
        s->x = d.x;
        s->y = d.y;
        if (!d.is_virtual) s->drawable = x->root;
        return dimensions(d.width, d.height) && (d.is_virtual || (h->session == TELE_SESSION_X11 && x->d));
    }
    return 0;
}

uint32_t tele_host_stream_start_capture(uint32_t host, uint32_t target, uint8_t window,
                                         uint32_t fps, uint32_t bitrate, uint32_t codec) {
    if (!fps || fps > 1000000) return 0;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return 0;
    TeleLinuxStream *s = stream(h, 0);
    uint32_t id = 0;
    if (s) {
        *s = (TeleLinuxStream){.target_id=target, .is_window=!!window, .fps=fps,
            .bitrate_kbps=bitrate, .preferred_codec=codec, .active_codec=TELE_CODEC_TILE_NEON,
            .idr_requested=1, .v4l2_fd=-1};
        if (source(h, s)) id = s->id = ++h->next_id;
    }
    tele_linux_host_unlock(h);
    return id;
}

int32_t tele_host_stream_reconfigure(uint32_t host, uint32_t id, uint32_t fps,
                                      uint32_t bitrate, uint8_t idr) {
    if (!id || !fps || fps > 1000000) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxStream *s = stream(h, id);
    if (s) {
        s->fps = fps;
        s->bitrate_kbps = bitrate;
        s->idr_requested |= !!idr;
    }
    int rc = s ? 0 : TELE_HOST_ERR_ARG;
    tele_linux_host_unlock(h);
    return rc;
}

static uint8_t *snapshot(TeleX11 *x, TeleLinuxStream *s) {
    XImage *(*get)(Display *, Xid, int, int, unsigned, unsigned, unsigned long, int);
    unsigned long (*pixel)(XImage *, int, int);
    int (*destroy)(XImage *);
    if (!LOAD(x->lib, XGetImage, get) || !LOAD(x->lib, XGetPixel, pixel) ||
        !LOAD(x->lib, XDestroyImage, destroy)) return NULL;
    XImage *image = get(x->d, s->drawable, s->x, s->y, s->width, s->height, ~0UL, 2);
    if (!image) return NULL;
    uint8_t *buf = malloc(s->width*s->height*4);
    if (buf) {
        uint8_t *p = buf;
        for (unsigned y = 0; y < s->height; ++y)
            for (unsigned col = 0; col < s->width; ++col) {
                unsigned long v = pixel(image, col, y);
                *p++ = v;
                *p++ = v >> 8;
                *p++ = v >> 16;
                *p++ = 255;
            }
    }
    destroy(image);
    return buf;
}

/* libs/stream/tile_codec.blood: TT v1, big-endian, row-major RGBA. */
enum { HEADER = 13, TILE = 16 };
static void put16(uint8_t *p, unsigned v) { p[0] = v >> 8; p[1] = v; }
static unsigned get16(const uint8_t *p) { return ((unsigned)p[0] << 8) | p[1]; }
static unsigned span(unsigned n) { return n < TILE ? n : TILE; }

static size_t encode(TeleLinuxStream *s, uint8_t *pixels, uint8_t *out, size_t cap) {
    if (cap < HEADER) return 0;
    memcpy(out, "TT\1\20", 4);
    out[4] = s->idr_requested;
    put16(out+5, s->width);
    put16(out+7, s->height);
    size_t n = HEADER;
    unsigned dirty = 0, stride = s->width*4;
    for (unsigned y = 0; y < s->height; y += TILE) {
        for (unsigned x = 0; x < s->width; x += TILE) {
            unsigned cols = span(s->width-x), rows = span(s->height-y);
            size_t offset = y*stride + x*4;
            int changed = s->idr_requested;
            for (unsigned j = 0; pixels && !changed && j < rows; ++j) {
                size_t pos = offset + j*stride;
                changed = memcmp(pixels+pos, s->capture_buf+pos, cols*4);
            }
            if (!changed) continue;
            uint8_t raw[TILE*TILE*4] = {0,0,0,255};
            int solid = 1;
            for (unsigned j = 0; pixels && j < rows; ++j) {
                tele_linux_blit_rgba_to_bgra(raw+j*cols*4, cols*4, pixels+offset+j*stride,
                                              stride, cols, 1);
                for (unsigned k = 0; solid && k < cols; ++k)
                    solid = !memcmp(raw, raw+(j*cols+k)*4, 4);
            }
            unsigned bytes = solid ? 5 : rows*cols*4;
            if (cap-n < 7+bytes) return 0;
            put16(out+n, x/TILE);
            put16(out+n+2, y/TILE);
            out[n+4] = solid;
            put16(out+n+5, bytes);
            n += 7;
            if (solid) out[n++] = rows*cols-1;
            memcpy(out+n, raw, solid ? 4 : bytes);
            n += solid ? 4 : bytes;
            ++dirty;
        }
    }
    put16(out+9, dirty >> 16);
    put16(out+11, dirty);
    return n;
}

int32_t tele_host_stream_poll_encoded(uint32_t host, uint32_t id, TeleHostFrameMeta *meta,
                                       uint8_t *out, size_t cap) {
    if (!id || !meta || !out) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxStream *s = stream(h, id);
    uint64_t now = tele_linux_now_us();
    int rc = TELE_HOST_ERR_ARG;
    *meta = (TeleHostFrameMeta){0};
    if (!s) goto done;
    rc = 0;
    if (!s->idr_requested && now-s->last_frame_us < 1000000/s->fps) goto done;
    uint8_t *pixels = s->drawable ? snapshot(&h->x11, s) : NULL;
    if (h->headless && s->is_window && s->target_id) {
        TeleLinuxViewer *v = viewer(h, s->target_id);
        if (v && v->bgra_buf) {
            if (!s->capture_buf || v->surface_w != s->width || v->surface_h != s->height)
                s->idr_requested = 1;
            s->width = v->surface_w;
            s->height = v->surface_h;
            size_t bytes = s->width*s->height*4;
            pixels = malloc(bytes);
            if (!pixels) {
                rc = TELE_HOST_ERR_IO;
                goto done;
            }
            memcpy(pixels, v->bgra_buf, bytes);
        } else if (s->capture_buf) s->idr_requested = 1;
    }
    if (s->drawable && !pixels) {
        rc = TELE_HOST_ERR_IO;
        goto done;
    }
    size_t n = encode(s, pixels, out, cap);
    if (!n) {
        free(pixels);
        rc = TELE_HOST_ERR_ARG;
        goto done;
    }
    *meta = (TeleHostFrameMeta){.pts_us=now, .width=s->width, .height=s->height,
        .codec=s->active_codec, .data_len=n, .is_keyframe=s->idr_requested, .is_window=s->is_window};
    free(s->capture_buf);
    s->capture_buf = pixels;
    s->capture_cap = pixels ? s->width*s->height*4 : 0;
    s->last_frame_us = now;
    ++s->frame_seq;
    s->idr_requested = 0;
    rc = (int32_t)n;
done:
    tele_linux_host_unlock(h);
    return rc;
}

static void stop(TeleLinuxStream *s) {
    free(s->capture_buf);
    if (s->v4l2_fd >= 0) close(s->v4l2_fd);
    *s = (TeleLinuxStream){.v4l2_fd=-1};
}

int32_t tele_host_stream_stop_capture(uint32_t host, uint32_t id) {
    if (!id) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxStream *s = stream(h, id);
    if (s) stop(s);
    int rc = s ? 0 : TELE_HOST_ERR_ARG;
    tele_linux_host_unlock(h);
    return rc;
}

static TeleLinuxViewer *viewer(TeleLinuxHost *h, uint32_t id) {
    for (size_t i = 0; i < COUNT(h->viewers); ++i)
        if (h->viewers[i].id == id) return &h->viewers[i];
    return NULL;
}

static int make_window(TeleX11 *x, TeleLinuxViewer *v) {
    Xid (*create)(Display *, Xid, int, int, unsigned, unsigned, unsigned, Xid, Xid);
    int (*title)(Display *, Xid, const char *), (*map)(Display *, Xid);
    int (*change)(Display *, Xid, Xid, Xid, int, int, const unsigned char *, int);
    if (!x->d || !LOAD(x->lib, XCreateSimpleWindow, create) || !LOAD(x->lib, XStoreName, title) ||
        !LOAD(x->lib, XMapWindow, map) || !LOAD(x->lib, XChangeProperty, change)) return 0;
    v->window = create(x->d, x->root, v->x, v->y, v->width, v->height, 0, 0, 0);
    if (!v->window) return 0;
    title(x->d, v->window, v->title);
    if (v->borderless) {
        Xid atom = x->atom(x->d, "_MOTIF_WM_HINTS", 0), hints[5] = {2,0,0,0,0};
        change(x->d, v->window, atom, atom, 32, 0, (const unsigned char *)hints, 5);
    }
    if (v->fullscreen) {
        Xid atom = x->atom(x->d, "_NET_WM_STATE_FULLSCREEN", 0);
        change(x->d, v->window, x->atom(x->d, "_NET_WM_STATE", 0), 4, 32, 0,
               (const unsigned char *)&atom, 1);
    }
    map(x->d, v->window);
    x->flush(x->d);
    return 1;
}

uint32_t tele_host_viewer_open(uint32_t host, uint8_t borderless, uint8_t fullscreen,
                                int32_t x, int32_t y, uint32_t w, uint32_t height,
                                const uint8_t *title, size_t len) {
    if (!dimensions(w, height) || (!title && len)) return 0;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return 0;
    TeleLinuxViewer *v = viewer(h, 0);
    uint32_t id = 0;
    if (v) {
        *v = (TeleLinuxViewer){.borderless=borderless, .fullscreen=fullscreen,
            .x=x, .y=y, .width=w, .height=height};
        if (len >= sizeof(v->title)) len = sizeof(v->title)-1;
        if (len) memcpy(v->title, title, len);
        if (h->headless || tele_wl_open(h->wayland, v) || make_window(&h->x11, v)) id = v->id = ++h->next_id;
    }
    tele_linux_host_unlock(h);
    return id;
}

typedef struct Visual Visual;
static int paint(TeleX11 *x, TeleLinuxViewer *v, uint32_t codec, uint64_t pts) {
    v->last_codec = codec;
    v->last_pts_us = pts;
    if (v->window) {
        int (*screen)(Display *), (*depth)(Display *, int), (*destroy)(XImage *);
        Visual *(*visual)(Display *, int);
        GC (*gc)(Display *, int);
        XImage *(*create)(Display *, Visual *, unsigned, int, int, char *, unsigned, unsigned, int, int);
        int (*put)(Display *, Xid, GC, XImage *, int, int, int, int, unsigned, unsigned);
        if (!LOAD(x->lib, XDefaultScreen, screen) || !LOAD(x->lib, XDefaultDepth, depth) ||
            !LOAD(x->lib, XDefaultVisual, visual) || !LOAD(x->lib, XDefaultGC, gc) ||
            !LOAD(x->lib, XCreateImage, create) || !LOAD(x->lib, XPutImage, put) ||
            !LOAD(x->lib, XDestroyImage, destroy)) return TELE_HOST_ERR_UNSUP;
        int s = screen(x->d), bits = depth(x->d, s);
        if (bits != 24 && bits != 32) return TELE_HOST_ERR_UNSUP;
        size_t bytes = v->surface_w*v->surface_h*4;
        char *copy = malloc(bytes);
        if (!copy) return TELE_HOST_ERR_IO;
        memcpy(copy, v->bgra_buf, bytes);
        XImage *img = create(x->d, visual(x->d, s), bits, 2, 0, copy,
                             v->surface_w, v->surface_h, 32, v->surface_w*4);
        if (!img) {
            free(copy);
            return TELE_HOST_ERR_IO;
        }
        put(x->d, v->window, gc(x->d, s), img, 0, 0, 0, 0, v->surface_w, v->surface_h);
        destroy(img);
        x->flush(x->d);
    }
    if (v->wl_window && !tele_wl_paint(v)) return TELE_HOST_ERR_IO;
    ++v->frames_presented;
    return 0;
}

static int resize(TeleLinuxViewer *v, unsigned w, unsigned height) {
    size_t bytes = w*height*4;
    if (bytes > v->bgra_cap) {
        uint8_t *p = realloc(v->bgra_buf, bytes);
        if (!p) return 0;
        v->bgra_buf = p;
        v->bgra_cap = bytes;
    }
    v->surface_w = w;
    v->surface_h = height;
    return 1;
}

int32_t tele_host_viewer_present_rgba(uint32_t host, uint32_t id, uint32_t w, uint32_t height,
                                      const uint8_t *rgba, size_t len) {
    if (!id || !rgba || !dimensions(w, height) || len < w*height*4) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxViewer *v = viewer(h, id);
    int rc = TELE_HOST_ERR_ARG;
    if (v && resize(v, w, height)) {
        tele_linux_blit_rgba_to_bgra(v->bgra_buf, w*4, rgba, w*4, w, height);
        rc = paint(&h->x11, v, 0, tele_linux_now_us());
    } else if (v) rc = TELE_HOST_ERR_IO;
    tele_linux_host_unlock(h);
    return rc;
}

/* Validate the whole payload before mutating the reference surface. */
static int tiles(uint8_t *dst, unsigned w, unsigned h, const uint8_t *p, size_t n) {
    unsigned cols = (w+15)/16, total = cols*((h+15)/16), next = 0;
    unsigned count = (get16(p+9)<<16) | get16(p+11), key = p[4];
    if (count > total || (key && count != total)) return 0;
    n -= HEADER;
    p += HEADER;
    while (count--) {
        if (n < 7) return 0;
        unsigned x = get16(p)*TILE, y = get16(p+2)*TILE;
        unsigned index = (y/TILE)*cols + x/TILE;
        if (x >= w || y >= h || index < next) return 0;
        next = index+1;
        unsigned width = span(w-x), pixels = width*span(h-y);
        unsigned tag = p[4], bytes = get16(p+5);
        if (tag > 2 || (key && tag == 2) || bytes > n-7 ||
            (tag ? bytes%5 != 0 : bytes != pixels*4)) return 0;
        p += 7;
        n -= 7+bytes;
        unsigned i = 0;
        while (bytes) {
            unsigned run = tag ? 1u + *p++ : 1;
            bytes -= tag ? 5 : 4;
            if (run > pixels-i) return 0;
            if (dst) {
                uint8_t bgra[4] = {p[2],p[1],p[0],p[3]};
                for (unsigned j = i; j < i+run; ++j) {
                    uint8_t *q = dst+((y+j/width)*w+x+j%width)*4;
                    if (tag == 2) {
                        for (unsigned k = 0; k < 4; ++k) q[k] ^= bgra[k];
                    } else memcpy(q, bgra, 4);
                }
            }
            i += run;
            p += 4;
        }
        if (i != pixels) return 0;
    }
    return n == 0;
}

int32_t tele_host_viewer_present_encoded(uint32_t host, uint32_t id, const TeleHostFrameMeta *m,
                                         const uint8_t *p, size_t n) {
    if (!id || !m || !p || n != m->data_len) return TELE_HOST_ERR_ARG;
    if (m->codec != TELE_CODEC_TILE_NEON) return TELE_HOST_ERR_UNSUP;
    unsigned w = m->width, height = m->height;
    if (!dimensions(w, height) || n < HEADER || memcmp(p, "TT\1\20", 4) ||
        m->is_keyframe > 1 || p[4] != m->is_keyframe || get16(p+5) != w ||
        get16(p+7) != height || !tiles(NULL, w, height, p, n)) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxViewer *v = viewer(h, id);
    int rc = TELE_HOST_ERR_ARG;
    if (v && (m->is_keyframe || (v->last_codec == m->codec && v->surface_w == w &&
        v->surface_h == height))) {
        if (!resize(v, w, height)) rc = TELE_HOST_ERR_IO;
        else {
            tiles(v->bgra_buf, w, height, p, n);
            rc = paint(&h->x11, v, m->codec, m->pts_us);
        }
    }
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_viewer_set_bounds(uint32_t host, uint32_t id, int32_t x, int32_t y,
                                    uint32_t w, uint32_t height) {
    if (!id || !dimensions(w, height)) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxViewer *v = viewer(h, id);
    int rc = TELE_HOST_ERR_ARG;
    if (v) {
        v->x = x;
        v->y = y;
        v->width = w;
        v->height = height;
        int (*move)(Display *, Xid, int, int, unsigned, unsigned);
        rc = 0;
        if (v->window && LOAD(h->x11.lib, XMoveResizeWindow, move)) {
            move(h->x11.d, v->window, x, y, w, height);
            h->x11.flush(h->x11.d);
        } else if (v->window) rc = TELE_HOST_ERR_UNSUP;
    }
    tele_linux_host_unlock(h);
    return rc;
}

static void destroy_viewer(TeleX11 *x, TeleLinuxViewer *v) {
    int (*destroy)(Display *, Xid);
    if (v->window && LOAD(x->lib, XDestroyWindow, destroy)) {
        destroy(x->d, v->window);
        x->flush(x->d);
    }
    tele_wl_close(v->wl_window);
    free(v->bgra_buf);
    *v = (TeleLinuxViewer){0};
}

int32_t tele_host_viewer_close(uint32_t host, uint32_t id) {
    if (!id) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxViewer *v = viewer(h, id);
    if (v) destroy_viewer(&h->x11, v);
    int rc = v ? 0 : TELE_HOST_ERR_ARG;
    tele_linux_host_unlock(h);
    return rc;
}

void tele_linux_display_shutdown(TeleLinuxHost *h) {
    for (size_t i = 0; i < COUNT(h->streams); ++i) stop(&h->streams[i]);
    for (size_t i = 0; i < COUNT(h->viewers); ++i) destroy_viewer(&h->x11, &h->viewers[i]);
    for (size_t i = 0; i < COUNT(h->virtuals); ++i) remove_output(&h->virtuals[i]);
    tele_close(h->wayland); tele_close(h->pipewire); tele_close(h->va);
}
