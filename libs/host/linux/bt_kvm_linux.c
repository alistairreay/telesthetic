#include "bt_linux_internal.h"
#include <poll.h>
#include <sys/socket.h>

/* Standard Linux BlueZ kernel ABI (zero compile-time libbluetooth-dev dependency). */
#define TELE_AF_BLUETOOTH 31
#define TELE_BTPROTO_L2CAP 0
#define TELE_SOL_BLUETOOTH 274
#define TELE_BT_SECURITY 4
#define TELE_BT_SECURITY_MEDIUM 2

typedef struct { uint8_t b[6]; } tele_bdaddr_t;
typedef struct {
    sa_family_t l2_family;
    uint16_t l2_psm;
    tele_bdaddr_t l2_bdaddr;
    uint16_t l2_cid;
    uint8_t l2_bdaddr_type;
} tele_sockaddr_l2;
typedef struct {
    uint8_t level;
    uint8_t key_size;
} tele_bt_security;

static int hex_nib(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

int tele_linux_bt_parse_addr(const char *s, uint8_t out[6]) {
    if (!s) return 0;
    unsigned i = 0;
    while (*s && i < 6) {
        while (*s == ':' || *s == '-' || *s == '_' || *s == ' ') ++s;
        int hi = hex_nib(s[0]), lo = s[0] ? hex_nib(s[1]) : -1;
        if (hi < 0 || lo < 0) return 0;
        out[i++] = (uint8_t)((hi << 4) | lo);
        s += 2;
    }
    return i == 6;
}

static int is_zero_addr(const uint8_t a[6]) {
    return (a[0] | a[1] | a[2] | a[3] | a[4] | a[5]) == 0;
}

static uint32_t load_u32_le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wake_worker(TeleLinuxBt *bt) {
    if (bt->wake_wr >= 0) {
        uint8_t b = 1;
        ssize_t r = write(bt->wake_wr, &b, 1);
        (void)r;
    }
}

void tele_linux_bt_refresh_lane_locked(TeleLinuxBt *bt, TeleLinuxBtPeer *p) {
    uint64_t now = tele_linux_now_us();
    uint8_t ble_recent = bt->sd.last_ble_rx_us && now >= bt->sd.last_ble_rx_us &&
                         (now - bt->sd.last_ble_rx_us) < 5000000ULL;
    p->stats.ble_connected = (p->cfg.enable_ble_gatt && (bt->sd.ble_notify_active || ble_recent)) ? 1 : 0;
    p->stats.l2cap_connected = (p->client_idx >= 0 && bt->clients[p->client_idx].fd >= 0) ? 1 : 0;
    if (p->stats.l2cap_connected) p->stats.active_lane = TELE_BT_LANE_L2CAP;
    else if (p->stats.ble_connected) p->stats.active_lane = TELE_BT_LANE_BLE_GATT;
    else p->stats.active_lane = TELE_BT_LANE_NONE;
}

void tele_linux_bt_push_rx(TeleLinuxBt *bt, int peer_idx, uint8_t lane, const uint8_t data[20]) {
    pthread_mutex_lock(&bt->mu);
    if (bt->rx_count == TELE_BT_RX_CAP) {
        bt->rx_head = (bt->rx_head + 1) % TELE_BT_RX_CAP;
        --bt->rx_count;
    }
    TeleHostBtFrame *f = &bt->rx_ring[(bt->rx_head + bt->rx_count++) % TELE_BT_RX_CAP];
    memcpy(f->data, data, 20);
    f->len = 20;
    f->lane = lane;
    f->_pad[0] = f->_pad[1] = 0;
    if (peer_idx >= 0 && peer_idx < TELE_BT_MAX_PEERS && bt->peers[peer_idx].used) {
        f->peer_lo = bt->peers[peer_idx].peer_lo;
        f->peer_hi = bt->peers[peer_idx].peer_hi;
        bt->peers[peer_idx].stats.rx_frames++;
    } else {
        f->peer_lo = f->peer_hi = 0;
    }
    f->timestamp_us = tele_linux_now_us();
    pthread_mutex_unlock(&bt->mu);
}

static int find_peer_locked(TeleLinuxBt *bt, const uint8_t id[32]) {
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i)
        if (bt->peers[i].used && memcmp(bt->peers[i].peer_id, id, 32) == 0) return i;
    return -1;
}

static void bind_client_to_peer_locked(TeleLinuxBt *bt, int cidx) {
    TeleLinuxL2Client *c = &bt->clients[cidx];
    c->peer_idx = -1;
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i) {
        TeleLinuxBtPeer *p = &bt->peers[i];
        if (!p->used) continue;
        if (!is_zero_addr(p->cfg.bt_addr) && memcmp(p->cfg.bt_addr, c->addr, 6) == 0) {
            p->client_idx = cidx;
            p->stats.classic_paired = 1;
            c->peer_idx = i;
            tele_linux_bt_refresh_lane_locked(bt, p);
            return;
        }
    }
}

static void close_client_locked(TeleLinuxBt *bt, int cidx) {
    TeleLinuxL2Client *c = &bt->clients[cidx];
    if (c->fd >= 0) close(c->fd);
    c->fd = -1;
    if (c->peer_idx >= 0 && c->peer_idx < TELE_BT_MAX_PEERS && bt->peers[c->peer_idx].client_idx == cidx) {
        bt->peers[c->peer_idx].client_idx = -1;
        tele_linux_bt_refresh_lane_locked(bt, &bt->peers[c->peer_idx]);
    }
    c->peer_idx = -1;
}

static void accept_l2cap(TeleLinuxBt *bt) {
    tele_sockaddr_l2 remote = {0};
    socklen_t len = sizeof(remote);
    int fd = accept4(bt->l2cap_listen_fd, (struct sockaddr *)&remote, &len, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) return;
    int snd = 4096, rcv = 8192;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
    uint8_t msb[6];
    for (int i = 0; i < 6; ++i) msb[i] = remote.l2_bdaddr.b[5 - i];
    pthread_mutex_lock(&bt->mu);
    int slot = -1;
    for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i) {
        if (bt->clients[i].fd >= 0 && memcmp(bt->clients[i].addr, msb, 6) == 0) {
            close_client_locked(bt, i);
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i)
            if (bt->clients[i].fd < 0) { slot = i; break; }
    }
    if (slot < 0) {
        close(fd);
    } else {
        bt->clients[slot].fd = fd;
        memcpy(bt->clients[slot].addr, msb, 6);
        bind_client_to_peer_locked(bt, slot);
    }
    pthread_mutex_unlock(&bt->mu);
}

static void read_l2cap_client(TeleLinuxBt *bt, int cidx) {
    pthread_mutex_lock(&bt->mu);
    int fd = bt->clients[cidx].fd;
    int pidx = bt->clients[cidx].peer_idx;
    pthread_mutex_unlock(&bt->mu);
    if (fd < 0) return;
    uint8_t buf[64];
    for (int k = 0; k < 32; ++k) {
        ssize_t n = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
        if (n == 20) {
            tele_linux_bt_push_rx(bt, pidx, TELE_BT_LANE_L2CAP, buf);
        } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
            pthread_mutex_lock(&bt->mu);
            if (bt->clients[cidx].fd == fd) close_client_locked(bt, cidx);
            pthread_mutex_unlock(&bt->mu);
            break;
        } else if (n < 0) {
            break;
        }
    }
}

static void *bt_worker(void *arg) {
    TeleLinuxBt *bt = (TeleLinuxBt *)arg;
    for (;;) {
        pthread_mutex_lock(&bt->mu);
        uint8_t stop = bt->stop;
        int lfd = bt->l2cap_listen_fd;
        int cfds[TELE_BT_MAX_CLIENTS];
        for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i) cfds[i] = bt->clients[i].fd;
        uint8_t pairing = bt->pair_window_active;
        pthread_mutex_unlock(&bt->mu);
        if (stop) break;

        struct pollfd fds[3 + TELE_BT_MAX_CLIENTS];
        int nfds = 0;
        fds[nfds++] = (struct pollfd){.fd = bt->wake_rd, .events = POLLIN};
        int listen_slot = -1;
        if (lfd >= 0) {
            listen_slot = nfds;
            fds[nfds++] = (struct pollfd){.fd = lfd, .events = POLLIN};
        }
        int dbus_slot = -1;
        short dbus_ev = 0;
        int dfd = tele_linux_bt_dbus_fd(bt, &dbus_ev);
        if (dfd >= 0) {
            dbus_slot = nfds;
            fds[nfds++] = (struct pollfd){.fd = dfd, .events = dbus_ev ? dbus_ev : POLLIN};
        }
        int cslots[TELE_BT_MAX_CLIENTS];
        for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i) {
            cslots[i] = -1;
            if (cfds[i] >= 0) {
                cslots[i] = nfds;
                fds[nfds++] = (struct pollfd){.fd = cfds[i], .events = POLLIN};
            }
        }
        int timeout_ms = pairing ? 250 : 1000;
        int rc = poll(fds, (nfds_t)nfds, timeout_ms);
        if (rc < 0 && errno == EINTR) continue;
        if (fds[0].revents & POLLIN) {
            uint8_t drain[32];
            while (read(bt->wake_rd, drain, sizeof(drain)) > 0) {}
        }
        if (listen_slot >= 0 && (fds[listen_slot].revents & POLLIN)) accept_l2cap(bt);
        for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i) {
            if (cslots[i] >= 0 && (fds[cslots[i]].revents & (POLLIN | POLLHUP | POLLERR)))
                read_l2cap_client(bt, i);
        }
        if (dbus_slot >= 0 || pairing || bt->notify_count || bt->pair_req_pending || bt->check_paired_pending)
            tele_linux_bt_dbus_tick(bt);
    }
    return NULL;
}

static int open_l2cap_listener(uint16_t psm) {
    int fd = socket(TELE_AF_BLUETOOTH, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, TELE_BTPROTO_L2CAP);
    if (fd < 0) return -1;
    int snd = 4096, rcv = 8192;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
    tele_bt_security sec = {.level = TELE_BT_SECURITY_MEDIUM, .key_size = 0};
    (void)setsockopt(fd, TELE_SOL_BLUETOOTH, TELE_BT_SECURITY, &sec, sizeof(sec));
    tele_sockaddr_l2 addr = {.l2_family = TELE_AF_BLUETOOTH, .l2_psm = psm};
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) || listen(fd, 4)) {
        close(fd);
        return -1;
    }
    return fd;
}

static void fill_random_token(uint8_t out[8]) {
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, out, 8);
        close(fd);
        if (n == 8) return;
    }
    uint64_t t = tele_linux_now_us() ^ ((uint64_t)getpid() << 32);
    memcpy(out, &t, 8);
}

void tele_linux_bt_init(TeleLinuxHost *h) {
    TeleLinuxBt *bt = calloc(1, sizeof(*bt));
    if (!bt) return;
    pthread_mutex_init(&bt->mu, NULL);
    bt->wake_rd = bt->wake_wr = bt->l2cap_listen_fd = -1;
    bt->pair_peer_idx = -1;
    for (int i = 0; i < TELE_BT_MAX_PEERS; ++i) bt->peers[i].client_idx = -1;
    for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i) { bt->clients[i].fd = -1; bt->clients[i].peer_idx = -1; }
    fill_random_token(bt->ble_token);
    h->bt = bt;

    const char *allow_headless = tele_env("TELE_BT_ALLOW_HEADLESS");
    bt->live = (!h->headless) || (allow_headless && allow_headless[0] == '1');
    if (!bt->live) return;

    int pfd[2];
    if (pipe2(pfd, O_NONBLOCK | O_CLOEXEC) == 0) { bt->wake_rd = pfd[0]; bt->wake_wr = pfd[1]; }
    bt->l2cap_listen_fd = open_l2cap_listener(TELE_BT_KVM_PSM_DEFAULT);
    if (bt->l2cap_listen_fd >= 0) bt->l2cap_psm = TELE_BT_KVM_PSM_DEFAULT;
    (void)tele_linux_bt_dbus_init(bt);
    if (bt->l2cap_listen_fd >= 0 || bt->sd.bus) {
        if (pthread_create(&bt->thread, NULL, bt_worker, bt) == 0) bt->thread_started = 1;
    }
}

void tele_linux_bt_shutdown(TeleLinuxHost *h) {
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    if (!bt) return;
    pthread_mutex_lock(&bt->mu);
    bt->stop = 1;
    pthread_mutex_unlock(&bt->mu);
    wake_worker(bt);
    if (bt->thread_started) pthread_join(bt->thread, NULL);
    tele_linux_bt_dbus_shutdown(bt);
    for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i)
        if (bt->clients[i].fd >= 0) close(bt->clients[i].fd);
    if (bt->l2cap_listen_fd >= 0) close(bt->l2cap_listen_fd);
    if (bt->wake_rd >= 0) close(bt->wake_rd);
    if (bt->wake_wr >= 0) close(bt->wake_wr);
    pthread_mutex_destroy(&bt->mu);
    free(bt);
    h->bt = NULL;
}

int32_t tele_host_bt_local_info(uint32_t host, TeleHostBtLocalInfo *out_info) {
    if (!out_info) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    *out_info = (TeleHostBtLocalInfo){0};
    if (bt) {
        pthread_mutex_lock(&bt->mu);
        memcpy(out_info->bt_addr, bt->local_addr, 6);
        out_info->l2cap_psm = bt->l2cap_psm;
        memcpy(out_info->ble_token, bt->ble_token, 8);
        uint8_t caps = 0;
        if (bt->l2cap_listen_fd >= 0) caps |= TELE_BT_CAP_L2CAP_SERVER;
        if (bt->sd.bus) caps |= TELE_BT_CAP_BLE_PERIPHERAL | TELE_BT_CAP_SSP_PAIR;
        out_info->caps = caps;
        out_info->powered = bt->powered;
        out_info->authorized = bt->powered;
        out_info->pairing_window = bt->pair_window_active;
        pthread_mutex_unlock(&bt->mu);
    }
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_host_bt_set_peer(uint32_t host, const uint8_t *peer_id, size_t peer_id_len,
                              const TeleHostBtPeerConfig *cfg) {
    if (!peer_id || peer_id_len != 32 || !cfg) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    int32_t rc = TELE_HOST_OK;
    if (bt) {
        pthread_mutex_lock(&bt->mu);
        int slot = find_peer_locked(bt, peer_id);
        if (slot < 0) {
            for (int i = 0; i < TELE_BT_MAX_PEERS; ++i)
                if (!bt->peers[i].used) { slot = i; break; }
        }
        if (slot < 0) {
            rc = TELE_HOST_ERR_BUSY;
        } else {
            TeleLinuxBtPeer *p = &bt->peers[slot];
            if (!p->used) {
                memset(p, 0, sizeof(*p));
                p->used = 1;
                p->client_idx = -1;
                memcpy(p->peer_id, peer_id, 32);
                p->peer_lo = load_u32_le(peer_id);
                p->peer_hi = load_u32_le(peer_id + 4);
                p->stats.rssi_dbm = -127;
            }
            p->cfg = *cfg;
            for (int i = 0; i < TELE_BT_MAX_CLIENTS; ++i)
                if (bt->clients[i].fd >= 0 && !is_zero_addr(cfg->bt_addr) &&
                    memcmp(bt->clients[i].addr, cfg->bt_addr, 6) == 0) {
                    p->client_idx = i;
                    bt->clients[i].peer_idx = slot;
                }
            tele_linux_bt_refresh_lane_locked(bt, p);
            bt->check_paired_pending = 1;
        }
        pthread_mutex_unlock(&bt->mu);
        if (rc == TELE_HOST_OK) wake_worker(bt);
    }
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_bt_request_pair(uint32_t host, const uint8_t *peer_id, size_t peer_id_len,
                                  const uint8_t *bt_addr, size_t bt_addr_len, uint32_t timeout_sec) {
    if (!peer_id || peer_id_len != 32 || !bt_addr || bt_addr_len != 6 || is_zero_addr(bt_addr))
        return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    int32_t rc = TELE_HOST_OK;
    if (bt) {
        pthread_mutex_lock(&bt->mu);
        int slot = find_peer_locked(bt, peer_id);
        if (slot < 0) {
            rc = TELE_HOST_ERR_ARG;
        } else {
            uint32_t sec = timeout_sec < 5 ? 5 : timeout_sec > 30 ? 30 : timeout_sec;
            memcpy(bt->pair_allowed_addr, bt_addr, 6);
            memcpy(bt->peers[slot].cfg.bt_addr, bt_addr, 6);
            bt->pair_peer_idx = slot;
            bt->pair_timeout_sec = sec;
            bt->pair_req_pending = 1;
            bt->peers[slot].stats.pairing_state = TELE_BT_PAIR_IN_PROGRESS;
        }
        pthread_mutex_unlock(&bt->mu);
        if (rc == TELE_HOST_OK) wake_worker(bt);
    }
    tele_linux_host_unlock(h);
    return rc;
}

int32_t tele_host_bt_send_frame(uint32_t host, const uint8_t *peer_id, size_t peer_id_len,
                                const uint8_t *frame, size_t frame_len) {
    if (!peer_id || peer_id_len != 32 || !frame || frame_len != 20) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    int32_t lane = TELE_BT_LANE_NONE;
    if (bt && bt->live) {
        int l2fd = -1;
        uint8_t use_notify = 0;
        pthread_mutex_lock(&bt->mu);
        int slot = find_peer_locked(bt, peer_id);
        if (slot >= 0) {
            TeleLinuxBtPeer *p = &bt->peers[slot];
            if (p->client_idx >= 0 && bt->clients[p->client_idx].fd >= 0) {
                l2fd = bt->clients[p->client_idx].fd;
                p->stats.tx_frames++;
                lane = TELE_BT_LANE_L2CAP;
            } else if (bt->sd.ble_notify_active) {
                if (bt->notify_count == TELE_BT_NOTIFY_CAP) {
                    bt->notify_head = (bt->notify_head + 1) % TELE_BT_NOTIFY_CAP;
                    --bt->notify_count;
                    p->stats.tx_drops++;
                }
                size_t tail = (bt->notify_head + bt->notify_count++) % TELE_BT_NOTIFY_CAP;
                memcpy(bt->notify_ring[tail], frame, 20);
                p->stats.tx_frames++;
                use_notify = 1;
                lane = TELE_BT_LANE_BLE_GATT;
            }
        }
        pthread_mutex_unlock(&bt->mu);
        if (l2fd >= 0) {
            ssize_t sent = send(l2fd, frame, 20, MSG_DONTWAIT | MSG_NOSIGNAL);
            if (sent != 20) {
                pthread_mutex_lock(&bt->mu);
                if (slot >= 0) bt->peers[slot].stats.tx_drops++;
                pthread_mutex_unlock(&bt->mu);
                lane = TELE_BT_LANE_NONE;
            }
        } else if (use_notify) {
            wake_worker(bt);
        }
    }
    tele_linux_host_unlock(h);
    return lane;
}

int32_t tele_host_bt_poll_frame(uint32_t host, TeleHostBtFrame *out_frames, size_t max_frames) {
    if (!out_frames && max_frames) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    int32_t n = 0;
    if (bt && max_frames) {
        pthread_mutex_lock(&bt->mu);
        size_t take = max_frames < bt->rx_count ? max_frames : bt->rx_count;
        for (size_t i = 0; i < take; ++i)
            out_frames[i] = bt->rx_ring[(bt->rx_head + i) % TELE_BT_RX_CAP];
        bt->rx_head = (bt->rx_head + take) % TELE_BT_RX_CAP;
        bt->rx_count -= take;
        n = (int32_t)take;
        pthread_mutex_unlock(&bt->mu);
    }
    tele_linux_host_unlock(h);
    return n;
}

int32_t tele_host_bt_peer_stats(uint32_t host, const uint8_t *peer_id, size_t peer_id_len,
                                TeleHostBtPeerStats *out_stats) {
    if (!peer_id || peer_id_len != 32 || !out_stats) return TELE_HOST_ERR_ARG;
    *out_stats = (TeleHostBtPeerStats){.rssi_dbm = -127};
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    if (bt) {
        pthread_mutex_lock(&bt->mu);
        int slot = find_peer_locked(bt, peer_id);
        if (slot >= 0) {
            tele_linux_bt_refresh_lane_locked(bt, &bt->peers[slot]);
            *out_stats = bt->peers[slot].stats;
        }
        pthread_mutex_unlock(&bt->mu);
    }
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_host_bt_disconnect_peer(uint32_t host, const uint8_t *peer_id, size_t peer_id_len) {
    if (!peer_id || peer_id_len != 32) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    TeleLinuxBt *bt = (TeleLinuxBt *)h->bt;
    if (bt) {
        pthread_mutex_lock(&bt->mu);
        int slot = find_peer_locked(bt, peer_id);
        if (slot >= 0) {
            int cidx = bt->peers[slot].client_idx;
            if (cidx >= 0) close_client_locked(bt, cidx);
            memset(&bt->peers[slot], 0, sizeof(bt->peers[slot]));
            bt->peers[slot].client_idx = -1;
        }
        pthread_mutex_unlock(&bt->mu);
    }
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}
