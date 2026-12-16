#include "VTCapture.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>

static double clock_seconds(clockid_t clock) {
    struct timespec time;
    if (clock_gettime(clock, &time) != 0) abort();
    return time.tv_sec + time.tv_nsec / 1e9;
}

int main(void) {
    enum { rate = 48000, channels = 2, chunk = 256, minutes = 30 };
    const uint64_t iterations = (uint64_t)rate * minutes * 60 / chunk;
    VTRing *ring = vt_ring_create(10 * rate, chunk, channels, sizeof(float), false);
    if (!ring) return 1;

    float samples[chunk * channels], recovered[chunk * channels];
    for (int i = 0; i < chunk * channels; i++) samples[i] = (float)(i % 64 - 32) / 128.0f;
    AudioBufferList input = {
        .mNumberBuffers = 1,
        .mBuffers = {{ .mNumberChannels = channels, .mDataByteSize = sizeof(samples), .mData = samples }}
    };
    AudioBufferList output = {0};
    AudioTimeStamp timestamp = { .mFlags = kAudioTimeStampSampleTimeValid };
    VTPacket packet;
    double squares = 0;
    uint64_t readFrames = 0;
    const double startWall = clock_seconds(CLOCK_MONOTONIC);
    const double startCPU = clock_seconds(CLOCK_PROCESS_CPUTIME_ID);
    for (uint64_t i = 0; i < iterations; i++) {
        timestamp.mSampleTime = (double)(i * chunk);
        vt_capture_io(0, &timestamp, &input, &timestamp, &output, &timestamp, ring);
        if (!vt_ring_read(ring, recovered, &packet)) {
            vt_ring_destroy(ring);
            return 1;
        }
        readFrames += packet.frames;
        squares += vt_pcm_measure(recovered, packet.frames, channels, sizeof(float), true, false).sumSquares;
    }
    const double elapsedCPU = clock_seconds(CLOCK_PROCESS_CPUTIME_ID) - startCPU;
    const double elapsedWall = clock_seconds(CLOCK_MONOTONIC) - startWall;
    const VTMetrics metrics = vt_ring_metrics(ring);
    vt_ring_destroy(ring);
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0) return 1;

    printf("Synthetic in-memory run: %u min, %u Hz, stereo Float32, %u frames/callback\n", minutes, rate, chunk);
    printf("Frames: %" PRIu64 " · dropped: %" PRIu64 " · timestamp gaps: %" PRIu64 "\n",
           readFrames, metrics.framesDropped, metrics.timestampDiscontinuities);
    printf("CPU: %.3f s · wall: %.3f s · peak process RSS: %.2f MiB · sum of squares: %.3f\n",
           elapsedCPU, elapsedWall, (double)usage.ru_maxrss / (1024 * 1024), squares);
    return (readFrames == iterations * chunk && metrics.framesDropped == 0 &&
            metrics.timestampDiscontinuities == 0) ? 0 : 1;
}
