#include "host_linux_internal.h"
#include <linux/input.h>
#include <float.h>
#include <math.h>

static int number(int dir, const char *channel, const char *suffix, double *out) {
    char name[80], buf[128];
    snprintf(name, sizeof(name), "%s%s", channel, suffix);
    int fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return 0;
    ssize_t n = read(fd, buf, sizeof(buf)-1);
    close(fd);
    if (n <= 0 || n == (ssize_t)sizeof(buf)-1) return 0;
    buf[n] = 0;
    char *end;
    double v = strtod(buf, &end);
    if (end == buf || end + strspn(end, " \r\n\t") != buf+n || !isfinite(v)) return 0;
    *out = v;
    return 1;
}

static int scaled(int dir, const char *channel, const char *group, float *out) {
    double raw, scale = 1, offset = 0;
    if (!number(dir, channel, "_raw", &raw)) return 0;
    if (!number(dir, channel, "_scale", &scale)) number(dir, group, "_scale", &scale);
    if (!number(dir, channel, "_offset", &offset)) number(dir, group, "_offset", &offset);
    double v = (raw + offset) * scale;
    if (!isfinite(v) || v < -FLT_MAX || v > FLT_MAX) return 0;
    *out = (float)v;
    return 1;
}

static int triple(int dir, const char *group, float *x, float *y, float *z) {
    float v[3];
    for (size_t i = 0; i < COUNT(v); ++i) {
        char channel[32];
        snprintf(channel, sizeof(channel), "%s_%c", group, "xyz"[i]);
        if (!scaled(dir, channel, group, &v[i])) return 0;
    }
    *x = v[0];
    *y = v[1];
    *z = v[2];
    return 1;
}

static void scan_iio(const char *root, TeleHostSensorSample *s) {
    DIR *d = opendir(root);
    if (!d) return;
    struct dirent *entry;
    while (s->valid_mask != 7 && (entry = readdir(d))) {
        if (strncmp(entry->d_name, "iio:device", 10)) continue;
        int fd = openat(dirfd(d), entry->d_name, O_DIRECTORY | O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        if (!(s->valid_mask & 1) &&
            triple(fd, "in_accel", &s->accel_x, &s->accel_y, &s->accel_z)) s->valid_mask |= 1;
        if (!(s->valid_mask & 2) &&
            triple(fd, "in_anglvel", &s->gyro_x, &s->gyro_y, &s->gyro_z)) s->valid_mask |= 2;
        if (!(s->valid_mask & 4)) {
            float angle;
            double deg;
            if (scaled(fd, "in_angl", "in_angl", &angle) ||
                scaled(fd, "in_angl0", "in_angl", &angle)) s->lid_angle_deg = angle;
            else if (number(fd, "lid_angle_deg", "", &deg) && deg >= 0 && deg <= FLT_MAX)
                s->lid_angle_deg = (float)deg;
            if (s->lid_angle_deg >= 0) s->valid_mask |= 4;
            else s->lid_angle_deg = -1;
        }
        close(fd);
    }
    closedir(d);
}

static int evdev_sample(int fd, TeleHostSensorSample *s) {
    float v[3];
    for (unsigned i = 0; i < COUNT(v); ++i) {
        struct input_absinfo a;
        if (ioctl(fd, EVIOCGABS(ABS_X+i), &a) < 0 || a.resolution <= 0) return 0;
        v[i] = 9.80665f * a.value / a.resolution;
    }
    s->accel_x = v[0];
    s->accel_y = v[1];
    s->accel_z = v[2];
    s->valid_mask |= 1;
    return 1;
}

static int probe_accel(void) {
    DIR *d = opendir("/dev/input");
    if (!d) return -1;
    struct dirent *entry;
    int found = -1;
    while ((entry = readdir(d))) {
        if (strncmp(entry->d_name, "event", 5)) continue;
        int fd = openat(dirfd(d), entry->d_name, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        unsigned long props = 0;
        char name[128] = {0};
        ioctl(fd, EVIOCGPROP(sizeof(props)), &props);
        ioctl(fd, EVIOCGNAME(sizeof(name)-1), name);
        if (((props & (1UL << INPUT_PROP_ACCELEROMETER)) || strcasestr(name, "accel")) &&
            evdev_sample(fd, &(TeleHostSensorSample){0})) {
            found = fd;
            break;
        }
        close(fd);
    }
    closedir(d);
    return found;
}

int32_t tele_host_sensor_read(uint32_t host, TeleHostSensorSample *s) {
    if (!s) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    *s = (TeleHostSensorSample){.lid_angle_deg = -1, .timestamp_us = tele_linux_now_us()};
    scan_iio(h->iio_root, s);
    if (!(s->valid_mask & 1) && !h->headless && h->accel_evdev_fd >= 0)
        evdev_sample(h->accel_evdev_fd, s);
    tele_linux_host_unlock(h);
    return TELE_HOST_OK;
}

typedef struct {
    int format;
    uint32_t rate;
    uint8_t channels;
} SampleSpec;

typedef struct {
    int (*params)(struct _snd_pcm *, int, int, unsigned, unsigned, int, unsigned);
    int (*prepare)(struct _snd_pcm *);
    int (*recover)(struct _snd_pcm *, int, int);
} PcmOps;

static int pcm_ops(TeleLinuxHost *h, PcmOps *ops) {
    return h->pcm_open && h->pcm_close && h->pcm_readi && h->pcm_writei &&
        LOAD(h->alsa, snd_pcm_set_params, ops->params) &&
        LOAD(h->alsa, snd_pcm_prepare, ops->prepare) &&
        LOAD(h->alsa, snd_pcm_recover, ops->recover);
}

typedef struct pa_simple *(*PulseNew)(const char *, const char *, int, const char *,
    const char *, const SampleSpec *, const void *, const void *, int *);

static int pulse_ops(TeleLinuxHost *h, PulseNew *create) {
    return h->pulse_free && h->pulse_read && h->pulse_write &&
        LOAD(h->pulse, pa_simple_new, *create);
}

void tele_linux_audio_sensor_init(TeleLinuxHost *h) {
    const char *root = tele_env("TELE_LINUX_IIO_ROOT");
    if (!root) root = "/sys/bus/iio/devices";
    if (strlen(root) < sizeof(h->iio_root)) strcpy(h->iio_root, root);
    h->accel_evdev_fd = -1;
    if (h->headless) return;
    TeleHostSensorSample s = {.lid_angle_deg = -1};
    scan_iio(h->iio_root, &s);
    if (!(s.valid_mask & 1)) h->accel_evdev_fd = probe_accel();
    if (s.valid_mask || h->accel_evdev_fd >= 0) h->caps |= TELE_CAP_IMU_SENSOR;
    /* probe_desktop owns the dlopen handles. Open devices only on first use. */
    PulseNew create;
    PcmOps ops;
    if (pcm_ops(h, &ops) || pulse_ops(h, &create)) h->caps |= TELE_CAP_ULTRASONIC_IO;
}

void tele_linux_audio_sensor_shutdown(TeleLinuxHost *h) {
    if (h->accel_evdev_fd >= 0) close(h->accel_evdev_fd);
    if (h->pcm_in) h->pcm_close(h->pcm_in);
    if (h->pcm_out) h->pcm_close(h->pcm_out);
    if (h->pulse_in) h->pulse_free(h->pulse_in);
    if (h->pulse_out) h->pulse_free(h->pulse_out);
}

static int transfer(TeleLinuxHost *h, const float *tx, float *rx, size_t frames) {
    enum { FLOAT_LE = 14, RW_INTERLEAVED = 3, PA_FLOAT32LE = 5 };
    unsigned channels = rx ? 2 : 1;
    struct _snd_pcm **pcm = rx ? &h->pcm_in : &h->pcm_out;
    struct pa_simple **pa = rx ? &h->pulse_in : &h->pulse_out;
    PcmOps ops;
    if (!*pa && pcm_ops(h, &ops)) {
        if (!*pcm) {
            struct _snd_pcm *p = NULL;
            if (!h->pcm_open(&p, "default", rx != NULL, 0)) {
                if (ops.params(p, FLOAT_LE, RW_INTERLEAVED, channels, 48000, 1, 40000) < 0 ||
                    ops.prepare(p) < 0) h->pcm_close(p);
                else *pcm = p;
            }
        }
        if (*pcm) {
            unsigned retries = 0;
            size_t done = 0;
            while (done < frames) {
                long n = rx ? h->pcm_readi(*pcm, rx+2*done, frames-done)
                            : h->pcm_writei(*pcm, tx+done, frames-done);
                if (n > 0 && (size_t)n <= frames-done) done += (size_t)n;
                else if (n >= 0 || ++retries > 3 || ops.recover(*pcm, (int)n, 1) < 0) {
                    h->pcm_close(*pcm);
                    *pcm = NULL;
                    return TELE_HOST_ERR_IO;
                }
            }
            return TELE_HOST_OK;
        }
    }
    PulseNew create;
    if (!pulse_ops(h, &create)) return TELE_HOST_ERR_UNSUP;
    SampleSpec spec = {PA_FLOAT32LE, 48000, (uint8_t)channels};
    if (!*pa) *pa = create(NULL, "Telesthetic", rx ? 2 : 1, NULL, "Ultrasonic",
                           &spec, NULL, NULL, NULL);
    if (!*pa) return TELE_HOST_ERR_UNSUP;
    size_t bytes = frames * channels * sizeof(float);
    int rc = rx ? h->pulse_read(*pa, rx, bytes, NULL) : h->pulse_write(*pa, tx, bytes, NULL);
    if (rc >= 0) return TELE_HOST_OK;
    h->pulse_free(*pa);
    *pa = NULL;
    return TELE_HOST_ERR_IO;
}

static int audio(uint32_t host, const float *tx, float *rx, size_t n, unsigned channels,
                 TeleHostAudioStamp *stamp) {
    if ((!tx && !rx && n) || n > 480000) return TELE_HOST_ERR_ARG;
    TeleLinuxHost *h = tele_linux_host_lock(host);
    if (!h) return TELE_HOST_ERR_ARG;
    uint64_t now = tele_linux_now_us();
    int rc = TELE_HOST_OK;
    if (n && !h->headless) rc = transfer(h, tx, rx, n);
    else if (rx && n) memset(rx, 0, n * 2 * sizeof(float));
    if (!rc && stamp) *stamp = (TeleHostAudioStamp){now, 48000, channels, (uint32_t)n, 0};
    tele_linux_host_unlock(h);
    return rc ? rc : (channels == 2 ? (int)n : 0);
}

int32_t tele_host_audio_ultrasonic_tx(uint32_t host, const float *mono, size_t n,
                                      TeleHostAudioStamp *stamp) {
    return audio(host, mono, NULL, n, 1, stamp);
}

int32_t tele_host_audio_ultrasonic_rx(uint32_t host, float *stereo, size_t n,
                                      TeleHostAudioStamp *stamp) {
    return audio(host, NULL, stereo, n, 2, stamp);
}
