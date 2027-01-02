#include "../edge_raster.h"

// Optional wlr-layer-shell v1, one private display connection per visible edge.
// Never fall back to an input-capable toplevel when the extension is absent.
static const WInterface edge_role = {
    "zwlr_layer_surface_v1", 1, 8, (const WMessage[]){
        {"set_size","uu",tele_wl_null_types}, {"set_anchor","u",tele_wl_null_types},
        {"set_exclusive_zone","i",tele_wl_null_types}, {"set_margin","iiii",tele_wl_null_types},
        {"set_keyboard_interactivity","u",tele_wl_null_types}, {"get_popup","o",tele_wl_null_types},
        {"ack_configure","u",tele_wl_null_types}, {"destroy","",tele_wl_null_types}},
    2, (const WMessage[]){{"configure","uuu",tele_wl_null_types},{"closed","",tele_wl_null_types}}
};
static const WInterface *edge_objects[] = {&edge_role,NULL,NULL,NULL,NULL};
static const WInterface edge_shell = {
    "zwlr_layer_shell_v1", 1, 1,
    (const WMessage[]){{"get_layer_surface","no?ous",edge_objects}}, 0, NULL
};

static int edge_configure(const void *ctx, void *proxy, uint32_t op, const WMessage *msg, WArg *args) {
    (void)msg;
    TeleWayland *w = (TeleWayland *)ctx;
    if (op) { w->closed = 1; return 0; }
    w->send(proxy, 6, NULL, 1, 0, args[0].u);
    TeleLinuxViewer *v = w->viewer;
    if (!v->width) v->width = args[1].u;
    if (!v->height) v->height = args[2].u;
    w->configured = v->width && v->height && v->width <= 32768 && v->height <= 32768;
    return 0;
}

static int open_edge(void *dl, TeleLinuxViewer *v, unsigned edge) {
    TeleWayland *w = tele_wl_connect(dl);
    if (!w || !w->layer_shell || !w->compositor || !w->shm) goto fail;
    const WInterface *region_type = dlsym(dl, "wl_region_interface");
    if (!region_type) goto fail;
    w->viewer = v;
    w->top = w->send(w->registry,0,&edge_shell,1,0,w->layer_shell,edge_shell.name,1u,NULL);
    w->surface = w->send(w->compositor,0,w->surface_type,1,0,NULL);
    if (!w->surface || !w->top) goto fail;
    WProxy *empty = w->send(w->compositor,1,region_type,1,0,NULL);
    if (!empty) goto fail;
    w->send(w->surface,5,NULL,1,0,empty);
    w->send(empty,0,NULL,1,1);
    w->role = w->send(w->top,0,&edge_role,1,0,NULL,w->surface,NULL,3u,"Telesthetic");
    if (!w->role || w->listen(w->role,edge_configure,w,NULL)) goto fail;
    static const unsigned anchors[] = {7,11,13,14};
    v->width = edge < 2 ? 40 : 0;
    v->height = edge < 2 ? 0 : 40;
    w->send(w->role,0,NULL,1,0,v->width,v->height);
    w->send(w->role,1,NULL,1,0,anchors[edge]);
    w->send(w->role,2,NULL,1,0,-1);
    w->send(w->surface,6,NULL,1,0);
    if (w->roundtrip(w->display) < 0 || w->closed || !w->configured) goto fail;
    v->surface_w = v->width;
    v->surface_h = v->height;
    v->bgra_buf = malloc(v->width*v->height*4);
    if (!v->bgra_buf) goto fail;
    v->wl_window = w;
    return 1;
fail:
    tele_wl_close(w);
    return 0;
}

typedef struct {
    unsigned mask, style;
    float pos, intensity, proximity;
} EdgeState;

static void paint_edge(TeleLinuxViewer *v, unsigned edge, EdgeState s) {
    unsigned n = edge < 2 ? v->height : v->width;
    uint32_t *pixels = (uint32_t *)v->bgra_buf;
    for (unsigned i = 0; i < n; i += 2) {
        uint32_t row[20];
        tele_edge_row(row,s.style,1,i/2,n,s.pos,s.intensity,s.proximity);
        for (unsigned y = i; y < i+2 && y < n; ++y) {
            for (unsigned x = 0; x < 40; ++x) {
                unsigned d = edge & 1 ? 39-x : x;
                uint32_t c = row[x/2];
                double span = s.style == 5 ? n*.04 : 6;
                if (!x && s.style != 2 && fabs(y-s.pos*n) <= span)
                    c = tele_ink(2.7*s.intensity*(1+.35*s.proximity),255,255,255);
                if (x == 2 && s.style == 2 && fabs(y-s.pos*n) <= n*.06)
                    c = tele_ink(1.4*s.intensity,0,0,0);
                pixels[edge < 2 ? y*40+d : d*n+y] = c;
            }
        }
    }
}

typedef struct EdgeWorker {
    void *dl;
    pthread_t thread;
    pthread_cond_t wake;
    pthread_mutex_t mu;
    EdgeState state;
    int pending, stop;
} EdgeWorker;

static void close_edge(TeleLinuxViewer *v) {
    tele_wl_close(v->wl_window);
    free(v->bgra_buf);
    *v = (TeleLinuxViewer){0};
}

// Coalesce changes outside the input thread. A stationary cursor never polls.
static void *edge_loop(void *arg) {
    EdgeWorker *worker = arg;
    TeleLinuxViewer strips[4] = {0};
    unsigned failed = 0;
    for (;;) {
        pthread_mutex_lock(&worker->mu);
        while (!worker->pending && !worker->stop) pthread_cond_wait(&worker->wake,&worker->mu);
        EdgeState s = worker->state;
        int stop = worker->stop;
        worker->pending = 0;
        pthread_mutex_unlock(&worker->mu);
        if (stop) break;
        failed &= s.mask;
        for (unsigned i = 0; i < 4; ++i) {
            TeleLinuxViewer *v = &strips[i];
            if (!(s.mask & (1u<<i))) { close_edge(v); continue; }
            if (failed & (1u<<i)) continue;
            if (!v->wl_window && !open_edge(worker->dl,v,i)) {
                failed |= 1u<<i;
                continue;
            }
            paint_edge(v,i,s);
            if (!tele_wl_paint_format(v,0)) close_edge(v); // ARGB8888
        }
    }
    for (unsigned i = 0; i < 4; ++i) close_edge(&strips[i]);
    return NULL;
}

static void submit_edges(TeleLinuxHost *h) {
    if (h->headless || !h->wayland) return;
    EdgeState next = {h->edge_style ? h->glow_edge_mask : 0,h->edge_style,h->glow_pos_norm,
                      h->glow_intensity,h->glow_proximity};
    EdgeWorker *w = h->edge_worker;
    if (!w) {
        if (!next.mask || !(w = calloc(1,sizeof(*w)))) return;
        w->dl = h->wayland;
        if (pthread_mutex_init(&w->mu,NULL)) { free(w); return; }
        if (pthread_cond_init(&w->wake,NULL)) { pthread_mutex_destroy(&w->mu); free(w); return; }
        if (pthread_create(&w->thread,NULL,edge_loop,w)) {
            pthread_cond_destroy(&w->wake);
            pthread_mutex_destroy(&w->mu);
            free(w);
            return;
        }
        h->edge_worker = w;
    }
    pthread_mutex_lock(&w->mu);
    EdgeState prev = w->state;
    if (next.mask != prev.mask || (next.mask && (next.pos != prev.pos ||
        next.intensity != prev.intensity || next.style != prev.style || next.proximity != prev.proximity))) {
        w->state = next;
        w->pending = 1;
        pthread_cond_signal(&w->wake);
    }
    pthread_mutex_unlock(&w->mu);
}

static void stop_edges(TeleLinuxHost *h) {
    EdgeWorker *w = h->edge_worker;
    if (!w) return;
    pthread_mutex_lock(&w->mu);
    w->stop = 1;
    pthread_cond_signal(&w->wake);
    pthread_mutex_unlock(&w->mu);
    pthread_join(w->thread,NULL);
    pthread_cond_destroy(&w->wake);
    pthread_mutex_destroy(&w->mu);
    free(w);
    h->edge_worker = NULL;
}
