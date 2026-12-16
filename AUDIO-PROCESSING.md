# Audio processing: trimming and format conversion (Phase C.2)

Phase C.2 adds trimming, FLAC delivery, an output-format preference and conversion of new and historical recordings. Capture is unchanged: VoxTap still records native PCM to CAF, and every conversion runs afterwards from that finished file. This document describes the design, the codec decisions, the fidelity rules and what was verified on 15 December 2026.

All work is uncommitted in the working tree. Nothing was committed, pushed or distributed.

## Status at a glance

| Area | State |
| --- | --- |
| Native FLAC encode and decode through AudioToolbox | Implemented and verified. No libFLAC, FFmpeg or other codec dependency was added. |
| Unified streamed processor (trim, convert, trim and convert) | Implemented and verified by unit tests, an independent decoder and Release measurements. |
| Output-format preference, automatic delivery after recording | Implemented and verified by tests, a hosted render and a live recording in the signed Release app (see "Live delivery check"). |
| Trim editor, Save as New, Replace with recoverable original | Implemented and verified by tests, including simulated crashes at every replacement stage. |
| Historical Convert Format and batch conversion | Implemented and verified by tests and hosted renders. |
| Library format awareness, renditions and derivative provenance | Implemented and verified by tests and hosted renders. |
| Capture regression | Ring stress, ASan/UBSan and TSan passed. A hosted Release capture of the deterministic player produced 0 drops, 0 timestamp gaps and 0 sample mismatches. |
| 32-bit FLAC | Not offered. The native encoder rejects it on this system. |
| RF64 / BW64 for WAV over 4 GiB | Deferred. AudioToolbox lists the types as writable, but VoxTap does not offer them until they are verified end to end. Large exports are rejected up front with a recommendation to use CAF or FLAC. |
| Manual end-to-end check in the running app (record, then automatic FLAC delivery) | Verified: 64 s live recording of the deterministic player, FLAC delivered and decoded with 0 sample mismatches. |

## Architecture

Capture and processing are separate. The real-time callback, ring and writer are untouched. Conversion failure can never fail a recording, and the manifest's capture integrity is never rewritten by processing.

```
CaptureEngine → native CAF + manifest            (unchanged)
          │
          ▼ (after finalization, or from the library)
AudioProcessingRequest ──► AudioProcessor.plan ──► AudioProcessor.process
   source, frame range,       validate range,       AudioReader (CAF/WAV/FLAC/M4A)
   format, destination,       format limits,          → SampleConversion (8,192-frame chunks)
   FLAC level                 storage estimate        → PCMFileWriter / EncodedWriter
                                                     → SHA-256 of the PCM handed to the writer
                                                     → reopen and decode every frame, compare digest
                                                     → exclusive publish (renamex_np RENAME_EXCL)
```

- **`voxtap/Processing/ProcessingModel.swift`** holds the value types shared with session metadata (`AudioOutputFormat`, `ConversionPolicy`, `ConversionCounters`, `ProcessingVerification`, `AudioDerivation`, `AudioRendition`). It has no encoder dependency, so the capture-only command-line tools still compile.
- **`AudioCodecIO.swift`**: `AudioReader` reads linear PCM through AudioFile and FLAC/ALAC through ExtAudioFile with a packed little-endian integer client format at the source's own depth (20-bit FLAC widens exactly to 24). `PCMFileWriter` writes CAF/WAV. `EncodedWriter` writes FLAC/ALAC and sets and reads back the FLAC compression level.
- **`SampleConversion.swift`** plans one deterministic per-sample transform per operation.
- **`AudioProcessor.swift`** runs a request in a single streamed pass with bounded memory, progress coalesced to 100 ms, cancellation between chunks and staged output in a `.voxtap-process-<UUID>` folder beside the destination.
- **`Derivation.swift`** builds derivative metadata, rebases markers and saves trimmed or converted recordings as new library items.
- **`Replacement.swift`** performs the journaled Replace transaction and recovery.
- **`ProcessingQueue.swift`** runs delivery and batch jobs one at a time on the main actor. Starting a recording pauses it: a running job is cancelled and becomes *deferred*, then restarts after capture finishes.

Frame ranges are half-open integer ranges `[start, end)` of `UInt64` frames throughout. Timestamps are converted to frames with integer arithmetic (up to nine fractional digits, round half up), so positions stay exact for multi-hour recordings.

## Native FLAC probe

Measured on macOS 27.2.1, Xcode 27.2, Apple M5. The app repeats a small version of this probe at run time (a real 4,611-frame encode and decode at 16 and 24 bits, and an attempt at 32 bits) and only lists FLAC formats that pass.

| Question | Result |
| --- | --- |
| Encoder present | Yes: `kAudioFormatFLAC` is in the encode format IDs, and the FLAC file type is writable. |
| Bit depths | 16 and 24 bits encode and decode exactly. 20-bit sources decode. 32-bit is rejected by the encoder (`'!dat'`). |
| Sample rates | Exact round trips from 8 kHz to 655,350 Hz. 705,600 Hz is rejected. |
| Channels | 1 to 8 channels round-trip exactly with the source channel order. 9 channels are rejected (`'fmt?'`). Multichannel files carry a `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` comment (8 channels: `0x63F`). |
| Frame counts and finalization | STREAMINFO totals and MD5 are correct, and the reference `flac -t` (1.5.0) accepts the files. |
| **Short streams** | **Streams shorter than 4,608 frames produce a malformed file with no `fLaC` signature that cannot be reopened.** VoxTap therefore refuses FLAC output below 4,608 frames (96 ms at 48 kHz) and suggests CAF or WAV. |
| Compression levels | `kAudioConverterCodecQuality` maps to FLAC levels 0 to 8 (default 5). An out-of-range value silently resets to 5, so VoxTap validates the level and reads it back. |

Compression level sizes for 60 s of 24-bit stereo sine plus noise (ratio to 24-bit PCM, encode time): level 0 0.753 in 0.11 s, levels 1–2 0.563, level 3 0.717 (no stereo decorrelation), levels 4–5 0.548 in 0.21 s, level 6 0.548 in 0.40 s, levels 7–8 0.547 (level 8 0.85 s). Level 5 is the default because higher levels cost two to four times the time for less than 0.2 % size.

**Conclusion:** the native encoder is sufficient for 16- and 24-bit delivery. No additional codec dependency was needed.

## Formats and fidelity

| Output | Container and samples | From Float32 capture | From integer sources |
| --- | --- | --- | --- |
| CAF — Native PCM | CAF, source representation | Exact copy | Exact copy |
| WAV — Native PCM | WAV, source representation (little-endian) | Exact, including NaN, infinities and −0 | Exact (8-bit sources are rejected because WAV 8-bit is unsigned) |
| WAV — 24-bit / 16-bit | WAV integer PCM | Quantized | Exact widening, or requantization when narrower |
| FLAC — 24-bit / 16-bit | FLAC, level 0–8 | Quantized, then lossless | Exact widening, or requantization when narrower |
| ALAC — 24-bit | M4A | Quantized, then lossless | Exact widening, or requantization when narrower |

Rules applied by `SampleConversion`:

- Float to integer: multiply by 2^(bits−1), round to nearest with ties away from zero, saturate to the integer range. NaN and infinities become 0. Saturated and non-finite samples are counted separately.
- Integer to narrower integer: integer division by the step with ties away from zero, then saturate. No dither.
- Integer to wider integer: exact left shift.
- No normalization, gain, resampling, downmixing or channel reordering. Sample rate and channel count always follow the source.
- An integer source is never re-quantized when the target depth is the same or wider, so FLAC → WAV → FLAC loops preserve samples exactly.

A conversion that saturated samples completes with a warning, for example: “Conversion completed. 214 samples exceeded the selected integer PCM range and were saturated. The original recording is unchanged. Use CAF or native WAV when exact floating-point preservation matters.”

WAV is limited to 4 GiB of data. VoxTap checks the size with 64-bit arithmetic before any work starts and recommends CAF or FLAC for longer selections.

## Verification of every output

Each conversion computes a SHA-256 digest of the canonical PCM it hands to the writer. After the file is closed, VoxTap reopens it, checks the container, codec, sample rate, channel count, sample representation, frame count and (for FLAC) the `fLaC` signature, decodes every frame and compares the digest. Only a fully verified file is published, and the result records `verification.level = "full"`. A mismatch, a short file or a failed reopen discards the staged output.

Before writing, VoxTap compares the estimated output size plus a 64 MB reserve with free space. Staging folders older than one hour that are not referenced by a job or journal are removed during library scans.

## Trimming

The trim editor (Library → **Trim…**, or **Trim…** in the completion view) shows the original and retained duration and the exact frame range. Outside the range is dimmed and the yellow handles can be dragged; clicking elsewhere seeks without moving the range. Start and end accept `H:MM:SS.mmm` and have ±1 frame buttons and **Set to Playhead**. **Preview**, **Preview Start**, **Preview End**, zoom, fit, scroll, **Select Entire Recording** and **Reset** are available. Validation keeps `0 ≤ start < end ≤ frames`. The trim handles are exposed to VoiceOver as adjustable “Trim start” and “Trim end” elements.

**Save as New Recording** (default) creates a new session UUID, title “Title — Trimmed” and an output file in the chosen format. The source is not modified.

**Replace Recording** asks for confirmation and runs a journaled transaction:

1. Write `VoxTap-<new>.replace.json` describing the source files, the staged output and the target names.
2. Publish the verified output exclusively.
3. Save the derivative metadata.
4. Move the original audio and sidecars into `Replaced Originals/VoxTap-<source UUID>/` with exclusive moves.
5. Delete the journal.

On the next library scan, a leftover journal is rolled forward when the output was published, or rolled back (staged output removed, original untouched) when it was not. A journal that does not match the files on disk is left in place and reported rather than guessed at. Replacement never deletes the original; **Replace and Move Original to Trash** moves the archived original to the Trash, where it remains recoverable.

### Provenance and metadata

A derivative records `AudioDerivation`: source session, title and filename, source frame range and count, source sample rate, source capture integrity and notes, operation, output format and frame count, conversion policy, saturated and non-finite counts, verification and FLAC level. The inspector shows this as “Trimmed and converted from …” with source range, source capture integrity and processing integrity kept separate.

Markers inside `[start, end)` move to `frame − start` and keep their estimated flag; markers outside, including one exactly at `end`, are excluded. Notes, tags and source application are inherited. Favorite status is not inherited, because it marks the specific item the user chose. A derivative's library status shows the source's capture integrity, never a new capture claim.

## Workflows

- **Before recording:** the recorder's **Output format** box (and Settings → Output) chooses CAF, WAV (native, 24-bit, 16-bit), FLAC (24-bit, 16-bit when verified) or ALAC. It shows the rate and channel count as provisional until capture starts, and states that native PCM is captured first.
- **After recording:** when automatic conversion is on and the format is not CAF, the finished CAF is queued for delivery. The recorder reports “Converting to FLAC”, “Verifying output”, “Delivery complete” or “Conversion failed — native recording preserved”, and the conversion can be cancelled. The completion view offers Play, Trim…, Convert…, Reveal in Finder, Review in Library and Done, and can open the review automatically.
- **Historical recordings:** the library context menu has Play, Trim…, Convert Format…, Export Selection…, Rename…, Favorite, Reveal in Finder, Copy File Path and Files and Diagnostics. Convert Format lists only formats this runtime can produce, inspects the source's real properties, keeps the original and either stores the file with the recording as an alternative version or writes it to another folder.
- **Batch conversion:** select several recordings and choose **Convert N Recordings…**. Jobs run one at a time with total, completed and failed counts and per-job progress. A failure affects only that recording, cancelling keeps completed outputs, and sources are never deleted.

Settings → Output holds the default output format, default integer bit depth, automatic conversion, **Keep original CAF** (turning it off asks for confirmation; a verified delivery then moves the CAF to the Trash), ask before replacing, open review after recording, preferred export folder and FLAC compression level.

## Library

The library reads CAF, WAV, FLAC and M4A. Rows show format summaries such as “FLAC 24-bit · 48 kHz”. Deliveries and alternative versions are grouped under their session in a **Versions** section with role, format, policy and verification. A trimmed recording is its own library item with a scissors badge. No database is used: everything lives in the existing JSON sidecars, with `derivation`, `renditions` and `originalArchive` as optional fields that older versions ignore.

## Measurements

Release build, Apple M5, macOS 27.2.1, synthetic 10-minute stereo 48 kHz Float32 source (two partials with a slow envelope plus low-level noise, peak about −3 dBFS). Files were in the page cache (warm), so these are processing rates, not disk rates. Times include full verification. Two runs; run 2 shown. Run 1 was within 5 % except trim only, which took 0.12 s.

| Operation | Time | Of which verification | Real-time factor | Output |
| --- | --- | --- | --- | --- |
| CAF Float32 → WAV Float32 (exact) | 0.23 s | 0.09 s | 2,670× | 230.4 MB |
| CAF Float32 → WAV 24-bit | 0.27 s | 0.06 s | 2,220× | 172.8 MB |
| CAF Float32 → FLAC 24-bit, level 5 | 3.05 s | 0.78 s | 197× | 98.3 MB |
| CAF Float32 → FLAC 16-bit, level 5 | 2.50 s | 0.47 s | 240× | 47.0 MB |
| CAF Float32 → ALAC 24-bit | 2.44 s | 0.73 s | 246× | 118.5 MB |
| FLAC 24-bit → WAV 24-bit | 1.43 s | 0.08 s | 421× | 172.8 MB |
| WAV 24-bit → FLAC 24-bit (exact) | 3.11 s | 0.78 s | 193× | 98.3 MB |
| Trim only, middle half, CAF → CAF | 0.10 s | 0.04 s | 2,910× | 115.2 MB |
| Trim and convert, middle half, CAF → FLAC 24-bit | 1.51 s | 0.38 s | 199× | 49.1 MB |

- A plain sequential decode of the 10-minute FLAC took 0.71 s (about 850× real time).
- FLAC 24-bit was 57 % of 24-bit PCM and 43 % of the Float32 CAF for this noisy synthetic signal. FLAC 16-bit was 41 % of 16-bit PCM. ALAC 24-bit was 69 % of 24-bit PCM. Speech with pauses compresses further; noise-like material less.
- Verification adds 25–40 % of the conversion time.
- Peak physical footprint of the whole test process stayed at 47–50 MiB, and growth during any single operation was at most 0.2 MiB, confirming bounded memory regardless of file length.

Binary size (Release, unsigned, same flags): executable 3,810,616 → 5,729,336 bytes (+1.92 MB, +50 %); `__text` 1,031,536 → 1,685,708 bytes; app bundle 3,732 → 5,604 KiB. No new frameworks or libraries are linked; the growth is the processing subsystem and the new SwiftUI views.

To reproduce, build for testing in Release and run `ProcessingBenchmarkTests` with `TEST_RUNNER_VOXTAP_C2_BENCH_DIR` set to an output folder (`TEST_RUNNER_VOXTAP_C2_BENCH_MINUTES` changes the length). It writes `c2-throughput.json`.

## Tests

`Tests/PhaseC2ProcessingTests.swift`, `Tests/PhaseC2LibraryTests.swift` and `Tests/PhaseC2VisualTests.swift` add 19 tests (2 of them opt-in). Debug and Release: 68 tests, 0 failures, 4 opt-in tests skipped by default. Coverage includes:

- The FLAC capability probe with real streams; rejected options (32-bit, 9 channels, 705.6 kHz, fewer than 4,608 frames, invalid levels, 8-bit native WAV).
- Native float WAV bit-exactness with NaN, ±infinity, −0 and big-endian sources.
- Float quantization to WAV 24/16, FLAC 24/16 and ALAC against an independent reference at 44.1, 48 and 96 kHz with 1, 2 and 6 channels, using silence, sines, impulses, opposite-phase stereo, random data, integer extremes, over-full-scale and non-finite values, with exact saturation and non-finite counts.
- Integer preservation: WAV24 → FLAC24 → WAV24, FLAC → FLAC, FLAC → ALAC → FLAC, 16 → 24 widening and 24 → 16 requantization.
- Frame-exact trims at many boundaries with six channels, including FLAC seeking; timestamp parsing at long positions; the 4 GiB WAV check.
- Faults (encoder write failure, finalization failure, verification mismatch, insufficient space), cancellation, destination collisions and Unicode names, each leaving the source untouched and no partial output.
- Decoding VoxTap's FLAC with the reference `flac` 1.5.0 decoder (skipped automatically when `flac` is not installed).
- Marker rebasing, Save as New, replacement interrupted at every stage, ambiguous journals, rendition grouping and legacy files, queue ordering, deferral during recording and failure isolation, and delivery failure keeping the native recording.

The opt-in tests render the screenshots below (`TEST_RUNNER_VOXTAP_SCREENSHOT_DIR`) and run the benchmark.

## Capture regression

The capture code (`VTCapture.c`, `CaptureEngine`, `PCMWriter`) was not changed.

- `Tools/RingStress.c` with the four documented seeds passed, and the ASan/UBSan and TSan builds passed all three documented seeds each.
- The hosted Release capture test (`ProductVisualTests/testProfileNativeWindowWithSyntheticCapture`, deterministic player `voxtap-signal play-progress 40 42173`) passed: 807,424 frames, 0 drops, 0 timestamp gaps, status complete. The kept CAF was checked with `verify-progress`: 790,212 frames aligned (97.9 %; the rest precede the first numbered marker), 17 markers, 0 marker spacing errors, 0 sample mismatches, 0 non-finite frames.
- An earlier run of the same test failed only its live-waveform assertion because the test window was occluded on the desktop. The diagnostic line added to the test showed `occluded=true` and the recorder correctly suspended visuals. The rerun with the window visible passed.
- The standalone `Tools/live-soak.sh` build compiled, but its freshly built binary captured only zeros, consistent with that binary not having system audio permission in this session. Its result is not counted.
- `Tools/live-soak.sh` and `Tools/product-profile.sh` were updated to compile the new shared model file and the processing subsystem.

## Live delivery check

On 15 December 2026 the signed Release app was driven through its interface: source **VoxTap Test Signal** (the deterministic player, `play-progress 300 42173`), output format **FLAC — 24-bit**, automatic conversion on, a 64-second recording into a disposable folder.

- The recorder reported Complete with “No detected capture errors”, then “Delivery complete · every sample verified”. The completion view showed the waveform and Play, Trim…, Convert…, Reveal in Finder, Review in Library and Done.
- Manifest: 3,085,824 frames written, 0 dropped, 0 timestamp gaps, status complete. The native CAF (24.7 MB) and the FLAC (12.7 MB, 52 % of the CAF) were both published.
- `verify-progress` on the CAF: 3,075,552 frames aligned (99.7 %, the rest precede the first numbered marker), 65 markers, 0 marker spacing errors, 0 sample mismatches.
- The reference `flac -t` accepted the FLAC (3,085,824 samples, 24-bit, 48 kHz, 2 channels). Decoding it with `afconvert` and running `verify-progress` on the result gave the same 0 mismatches and 0 maximum error, because the player's signal is exactly representable in 24 bits.
- The session sidecar records a Delivery rendition: `flac24`, 3,085,824 frames, float quantization, 0 saturated and 0 non-finite samples, full verification.

The format choice made in the app is stored in your preferences, so the preferences were restored to their earlier state afterwards.

## Screenshots

Rendered by the real SwiftUI views in native AppKit windows from disposable synthetic recordings (`ProcessingVisualTests`), in `Docs/Screenshots/Phase-C2/`:

| File | Shows |
| --- | --- |
| `C2-Recorder-Output-Format.png` | Recorder with FLAC 24-bit selected (cropped to the recorder pane) |
| `C2-Settings-Output.png` | Settings → Output |
| `C2-Completion-Review.png` | Completion view after a real queued FLAC delivery finished and verified |
| `C2-Trim-Editor.png` | Trim editor with a 2.000–9.000 s range |
| `C2-Convert-Format.png` | Convert Format sheet |
| `C2-Library-Derivative.png` | Trimmed FLAC derivative with provenance and a rebased marker |
| `C2-Library-Renditions.png` | Source recording with its FLAC delivery under Versions |
| `C2-Batch-Convert.png`, `C2-Batch-Progress.png` | Batch conversion sheet and a finished batch |

These are rendered views. The live delivery check above was driven in the running app.

## Manual checks

| Check | Why it is still open |
| --- | --- |
| Start a second recording while a delivery is converting; confirm it pauses and resumes. | Covered by tests, not yet observed in the app. |
| Replace a recording and then recover it from `Replaced Originals` and from the Trash. | The Trash path is not exercised automatically to avoid touching the real Trash. |
| VoiceOver pass over the trim editor and sheets. | Labels are present; not yet checked with VoiceOver running. |
| macOS 14.2 runtime, especially the FLAC encoder's availability and limits. | Only macOS 27.2.1 was available. FLAC is hidden at run time if the probe fails. |
