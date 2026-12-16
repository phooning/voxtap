#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=${VOXTAP_PROFILE_BUILD:-$(mktemp -d "${TMPDIR:-/tmp}/voxtap-profile.XXXXXX")}
mkdir -p "$build_dir"
if [[ ${VOXTAP_PROFILE_READY:-0} != 1 ]]; then
    xcrun clang -O2 -arch arm64 -mmacosx-version-min=14.2 -c voxtap/Capture/VTCapture.c -o "$build_dir/VTCapture.o"
    xcrun swiftc -O -swift-version 6 -target arm64-apple-macosx14.2 -module-cache-path "$build_dir/cache" \
        -import-objc-header voxtap/Capture/VTCapture.h voxtap/AudioHAL/HAL.swift voxtap/Capture/AudioFormat.swift \
        voxtap/Storage/CAFVerification.swift voxtap/Sessions/{RecordingLibrary,SessionMetadata,SessionNaming,AppPreferences}.swift \
        voxtap/Waveform/{WaveformData,WaveformAnalyzer,LiveMeter}.swift voxtap/Review/{AudioExporter,PCMSource}.swift voxtap/Processing/*.swift \
        voxtap/Storage/SessionManifest.swift Tools/ProductProfile.swift "$build_dir/VTCapture.o" -o "$build_dir/voxtap-product-profile"
fi
/usr/bin/time -lp "$build_dir/voxtap-product-profile" "$@"
