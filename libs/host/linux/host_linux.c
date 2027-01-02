#include "host_linux_internal.h"
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>

static pthread_mutex_t table_mu = PTHREAD_MUTEX_INITIALIZER;
static TeleLinuxHost *hosts[16];
static uint32_t serial;

uint64_t tele_linux_now_us(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) return 0;
    return (uint64_t)t.tv_sec * 1000000 + (unsigned long)t.tv_nsec / 1000;
}

int tele_linux_dlsym_fn(void *dl, const char *name, void *out) {
    _Static_assert(sizeof(void *) == sizeof(void (*)(void)), "Linux function pointer ABI");
    if (!out) return 0;
    void *sym = dl && name ? dlsym(dl, name) : NULL;
    memcpy(out, &sym, sizeof(sym));
    return sym != NULL;
}

int tele_linux_hypr_ipc(const char *cmd, char *out, size_t cap) {
    const char *sig = tele_env("HYPRLAND_INSTANCE_SIGNATURE");
    const char *base = tele_env("XDG_RUNTIME_DIR");
    if (!sig || strchr(sig, '/') || !cmd || !out || cap < 2) return -1;
    out[0] = 0;
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    int n = snprintf(addr.sun_path, sizeof(addr.sun_path), "%s/hypr/%s/.socket.sock",
                     base ? base : "/tmp", sig);
    if (n < 0 || (size_t)n >= sizeof(addr.sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    struct timeval timeout = {.tv_usec = 250000};
    int rc = -1;
    size_t used = 0, len = strlen(cmd);
    if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        connect(fd, (struct sockaddr *)&addr, sizeof(addr))) goto done;
    while (len) {
        ssize_t sent = send(fd, cmd, len, MSG_NOSIGNAL);
        if (sent <= 0) goto done;
        cmd += sent;
        len -= (size_t)sent;
    }
    while (used < cap - 1) {
        ssize_t got = recv(fd, out + used, cap - 1 - used, 0);
        if (got < 0) goto done;
        if (!got) {
            if (used) rc = 0;
            break;
        }
        used += (size_t)got;
    }
done:
    out[used] = 0;
    close(fd);
    return rc;
}

TeleLinuxHost *tele_linux_host_lock(uint32_t handle) {
    pthread_mutex_lock(&table_mu);
    TeleLinuxHost *h = hosts[handle % COUNT(hosts)];
    if (!h || h->handle != handle) h = NULL;
    if (h) pthread_mutex_lock(&h->mu);
    pthread_mutex_unlock(&table_mu);
    return h;
}

void tele_linux_host_unlock(TeleLinuxHost *h) {
    pthread_mutex_unlock(&h->mu);
}

static int readable_sensor(int dir) {
    const char *names[] = {"in_accel_x_raw", "in_anglvel_x_raw", "in_accel_x_input",
                           "in_anglvel_x_input", "in_angl_raw"};
    for (size_t i = 0; i < COUNT(names); ++i)
        if (!faccessat(dir, names[i], R_OK, 0)) return 1;
    return 0;
}

static void probe_iio(TeleLinuxHost *h) {
    const char *root = tele_env("TELE_LINUX_IIO_ROOT");
    if (!root) root = "/sys/bus/iio/devices";
    if (strlen(root) >= sizeof(h->iio_root)) return;
    strcpy(h->iio_root, root);
    DIR *dir = opendir(root);
    if (!dir) return;
    int found = readable_sensor(dirfd(dir));
    struct dirent *e;
    while (!found && (e = readdir(dir))) {
        if (strncmp(e->d_name, "iio:device", 10)) continue;
        int fd = openat(dirfd(dir), e->d_name, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) continue;
        found = readable_sensor(fd);
        close(fd);
    }
    if (found) {
        h->has_iio = 1;
        h->caps |= TELE_CAP_IMU_SENSOR;
    }
    closedir(dir);
}

static void probe_desktop(TeleLinuxHost *h) {
    h->alsa = tele_open("libasound.so.2");
    h->pulse = tele_open("libpulse-simple.so.0");
    LOAD(h->alsa, snd_pcm_open, h->pcm_open);
    LOAD(h->alsa, snd_pcm_close, h->pcm_close);
    LOAD(h->alsa, snd_pcm_readi, h->pcm_readi);
    LOAD(h->alsa, snd_pcm_writei, h->pcm_writei);
    LOAD(h->alsa, snd_pcm_set_params, h->pcm_params);
    LOAD(h->alsa, snd_pcm_prepare, h->pcm_prepare);
    LOAD(h->alsa, snd_pcm_recover, h->pcm_recover);
    LOAD(h->pulse, pa_simple_read, h->pulse_read);
    LOAD(h->pulse, pa_simple_write, h->pulse_write);
    LOAD(h->pulse, pa_simple_free, h->pulse_free);
    if (tele_env("DBUS_SESSION_BUS_ADDRESS")) h->dbus = tele_open("libdbus-1.so.3");
}

uint32_t tele_host_init(uint8_t headless) {
    TeleLinuxHost *h = calloc(1, sizeof(*h));
    if (!h || pthread_mutex_init(&h->mu, NULL)) {
        free(h);
        return 0;
    }
    pthread_mutex_lock(&table_mu);
    for (size_t i = 0; i < COUNT(hosts); ++i) {
        if (!++serial) ++serial;
        if (hosts[serial % COUNT(hosts)]) continue;
        h->handle = serial;
        h->edge_style = 1;
        h->glow_pos_norm = 0.5f;
        hosts[serial % COUNT(hosts)] = h;
        break;
    }
    if (!h->handle) {
        pthread_mutex_unlock(&table_mu);
        pthread_mutex_destroy(&h->mu);
        free(h);
        return 0;
    }
    pthread_mutex_lock(&h->mu);
    pthread_mutex_unlock(&table_mu);
    h->active = 1;
    h->next_id = 0x80000000u;
    h->accel_evdev_fd = h->pump_timer_fd = -1;
    if (!headless) {
        if (tele_env("HYPRLAND_INSTANCE_SIGNATURE")) h->session = TELE_SESSION_HYPRLAND;
        else if (tele_env("WAYLAND_DISPLAY")) h->session = TELE_SESSION_WAYLAND;
        else if (tele_env("DISPLAY")) h->session = TELE_SESSION_X11;
    }
    h->headless = h->session == TELE_SESSION_HEADLESS;
    h->caps = TELE_CAP_CLIPBOARD | TELE_CAP_FILE_DND | TELE_CAP_VIRTUAL_DISPLAY;
    probe_iio(h);
    if (!h->headless) probe_desktop(h);
    tele_linux_input_init(h);
    tele_linux_display_init(h);
    tele_linux_audio_sensor_init(h);
    tele_linux_share_init(h);
    tele_linux_ui_init(h);
    tele_linux_bt_init(h);
    uint32_t handle = h->handle;
    tele_linux_host_unlock(h);
    return handle;
}

int32_t tele_host_shutdown(uint32_t host) {
    pthread_mutex_lock(&table_mu);
    TeleLinuxHost **slot = &hosts[host % COUNT(hosts)];
    TeleLinuxHost *h = *slot;
    if (!h || h->handle != host) {
        pthread_mutex_unlock(&table_mu);
        return TELE_HOST_ERR_ARG;
    }
    *slot = NULL;
    pthread_mutex_unlock(&table_mu);
    pthread_mutex_lock(&h->mu);
    h->active = 0;
    tele_linux_bt_shutdown(h);
    tele_linux_ui_shutdown(h);
    tele_linux_share_shutdown(h);
    tele_linux_audio_sensor_shutdown(h);
    tele_linux_display_shutdown(h);
    tele_linux_input_shutdown(h);
    tele_close(h->alsa);
    tele_close(h->pulse);
    tele_close(h->dbus);
    tele_linux_host_unlock(h);
    pthread_mutex_destroy(&h->mu);
    free(h);
    return TELE_HOST_OK;
}

uint32_t tele_host_capabilities(uint32_t host) {
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return 0;
    uint32_t caps = h->caps;
    tele_linux_host_unlock(h);
    return caps;
}

int32_t tele_host_read_clock(uint32_t host, TeleHostClock *out) {
    if (!out) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    *out = (TeleHostClock){tele_linux_now_us(), h->clipboard_gen};
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

int32_t tele_linux_ui_push_action(uint32_t host, const TeleHostUiAction *action) {
    if (!action) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    int rc = TELE_HOST_ERR_BUSY;
    if (h->action_count < COUNT(h->action_ring)) {
        h->action_ring[h->action_tail] = *action;
        h->action_tail = (h->action_tail + 1) % COUNT(h->action_ring);
        ++h->action_count;
        rc = TELE_HOST_OK;
    }
    tele_linux_host_unlock(h);
    return rc;
}
