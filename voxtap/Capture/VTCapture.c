#include "VTCapture.h"
#include <math.h>
#include <stddef.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Capture requires lock-free 64-bit atomics");
_Static_assert(ATOMIC_LONG_LOCK_FREE == 2, "Capture requires lock-free 64-bit atomics");
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "Capture requires lock-free gate atomics");

enum { active = 1, closed = 2, overlap = 4, stateFlags = 7 };

_Static_assert(sizeof(uintptr_t) == sizeof(uint64_t), "Capture requires 64-bit opaque tokens");

// One system capture per process. The slot itself lasts until process exit. A late
// callback may read this atomic even after HAL has destroyed its registration.
static _Atomic uint64_t callbackState;
static _Atomic uint64_t nextGeneration;
static VTRing *callbackRing;
static void mark_overlap(VTRing *ring);

void *vt_callback_bind(VTRing *ring) {
    uint64_t vacant = 0;
    if (!atomic_compare_exchange_strong_explicit(&callbackState, &vacant, closed,
                                                 memory_order_acquire, memory_order_relaxed)) return NULL;
    const uint64_t generation = atomic_load_explicit(&nextGeneration, memory_order_relaxed);
    // Keep pointer-shaped opaque values within the low 47 bits on arm64. Never reuse one.
    if (generation >= (UINT64_C(1) << 44) - 1) {
        atomic_store_explicit(&callbackState, 0, memory_order_release);
        return NULL;
    }
    const uint64_t token = (generation + 1) << 3;
    atomic_store_explicit(&nextGeneration, generation + 1, memory_order_relaxed);
    callbackRing = ring;
    atomic_store_explicit(&callbackState, token, memory_order_release);
    return (void *)(uintptr_t)token;
}

bool vt_callback_detach(void *context) {
    const uint64_t token = (uintptr_t)context;
    uint64_t state = atomic_load_explicit(&callbackState, memory_order_acquire);
    for (;;) {
        if ((state & ~(uint64_t)stateFlags) != token) return true;
        if (state & closed) break;
        if (atomic_compare_exchange_weak_explicit(&callbackState, &state, state | closed,
                                                  memory_order_acq_rel, memory_order_acquire)) break;
    }
    if ((state & active) &&
        (atomic_load_explicit(&callbackState, memory_order_acquire) & active)) return false;
    if (atomic_load_explicit(&callbackState, memory_order_relaxed) & overlap) mark_overlap(callbackRing);
    callbackRing = NULL;
    atomic_store_explicit(&callbackState, 0, memory_order_release);
    return true;
}

struct VTRing {
    uint8_t *samples;
    VTPacket *packets;
    uint32_t capacity, packetCapacity, maxPacket, planes, channels, sampleBytes, planeStride;
    _Atomic uint32_t gate;
    _Atomic uint64_t readFrames, writeFrames, readPackets, writePackets;
    _Atomic uint64_t callbacks, emptyCallbacks, invalidLayouts, framesReceived, framesDropped;
    _Atomic uint64_t overflowCallbacks, highWaterFrames, maxCallbackFrames, timestampDiscontinuities;
    _Atomic uint64_t callbacksWithoutSampleTime, firstHostTime, lastHostTime;
    _Atomic uint64_t metadataHighWater, sampleFullCallbacks, metadataFullCallbacks, oversizedCallbacks;
    _Atomic uint64_t overlappingCallbacks, forwardSampleGaps, backwardSampleJumps;
    _Atomic uint64_t callbacksWithoutHostTime, hostTimeRegressions;
    _Atomic uint64_t firstPairedHostTime, lastPairedHostTime, firstPairedSampleBits, lastPairedSampleBits;
    bool previousSampleTimeValid;
    double nextSampleTime;
};

static void mark_overlap(VTRing *ring) {
    atomic_fetch_add_explicit(&ring->overlappingCallbacks, 1, memory_order_relaxed);
}

static void *preallocate(size_t size) {
    uint8_t *memory = malloc(size);
    // Touch every page before HAL starts. The OS can still page out ordinary process memory.
    if (memory) {
        const size_t pageSize = (size_t)getpagesize();
        volatile uint8_t *pages = memory;
        for (size_t offset = 0; offset < size; offset += pageSize) pages[offset] = 0;
        pages[size - 1] = 0;
    }
    return memory;
}

VTRing *vt_ring_create(uint32_t capacity, uint32_t maxPacket, uint32_t channels,
                      uint32_t sampleBytes, bool planar) {
    if (!capacity || !maxPacket || maxPacket > UINT32_MAX / 512 || maxPacket > capacity || !channels || channels > 64 ||
        !sampleBytes || sampleBytes > 8) return NULL;
    VTRing *ring = calloc(1, sizeof(*ring));
    if (!ring) return NULL;
    ring->capacity = capacity;
    ring->maxPacket = maxPacket;
    ring->channels = channels;
    ring->sampleBytes = sampleBytes;
    ring->planes = planar ? channels : 1;
    ring->planeStride = sampleBytes * (planar ? 1 : channels);
    // Metadata can hold ten seconds of callbacks averaging at least 32 frames.
    ring->packetCapacity = capacity / 32 + 32;
    ring->samples = preallocate((size_t)capacity * channels * sampleBytes);
    ring->packets = preallocate((size_t)ring->packetCapacity * sizeof(VTPacket));
    if (!ring->samples || !ring->packets) {
        vt_ring_destroy(ring);
        return NULL;
    }
#define INIT(field) atomic_init(&ring->field, 0)
    INIT(gate);
    INIT(readFrames); INIT(writeFrames); INIT(readPackets); INIT(writePackets);
    INIT(callbacks); INIT(emptyCallbacks); INIT(invalidLayouts); INIT(framesReceived);
    INIT(framesDropped); INIT(overflowCallbacks); INIT(highWaterFrames); INIT(maxCallbackFrames);
    INIT(timestampDiscontinuities); INIT(callbacksWithoutSampleTime); INIT(firstHostTime); INIT(lastHostTime);
    INIT(metadataHighWater); INIT(sampleFullCallbacks); INIT(metadataFullCallbacks); INIT(oversizedCallbacks);
    INIT(overlappingCallbacks); INIT(forwardSampleGaps); INIT(backwardSampleJumps);
    INIT(callbacksWithoutHostTime); INIT(hostTimeRegressions);
    INIT(firstPairedHostTime); INIT(lastPairedHostTime); INIT(firstPairedSampleBits); INIT(lastPairedSampleBits);
#undef INIT
    return ring;
}

void vt_ring_destroy(VTRing *ring) {
    if (!ring) return;
    free(ring->samples);
    free(ring->packets);
    free(ring);
}

void vt_ring_close(VTRing *ring) {
    atomic_fetch_or_explicit(&ring->gate, closed, memory_order_acq_rel);
}

bool vt_ring_quiescent(const VTRing *ring) {
    return atomic_load_explicit(&ring->gate, memory_order_acquire) == closed;
}

#define LOAD(field) atomic_load_explicit(&ring->field, memory_order_relaxed)
#define STORE(field, value) atomic_store_explicit(&ring->field, value, memory_order_relaxed)
// The IOProc is the only writer of these counters, and snapshots may read them at any time.
#define ADD(field, value) STORE(field, LOAD(field) + (value))

static void write_input(VTRing *ring, const AudioBufferList *input, const AudioTimeStamp *time) {
    ADD(callbacks, 1);
    if (!input->mNumberBuffers) {
        ADD(emptyCallbacks, 1);
        ring->previousSampleTimeValid = false;
        return;
    }

    if (input->mNumberBuffers != ring->planes) {
        ADD(invalidLayouts, 1);
        ring->previousSampleTimeValid = false;
        return; // Frame count cannot be inferred for an unknown layout.
    }
    // Core Audio stores the flexible buffer array inline after the list header.
    const AudioBuffer *firstBuffer = (const void *)((const uint8_t *)input + offsetof(AudioBufferList, mBuffers));
    const uint32_t frames = firstBuffer->mDataByteSize / ring->planeStride;
    const uint32_t channelsPerPlane = ring->channels / ring->planes;
    bool hasPayload = false;
    bool validLayout = true;
    for (uint32_t i = 0; i < ring->planes; i++) {
        const AudioBuffer *buffer = firstBuffer + i;
        hasPayload |= buffer->mDataByteSize != 0;
        validLayout &= buffer->mNumberChannels == channelsPerPlane &&
                       buffer->mDataByteSize == frames * ring->planeStride &&
                       (!frames || buffer->mData);
    }
    if (!hasPayload) {
        ADD(emptyCallbacks, 1);
        ring->previousSampleTimeValid = false;
        return;
    }
    if (!validLayout || !frames) {
        ADD(invalidLayouts, 1);
        ring->previousSampleTimeValid = false;
        return;
    }

    ADD(framesReceived, frames);
    if (frames > LOAD(maxCallbackFrames)) STORE(maxCallbackFrames, frames);
    const bool hostValid = (time->mFlags & kAudioTimeStampHostTimeValid) && time->mHostTime != 0;
    const bool sampleValid = (time->mFlags & kAudioTimeStampSampleTimeValid) &&
                             isfinite(time->mSampleTime) && fabs(time->mSampleTime) < 0x1p52;
    if (hostValid) {
        if (!LOAD(firstHostTime)) STORE(firstHostTime, time->mHostTime);
        if (time->mHostTime <= LOAD(lastHostTime)) ADD(hostTimeRegressions, 1);
        STORE(lastHostTime, time->mHostTime);
    } else {
        ADD(callbacksWithoutHostTime, 1);
    }
    if (sampleValid) {
        if (ring->previousSampleTimeValid) {
            const double difference = time->mSampleTime - ring->nextSampleTime;
            if (fabs(difference) > 0.5) {
                ADD(timestampDiscontinuities, 1);
                if (difference > 0) ADD(forwardSampleGaps, 1);
                else ADD(backwardSampleJumps, 1);
            }
        }
        ring->nextSampleTime = time->mSampleTime + frames;
        ring->previousSampleTimeValid = true;
        if (hostValid) {
            uint64_t sampleBits;
            memcpy(&sampleBits, &time->mSampleTime, sizeof(sampleBits));
            if (!LOAD(firstPairedHostTime)) {
                STORE(firstPairedHostTime, time->mHostTime);
                STORE(firstPairedSampleBits, sampleBits);
            }
            STORE(lastPairedHostTime, time->mHostTime);
            STORE(lastPairedSampleBits, sampleBits);
        }
    } else {
        ADD(callbacksWithoutSampleTime, 1);
        ring->previousSampleTimeValid = false;
    }

    const uint64_t writeFrame = LOAD(writeFrames), writePacket = LOAD(writePackets);
    const uint64_t queued = writeFrame - atomic_load_explicit(&ring->readFrames, memory_order_acquire);
    const uint64_t packetCount = writePacket - atomic_load_explicit(&ring->readPackets, memory_order_acquire);
    const bool oversized = frames > ring->maxPacket || writeFrame > UINT64_MAX - frames;
    const bool sampleFull = frames > ring->capacity - queued;
    const bool metadataFull = packetCount >= ring->packetCapacity;
    if (oversized || sampleFull || metadataFull) {
        if (oversized) ADD(oversizedCallbacks, 1);
        else if (sampleFull) ADD(sampleFullCallbacks, 1);
        else ADD(metadataFullCallbacks, 1);
        ADD(framesDropped, frames);
        ADD(overflowCallbacks, 1);
        return;
    }

    const uint32_t start = (uint32_t)(writeFrame % ring->capacity);
    const uint32_t first = frames < ring->capacity - start ? frames : ring->capacity - start;
    const size_t firstBytes = (size_t)first * ring->planeStride;
    for (uint32_t i = 0; i < ring->planes; i++) {
        uint8_t *plane = ring->samples + (size_t)i * ring->capacity * ring->planeStride;
        const uint8_t *source = (firstBuffer + i)->mData;
        memcpy(plane + (size_t)start * ring->planeStride, source, firstBytes);
        if (first < frames)
            memcpy(plane, source + firstBytes, (size_t)(frames - first) * ring->planeStride);
    }
    ring->packets[writePacket % ring->packetCapacity] = (VTPacket){ .frames = frames, .time = *time };
    if (queued + frames > LOAD(highWaterFrames)) STORE(highWaterFrames, queued + frames);
    if (packetCount + 1 > LOAD(metadataHighWater)) STORE(metadataHighWater, packetCount + 1);
    STORE(writeFrames, writeFrame + frames);
    atomic_store_explicit(&ring->writePackets, writePacket + 1, memory_order_release);
}

OSStatus vt_capture_io(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *input, const AudioTimeStamp *time,
                       AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    (void)device; (void)now; (void)output; (void)outputTime;
    VTRing *ring = context;
    if (!ring) return 0;
    uint32_t expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&ring->gate, &expected, active,
                                                 memory_order_acquire, memory_order_relaxed)) {
        if (expected == active) atomic_fetch_add_explicit(&ring->overlappingCallbacks, 1, memory_order_relaxed);
        return 0;
    }
#ifdef VT_STRESS_HOOK
    extern void vt_stress_before_copy(void);
    vt_stress_before_copy();
#endif
    write_input(ring, input, time);
    atomic_fetch_and_explicit(&ring->gate, (uint32_t)~active, memory_order_release);
    return 0;
}

OSStatus vt_hal_io(AudioObjectID device, const AudioTimeStamp *now,
                   const AudioBufferList *input, const AudioTimeStamp *time,
                   AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    const uint64_t token = (uintptr_t)context;
    if (token == 0) return 0;
#ifdef VT_STRESS_HOOK
    extern void vt_stress_before_entry(void);
    vt_stress_before_entry();
#endif
    uint64_t expected = atomic_load_explicit(&callbackState, memory_order_relaxed);
    // HAL supplies one producer. Bound retries even if an unexpected concurrent
    // entry races the gate. A successful overlap tag also disqualifies the session.
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        if ((expected & ~(uint64_t)(active | overlap)) != token) break;
        if (expected & active) {
            if ((expected & overlap) ||
                atomic_compare_exchange_strong_explicit(&callbackState, &expected, expected | overlap,
                                                        memory_order_relaxed, memory_order_relaxed)) break;
            continue;
        }
        if (!atomic_compare_exchange_strong_explicit(&callbackState, &expected, expected | active,
                                                     memory_order_acquire, memory_order_relaxed)) continue;
#ifdef VT_STRESS_HOOK
        extern void vt_stress_after_entry(void);
        vt_stress_after_entry();
#endif
        vt_capture_io(device, now, input, time, output, outputTime, callbackRing);
        atomic_fetch_and_explicit(&callbackState, ~(uint64_t)active, memory_order_release);
        break;
    }
    return 0;
}

VTMetrics vt_ring_metrics(const VTRing *ring) {
    const uint64_t read = LOAD(readFrames), write = LOAD(writeFrames);
    const uint64_t readPackets = LOAD(readPackets), writePackets = LOAD(writePackets);
    uint64_t queuedFrames = write > read ? write - read : 0;
    uint64_t queuedPackets = writePackets > readPackets ? writePackets - readPackets : 0;
    if (queuedFrames > ring->capacity) queuedFrames = ring->capacity;
    if (queuedPackets > ring->packetCapacity) queuedPackets = ring->packetCapacity;
    const uint64_t firstBits = LOAD(firstPairedSampleBits), lastBits = LOAD(lastPairedSampleBits);
    double firstSample, lastSample;
    memcpy(&firstSample, &firstBits, sizeof(firstSample));
    memcpy(&lastSample, &lastBits, sizeof(lastSample));
    return (VTMetrics){
        .callbacks = LOAD(callbacks), .emptyCallbacks = LOAD(emptyCallbacks), .invalidLayouts = LOAD(invalidLayouts),
        .framesReceived = LOAD(framesReceived), .framesDropped = LOAD(framesDropped),
        .overflowCallbacks = LOAD(overflowCallbacks), .highWaterFrames = LOAD(highWaterFrames),
        .maxCallbackFrames = LOAD(maxCallbackFrames), .timestampDiscontinuities = LOAD(timestampDiscontinuities),
        .callbacksWithoutSampleTime = LOAD(callbacksWithoutSampleTime),
        .firstHostTime = LOAD(firstHostTime), .lastHostTime = LOAD(lastHostTime),
        .queuedFrames = queuedFrames,
        .framesAccepted = write,
        .packetsAccepted = writePackets,
        .queuedPackets = queuedPackets,
        .sampleCapacityFrames = ring->capacity, .metadataCapacityPackets = ring->packetCapacity,
        .metadataHighWater = LOAD(metadataHighWater), .sampleFullCallbacks = LOAD(sampleFullCallbacks),
        .metadataFullCallbacks = LOAD(metadataFullCallbacks), .oversizedCallbacks = LOAD(oversizedCallbacks),
        .overlappingCallbacks = LOAD(overlappingCallbacks), .forwardSampleGaps = LOAD(forwardSampleGaps),
        .backwardSampleJumps = LOAD(backwardSampleJumps), .callbacksWithoutHostTime = LOAD(callbacksWithoutHostTime),
        .hostTimeRegressions = LOAD(hostTimeRegressions),
        .firstPairedSampleTime = firstSample, .lastPairedSampleTime = lastSample,
        .firstPairedHostTime = LOAD(firstPairedHostTime), .lastPairedHostTime = LOAD(lastPairedHostTime)
    };
}

bool vt_ring_read(VTRing *ring, void *interleaved, VTPacket *packet) {
    const uint64_t position = LOAD(readPackets);
    if (position == atomic_load_explicit(&ring->writePackets, memory_order_acquire)) return false;
    *packet = ring->packets[position % ring->packetCapacity];
    const uint64_t readFrame = LOAD(readFrames);
    const uint32_t start = (uint32_t)(readFrame % ring->capacity);
    const uint32_t first = packet->frames < ring->capacity - start ? packet->frames : ring->capacity - start;
    if (ring->planes == 1) {
        const size_t firstBytes = (size_t)first * ring->planeStride;
        memcpy(interleaved, ring->samples + (size_t)start * ring->planeStride, firstBytes);
        if (first < packet->frames)
            memcpy((uint8_t *)interleaved + firstBytes, ring->samples,
                   (size_t)(packet->frames - first) * ring->planeStride);
    } else {
        uint8_t *output = interleaved;
        for (uint32_t f = 0; f < packet->frames; f++) {
            const uint32_t index = f < first ? start + f : f - first;
            for (uint32_t plane = 0; plane < ring->planes; plane++) {
                const size_t offset = ((size_t)plane * ring->capacity + index) * ring->sampleBytes;
                memcpy(output, ring->samples + offset, ring->sampleBytes);
                output += ring->sampleBytes;
            }
        }
    }
    atomic_store_explicit(&ring->readFrames, readFrame + packet->frames, memory_order_release);
    atomic_store_explicit(&ring->readPackets, position + 1, memory_order_release);
    return true;
}

static double normalized_sample(const uint8_t *bytes, uint32_t width, bool floating, bool bigEndian) {
    uint64_t bits = 0;
    if (bigEndian) {
        for (uint32_t i = 0; i < width; i++) bits = (bits << 8) | bytes[i];
    } else {
        memcpy(&bits, bytes, width); // arm64 macOS is little-endian.
    }
    if (floating) {
        if (width == 4) {
            uint32_t word = (uint32_t)bits;
            float value;
            memcpy(&value, &word, sizeof(value));
            return value;
        }
        double value;
        memcpy(&value, &bits, sizeof(value));
        return value;
    }
    const uint64_t signBit = UINT64_C(1) << (width * 8 - 1);
    const int64_t signedValue = (int64_t)(bits ^ signBit) - (int64_t)signBit;
    return (double)signedValue / (double)signBit;
}

VTSignal vt_pcm_measure(const void *bytes, uint32_t frames, uint32_t channels,
                        uint32_t sampleBytes, bool floating, bool bigEndian) {
    return vt_pcm_measure_channels(bytes, frames, channels, sampleBytes, floating, bigEndian, NULL);
}

VTSignal vt_pcm_measure_channels(const void *bytes, uint32_t frames, uint32_t channels,
                                 uint32_t sampleBytes, bool floating, bool bigEndian, VTChannelPeak *peaks) {
    VTSignal signal = {0};
    if (floating ? (sampleBytes != 4 && sampleBytes != 8) : (sampleBytes == 0 || sampleBytes > 4)) return signal;
    const double positiveRail = floating ? 1.0 : 1.0 - ldexp(1.0, 1 - (int)sampleBytes * 8);
    const uint8_t *sample = bytes;
    for (uint32_t frame = 0; frame < frames; frame++) {
        bool silent = true;
        for (uint32_t channel = 0; channel < channels; channel++, sample += sampleBytes) {
            double value = normalized_sample(sample, sampleBytes, floating, bigEndian);
            if (!isfinite(value)) {
                signal.nonfiniteSamples++;
                silent = false;
                continue;
            }
            silent &= value == 0;
            double magnitude = fabs(value);
            signal.peak = fmax(signal.peak, magnitude);
            if (peaks) {
                peaks[channel].peak = fmax(peaks[channel].peak, magnitude);
                peaks[channel].clipped |= value >= positiveRail || value <= -1.0;
            }
            signal.sumSquares += value * value;
        }
        signal.silentFrames += silent;
    }
    return signal;
}

void vt_pcm_extrema(const void *bytes, uint32_t frames, uint32_t channels, uint32_t width,
                    bool floating, bool bigEndian, VTExtrema *extrema) {
    const uint8_t *start = bytes;
    for (uint32_t channel = 0; channel < channels; channel++) {
        VTExtrema range = extrema[channel];
        const uint8_t *sample = start + channel * width;
        for (uint32_t i = 0; i < frames; i++) {
            double value;
            if (floating && !bigEndian && width == 4) {
                float word;
                memcpy(&word, sample, sizeof(word));
                value = word;
            } else {
                value = normalized_sample(sample, width, floating, bigEndian);
            }
            if (isfinite(value)) {
                float finite = (float)fmax(-0x1.fffffep127, fmin(0x1.fffffep127, value));
                if (!range.valid) range = (VTExtrema){finite, finite, true};
                else {
                    range.minimum = fminf(range.minimum, finite);
                    range.maximum = fmaxf(range.maximum, finite);
                }
            }
            if (i + 1 < frames) sample += channels * width;
        }
        extrema[channel] = range;
    }
}

void vt_pcm_quantize24(const void *bytes, uint32_t frames, uint32_t channels, uint32_t width,
                       bool floating, bool bigEndian, uint8_t *output) {
    const uint8_t *sample = bytes;
    for (uint64_t i = 0; i < (uint64_t)frames * channels; i++, sample += width, output += 3) {
        double level = normalized_sample(sample, width, floating, bigEndian);
        // Round to nearest with ties away from zero. Nonfinite samples map to zero.
        double scaled = isfinite(level) ? fmax(-8388608.0, fmin(8388607.0, level * 8388608.0)) : 0.0;
        uint32_t word = (uint32_t)(int32_t)round(scaled);
        output[0] = (uint8_t)word;
        output[1] = (uint8_t)(word >> 8);
        output[2] = (uint8_t)(word >> 16);
    }
}
