#import "host_mac_internal.h"
#import <AudioToolbox/AudioToolbox.h>
#import <IOKit/hid/IOHIDManager.h>
#import <mach/mach_time.h>

enum { Rate = 48000, Capacity = 24000 };
typedef struct {
    float samples[2];
    uint64_t us;
} StereoFrame;

@interface TeleAudio : NSObject {
  @public
    AudioQueueRef input, output;
    os_unfair_lock ringLock;
    StereoFrame *ring;
    unsigned head, count;
    IOHIDManagerRef manager;
    NSSet *devices;
}
@end
@implementation TeleAudio
@end

static uint64_t hostMicros(const AudioTimeStamp *time) {
    if (!time || !(time->mFlags & kAudioTimeStampHostTimeValid) || !time->mHostTime) return tele_mac_now_us();
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (__uint128_t)time->mHostTime * base.numer / base.denom / 1000;
}

static AudioStreamBasicDescription pcm(unsigned channels) {
    return (AudioStreamBasicDescription){.mSampleRate = Rate,
                                         .mFormatID = kAudioFormatLinearPCM,
                                         .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
                                         .mFramesPerPacket = 1,
                                         .mChannelsPerFrame = channels,
                                         .mBitsPerChannel = 32,
                                         .mBytesPerFrame = channels * sizeof(float),
                                         .mBytesPerPacket = channels * sizeof(float)};
}

static void received(void *ctx, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp *time,
                     UInt32 packets, const AudioStreamPacketDescription *desc) {
    (void)packets;
    (void)desc;
    TeleAudio *a = (__bridge TeleAudio *)ctx;
    const float *data = buffer->mAudioData;
    unsigned frames = buffer->mAudioDataByteSize / (2 * sizeof(float));
    uint64_t start = hostMicros(time);
    os_unfair_lock_lock(&a->ringLock);
    for (unsigned i = 0; i < frames; i++) {
        unsigned pos = (a->head + a->count) % Capacity;
        a->ring[pos] = (StereoFrame){{data[2 * i], data[2 * i + 1]}, start + i * 1000000ULL / Rate};
        if (a->count < Capacity)
            a->count++;
        else
            a->head = (a->head + 1) % Capacity;
    }
    os_unfair_lock_unlock(&a->ringLock);
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static BOOL startInput(TeleAudio *a) {
    AudioStreamBasicDescription format = pcm(2);
    a->ring = calloc(Capacity, sizeof(StereoFrame));
    if (!a->ring) return NO;
    OSStatus err = AudioQueueNewInput(&format, received, (__bridge void *)a, NULL, NULL, 0, &a->input);
    for (int i = 0; !err && i < 3; i++) {
        AudioQueueBufferRef b;
        err = AudioQueueAllocateBuffer(a->input, 480 * format.mBytesPerFrame, &b);
        if (!err) err = AudioQueueEnqueueBuffer(a->input, b, 0, NULL);
    }
    if (!err && !AudioQueueStart(a->input, NULL)) return YES;
    if (a->input) AudioQueueDispose(a->input, true);
    a->input = NULL;
    free(a->ring);
    a->ring = NULL;
    a->head = a->count = 0;
    return NO;
}

int32_t tele_host_audio_ultrasonic_rx(uint32_t handle, float *out, size_t max, TeleHostAudioStamp *stamp) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out && max) return TELE_HOST_ERR_ARG;
    TeleHostAudioStamp result = {tele_mac_now_us(), Rate, 2, 0, 0};
    if (!h->headless && max) {
        TeleAudio *a = h->audio_sensor;
        @synchronized(a) {
            if (!a->input && !startInput(a)) return TELE_HOST_ERR_IO;
            os_unfair_lock_lock(&a->ringLock);
            result.frames = MIN(max, a->count);
            if (result.frames) result.timestamp_us = a->ring[a->head].us;
            for (unsigned i = 0; i < result.frames; i++) {
                memcpy(out + 2 * i, a->ring[a->head].samples, 2 * sizeof(float));
                a->head = (a->head + 1) % Capacity;
            }
            a->count -= result.frames;
            os_unfair_lock_unlock(&a->ringLock);
        }
    }
    if (stamp) *stamp = result;
    return (int32_t)result.frames;
}

static void played(void *ctx, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void)ctx;
    AudioQueueFreeBuffer(queue, buffer);
}

int32_t tele_host_audio_ultrasonic_tx(uint32_t handle, const float *mono, size_t n,
                                      TeleHostAudioStamp *stamp) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if ((!mono && n) || n > 480000) return TELE_HOST_ERR_ARG;
    TeleHostAudioStamp result = {tele_mac_now_us(), Rate, 1, (uint32_t)n, 0};
    if (!h->headless && n) {
        TeleAudio *a = h->audio_sensor;
        @synchronized(a) {
            AudioStreamBasicDescription format = pcm(1);
            if (!a->output && AudioQueueNewOutput(&format, played, NULL, NULL, NULL, 0, &a->output))
                return TELE_HOST_ERR_IO;
            AudioQueueBufferRef b;
            UInt32 bytes = (UInt32)n * sizeof(float);
            if (AudioQueueAllocateBuffer(a->output, bytes, &b)) return TELE_HOST_ERR_IO;
            memcpy(b->mAudioData, mono, bytes);
            b->mAudioDataByteSize = bytes;
            if (AudioQueueEnqueueBuffer(a->output, b, 0, NULL) || AudioQueueStart(a->output, NULL)) {
                AudioQueueDispose(a->output, true);
                a->output = NULL;
                return TELE_HOST_ERR_IO;
            }
            AudioTimeStamp now = {0};
            AudioQueueGetCurrentTime(a->output, NULL, &now, NULL);
            result.timestamp_us = hostMicros(&now);
        }
    }
    if (stamp) *stamp = result;
    return TELE_HOST_OK;
}

void tele_mac_audio_sensor_init(TeleMacHost *h) {
    if (h->headless) return;
    TeleAudio *a = [TeleAudio new];
    h->audio_sensor = a;
    a->manager = IOHIDManagerCreate(NULL, kIOHIDOptionsTypeNone);
    if (!a->manager) return;
    NSMutableArray *matches = [NSMutableArray array];
    for (NSNumber *page in @[ @0xff00, @0x20 ]) {
        for (NSNumber *usage in @[ @3, @9, @0x8a ]) {
            if (usage.intValue == 0x8a && page.intValue != 0x20) continue;
            [matches addObject:@{@kIOHIDDeviceUsagePageKey : page, @kIOHIDDeviceUsageKey : usage}];
        }
    }
    IOHIDManagerSetDeviceMatchingMultiple(a->manager, (__bridge CFArrayRef)matches);
    if (!IOHIDManagerOpen(a->manager, kIOHIDOptionsTypeNone))
        a->devices = CFBridgingRelease(IOHIDManagerCopyDevices(a->manager));
}

void tele_mac_audio_sensor_shutdown(TeleMacHost *h) {
    TeleAudio *a = h->audio_sensor;
    if (!a) return;
    if (a->input) AudioQueueDispose(a->input, true);
    if (a->output) AudioQueueDispose(a->output, true);
    free(a->ring);
    if (a->manager) {
        IOHIDManagerClose(a->manager, kIOHIDOptionsTypeNone);
        CFRelease(a->manager);
    }
    h->audio_sensor = nil;
}

uint32_t tele_mac_audio_sensor_caps(TeleMacHost *h) {
    TeleAudio *a = h->audio_sensor;
    if (!a) return 0;
    return TELE_CAP_ULTRASONIC_IO | (a->devices.count ? TELE_CAP_IMU_SENSOR : 0);
}

static void readDevice(IOHIDDeviceRef device, TeleHostSensorSample *s) {
    BOOL lid = IOHIDDeviceConformsTo(device, 0x20, 0x8a);
    BOOL gyro = IOHIDDeviceConformsTo(device, 0xff00, 9) || IOHIDDeviceConformsTo(device, 0x20, 9);
    if (!lid && !gyro && !IOHIDDeviceConformsTo(device, 0xff00, 3) && !IOHIDDeviceConformsTo(device, 0x20, 3))
        return;

    float axis[3] = {0};
    unsigned seen = 0;
    unsigned first = lid ? 0x5e1 : gyro ? 0x457 : 0x453;
    NSArray *elements = CFBridgingRelease(IOHIDDeviceCopyMatchingElements(device, NULL, 0));
    for (id item in elements) {
        IOHIDElementRef e = (__bridge IOHIDElementRef)item;
        unsigned index = IOHIDElementGetUsage(e) - first;
        if (IOHIDElementGetUsagePage(e) != 0x20 || index >= (lid ? 1u : 3u)) continue;
        IOHIDValueRef v = NULL;
        if (IOHIDDeviceGetValue(device, e, &v) || !v || !IOHIDValueGetTimeStamp(v)) continue;
        axis[index] = IOHIDValueGetScaledValue(v, kIOHIDValueScaleTypePhysical);
        if (isfinite(axis[index])) seen |= 1u << index;
    }
    // AppleSPUHIDDevice can expose one opaque input report instead of axis elements.
    io_service_t service = IOHIDDeviceGetService(device);
    if (seen != (lid ? 1u : 7u) && service && IOObjectConformsTo(service, "AppleSPUHIDDevice")) {
        uint8_t report[64] = {0};
        CFIndex len = sizeof(report);
        if (IOHIDDeviceGetReport(device, kIOHIDReportTypeInput, lid ? 1 : 0, report, &len)) return;
        if (lid && len >= 3 && report[0] == 1) {
            axis[0] = report[1] | (report[2] << 8);
            seen = 1;
        } else if (!lid && len == 22) {
            int32_t raw[3];
            memcpy(raw, report + 6, sizeof(raw));
            for (unsigned i = 0; i < 3; i++)
                axis[i] = raw[i] / 65536.f;
            seen = 7;
        }
    }
    if (lid) {
        if (seen && axis[0] >= 0 && axis[0] <= 360) {
            s->lid_angle_deg = axis[0];
            s->valid_mask |= 4;
        }
    } else if (seen == 7) {
        float unit = gyro ? M_PI / 180 : 9.80665;
        if (gyro) {
            s->gyro_x = axis[0] * unit;
            s->gyro_y = axis[1] * unit;
            s->gyro_z = axis[2] * unit;
        } else {
            s->accel_x = axis[0] * unit;
            s->accel_y = axis[1] * unit;
            s->accel_z = axis[2] * unit;
        }
        s->valid_mask |= gyro ? 2 : 1;
    }
}

int32_t tele_host_sensor_read(uint32_t handle, TeleHostSensorSample *out) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out) return TELE_HOST_ERR_ARG;
    *out = (TeleHostSensorSample){.lid_angle_deg = -1, .timestamp_us = tele_mac_now_us()};
    if (h->headless) return TELE_HOST_OK;
    @autoreleasepool {
        TeleAudio *a = h->audio_sensor;
        @synchronized(a) {
            for (id device in a->devices)
                readDevice((__bridge IOHIDDeviceRef)device, out);
        }
    }
    return TELE_HOST_OK;
}
