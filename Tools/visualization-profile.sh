#!/bin/bash
set -euo pipefail

tool="$(cd "$(dirname "$0")" && pwd)/VisualizationProfile.swift"
cd "${VOXTAP_PROFILE_SOURCE:-$(dirname "$0")/..}"
build_dir=${VOXTAP_PROFILE_BUILD:-$(mktemp -d "${TMPDIR:-/tmp}/voxtap-visualization-profile.XXXXXX")}
mkdir -p "$build_dir"

if [[ ${VOXTAP_PROFILE_READY:-0} != 1 ]]; then
    xcrun clang -O2 -arch arm64 -mmacosx-version-min=14.2 -c voxtap/Capture/VTCapture.c -o "$build_dir/VTCapture.o"
    visual_sources=(voxtap/Waveform/WaveformData.swift)
    if [[ -f voxtap/Waveform/LiveMeter.swift ]]; then
        visual_sources+=(-D REVISED_VISUALS voxtap/Waveform/LiveMeter.swift)
    fi
    xcrun swiftc -O -swift-version 6 -target arm64-apple-macosx14.2 -module-cache-path "$build_dir/cache" \
        -import-objc-header voxtap/Capture/VTCapture.h voxtap/AudioHAL/HAL.swift voxtap/Capture/{AudioFormat,RecordingState}.swift \
        voxtap/Storage/{PCMWriter,SessionManifest,CAFVerification}.swift voxtap/Sessions/{SessionNaming,SessionMetadata}.swift \
        voxtap/Processing/ProcessingModel.swift "${visual_sources[@]}" "$tool" "$build_dir/VTCapture.o" \
        -o "$build_dir/visualization-profile"
fi
"$build_dir/visualization-profile" "$@"
