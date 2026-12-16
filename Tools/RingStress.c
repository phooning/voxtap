#include "VTCapture.h"
#include <assert.h>
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

typedef struct {
    uint32_t seed, capacity, limit, minPacket, maxPacket, stallUS, rounds, seconds;
    uint64_t iterations;
    bool planar;
} Configuration;

typedef struct {
    Configuration config;
    VTRing *ring;
    void *token;
    bool closeConcurrently;
    _Atomic bool done;
    _Atomic uint64_t attempts;
    uint64_t generated, sent, received, sentHash, receivedHash;
    double deadline;
} Run;

static double seconds_now(void) {
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return now.tv_sec + now.tv_nsec / 1e9;
}

static void sleep_microseconds(uint32_t us) {
    struct timespec delay = { .tv_sec = us / 1000000, .tv_nsec = (us % 1000000) * 1000 };
    nanosleep(&delay, NULL);
}

static uint32_t next(uint32_t *seed) {
    *seed ^= *seed << 13;
    *seed ^= *seed >> 17;
    *seed ^= *seed << 5;
    return *seed;
}

static uint32_t sample(uint64_t frame, uint32_t channel, uint32_t seed) {
    uint64_t value = frame + UINT64_C(0x9E3779B97F4A7C15) * (channel + 1) + seed;
    value = (value ^ (value >> 30)) * UINT64_C(0xBF58476D1CE4E5B9);
    value = (value ^ (value >> 27)) * UINT64_C(0x94D049BB133111EB);
    return (uint32_t)(value ^ (value >> 31));
}

static uint64_t hash_packet(uint64_t hash, uint64_t start, uint32_t frames) {
    return (hash ^ (start * UINT64_C(1099511628211) + frames)) * UINT64_C(1099511628211);
}

static void *produce(void *context) {
    Run *run = context;
    const Configuration config = run->config;
    const unsigned planes = config.planar ? 2 : 1;
    AudioBufferList *input = calloc(1, offsetof(AudioBufferList, mBuffers) + planes * sizeof(AudioBuffer));
    uint32_t *samples = malloc((size_t)config.maxPacket * 2 * sizeof(uint32_t));
    assert(input && samples);
    input->mNumberBuffers = planes;
    AudioBuffer *buffers = (void *)((uint8_t *)input + offsetof(AudioBufferList, mBuffers));
    uint32_t random = config.seed;
    uint64_t frames = 0, accepted = 0;
    AudioBufferList out = {0};
    for (uint64_t i = 0; (!config.iterations || i < config.iterations) &&
                         (!config.seconds || seconds_now() < run->deadline); ++i) {
        const uint32_t count = config.minPacket + next(&random) % (config.maxPacket - config.minPacket + 1);
        if (config.planar) {
            for (uint32_t channel = 0; channel < 2; ++channel) {
                uint32_t *plane = samples + (size_t)channel * config.maxPacket;
                buffers[channel] = (AudioBuffer){1, count * 4, plane};
                for (uint32_t f = 0; f < count; ++f) plane[f] = sample(frames + f, channel, config.seed);
            }
        } else {
            buffers[0] = (AudioBuffer){2, count * 8, samples};
            for (uint32_t f = 0; f < count; ++f) {
                samples[2 * f] = sample(frames + f, 0, config.seed);
                samples[2 * f + 1] = sample(frames + f, 1, config.seed);
            }
        }
        const AudioTimeStamp time = {
            .mSampleTime = (double)frames + 0.25,
            .mHostTime = frames + 1000,
            .mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid
        };
        vt_hal_io(0, &time, input, &time, &out, &time, run->token);
        const uint64_t published = vt_ring_metrics(run->ring).framesAccepted;
        if (published != accepted) {
            assert(published == accepted + count);
            accepted = published;
            run->sentHash = hash_packet(run->sentHash, frames, count);
        }
        frames += count;
        atomic_store_explicit(&run->attempts, i + 1, memory_order_relaxed);
        if ((i & 127) == 0) sched_yield();
    }
    run->sent = accepted;
    run->generated = frames;
    free(samples);
    free(input);
    atomic_store_explicit(&run->done, true, memory_order_release);
    return NULL;
}

static void *consume(void *context) {
    Run *run = context;
    const Configuration config = run->config;
    uint32_t random = config.seed ^ UINT32_C(0xB09529F1);
    uint32_t *samples = malloc((size_t)config.limit * 2 * sizeof(uint32_t));
    assert(samples);
    uint64_t end = 0;
    VTPacket packet;
    for (;;) {
        const bool producerDone = atomic_load_explicit(&run->done, memory_order_acquire);
        if (!vt_ring_read(run->ring, samples, &packet)) {
            if (producerDone) break;
            sched_yield();
            continue;
        }
        assert(packet.frames >= config.minPacket && packet.frames <= config.limit);
        const uint64_t start = packet.time.mHostTime - 1000;
        assert(start >= end);
        assert(packet.time.mSampleTime == (double)start + 0.25);
        assert(packet.time.mFlags == (kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid));
        for (uint32_t f = 0; f < packet.frames; ++f) {
            assert(samples[2 * f] == sample(start + f, 0, config.seed));
            assert(samples[2 * f + 1] == sample(start + f, 1, config.seed));
        }
        end = start + packet.frames;
        run->received += packet.frames;
        run->receivedHash = hash_packet(run->receivedHash, start, packet.frames);
        if (config.stallUS && (next(&random) & 127) == 0)
            sleep_microseconds(1 + next(&random) % config.stallUS);
    }
    free(samples);
    return NULL;
}

static void *close_during_production(void *context) {
    Run *run = context;
    if (run->config.seconds) {
        while (seconds_now() < run->deadline - (double)run->config.seconds / 2 &&
               !atomic_load_explicit(&run->done, memory_order_acquire)) sched_yield();
    } else {
        while (atomic_load_explicit(&run->attempts, memory_order_relaxed) < run->config.iterations / 2 &&
               !atomic_load_explicit(&run->done, memory_order_acquire)) sched_yield();
    }
    vt_ring_close(run->ring);
    vt_ring_close(run->ring);
    return NULL;
}

#ifdef VT_STRESS_HOOK
static _Atomic int delayPoint, pauseState;

static void pause_at(int point) {
    if (atomic_load(&delayPoint) != point) return;
    atomic_store(&pauseState, 1);
    while (atomic_load(&pauseState) != 2) sched_yield();
}

void vt_stress_before_entry(void) { pause_at(1); }
void vt_stress_after_entry(void) { pause_at(2); }
void vt_stress_before_copy(void) { pause_at(3); }

static void *one_packet(void *token) {
    uint32_t values[2] = {1, 2};
    AudioBufferList input = {1, {{2, 8, values}}}, out = {0};
    AudioTimeStamp time = { .mSampleTime = 1, .mFlags = kAudioTimeStampSampleTimeValid };
    vt_hal_io(0, &time, &input, &time, &out, &time, token);
    return NULL;
}

static void exercise_delayed_entry(void) {
    for (int point = 1; point <= 3; ++point) {
        for (unsigned i = 0; i < 128; ++i) {
            VTRing *old = vt_ring_create(19, 4, 2, 4, false);
            assert(old);
            void *token = vt_callback_bind(old);
            assert(token);
            atomic_store(&pauseState, 0);
            atomic_store(&delayPoint, point);
            pthread_t callback;
            assert(pthread_create(&callback, NULL, one_packet, token) == 0);
            while (atomic_load(&pauseState) != 1) sched_yield();
            vt_ring_close(old);
            assert(vt_ring_quiescent(old) == (point != 3));
            assert(vt_callback_detach(token) == (point == 1));
            if (point == 1) vt_ring_destroy(old);
            VTRing *fresh = vt_ring_create(17, 4, 2, 4, false);
            assert(fresh);
            if (point != 1) assert(vt_callback_bind(fresh) == NULL);
            void *replacement = point == 1 ? vt_callback_bind(fresh) : NULL;
            atomic_store(&pauseState, 2);
            assert(pthread_join(callback, NULL) == 0);
            atomic_store(&delayPoint, 0);
            if (point != 1) {
                assert(vt_callback_detach(token));
                assert(vt_ring_quiescent(old));
                assert(vt_ring_metrics(old).framesReceived == (point == 3 ? 1 : 0));
                if (point == 3) {
                    uint32_t samples[2];
                    VTPacket packet;
                    assert(vt_ring_read(old, samples, &packet));
                    assert(packet.frames == 1 && samples[0] == 1 && samples[1] == 2);
                }
                vt_ring_destroy(old);
                replacement = vt_callback_bind(fresh);
            }
            assert(replacement && replacement != token);
            one_packet(token);
            assert(vt_ring_metrics(fresh).framesReceived == 0);
            one_packet(replacement);
            assert(vt_ring_metrics(fresh).framesReceived == 1);
            assert(vt_callback_detach(replacement));
            vt_ring_destroy(fresh);
        }
    }
}
#endif

static uint64_t value(const char *text) {
    char *end;
    errno = 0;
    const uint64_t result = strtoull(text, &end, 10);
    if (errno || *text == '-' || !*text || *end) abort();
    return result;
}

int main(int argc, char **argv) {
    Configuration config = {42, 127, 32, 1, 48, 400, 6, 0, 200000, false};
    if (argc != 1 && argc != 11) {
        fprintf(stderr, "usage: %s [seed iterations seconds capacity packet-limit min-packet max-packet stall-us rounds planar]\n", argv[0]);
        return 2;
    }
    if (argc == 11) {
        for (int i = 1; i <= 10; ++i) if (i != 2 && value(argv[i]) > UINT32_MAX) return 2;
        config = (Configuration){ (uint32_t)value(argv[1]), (uint32_t)value(argv[4]), (uint32_t)value(argv[5]),
            (uint32_t)value(argv[6]), (uint32_t)value(argv[7]), (uint32_t)value(argv[8]),
            (uint32_t)value(argv[9]), (uint32_t)value(argv[3]), value(argv[2]), value(argv[10]) != 0 };
    }
    if ((!config.seconds && !config.iterations) || !config.seed || !config.rounds || !config.minPacket ||
        config.maxPacket < config.minPacket || config.maxPacket > 65536 || config.capacity > 10000000 ||
        config.limit > config.capacity || !config.limit || config.iterations > UINT64_C(1000000000)) return 2;
#ifdef VT_STRESS_HOOK
    exercise_delayed_entry();
    puts("384 forced delays before admission, after HAL admission and immediately before PCM copy passed");
#endif
    uint64_t total = 0, received = 0, drops = 0, sampleFull = 0, metadataFull = 0, oversized = 0;
    for (unsigned n = 0; n < config.rounds; ++n) {
        Run run = { .config = config, .closeConcurrently = (n & 1) != 0 };
        if (n) run.config.seed = config.seed ^ (UINT32_C(0x5276B9DF) * n);
        if (!run.config.seed) run.config.seed = 1;
        run.ring = vt_ring_create(config.capacity, config.limit, 2, 4, config.planar);
        assert(run.ring);
        run.token = vt_callback_bind(run.ring);
        assert(run.token);
        run.deadline = seconds_now() + config.seconds;
        pthread_t consumer, producer, closer;
        assert(pthread_create(&consumer, NULL, consume, &run) == 0);
        assert(pthread_create(&producer, NULL, produce, &run) == 0);
        if (run.closeConcurrently) assert(pthread_create(&closer, NULL, close_during_production, &run) == 0);
        assert(pthread_join(producer, NULL) == 0);
        if (run.closeConcurrently) assert(pthread_join(closer, NULL) == 0);
        assert(pthread_join(consumer, NULL) == 0);
        vt_ring_close(run.ring);
        assert(vt_ring_quiescent(run.ring) && vt_callback_detach(run.token));
        const VTMetrics stats = vt_ring_metrics(run.ring);
        assert(run.sent == run.received && run.sentHash == run.receivedHash && run.sent == stats.framesAccepted);
        assert(stats.framesReceived == stats.framesAccepted + stats.framesDropped);
        assert(run.closeConcurrently ? stats.framesReceived <= run.generated : stats.framesReceived == run.generated);
        assert(stats.timestampDiscontinuities == 0 && stats.hostTimeRegressions == 0 &&
               stats.queuedFrames == 0 && stats.queuedPackets == 0 && stats.overlappingCallbacks == 0);
        assert(stats.overflowCallbacks == stats.sampleFullCallbacks + stats.metadataFullCallbacks + stats.oversizedCallbacks);
        assert(stats.highWaterFrames <= config.capacity && stats.metadataHighWater <= stats.metadataCapacityPackets);
        total += atomic_load(&run.attempts);
        received += run.received;
        drops += stats.framesDropped;
        sampleFull += stats.sampleFullCallbacks;
        metadataFull += stats.metadataFullCallbacks;
        oversized += stats.oversizedCallbacks;
        vt_ring_destroy(run.ring);
    }
    printf("seed=%u rounds=%u attempts=%" PRIu64 " verified_frames=%" PRIu64 " rejected_frames=%" PRIu64
           " sample_full=%" PRIu64 " metadata_full=%" PRIu64 " oversized=%" PRIu64 "\n",
           config.seed, config.rounds, total, received, drops, sampleFull, metadataFull, oversized);
}
