# VoxTap Phase C.1

## Recorder and review

The full recorder leads with the selected source, recorded duration and Start or Stop. Source search groups running output, favorites, recent targets and other applications. Running output is the Core Audio flag and can include silence. Background processes remain available through the source filter. The process disclosure exposes the exact helper selection and Core Audio identifier. Starting snapshots the explicit target. Subsequent process discovery cannot broaden that session.

Session naming remains optional. The full recorder shows the anticipated filename, and the completed result shows the published name. A successful publication clears the title for the next capture by default. General settings can reuse it. The output folder shows the final two path components with Finder and copy actions. Storage estimates and warnings remain visible, with capture diagnostics under a disclosure. Recorded time uses acknowledged audio frames. The diagnostics show wall-clock elapsed time when the observed difference exceeds one second.

The compact recorder shares the app delegate’s `AppController` with the full recorder and menu bar. It can edit the title, add markers and stop. It can show the sample meters while the full recorder is hidden. Settings are tabbed and support the system, light and dark appearances. The menu bar exposes the source, title, duration, marker and stop actions and can reopen either recorder. The red recording treatment is accompanied by text and a distinct symbol.

The library keeps resizable native panes and remembers whether its sidebar is collapsed. Search debounces ordinary typing and filters the index on a utility worker. A rescan preserves identifiers that remain present. Notes and tags autosave atomically after 450 ms and flush on selection changes, window close and quit. An unsuccessful write keeps the editable draft and provides a retry. A failed quit-time save offers a choice to keep the app open. The completed-recording rename dialog previews the proposed name and retains the existing recoverable exclusive move. The reviewed file and capture manifest keep their established identity rules.

The overview and detailed waveform share integer frame coordinates with markers, selection and export. Review supports click-to-seek, dragging a range and either edge, zoom around the playhead, fit to range, arrow-key panning on the focused waveform, and previous and next reachable markers. Marker positions beyond available audio stay visible in the list. AVAudioPlayer still handles review. Player opening runs on a utility worker and its pending result is discarded on a file switch. Playback preview uses a timer, while clip export uses the selected integer frame bounds.

## Presentation ownership and cost

`AppController` uses property-level Observation. The authoritative `LiveCapture` snapshot is available for marker creation and qualification independently of presentation state. Leaf views read separate waveform, meter, duration and health properties. Waveforms and meters receive coalesced updates at up to 10 Hz. The recorded time and routine health readouts update on whole recorded seconds, with immediate delivery for a changed capture-error state. Free-space checks remain on their ten-second worker cadence. Source fallback discovery runs only while the full recorder is visible and idle. Identical discovery results are suppressed.

The recorder observes AppKit visibility, minimization, occlusion and close. The library tab and fully hidden recorders suspend waveform publication. Compact-only visibility selects the writer’s meter path. Disabling the waveform in Settings removes both the history copy and waveform reduction while preserving meters. The writer can skip visualization under backlog, time budget or lock contention. The optional `waveformFramesSkipped` writer diagnostic counts acknowledged frames skipped while the waveform was requested. Recorder visibility changes and visualization skips have no role in callback admission, ring accounting or archival frame verification.

The live plot merges min/max extrema at approximately one column per display point, capped at 2,048. It keeps both stereo lanes and preserves extrema across the bins merged in one column. The ruler, the audio envelope and the interactive playhead and selection have independent view boundaries. A solid baseline crossing indicates actual sample-derived zero extrema. Shading represents gaps in the available live summary, and dashed timing marks represent discontinuities detected between adjacent processed segments. The capture manifest remains the source of record for HAL discontinuities and lost frames.

## Waveform storage and bounds

The rebuildable JSON overview cache uses schema version 2 and stores the source device and file identity, modification time, byte size, frame extent, sample rate, channel count, sample width and at most 2,048 bins. Reads reject cache files over 2 MB and validate extent, bin order and extrema. Changes to the source fingerprint or schema force regeneration, with a source-fingerprint check before atomic publication. A missing or invalid cache has no bearing on playback or the CAF. Version 1 caches rebuild on demand.

The overview streams CAF PCM using 8,192-frame reads. Zoom refinement keeps that scratch-buffer limit and replaces the visible summary with at most 2,048 bins from the exact visible frame range. To bound interaction work, a detail request reads at most 120 seconds and 64 MiB of source PCM. Larger viewports crop the overview until they fit those limits. Detail requests start after a short interaction pause, cancel when the range or selected file changes, and only publish while the result remains current. VoxTap uses this on-demand approach to avoid a persistent per-file pyramid before long-file responsiveness data justifies one.

## Verification and measurement

Build both revisions with their production Release settings in the same logged-in desktop and keep the signed baseline bundle intact. Use the same recorded source, sample rate, waveform mode, destination volume and window size. Profile a specific PID after startup using the independent sampler. Collect stack sampling in a separate interval. The sampler converts the sampled CPU clock via the host Mach timebase before dividing by monotonic wall time. RSS and physical footprint are sampled high-water values, and the p95 is the nearest rank over one-second intervals. The WindowServer PID can be passed separately on hosts that grant access to its task statistics.

```sh
xcrun swiftc -O Tools/StandaloneProfile.swift -o /tmp/voxtap-standalone-profile
/tmp/voxtap-standalone-profile 60 <VoxTap-PID>
sample <VoxTap-PID> 6 1 -file /tmp/voxtap-stacks.txt
Tools/product-profile.sh library
Tools/product-profile.sh review /path/to/synthetic.caf play
```

The baseline stack sample shows SwiftUI and AttributeGraph updates and waveform Canvas path construction during live capture. `RecorderReadouts` previously consumed all live telemetry together. Its meter, formatted file size, diagnostic disclosure and waveform shared the same update trigger, and the plot made a segment for each stored bin. The changes target those boundaries. The stack sample establishes where work occurred. It cannot quantify a per-component CPU saving by itself.


Stack sampling suspends the target's threads, including the HAL I/O thread. Do not run `sample` during a recording whose PCM you intend to verify. In the 15 December requalification a six-second `sample` during capture coincided with the only upstream sample-time gap. The engine reported it correctly, as described below.

## Qualification results (15 December 2026)

The original implementation session stopped during its final standalone check. A later session resumed from the uncommitted working tree, audited it against this document, reran the automated suites and repeated the standalone measurements. All results below were taken on the same Apple M5 MacBook Pro with macOS 27.2.1 and Xcode 27.2.

### Automated

| Check | Result |
| --- | --- |
| Debug `xcodebuild test` | 49 tests, 47 passed, 2 opt-in desktop fixtures skipped, 0 failures |
| Release `xcodebuild test` | 49 tests, 47 passed, 2 opt-in desktop fixtures skipped, 0 failures |
| Signed Release build | Succeeded with the Apple Development identity. The bundle used for the standalone runs is newer than every source file. |
| Ring stress, ASan/UBSan and TSan (`HARDENING.md` commands) | Passed, including 384 forced callback-delay cases per invocation. `VTCapture.c` is unchanged since this run, so it was not repeated. |

The Phase C.1 suite covers frame viewport arithmetic at large offsets, column reduction with opposite polarity and empty columns, recorder visibility and compact-recorder presentation requests, source grouping, metadata debounce with a failed write and retry, marker navigation with estimated and unreachable markers, discarding a pending player open after a file switch, and waveform cache handling. The cache test checks that a valid version 2 cache is reused and that a version 1 cache, inconsistent bins or a file over 2 MB are rebuilt. It also checks that detail reads stop at 120 seconds and reject empty or out-of-range spans.

### Standalone Release capture

Each run used the signed Release bundle, a fresh output folder passed with `-RecordingDirectory`, the deterministic 48 kHz stereo Float32 player with seed 42173, and the corrected `Tools/StandaloneProfile.swift` sampler over 60-second intervals.

| Recording | Frames stored | Ring drops | Timestamp gaps | PCM verification | Finalization |
| --- | ---: | ---: | ---: | --- | ---: |
| Phase C.1, interrupted session’s run (window open then closed, 133 s) | 6,389,760 | 0 | 0 | 6,379,608 aligned frames bit-exact (99.84%), 133 markers, 0 errors | 27.6 ms |
| Phase C baseline (162 s) | 7,765,504 | 0 | 0 | 7,750,200 aligned frames bit-exact (99.80%), 162 markers, 0 errors | 34.3 ms |
| Phase C.1 (157 s, with stack sampling) | 7,512,064 | 0 | 1 | Failed after a 2,428-frame upstream gap at 68.66 s, which fell inside the `sample` interval | 30.4 ms |

In the third run the ring, writer and file counts still agree. VoxTap detected the forward sample-time gap, published the file as `.incomplete.caf` and recorded the discontinuity in the manifest. The gap occurred upstream of the ring, during stack sampling, so it is attributed to the measurement rather than to Phase C.1. The first row is a clean Phase C.1 recording of the same build.

| Mean process CPU, one core (p95) | Phase C baseline | Phase C.1 |
| --- | ---: | ---: |
| Idle, window closed | 0.021% (0.102%) | 0.013% (0.035%) |
| Recording, window closed | 2.005% (5.948%) | 2.021% (2.286%) |
| Idle, window open | 0.756% (4.807%) | 0.018% (0.074%) — not matched |
| Recording, window open | 1.895% (5.728%) — not matched | 9.852% (14.464%) — not matched |

Only the window-closed rows are matched comparisons. Recording with the window closed costs the same mean CPU as the baseline, with a lower p95. The window-open rows cannot be compared. The desktop was in use during the runs and the window was obscured for at least part of each open interval. The baseline recorder showed no updating readouts in the open recording interval, so it was effectively hidden. The Phase C.1 recorder was obscured when checked after its interval, and its CPU suggests that it was visible for part of it. Peak RSS stayed between 72 and 128 MiB across both builds.

The interrupted session’s earlier “before” logs (`/tmp/voxtap-c1-before-*.log`) were taken with a sampler that divided Mach ticks by nanoseconds. They understate CPU by the 125/3 timebase ratio and are not used. Its library benchmark is unaffected: 1,000 entries scanned in 70 → 83 ms and 10,000 in 1,007 → 984 ms, with search and sort at 2.9 → 3.2 ms and 24 → 26 ms. Those small differences are within run-to-run noise.

### Status

| Status | Scope |
| --- | --- |
| Implemented and verified by automated tests | Waveform viewport and column reduction, presentation requests by recorder visibility, source grouping, metadata autosave with retry, marker navigation, pending player discard, waveform cache schema and detail bounds. All Phase B and Phase C regression tests still pass. |
| Implemented and verified in the standalone app | Capture with the recorder open and closed, menu Stop, exact PCM against the deterministic source, finalization and frame accounting, published filename, detection of an upstream timestamp gap, and suspended waveform work with the window closed. |
| Implemented but not empirically verified | Visible-waveform CPU, the compact recorder and its meters, the menu-bar controls other than Stop, title reuse, Settings appearance, library search debounce timing, rename preview, the quit-time save failure dialog, waveform click, drag, edge, zoom, pan and marker interactions in the GUI, and keyboard and VoiceOver behavior. |
| Remaining defects | None confirmed. The Phase C five-minute discontinuity remains unexplained. |
| Outstanding manual qualification | A matched visible-waveform measurement of both bundles with the recorder unobscured on an otherwise idle desktop, without `sample` during the profiled recording. The manual checks listed in the README, and the 30-minute and eight-hour runs. |
| Deferred to Phase C.2 | Post-recording and historical trimming, FLAC encoding, WAV and FLAC output preferences, and automatic and historical format conversion. |
