#!/bin/bash
set -euo pipefail

seconds=${1:-60}
mode=${2:-overlap}
destination=${3:-}
if [[ ! $seconds =~ ^[0-9]+$ ]] || ((seconds < 1 || seconds > 28800)); then
    echo "Use a duration from 1 to 28800 seconds." >&2
    exit 2
fi
case "$mode" in active|overlap|silent|idle|build) ;; *) exit 2 ;; esac
cd "$(dirname "$0")/.."
build_dir=${VOXTAP_TOOL_BUILD:-$(mktemp -d "${TMPDIR:-/tmp}/voxtap-tools.XXXXXX")}
mkdir -p "$build_dir"
build_dir=$(cd "$build_dir" && pwd -P)
if [[ ${VOXTAP_TOOLS_READY:-0} != 1 ]]; then
    xcrun clang -O2 -arch arm64 -mmacosx-version-min=14.2 -c voxtap/Capture/VTCapture.c -o "$build_dir/VTCapture.o"
    xcrun swiftc -O -swift-version 6 -target arm64-apple-macosx14.2 -module-cache-path "$build_dir/cache" \
        Tools/SignalHarness.swift Tools/ProgressSignal.swift -o "$build_dir/voxtap-signal"
    xcrun swiftc -O -swift-version 6 -target arm64-apple-macosx14.2 -module-cache-path "$build_dir/cache" \
        -import-objc-header voxtap/Capture/VTCapture.h voxtap/AudioHAL/{HAL,ProcessTap}.swift \
        voxtap/Capture/{AudioFormat,CaptureEngine,RecordingState}.swift \
        voxtap/Storage/{PCMWriter,SessionManifest,CAFVerification}.swift voxtap/Sessions/{SessionNaming,SessionMetadata}.swift voxtap/Processing/ProcessingModel.swift \
        voxtap/Waveform/{WaveformData,LiveMeter}.swift Tools/LiveCapture.swift \
        "$build_dir/VTCapture.o" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
        -o "$build_dir/voxtap-live"
fi
if [[ $mode == build ]]; then
    echo "TOOLS=$build_dir"
    exit
fi
if [[ $mode == idle ]]; then
    /usr/bin/time -lp "$build_dir/voxtap-live" idle "$seconds"
    exit
fi

if [[ -n $destination ]]; then
    mkdir "$destination"
    output=$(cd "$destination" && pwd -P)
else
    output=$(mktemp -d "${TMPDIR:-/tmp}/voxtap-soak.XXXXXX")
fi
echo "ARTIFACTS=$output"
players=()
capture_pid=
cleanup() {
    if [[ -n $capture_pid ]]; then
        kill "$capture_pid" 2>/dev/null || true
        wait "$capture_pid" 2>/dev/null || true
    fi
    for player in "${players[@]+"${players[@]}"}"; do
        kill "$player" 2>/dev/null || true
        wait "$player" 2>/dev/null || true
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Leave room for setup and stop so the synthetic source does not end first.
play_seconds=$((seconds + 45))
if [[ $mode == silent ]]; then
    "$build_dir/voxtap-signal" play-silent "$play_seconds" >"$output/selected.log" 2>&1 &
else
    "$build_dir/voxtap-signal" play-progress "$play_seconds" 42173 >"$output/selected.log" 2>&1 &
fi
selected=$!
players+=("$selected")
for ((attempt=0; attempt<80; attempt++)); do
    if grep -q '^PID ' "$output/selected.log"; then break; fi
    kill -0 "$selected" 2>/dev/null || break
    sleep .1
done
cat "$output/selected.log"
rate=$(awk '/^PID / { print $4; exit }' "$output/selected.log")
[[ $rate =~ ^[0-9]+$ ]]
estimate_kib=$((rate * 8 * seconds / 1024 + 65536))
free_kib=$(df -Pk "$output" | awk 'END { print $4 }')
if [[ ! $free_kib =~ ^[0-9]+$ ]] || ((free_kib < estimate_kib)); then
    echo "The disposable destination needs at least $estimate_kib KiB for this run." >&2
    exit 1
fi
if [[ $mode == overlap ]]; then
    "$build_dir/voxtap-signal" play-progress "$play_seconds" 98713 >"$output/other.log" 2>&1 &
    players+=("$!")
    for ((attempt=0; attempt<80; attempt++)); do
        if grep -q '^PID ' "$output/other.log"; then break; fi
        kill -0 "${players[1]}" 2>/dev/null || break
        sleep .1
    done
    grep '^PID ' "$output/other.log"
fi
"$build_dir/voxtap-live" "$selected" "$seconds" "$output" >"$output/capture.log" 2>&1 &
capture_pid=$!
if wait "$capture_pid"; then
    capture_pid=
    cat "$output/capture.log"
else
    capture_pid=
    cat "$output/capture.log" >&2
    exit 1
fi
for player in "${players[@]}"; do
    kill "$player" 2>/dev/null || true
    wait "$player" 2>/dev/null || true
done
players=()
recording=$(sed -n 's/^OUTPUT=//p' "$output/capture.log")
if [[ $mode == silent ]]; then
    grep 'stored=' "$output/capture.log" | awk '{
        for (i=1; i<=NF; i++) {
            split($i, a, "=")
            if (a[1] == "stored") stored=a[2]
            if (a[1] == "silent_frames") silent=a[2]
        }
        print
    } END { exit !(stored > 0 && stored == silent) }'
else
    "$build_dir/voxtap-signal" verify-progress "$recording" "$rate" 42173 >"$output/verification.log" 2>&1 || {
        cat "$output/verification.log" >&2
        exit 1
    }
    cat "$output/verification.log"
fi
