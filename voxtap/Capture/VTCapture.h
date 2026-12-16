#ifndef VT_CAPTURE_H
#define VT_CAPTURE_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct VTRing VTRing;

typedef struct {
    uint32_t frames;
    AudioTimeStamp time;
} VTPacket;

typedef struct {
    uint64_t callbacks;
    uint64_t emptyCallbacks;
    uint64_t invalidLayouts;
    uint64_t framesReceived;
    uint64_t framesAccepted;
    uint64_t framesDropped; // Countable frames rejected before publication.
    uint64_t packetsAccepted;
    uint64_t queuedPackets;
    uint64_t sampleCapacityFrames;
    uint64_t metadataCapacityPackets;
    uint64_t metadataHighWater;
    uint64_t sampleFullCallbacks;
    uint64_t metadataFullCallbacks;
    uint64_t oversizedCallbacks;
    uint64_t overlappingCallbacks;
    uint64_t overflowCallbacks;
    uint64_t highWaterFrames;
    uint64_t maxCallbackFrames;
    uint64_t timestampDiscontinuities;
    uint64_t callbacksWithoutSampleTime;
    uint64_t forwardSampleGaps;
    uint64_t backwardSampleJumps;
    uint64_t callbacksWithoutHostTime;
    uint64_t hostTimeRegressions;
    double firstPairedSampleTime;
    double lastPairedSampleTime;
    uint64_t firstPairedHostTime;
    uint64_t lastPairedHostTime;
    uint64_t firstHostTime;
    uint64_t lastHostTime;
    uint64_t queuedFrames;
} VTMetrics;

typedef struct {
    double sumSquares;
    double peak;
    uint32_t silentFrames;
    uint64_t nonfiniteSamples;
} VTSignal;

typedef struct {
    double peak;
    bool clipped;
} VTChannelPeak;

VTRing * _Nullable vt_ring_create(uint32_t capacity, uint32_t maxPacket, uint32_t channels,
                      uint32_t sampleBytes, bool planar);
void vt_ring_destroy(VTRing * _Nonnull ring);
void vt_ring_close(VTRing * _Nonnull ring);
bool vt_ring_quiescent(const VTRing * _Nonnull ring);
VTMetrics vt_ring_metrics(const VTRing * _Nonnull ring);

// HAL receives an opaque generation value, never a dereferenceable address into a session.
// Bind and detach are serialized by the control plane. Detach closes admission on its first
// call and returns false while a callback still holds the attachment.
void * _Nullable vt_callback_bind(VTRing * _Nonnull ring);
bool vt_callback_detach(void * _Nonnull token);
OSStatus vt_hal_io(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
                   const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull time,
                   AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime,
                   void * _Nullable token);

// Direct ring callback for the in-process harness. Its caller owns pointer lifetime.
OSStatus vt_capture_io(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
                       const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull time,
                       AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);

// Only the writer calls this. The output is interleaved PCM with unchanged sample bits.
bool vt_ring_read(VTRing * _Nonnull ring, void * _Nonnull interleaved, VTPacket * _Nonnull packet);
VTSignal vt_pcm_measure(const void * _Nonnull bytes, uint32_t frames, uint32_t channels,
                        uint32_t sampleBytes, bool floating, bool bigEndian);
// Optional channel accumulators are initialized by the writer and merged across packets.
VTSignal vt_pcm_measure_channels(const void * _Nonnull bytes, uint32_t frames, uint32_t channels,
                                 uint32_t sampleBytes, bool floating, bool bigEndian,
                                 VTChannelPeak * _Nullable peaks);

typedef struct {
    float minimum;
    float maximum;
    bool valid;
} VTExtrema;

// Writer/review helpers. The real-time callback does not call these routines.
void vt_pcm_extrema(const void * _Nonnull bytes, uint32_t frames, uint32_t channels, uint32_t sampleBytes,
                    bool floating, bool bigEndian, VTExtrema * _Nonnull extrema);
void vt_pcm_quantize24(const void * _Nonnull bytes, uint32_t frames, uint32_t channels, uint32_t sampleBytes,
                       bool floating, bool bigEndian, uint8_t * _Nonnull output);

#endif
