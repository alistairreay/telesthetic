#include "host_linux_internal.h"
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>

enum { LIMIT = 32 * 1024 * 1024 };
typedef struct {
    uint8_t *data;
    size_t len, cap;
} Bytes;

static int append(Bytes *b, const void *p, size_t n) {
    if (n > LIMIT - b->len) return 0;
    if (b->len + n > b->cap) {
        size_t cap = (b->len + n) * 2;
        if (cap > LIMIT) cap = LIMIT;
        uint8_t *buf = realloc(b->data, cap);
        if (!buf) return 0;
        b->data = buf;
        b->cap = cap;
    }
    if (n) memcpy(b->data+b->len, p, n);
    b->len += n;
    return 1;
}

static int copy_out(uint8_t *dst, size_t cap, const uint8_t *src, size_t n) {
    if (n > cap) n = cap;
    if (n) memcpy(dst, src, n);
    return (int)n;
}

static int hex(uint8_t c) {
    if (c >= '0' && c <= '9') return c-'0';
    if (c >= 'a' && c <= 'f') return c-'a'+10;
    if (c >= 'A' && c <= 'F') return c-'A'+10;
    return -1;
}

/* Decode in place. Each accepted line shrinks by at least the URI prefix. */
static size_t decode_paths(uint8_t *p, size_t n) {
    size_t used = 0;
    for (size_t i = 0; i < n;) {
        size_t start = i;
        while (i < n && p[i] != '\r' && p[i] != '\n') ++i;
        size_t end = i;
        if (i < n) ++i;
        if (end-start < 8 || memcmp(p+start, "file://", 7)) continue;
        start += 7;
        if (end-start >= 10 && !memcmp(p+start, "localhost/", 10)) start += 9;
        if (p[start] != '/') continue;
        size_t mark = used;
        while (start < end) {
            uint8_t c = p[start++];
            if (c == '%') {
                if (end-start < 2 || hex(p[start]) < 0 || hex(p[start+1]) < 0) goto reject;
                c = (uint8_t)(16*hex(p[start])+hex(p[start+1]));
                start += 2;
            } else if (c == '?' || c == '#') goto reject;
            if (!c) goto reject;
            p[used++] = c;
        }
        p[used++] = 0;
        continue;
reject:
        used = mark;
    }
    return used;
}

static int encode_paths(Bytes *b, const uint8_t *p, size_t n) {
    const char digits[] = "0123456789ABCDEF";
    for (size_t i = 0; i < n; ++i) {
        if ((!i || !p[i-1]) && !append(b, "file://", 7)) return 0;
        uint8_t c = p[i];
        if (!c) {
            if (!append(b, "\r\n", 2)) return 0;
        } else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                   (c >= '0' && c <= '9') || strchr("/-._~", c)) {
            if (!append(b, &c, 1)) return 0;
        } else {
            char escape[] = {'%', digits[c>>4], digits[c&15]};
            if (!append(b, escape, 3)) return 0;
        }
    }
    return !n || !p[n-1] || append(b, "\r\n", 2);
}

enum { CLIP, DRAG, TARGETS, PROPERTY, PRIVATE, REMOTE, URI, HTML, RTF, PNG, UTF8, TEXT };
static const char *const names[] = {
    "CLIPBOARD", "XdndSelection", "TARGETS", "_TELESTHETIC_DATA",
    "x-kde-passwordManagerHint", "application/x-telesthetic-remote", "text/uri-list",
    "text/html", "text/rtf", "image/png", "text/plain;charset=utf-8", "text/plain"
};
static const int formats[] = {
    [HTML]=TELE_CLIP_HTML, [RTF]=TELE_CLIP_RTF, [PNG]=TELE_CLIP_PNG,
    [UTF8]=TELE_CLIP_TEXT, [TEXT]=TELE_CLIP_TEXT
};

static int mime(uint32_t format) {
    for (int i = HTML; i <= TEXT; ++i)
        if ((uint32_t)formats[i] == format) return i;
    return -1;
}

static int wait_io(int fd, short events, uint64_t until) {
    for (;;) {
        uint64_t now = tele_linux_now_us();
        if (now >= until) return 0;
        struct pollfd p = {.fd=fd, .events=events};
        int rc = poll(&p, 1, (int)((until-now+999)/1000));
        if (rc >= 0 || errno != EINTR) return rc > 0;
    }
}

/* The socket allows MSG_NOSIGNAL without changing the process signal mask. */
static int wayland(char **argv, const uint8_t *src, size_t n, Bytes *out) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv)) return 0;
    pid_t pid = fork();
    if (!pid) {
        int target = out ? STDOUT_FILENO : STDIN_FILENO;
        close(sv[0]);
        if (sv[1] == target) {
            if (fcntl(target, F_SETFD, 0) < 0) _exit(126);
        } else {
            if (dup2(sv[1], target) < 0) _exit(126);
            close(sv[1]);
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    close(sv[1]);
    if (pid < 0) {
        close(sv[0]);
        return 0;
    }
    uint64_t until = tele_linux_now_us()+1000000;
    int ok = 0;
    while (out || n) {
        if (!wait_io(sv[0], out ? POLLIN : POLLOUT, until)) goto done;
        uint8_t buf[8192];
        ssize_t k = out ? recv(sv[0], buf, sizeof(buf), MSG_DONTWAIT)
                        : send(sv[0], src, n, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (k < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (k < 0 || (!k && !out)) goto done;
        if (!k) break;
        if (out) {
            if (!append(out, buf, (size_t)k)) goto done;
        } else {
            src += k;
            n -= (size_t)k;
        }
    }
    ok = 1;
done:
    close(sv[0]);
    int status;
    for (;;) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) return ok && WIFEXITED(status) && !WEXITSTATUS(status);
        if (r < 0 && errno != EINTR) return 0;
        if (!ok || tele_linux_now_us() >= until) break;
        poll(NULL, 0, 2);
    }
    kill(pid, SIGKILL);
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return 0;
}

typedef struct {
    Display *d;
    int (*close)(Display *);
    int (*pending)(Display *);
    int (*next)(Display *, XEvent *);
    int (*flush)(Display *);
    int (*fd)(Display *);
    int (*free)(void *);
    Xid (*owner)(Display *, Xid);
    int (*claim)(Display *, Xid, Xid, Xid);
    int (*convert)(Display *, Xid, Xid, Xid, Xid, Xid);
    int (*get)(Display *, Xid, Xid, long, long, int, Xid, Xid *, int *,
               unsigned long *, unsigned long *, unsigned char **);
    int (*change)(Display *, Xid, Xid, Xid, int, int, const unsigned char *, int);
    int (*send)(Display *, Xid, int, long, XEvent *);
    Xid utf8_string;
    size_t chunk;
} Selection;

void tele_linux_share_init(TeleLinuxHost *h) {
    if (h->headless || !tele_env("DISPLAY")) return;
    void *lib = tele_open("libX11.so.6");
    if (!lib) return;
    Selection *x = calloc(1, sizeof(*x));
    long (*max_request)(Display *);
    Display *(*open_display)(const char *);
    Xid (*root)(Display *), (*atom)(Display *, const char *, int);
    Xid (*window)(Display *, Xid, int, int, unsigned, unsigned, unsigned, Xid, Xid);
    if (!x || !LOAD(lib, XOpenDisplay, open_display) || !LOAD(lib, XDefaultRootWindow, root) ||
        !LOAD(lib, XMaxRequestSize, max_request) ||
        !LOAD(lib, XInternAtom, atom) || !LOAD(lib, XCreateSimpleWindow, window) ||
        !LOAD(lib, XCloseDisplay, x->close) || !LOAD(lib, XPending, x->pending) ||
        !LOAD(lib, XNextEvent, x->next) || !LOAD(lib, XFlush, x->flush) ||
        !LOAD(lib, XConnectionNumber, x->fd) || !LOAD(lib, XFree, x->free) ||
        !LOAD(lib, XGetSelectionOwner, x->owner) || !LOAD(lib, XSetSelectionOwner, x->claim) ||
        !LOAD(lib, XConvertSelection, x->convert) || !LOAD(lib, XGetWindowProperty, x->get) ||
        !LOAD(lib, XChangeProperty, x->change) || !LOAD(lib, XSendEvent, x->send) ||
        !(x->d = open_display(NULL))) {
        free(x);
        tele_close(lib);
        return;
    }
    /* XMaxRequestSize counts 4-byte words, including the six-word header. */
    long words = max_request(x->d);
    x->chunk = words > 6 && words <= 65535 ? (size_t)(words-6)*4 : 4096;
    h->clip_x11 = lib;
    h->clip_display = x;
    h->clip_window = window(x->d, root(x->d), 0, 0, 1, 1, 0, 0, 0);
    for (size_t i = 0; i < COUNT(names); ++i) h->clip_atoms[i] = atom(x->d, names[i], 0);
    x->utf8_string = atom(x->d, "UTF8_STRING", 0);
}

void tele_linux_share_shutdown(TeleLinuxHost *h) {
    Selection *x = h->clip_display;
    if (x) {
        x->close(x->d);
        free(x);
    }
    tele_close(h->clip_x11);
    free(h->clipboard.data);
    free(h->paths);
}

/* XSelectionRequestEvent has one extra Window before the notification fields. */
typedef struct {
    int type;
    unsigned long serial;
    int synthetic;
    Display *display;
    Xid owner, requestor, selection, target, property, time;
} Request;
typedef struct {
    int type;
    unsigned long serial;
    int synthetic;
    Display *display;
    Xid requestor, selection, target, property, time;
} Notify;
enum { CLEAR = 29, REQUEST = 30, NOTIFY = 31, XA_ATOM_ID = 4 };

static void respond(TeleLinuxHost *h, XEvent *event) {
    Selection *x = h->clip_display;
    Xid *a = h->clip_atoms;
    Request r;
    memcpy(&r, event, sizeof(r));
    Notify reply = {NOTIFY, 0, 0, x->d, r.requestor, r.selection, r.target, 0, r.time};
    Xid prop = r.property ? r.property : r.target;
    int drag = r.selection == a[DRAG];
    int type = drag ? URI : mime(h->clipboard.format);
    Bytes urls = {0};
    if (r.owner == h->clip_window && type >= 0 &&
        (drag ? h->drag_active : (r.selection == a[CLIP] && !h->clipboard.is_private))) {
        Xid offered[] = {a[TARGETS], a[type], a[TEXT], x->utf8_string};
        int count = type == UTF8 ? 4 : 2;
        if (r.target == a[TARGETS]) {
            x->change(x->d, r.requestor, prop, XA_ATOM_ID, 32, 0,
                      (const unsigned char *)offered, count);
            reply.property = prop;
        } else if (r.target == a[type] ||
                   (type == UTF8 && (r.target == a[TEXT] || r.target == x->utf8_string))) {
            if (!drag || encode_paths(&urls, h->paths, h->paths_len)) {
                size_t n = drag ? urls.len : h->clipboard.data_len;
                const uint8_t *p = drag ? urls.data : h->clipboard.data;
                /* Replace first, then append before sending SelectionNotify. */
                size_t offset = 0;
                do {
                    size_t chunk = n-offset;
                    if (chunk > x->chunk) chunk = x->chunk;
                    x->change(x->d, r.requestor, prop, r.target, 8, offset ? 2 : 0,
                              p ? p+offset : (const uint8_t *)"", (int)chunk);
                    offset += chunk;
                } while (offset < n);
                reply.property = prop;
            }
        }
    }
    free(urls.data);
    XEvent e = {0};
    memcpy(&e, &reply, sizeof(reply));
    x->send(x->d, r.requestor, 0, 0, &e);
    x->flush(x->d);
}

static int events(TeleLinuxHost *h, Xid selection, Xid target) {
    Selection *x = h->clip_display;
    for (int i = 0; x && i < 64 && x->pending(x->d); ++i) {
        XEvent e;
        x->next(x->d, &e);
        if (e.type == REQUEST) respond(h, &e);
        else if (e.type == CLEAR && h->drag_active &&
                 x->owner(x->d, h->clip_atoms[DRAG]) != h->clip_window) h->drag_active = 0;
        else if (e.type == NOTIFY && selection) {
            Notify n;
            memcpy(&n, &e, sizeof(n));
            if (n.requestor == h->clip_window && n.selection == selection && n.target == target)
                return n.property == h->clip_atoms[PROPERTY] ? 1 : -1;
        }
    }
    return 0;
}

void tele_linux_share_pump(TeleLinuxHost *h) {
    events(h, 0, 0);
}

static int convert(TeleLinuxHost *h, Xid sel, Xid target, Bytes *out, int atoms) {
    Selection *x = h->clip_display;
    Xid prop = h->clip_atoms[PROPERTY];
    x->convert(x->d, sel, target, prop, h->clip_window, 0);
    x->flush(x->d);
    uint64_t until = tele_linux_now_us()+300000;
    int rc;
    while (!(rc = events(h, sel, target))) {
        if (!wait_io(x->fd(x->d), POLLIN, until)) return 0;
    }
    if (rc < 0) return 0;
    Xid type;
    int format;
    unsigned long items, left;
    unsigned char *p = NULL;
    int ok = !x->get(x->d, h->clip_window, prop, 0, atoms ? 4096 : LIMIT/4, 1, 0,
                     &type, &format, &items, &left, &p) && !left &&
             type == (atoms ? XA_ATOM_ID : target) && format == (atoms ? 32 : 8) &&
             append(out, p, items * (atoms ? sizeof(Xid) : 1));
    if (p) x->free(p);
    return ok;
}

static int offered(const Bytes *types, const char *name) {
    size_t len = strlen(name);
    for (size_t i = 0; i < types->len;) {
        size_t start = i;
        while (i < types->len && types->data[i] != '\n' && types->data[i] != '\r') ++i;
        if (i-start == len && !memcmp(types->data+start, name, len)) return 1;
        ++i;
    }
    return 0;
}

static int live_read(TeleLinuxHost *h, TeleHostClipMeta *m, Bytes *data) {
    Selection *x = h->clip_display;
    Xid *a = h->clip_atoms, owner = 0, target = 0;
    int has[COUNT(names)] = {0}, string = 0;
    Bytes types = {0};
    int wl = h->session != TELE_SESSION_X11;
    if (wl) {
        if (!wayland((char *[]){"wl-paste", "--list-types", NULL}, NULL, 0, &types))
            goto fail;
        for (size_t i = PRIVATE; i < COUNT(names); ++i) has[i] = offered(&types, names[i]);
    } else {
        if (!x || !(owner = x->owner(x->d, a[CLIP]))) goto fail;
        if (owner == h->clip_window) return 0;
        if (!convert(h, a[CLIP], a[TARGETS], &types, 1)) goto fail;
        for (size_t pos = 0; pos < types.len; pos += sizeof(Xid)) {
            Xid atom;
            memcpy(&atom, types.data+pos, sizeof(atom));
            for (size_t i = PRIVATE; i < COUNT(names); ++i)
                if (atom == a[i]) has[i] = 1;
            if (atom == x->utf8_string) string = 1;
        }
    }
    free(types.data);
    m->is_private = has[PRIVATE] || has[REMOTE];
    m->is_files = has[URI];
    if (m->is_private) return 1;
    int i = HTML;
    while (i <= TEXT && !has[i]) ++i;
    if (i > TEXT) {
        if (!string) return 1;
        i = UTF8;
        target = x->utf8_string;
    }
    m->format = formats[i];
    if (wl) return wayland((char *[]){"wl-paste", "--no-newline", "--type",
                                      (char *)names[i], NULL}, NULL, 0, data) ? 1 : -1;
    return owner == x->owner(x->d, a[CLIP]) &&
        convert(h, a[CLIP], target ? target : a[i], data, 0) &&
        owner == x->owner(x->d, a[CLIP]) ? 1 : -1;
fail:
    free(types.data);
    return -1;
}

static void changed(TeleLinuxHost *h) {
    ++h->clipboard.change_count;
    ++h->clipboard_gen;
}

int32_t tele_host_clipboard_read(uint32_t host, TeleHostClipMeta *m, uint8_t *out, size_t cap) {
    if (!m || (!out && cap)) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    *m = (TeleHostClipMeta){0};
    Bytes data = {0};
    int live = h->headless ? 0 : live_read(h, m, &data);
    if (live > 0 && (m->format != h->clipboard.format || data.len != h->clipboard.data_len ||
        m->is_private != h->clipboard.is_private ||
        (data.len && memcmp(data.data, h->clipboard.data, data.len)))) {
        free(h->clipboard.data);
        h->clipboard.data = data.data;
        h->clipboard.data_len = data.len;
        h->clipboard.data_cap = data.cap;
        h->clipboard.format = m->format;
        h->clipboard.is_private = m->is_private;
        h->clipboard.marker_len = 0;
        data.data = NULL;
        changed(h);
    }
    free(data.data);
    int n = 0;
    if (live >= 0) {
        m->is_private = h->clipboard.is_private;
        m->format = h->clipboard.format;
        if (!m->is_private) {
            m->data_len = (uint32_t)h->clipboard.data_len;
            n = copy_out(out, cap, h->clipboard.data, m->data_len);
        }
    }
    m->change_count = h->clipboard.change_count;
    tele_linux_host_unlock(h);
    return n;
}

static int claim(TeleLinuxHost *h, int which) {
    Selection *x = h->clip_display;
    if (!x) return TELE_HOST_ERR_UNSUP;
    Xid sel = h->clip_atoms[which];
    x->claim(x->d, sel, h->clip_window, 0);
    return x->owner(x->d, sel) == h->clip_window ? TELE_HOST_OK : TELE_HOST_ERR_IO;
}

int32_t tele_host_clipboard_write(uint32_t host, uint32_t format, const uint8_t *marker,
                                  size_t len, const uint8_t *data, size_t n) {
    int type = mime(format);
    if (type < 0 || (!marker && len) || (!data && n) || n > LIMIT) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    Bytes b = {h->clipboard.data, 0, h->clipboard.data_cap};
    int rc = TELE_HOST_ERR_IO;
    if (append(&b, data, n)) {
        h->clipboard.data = b.data;
        h->clipboard.data_len = n;
        h->clipboard.data_cap = b.cap;
        h->clipboard.format = format;
        h->clipboard.is_private = 0;
        if (len > sizeof(h->clipboard.marker)) len = sizeof(h->clipboard.marker);
        if (len) memcpy(h->clipboard.marker, marker, len);
        h->clipboard.marker_len = len;
        changed(h);
        rc = TELE_HOST_OK;
        if (!h->headless && h->session == TELE_SESSION_X11) rc = claim(h, CLIP);
        else if (!h->headless && !wayland((char *[]){"wl-copy", "--type", (char *)names[type], NULL},
                                         data, n, NULL)) rc = TELE_HOST_ERR_IO;
    }
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_dnd_begin_native_drag(uint32_t host, int32_t x, int32_t y,
                                        const uint8_t *paths, size_t n) {
    if (!paths || !n || n > LIMIT) return TELE_HOST_ERR_ARG;
    for (size_t i = 0; i < n; ++i)
        if (!paths[i] && (!i || !paths[i-1])) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    Bytes b = {h->paths, 0, h->paths_cap};
    int rc = TELE_HOST_ERR_IO;
    if (append(&b, paths, n)) {
        h->paths = b.data;
        h->paths_cap = b.cap;
        h->paths_len = n;
        h->drag_x = x;
        h->drag_y = y;
        rc = !h->headless && h->session == TELE_SESSION_X11 ? claim(h, DRAG) : TELE_HOST_OK;
        h->drag_active = !rc;
    }
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_dnd_active_files(uint32_t host, uint8_t *out, size_t cap) {
    if (!out && cap) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int n = 0;
    Selection *x = h->clip_display;
    tele_linux_share_pump(h);
    if (h->drag_active) n = copy_out(out, cap, h->paths, h->paths_len);
    else if (!h->headless && x) {
        Bytes urls = {0};
        Xid sel = h->clip_atoms[DRAG], owner = x->owner(x->d, sel);
        if (owner && owner != h->clip_window && convert(h, sel, h->clip_atoms[URI], &urls, 0))
            n = copy_out(out, cap, urls.data, decode_paths(urls.data, urls.len));
        free(urls.data);
    }
    tele_linux_host_unlock(h);
    return n;
}
