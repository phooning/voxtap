# VoxTap Phase C

## Recording experience

The recorder shows the selected source, an editable session title, a predicted filename, elapsed stored-audio time, real sample peaks, RMS, waveform, free space and capture health. The app delegate still owns the controller independently of the window. Start and Stop are explicit. The menu bar shows the current title, source and duration and can add markers or stop capture after the window closes.

Use Command–R to start, Command–Shift–R to stop, and Command–Shift–M to add a marker. Command–M remains available to minimize the window. Command–F focuses the library search. In review, focus the waveform and press Space to play or pause. Title and notes fields retain ordinary Space input. Settings use the standard Command–Comma shortcut. Global shortcuts and named presets are deferred.

The app stores the directory, last supported bundle identity, filename rule, waveform duration and layout, RMS visibility, playback preferences, preferred export format, and low-space threshold locally. A remembered bundle resolves against newly discovered processes. Transient process IDs are never restored from preferences. The storage view uses 48 kHz stereo Float32 before negotiation and the actual packed PCM byte rate after negotiation. Free space is polled every ten seconds outside the capture queues. The controlled-stop threshold is the greater of 32 MiB or 30 seconds of estimated PCM. Other writers can consume the remaining space between polls.

## Session identity, filenames and recovery

Every captured session still has an immutable UUID. An open CAF retains a stable UUID-based `.inprogress.caf` path. Title edits and markers are coalesced into atomic writes to a UUID-based `.user.json` sidecar. The writer continues to own the open CAF. Publication runs after Phase B’s close, drain and readback checks, uses the actual recording start date, and uses an exclusive same-volume move. A suffix starts at `(2)` for a collision, with a UUID-derived fallback after 100 attempts. Finalized incomplete audio retains `.incomplete.caf`.

Titles are kept verbatim in user metadata. Filenames use NFC display text, remove path delimiters, controls and directional overrides, preserve international letters and joined emoji, and reserve a conservative 240-byte budget using decomposed UTF-8 length. The title-first convention retains its timestamp when the title is truncated. Default titles use the app name and start time. Filename dates use the local time zone.

Capture manifests and user metadata are separate. The library reads a tolerant projection of older capture manifests, recognizes earlier UUID audio names, and defaults absent editable fields. It scans only the configured directory, non-recursively. Load, search, sort and filtering require no audio decoding. An unassociated CAF has unknown integrity. Missing, interrupted, incomplete and failed entries have distinct indications. An external same-volume rename can be resolved by matching the recorded file identity. Legacy sessions without this identity depend on existing filename evidence. A copy or cross-volume move can appear as a missing record and a separate unverified file.

Completed renaming journals the previous path, proposed metadata and file identity before moving the CAF. Once the exclusive move succeeds, it atomically publishes the editable sidecar and removes the journal. A rescan rolls forward when the destination identifies the original file or clears an unapplied journal when the original still exists. An ambiguous journal is surfaced rather than applied. The original capture manifest, PCM, UUID, notes, tags, favorites and marker positions are preserved. The manifest records the filename at capture time. The editable sidecar records the current filename.

## Waveform, meters and markers

The HAL IOProc and ring admission protocol are unchanged. Once `AudioFileWritePackets` acknowledges a packet, the writer may pass those packed PCM bytes to a bounded C extrema reduction. It never passes sample pointers to SwiftUI. The live reducer uses approximately 10 ms bins and retains a maximum of 3,005 completed entries. It publishes at the existing coalesced 10 Hz control cadence. The Canvas draws one bounded path per display rather than building a view per bin.

The combined display uses the minimum and maximum across the channels. Opposite-polarity channels stay visible. Stereo can display separate left and right envelopes. Bin timing follows the written-frame position. Dotted ticks mark timing discontinuities detected between visually processed callbacks. Blank portions can represent skipped visualization work. Zero-valued captured samples render on the baseline. The diagnostics independently report known frame rejection or missing timing evidence where that information is available. Skipped visualization changes neither the CAF nor the recording counters.

When the recorder is obscured, minimized or closed, it stops requesting waveform analysis. Within a writer batch, an analysis time budget and ring-backlog guard can skip presentation work. The waveform lock is taken opportunistically by the writer. Completed waveforms are analyzed on a cancellable background worker using 8,192-frame reads and at most 2,048 envelope bins per file. Session ID and file identity, size and modification time qualify the versioned disposable cache. A writer or analyzer never loads an entire CAF into RAM.

Peak displays use sample amplitude and an approximately 1.5-second per-channel hold. The Phase B writer measures RMS over each nonempty drain batch, ordinarily about 25 ms. Levels are expressed in dBFS, with silence and unavailable samples shown separately. Near-full-scale begins at −1 dBFS. Values above 0 dBFS describe floating-point sample peaks. They do not establish true peaks or the cause of any clipping upstream. Meter reset affects the holds only. The session maximum comes from every acknowledged writer block, including while the window is closed.

Live markers are approximate current positions anchored to the latest acknowledged frame snapshot. When storage completes, the marker keeps that exact frame coordinate and its estimated flag. Unreachable positions after incomplete capture are flagged rather than moved to new audio. Playback markers use the current review position converted to an integer frame. Notes, marker metadata and favorites never modify the audio.

## Playback and exports

The inspector opens CAF playback on demand through the native `AVAudioPlayer`, used separately from the capture writer. It updates the playhead from the player’s position, releases the player on file changes and before recording, and supports volume, speed, seek, pause and range preview. Playback range stopping follows the review timer. Export uses the selected integer frame bounds. [Apple’s AVAudioPlayer documentation](https://developer.apple.com/documentation/avfaudio/avaudioplayer)

| Format | Fidelity |
| --- | --- |
| CAF native PCM | Copies interleaved archival sample bytes, including Float32 values outside ±1. |
| WAV native PCM | Preserves supported sample representations, rate and channel order. Big-endian samples are byte-swapped for WAV. Signed 8-bit input must use CAF or a deliberate integer-depth conversion. |
| WAV 24-bit | Rounds to nearest with ties away from zero, saturates outside the integer range, and maps nonfinite values to zero. Applies no dither, gain, normalization or resampling. |
| ALAC 24-bit in M4A | Compresses the same quantized 24-bit integer PCM losslessly. The test decodes it and verifies exact 24-bit values. |

Exports stream into a uniquely owned staging directory and publish exclusively. Size-checked standard WAV stops before the RIFF 32-bit byte limit. Native CAF remains an option for longer files. A cancellable export cleans up its staging files. Export, library audio analysis and playback are kept out of active capture. The range selection is an export/preview operation and does not trim the original.

## Verification commands

```sh
build_dir=$(mktemp -d /tmp/voxtap-c-xcode.XXXXXX)
for configuration in Debug Release; do
  xcodebuild -project voxtap.xcodeproj -scheme voxtap -configuration "$configuration" \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
    CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES test
done
xcodebuild -project voxtap.xcodeproj -scheme voxtap -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" CODE_SIGNING_ALLOWED=NO build

VOXTAP_MEASURE_WAVEFORM=1 Tools/live-soak.sh 300 active
Tools/live-soak.sh 60 overlap
VOXTAP_MEASURE_WAVEFORM=1 Tools/live-soak.sh 20 silent
Tools/live-soak.sh 20 idle

Tools/product-profile.sh library
Tools/product-profile.sh review "/path/to/a/synthetic-recording.caf" play
```

The library profile builds only small synthetic metadata entries and empty audio placeholders. Review profiling writes a scratch WAV and samples two seconds of playback with the player’s own volume at zero. The WAV is cleaned up at the end. Run the C concurrency and sanitizer commands in [HARDENING.md](HARDENING.md). The app and tools use no new runtime dependencies.

Build-for-testing can also render the native SwiftUI screenshot fixture with `VOXTAP_SCREENSHOT_DIR` set and `ProductVisualTests/testRenderNativeScreenshots` selected in the direct XCTest runner. For the hosted native capture profile, build the deterministic player with `Tools/live-soak.sh`, set `TEST_RUNNER_VOXTAP_GUI_PROFILE_PLAYER` to its absolute path and run the Release test command with `-only-testing:voxtapTests/ProductVisualTests/testProfileNativeWindowWithSyntheticCapture`. Set `TEST_RUNNER_VOXTAP_SCREENSHOT_DIR` to an existing output directory to save the live frame. The fixtures use disposable content and capture only the PID of the synthetic player they launch. The compiler’s SwiftUI macro host and macOS’s native test runner required access outside the managed shell on the qualification machine.

## Verification results

### Baseline and regression

The pre-change Debug and Release builds and all 28 Phase B tests passed on the Apple M5 MacBook Pro with macOS 27.2.1 and Xcode 27.2. The final native Debug and Release runs passed 39 tests each. Two opt-in desktop fixtures were skipped in the standard runs and passed in separate runs. The production Release executable is 2,945,144 bytes, about 2.81 MiB. The Phase B executable was about 958 KiB. The optimized Phase C concurrent C runs verified 467,724,729 accepted stereo frames over 135,251,958 producer attempts and reconciled deliberately induced bounded-buffer rejections. Combined ASan/UBSan and the separate TSan runs passed all three configurations and 384 forced callback-delay cases per invocation.

The Phase C PCM tests confirmed exact Float32 container conversion and CAF/WAV clip selection, including negative zero and values above full scale. The ALAC test decoded and checked the complete 24-bit output of a rounded and clipped fixture. Case-insensitive and concurrent collision tests preserved occupied paths. A simulated interrupted rename recovered the prior PCM and manifest, with the edited metadata under the same session ID.

### Library

| Synthetic index | Scan and sort by date | Search plus title sort | Process RSS before → after scan |
| ---: | ---: | ---: | ---: |
| 1,000 entries | 64 ms | 2.4 ms | 10.25 → 13.97 MiB |
| 10,000 entries | 588 ms | 21.7 ms | 9.53 → 42.80 MiB |

The optimized command-line tool used local filesystem metadata and JSON; no waveform, CAF decoding or UI list drawing ran in this measurement. The resulting entries remain in memory for lazy native list rendering.

### Live capture and review

The initial five-minute waveform-enabled run overlapped other development activity. It stored all 14,399,488 received frames and reported no ring drops. It detected one forward sample-time discontinuity and preserved the output as incomplete. The continuously numbered verifier independently failed alignment after the break. The cause was not established. This is a failed qualification run, even though the ring and file frame counts agreed.

A separate 60-second hidden-waveform overlap run completed at 48 kHz stereo Float32 with 2,880,512 stored frames, zero drops or timestamp gaps, and exact PCM on its aligned 98.95% interval. A 20-second silent-source run stored 960,512 zero-valued frames, with no known loss; the engine correctly retained the all-zero ambiguity warning. The early headless idle probe used 0.022% of one core.

The isolated five-minute retry passed with the writer’s discardable waveform budget enabled. It stored 14,400,512 frames at 48 kHz stereo Float32, with no drops, timestamp gaps or marker-spacing errors. All 14,365,316 aligned frames matched bit for bit (99.76% coverage). The first 35,196 frames precede initial alignment. There was no unverified trailing interval.

| Optimized headless capture | Mean process CPU, one core | Peak sampled RSS / footprint | Finalization |
| --- | ---: | ---: | ---: |
| Phase B, fresh 30 s comparison | 1.05% | 20.48 / 9.02 MiB | 13.9 ms |
| Phase C, 30 s with presentation off | 1.23% | 21.23 / 9.49 MiB | 21.2 ms |
| Phase C, 60 s overlapping players with presentation off | 0.87% | 21.20 / 9.42 MiB | 31.0 ms |
| Phase C, 5 min waveform analysis and snapshots | 1.18% | 21.17 / 10.13 MiB | 52.8 ms |
| Phase C, 20 s silence with waveform analysis | 1.09% | 21.34 / 9.69 MiB | 21.2 ms |

Both matched 30-second runs stored 1,440,256 frames and verified all aligned samples. The five-minute run populated at most 1,501 live bins and reached a 5,120-frame sample high-water mark and ten metadata slots. It sampled a peak of seven threads and 107,261 lifetime context-switch increments over the capture interval. Headless CPU uses process CPU time divided by monotonic elapsed time as a share of one core. The five-minute waveform run’s p95 and peak one-second intervals were 1.44% and 1.56%. Headless results exclude the Canvas and the audio daemon.

A streamed waveform of the 115 MB five-minute CAF took 38 ms and produced 2,048 bins. Native float WAV export took 39 ms on the same warm local volume. These are warm-cache elapsed times, with no forced durability sync or cold-drive throughput claim. Muted native playback opened the 300-second CAF, sought halfway in, and advanced 1.98 seconds in a two-second interval. The whole review profile peaked at 25.92 MiB RSS and 6.59 MiB physical footprint.

### Native window

The optimized hosted XCTest fixture used a native 920 × 606 point SwiftUI window and the same deterministic 48 kHz stereo source. Two passing runs confirmed a populated waveform with the window open and suspended waveform presentation after ordering it out. They stored 804,864 and 808,960 frames respectively, with zero ring drops or timestamp gaps, and preserved the marker and title edited during capture.

| Hosted Release measurement | Interval | Mean process CPU, one core |
| --- | ---: | ---: |
| Idle, window open | 7 s | 0.60–2.99% |
| Idle, window closed | 7 s | 0.61–0.96% |
| Capturing, waveform visible | 8 s | 8.20–10.65% |
| Capturing, window closed | 8 s | 2.18–2.59% |

CPU uses the same process-time divided by monotonic wall-time convention as the headless captures. The hosted process peaked at 143.98 MiB RSS without screenshots and 167.53 MiB RSS when the fixture rendered a bitmap between intervals. It includes the test framework and SwiftUI. During development, the same hosted fixture measured 26.84% open and 24.96% closed before recorder observation was narrowed. An additional attempt completed recording but failed the fixture’s visible-waveform assertion, so its CPU numbers do not qualify visible rendering. The passing runs exceeded the provisional window-closed and visible-overhead goals. A signed standalone GUI profile remains outstanding.


## Qualification status

| Status | Scope |
| --- | --- |
| Implemented and verified | Naming and exclusive collisions, legacy indexing, recovery after an interrupted rename, marker and note persistence, bounded min/max, native PCM and ALAC export fidelity, cancellation and source preservation, synthetic live isolation, timestamp reporting, and native open and closed window behavior in the fixture. |
| Implemented but not empirically verified | Signed first-run permission and denial recovery, end-to-end menu-bar controls, keyboard focus across native text fields, the range and native Save panel workflow, VoiceOver and high-contrast interaction, and the controlled stop on real storage depletion. |
| Partially implemented or qualified | Review uses a fixed-resolution streamed overview and timed range preview with frame-accurate export. Short GUI profiles and long-file seek passed, while the provisional GUI CPU goals and extended standalone playback still require qualification. |
| Deferred | Recording deletion, global hotkeys, named presets, a full zoomable waveform pyramid, optional spectrogram/activity segmentation, FLAC, destructive editing, and recording library database. |
| Blocked by environment | Signed macOS 14.2 runtime and permission qualification on the intended distribution identity. |
| Outstanding manual qualification | Physical routes and sleep/wake, external-volume removal, and the 30-minute and eight-hour live qualifications. |

For manual testing, record only the deterministic player or another source you intentionally select. Try empty and international titles, rename during and after capture, minimize the recorder and add a menu-bar marker, and stop from the menu bar. Open the result in the library, seek, test Space in the waveform and ordinary text input, export a short clip and compare the original CAF’s hash. Test a low-space stop only on a size-limited disposable volume. Repeat permission and route checks from the README with the intended signing identity. Run the longer headless qualifications with the exact commands in the hardening report.

## Files

- `Sessions/` owns file naming, preferences, editable sidecars and the reconstructable library.
- `Waveform/` owns the writer summaries and the streamed overview/cache.
- `Review/` owns packed PCM reads, playback and non-destructive export.
- `Views/`, `ContentView.swift`, `AppController.swift` and `MyApp.swift` own recorder, library, review, settings and menu-bar presentation.
- `CaptureEngine.swift`, `PCMWriter.swift` and the capture structs add writer-side presentation and named publication. The new C functions reduce/quantize PCM outside the existing callback.
- `Tests/PhaseCTests.swift` and the development tools cover the product workflows, screenshots and benchmarks.
