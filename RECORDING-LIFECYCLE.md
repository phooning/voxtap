# VoxTap — Recording lifecycle and file management

## Phase C.2.3 legacy replacement and integration checks

Reviewed revision: `ee6a0a5fcad9de7dd03c9bfcb0dd9c77c95eb5b8`. The library could open legacy audio with an observed file identity, but the editor required that identity to be present in a sidecar before it could replace the recording. Three disposable probes ran the reviewed editor's gate verbatim. A manifest-only CAF and a UUID-named CAF both threw Cocoa error 260 when loading the missing sidecar. An annotated sidecar without an identity decoded, then failed the identity guard. All three corresponding end-to-end replacement regressions pass after the correction. [Independent review](https://github.com/phooning/voxtap/pull/1#pullrequestreview-6450761924) · [Integration review](https://github.com/phooning/voxtap/pull/1#pullrequestreview-6450816656)

- Canonical preparation checks the observed source identity under the session metadata lock. A missing sidecar can be established from the matching manifest or UUID filename. A readable identity-less sidecar can supply the filename and annotations. Ambiguous candidates and competing session claims fail. Unreadable, malformed, unsupported and non-regular sidecars fail without being replaced.
- Preparation keeps the session UUID and current metadata. It flushes pending edits on the original timeline before persisting a legacy identity, and a repeated preparation leaves the same sidecar in place. Legacy ownership checks inspect the directory on initial association. A matching modern association needs only its own file and sidecar.
- Conversion and sample verification run outside the lock. Replacement rechecks the source and reads the latest canonical sidecar under the lock immediately before publication. It checks for pending delivery or rename journals and keeps the lock through the journal, exclusive move and canonical commit. The archive retains the original audio and prior metadata. Recovery uses the original and derivative identities already recorded in the journal. File identity checks cover ordinary moves and path reuse. They cannot make operations atomic against arbitrary external writers.
- Single and batch whole-file conversion share canonical preparation when linking a verified rendition to an existing library session. This also fixes verified files becoming unlinked for legacy sessions. Capture, PCM processing and the real-time path use the same code as the reviewed revision.

The 12 added tests cover manifest-only and UUID-only files, annotated identity-less sidecars, matching and conflicting modern identities, removed and reused sources, invalid sidecars, competing claims, pending notes and marker edits, idempotency, a canonical change during encoding, rollback after displacement, roll-forward after publication, and rendition linking. Successful replacements are checked for exact samples, frame counts, stable UUID and creation date, retained annotations, rebased marker IDs, archived original bytes and a single library entry. Existing completion, playback, marker timeline, publication, concurrent recovery and repeated replacement regressions passed in both configurations.

| Check | Reviewed revision | Phase C.2.3 |
| --- | --- | --- |
| Debug build and full XCTest suite | Build succeeded. 78 passed, 16 failed, 4 skipped (98 total). | Build succeeded. 90 passed, 16 failed, 4 skipped (110 total). |
| Optimized Release build and full XCTest suite | Build succeeded. 78 passed, 16 failed, 4 skipped (98 total). | Build succeeded. 90 passed, 16 failed, 4 skipped (110 total). |
| New regression tests | All three reproduction probes failed at the reviewed gate. | All 12 passed in both configurations. |
| SIGKILL matrix, system case-insensitive APFS | 27/30 recovered. | 27/30 recovered. All 13 replacement cases and 14 delivery cases passed. |
| Dedicated case-sensitive and case-insensitive APFS images | Both image types failed to create with `Device not configured`. | The same host restriction prevented both volume runs. |
| Manual Release workflow |  | A disposable ad hoc-signed app with a fixture-only library failed to launch through LaunchServices (`-10827`). A direct launch exited with status 134 before the workflow could run. |

Both revisions ran on macOS 27.3 with Xcode 27.3 using disposable build directories. Debug used Apple's standalone XCTest runner. Release used the same optimized Xcode objects relinked into a disposable, ad hoc-signed test library for the standalone runner. The four skips are the existing opt-in throughput, GUI profiling and screenshot tests. The same 16 test cases failed in all four runs. The matrix failed at delete-original `originalTrashed`, `cleanupRecorded` and the uninterrupted delete-original case because Trash access was denied.

| Affected tests | Observed failure |
| --- | --- |
| `AudioProcessingTests.testFailuresCancellationAndCollisionsPreserveSourceAndLeaveNoPartialOutput` | The test treated `CLIP.WAV` as free, then the processor rejected it as a collision. A separate probe confirmed case-insensitive lookup on the system test volume. The contradictory lookup inside this test remains unexplained. |
| `AudioProcessingTests.testFLACCapabilityProbeEncodesAndDecodesRealStreams`, `testFLACShortStreamsCompressionLevelsAndRejectedOptions`, `testFloatQuantizationToWAVAndFLACMatchesReferenceAndCountsWarnings`, `testIndependentReferenceDecoderAcceptsNativeFLAC`, `testTrimRangesAreFrameExactForEveryBoundaryAndChannelOrder` | The FLAC capability probe reported no available integer encoding depths. The FLAC encode step rejected the requested depth. |
| `AudioProcessingTests.testIntegerSourcesPreserveValuesAcrossFLACWAVAndALAC` | FLAC 24-bit output was unavailable. A subsequent open of the expected output failed. |
| `DerivativeLibraryTests.testDeliveryRecordsRenditionAndFailureKeepsNativeRecording`, `testLibraryGroupsRenditionsAndRecognizesLegacyAndMissingFiles`, `testQueueRunsSequentiallyDefersDuringRecordingAndIsolatesFailures`, `testRecordingStartDefersRunningConversionAndRestartsItAfterwards`, `testSaveAsNewCreatesIndependentVerifiedDerivativeAndKeepsSourceUnchanged` | These cases require successful FLAC delivery, conversion or derivative generation. The FLAC encoder was unavailable, leaving failed jobs or missing outputs. |
| `ProductPCMTests.test24BitExportClipsAndRoundsAndALACDecodesIdenticalIntegerPCM` | The native ALAC encoder failed to resolve with AudioToolbox status `1718449215`. |
| `RecordingLifecycleTests.testDeliveryInEveryFormatAndRetentionModeHasOneCorrectEntry` | Trash permission denied in deletion cases and the expected ALAC delivery was absent. |
| `RecordingLifecycleTests.testFailureAtEveryDeliveryBoundaryRecoversIdempotently`, `testRecordingStartAroundPublicationDeliversExactlyOnce` | Trash denied access, so cleanup and original-archive assertions failed. |

**Conditionally qualified.** The targeted compatibility, identity and recovery checks pass. Clean codec and Trash runs, the dedicated APFS runs, the mixed-case test discrepancy and the manual Release workflow remain open for independent integration review.

## Phase C.2.2 independent review remediation

Tested on 21 December 2026 with macOS 27.3 and Xcode 27.3. The reviewed revision was `8cc877a24a7425e52538c258919100856c6cac09`. Both P1 cases reproduced on that revision and pass after remediation. Release qualification remains open because the full suites and recovery matrix encountered environment failures and the live checks did not complete. [Independent review](https://github.com/phooning/voxtap/pull/1#pullrequestreview-6446813362)

### Identity and metadata

- Completion uses the verified delivery for the displayed filename, size and Reveal in Finder. Playback, waveform analysis, Trim and Convert use the canonical file. When the CAF is retained, it stays canonical so reviewing and processing can use its native samples. A committed delete-original delivery promotes the verified output. A missing canonical file disables playback and processing for that completion. The library can rediscover moved files within the same folder using their identities.
- Completion holds the identity captured at finalization. Playback rechecks it before opening and processing jobs carry the expected identity into the worker. Alternative renditions link only when the source is still canonical and the published file matches the staged output that was verified.
- Autosave records changes to individual editable fields and applies them to the latest session metadata. A pending notes edit leaves the replacement title, marker IDs, rebased positions and transaction fields intact. Marker changes from an earlier trim timeline are discarded with an inspector message while other fields are saved. Delivery promotion keeps the timeline, so pre-promotion marker edits still apply.
- Trim recovery rebases markers from the latest metadata saved on the old timeline. Rename recovery preserves annotations written after its journal was created. Identity checks detect ordinary moves and path reuse. They do not detect in-place edits or guarantee an atomic open against arbitrary concurrent external file swaps. Legacy library entries without a persisted identity still use the library's filename association when scanned, then carry the observed file identity into playback and processing.

### Qualification results

| Check | Result |
| --- | --- |
| P1 regression on reviewed Debug build | Both failed as expected. Completion and Trim selected a different CAF under the old pathname. A notes-only save after trim recovery restored four old marker positions and the old title. |
| P1 regressions on corrected Debug and Release builds | Both passed. Playback and processing also rejected a previously resolved file after its path was reused. The surviving marker retained its ID and moved from frame 30,000 to 25,200. Stale marker changes were rejected while the favorite edit saved. |
| Adjacent regressions | Keep-original and promoted delivery source selection, same-timeline marker edits, rename recovery, exact PCM and marker-preserving replacement passed in both configurations. |
| Full Debug suite | 98 tests, 78 passed, 16 failed, 4 skipped. |
| Full optimized Release suite | 98 tests, 78 passed, 16 failed, 4 skipped. |
| Reviewed Debug comparison in the same environment, including the two P1 regressions | 97 tests, 74 passed, 19 failed, 4 skipped. Every failing test case in the corrected builds also failed in this comparison. |
| SIGKILL recovery on the case-insensitive system APFS volume | 27 of 30 passed. macOS denied Trash access in three delete-original cases at or after the original should have been moved. The matrix verified exact samples, annotations, marker IDs, original-file recovery and idempotence in the passing cases. |
| Case-sensitive APFS and dedicated case-insensitive APFS images | Both image setups failed with `Device not configured`. The system-volume run is the only repeated matrix. |
| Recording interruption | Automated sleep, device invalidation and route-change tests passed, including captured-frame preservation. Live interruption remains unverified. |
| Conversion cancellation and quit | A native WAV test cancelled after the staged write and before verification. It preserved the source bytes and left no staged or published output. The matrix exercised process death during conversion. The GUI cancel and quit choices remain unverified. |
| Live Discord capture, audible playback and 30-minute live recording | Unverified. The terminal exposed no Core Audio output. The synthetic live soak stopped before capture, and the disposable app launch did not complete. |

The configured Mac Development signing identity was unavailable here. Both configurations built with command-line ad hoc signing in disposable directories. The normal hosted test runner could not reach `testmanagerd`. Debug ran via the standalone XCTest runner. Release used the same optimized Xcode objects relinked into a disposable test library for the standalone runner. The project signing configuration stayed intact. Four opt-in screenshot, GUI profiling and throughput tests skipped in each full-suite run.

The 16 common failing test cases are listed below. The logs showed unavailable FLAC or ALAC encoding and denied Trash access, with downstream failures after the expected output was absent.

| Suite | Failing test cases |
| --- | --- |
| `AudioProcessingTests` | `testFLACCapabilityProbeEncodesAndDecodesRealStreams`, `testFLACShortStreamsCompressionLevelsAndRejectedOptions`, `testFailuresCancellationAndCollisionsPreserveSourceAndLeaveNoPartialOutput`, `testFloatQuantizationToWAVAndFLACMatchesReferenceAndCountsWarnings`, `testIndependentReferenceDecoderAcceptsNativeFLAC`, `testIntegerSourcesPreserveValuesAcrossFLACWAVAndALAC`, `testTrimRangesAreFrameExactForEveryBoundaryAndChannelOrder` |
| `DerivativeLibraryTests` | `testDeliveryRecordsRenditionAndFailureKeepsNativeRecording`, `testLibraryGroupsRenditionsAndRecognizesLegacyAndMissingFiles`, `testQueueRunsSequentiallyDefersDuringRecordingAndIsolatesFailures`, `testRecordingStartDefersRunningConversionAndRestartsItAfterwards`, `testSaveAsNewCreatesIndependentVerifiedDerivativeAndKeepsSourceUnchanged` |
| `ProductPCMTests` | `test24BitExportClipsAndRoundsAndALACDecodesIdenticalIntegerPCM` |
| `RecordingLifecycleTests` | `testDeliveryInEveryFormatAndRetentionModeHasOneCorrectEntry`, `testFailureAtEveryDeliveryBoundaryRecoversIdempotently`, `testRecordingStartAroundPublicationDeliversExactlyOnce` |

### Offline performance comparison

Four interleaved optimized runs per revision processed a generated 30-minute stereo 48 kHz, 16-bit CAF with 86,400,000 frames. Both builds decoded the WAV and verified every output sample. Times are medians with ranges in brackets. This workload covers reading and processing a file of that length. The live capture CPU, memory and finalization baseline below remains unverified for this revision, as does compressed-codec throughput.

| Phase | Reviewed head | Corrected build |
| --- | ---: | ---: |
| Waveform, seconds | 0.434 [0.415–0.474] | 0.417 [0.405–0.453] |
| Native WAV export and verification, seconds | 0.423 [0.326–0.550] | 0.399 [0.396–0.465] |
| Footprint after WAV verification, MiB | 3.594 [3.563–3.672] | 3.438 [3.391–3.501] |

## Phase C.2.1 historical qualification

Qualified on 16 December 2026 on an Apple M5 with 16 GB, macOS 27.2 and Xcode 27.2, against baseline `f1066b8`. The work is on branch `phase-c2-1-recording-lifecycle`.

Evidence labels used below:

- **Automated**: covered by an XCTest or by `Tools/recovery-matrix.sh`.
- **Live**: done by hand in the signed Release app with real Core Audio capture.
- **Measured**: numbers recorded on this Mac.
- **Unverified**: not exercised. Treat as unknown.

## Result

Every tested recording of the generated signal matched it sample for sample. Every simulated crash in this pass recovered without losing or overwriting a recording. CPU, memory and conversion speed matched the baseline within run-to-run variation. The independent review subsequently identified the two regressions reproduced in Phase C.2.2. The unverified items under [Before release](#before-release) remain.

| Check | Result |
| --- | --- |
| Debug and Release builds, signed | Succeed with no compiler warnings |
| Full suite, Debug, system volume | 95 tests: 91 passed, 0 failed, 4 skipped |
| Full suite, Debug, case-insensitive and case-sensitive APFS images | Same result on each |
| Full suite, Release, case-insensitive image | Same result |
| Baseline suite, system volume | 77 tests: 73 passed, 0 failed, 4 skipped |
| Recovery matrix | 30 of 30 on each image |

The four skips are opt-in tests: two screenshot renderers, the GUI profile and the throughput benchmark. The last two were run separately for the measurements below.

## Why a normally stopped recording was marked incomplete

`CaptureEngine.finalize` used one test, "were there any errors?", to choose both the status and the file name. A backward step in the source's sample time is recorded as an error, so a recording that was stopped normally and whose file verified still became `.incomplete.caf`.

Three existing manifests on this Mac show exactly this: two sample-time jumps each, no dropped frames and no other error. It was reproduced live with a source that stops and restarts its audio engine. That recording had 7 discontinuities and no drops, and all four bursts of sound in it were bit-exact.

The manifest now answers these questions separately:

| Question | Where |
| --- | --- |
| Did the recording end normally? | `termination`: `user` or `interrupted` |
| Is the file closed and verified? | `containerFinalized` |
| Was capture intact? | `status`, `errors`, `warnings` and the capture counters, unchanged |
| Was the conversion exact? | The rendition's verification record |
| Were the annotations saved? | Autosave state and its error, shown in the inspector |

A recording that ended normally and has a verified file, but has capture errors or warnings, gets a clean name and is shown as **Complete with warnings**. The raw status stays `incomplete` where it was, and the errors are still listed. A recording ended by sleep, an invalidated stream or a failed write remains **Incomplete**.

## Naming and delivery

- A title you type is used as the file name, without a date. Untitled recordings keep a timestamp. A date can be turned on in Settings.
- A typed audio extension is replaced by the real one. A number is added only when an unrelated file already has the name.
- The output format and "Delete original" choices can be changed for one recording. The delete choice resets afterwards.
- Completion and Reveal in Finder prefer the verified delivery. Playback, Trim and Convert use the canonical file, as described in Phase C.2.2 above.

Delivery always runs in this order:

1. Finalize and verify the CAF.
2. Convert to a hidden staging file, decode it, and compare every sample.
3. Write a journal with the session, both file identities and the cleanup choice.
4. Publish with an exclusive rename, which cannot overwrite.
5. Save the metadata. If the original is to be deleted, the same write makes the delivery the main file.
6. Recheck the original's identity, move it to the Trash, record that, and remove the journal.

Recovery after a crash attaches a published file but never deletes an original.

## Trim and replacement

Replacement keeps the session: its ID, creation date, notes, favorite, tags and in-range markers with their IDs. The old audio and metadata go to `Replaced Originals` or the Trash.

Replacing a file with the **same name and format** is now implemented. The journal records the original being displaced, the original moves into the archive, and the trimmed file then takes the name by exclusive rename. If the process dies between those steps, the next scan puts the original back. If an unrelated file has taken the name meanwhile, recovery leaves both files alone, keeps the journal and reports the conflict.

## Corrections made to the supplied package

The package was applied without altering its anchors. It did not compile, and review and testing found more problems. All are fixed.

| Problem | Correction |
| --- | --- |
| Four compile errors in `AudioProcessingViews.swift` | Fixed |
| Same-name replacement added a number to the name | Journaled displacement, described above |
| A pending note could overwrite the file reference written by delivery, or be lost | Autosave merges edits into the latest metadata under a lock |
| Simultaneous library scans could recover one journal twice | Recovery is serialized and idempotent |
| A scan during delivery could show a duplicate or a false warning | Active deliveries are recognized |
| Starting a recording as a file was being published could repeat the delivery | The published result is kept |
| Quitting during a conversion abandoned it silently | VoxTap offers Finish and Quit, Quit Now or Cancel |
| Quitting while recording skipped the delivery | Delivery finishes before the app exits |
| Saving metadata again moved its dates back by up to 2 ms (also in the baseline) | Dates are now stable |
| The next file name preview kept the previous recording's time (also in the baseline) | Uses the current time when idle |

`VTCapture.c`, the ring, `PCMWriter`, metering, the codec layer and sample conversion are unchanged. There is no new gain, normalization, resampling, dither or dependency.

## Crash recovery matrix

**Automated.** `Tools/recovery-matrix.sh <disposable folder>` builds the app's own sources and kills the process with `SIGKILL` at each boundary. A new process then scans the folder twice. It checks for a single library entry, no leftover journal, exact audio, intact annotations, date and marker IDs, an untouched unrelated file, a recoverable original, and no change on the second scan.

| Killed | Keep original | Delete original |
| --- | --- | --- |
| Before conversion | CAF | CAF |
| During conversion | CAF | CAF |
| After verification | CAF | CAF |
| After writing the journal | CAF | CAF |
| After publication, before metadata | CAF, delivery attached | CAF, delivery attached |
| After metadata, before cleanup | CAF, delivery attached | Delivery is the main file, CAF kept as a version |
| After moving the original to the Trash | Not applicable | Delivery, CAF in Trash |
| After recording cleanup | CAF, delivery attached | Delivery, CAF in Trash |
| Not killed | CAF, delivery attached | Delivery, CAF in Trash |

| Replacement killed | Same name | Different name |
| --- | --- | --- |
| During conversion | Original | Original |
| After writing the journal | Original | Original |
| After displacing the original | Original put back | Not applicable |
| After publication | Trimmed, original archived | Trimmed, original archived |
| After saving metadata | Trimmed, original archived | Trimmed, original archived |
| After archiving | Trimmed, original archived | Trimmed, original archived |
| Not killed | Trimmed, original archived | Trimmed, original archived |

**Live:** the Release app was also opened on a folder whose replacement had been killed just after the original was displaced. It restored the original and showed one entry for it.

Also **automated**: a failed conversion, concurrent scans, pending autosaves, an active player on the original, repeated and colliding deliveries, and a recording starting around publication.

## Deterministic audio

**Live**, unless noted. The comparison program is independent of VoxTap and recomputes every expected sample from the generator's frame number.

| Recording | Frames | Mismatched samples |
| --- | ---: | ---: |
| 6 channels, 48 kHz, CAF and FLAC 24-bit, original kept | 913,920 | 0 |
| ALAC 24-bit, original deleted | 254,464 | 0 |
| Trim from completion, same name and format | 254,459 | 0 |
| Second trim from the library, converted to WAV 24-bit | 235,782 | 0 |
| Intermittent source, 44.1 kHz stereo, CAF and WAV 24-bit | 619,996 in four bursts | 0 |
| FLAC 16-bit, original deleted, app quit while recording | 280,576 | 0 |
| Thirteen native captures made during profiling | about 1,556,000 each | 0 |

The 16-bit file was compared with a separate implementation of the documented rounding rule. The profiling captures were made in the test host, six by the baseline and seven by the revised build.

A fourteenth profiling capture, made by the baseline, contained only silence and was discarded. The system log shows why: the test player's audio engine stopped itself about 0.1 s after starting because its output configuration changed, so it played nothing. The recording was an accurate record of a silent source. The player does not restart itself, so check for this when a deterministic run comes back silent.

## Other live checks

| Check | Result |
| --- | --- |
| Spotify, four recordings in native WAV and WAV 24-bit, 9 to 23 s, one across a track change | Complete, no discontinuities or drops |
| Very short recording, 0.24 s, FLAC 16-bit | Complete |
| Digital silence, 163,840 frames, CAF | Complete with warnings, no capture errors |
| Reveal in Finder | Selected the right file |
| Library playback, muted | Plays and seeks; sound was not listened to |
| Marker positions, creation date and waveform after two replacements | Correct |

## Performance

**Measured.** Both builds were signed Release builds run in the same test host, with the same source at 44.1 kHz stereo and a 120 Hz display. The table uses six baseline and seven revised runs, interleaved. Values are medians, with the range in brackets. CPU is a percentage of one core.

| Phase | Baseline | Revised |
| --- | ---: | ---: |
| Idle, window open | 2.00 [1.72–4.72] | 1.88 [0.56–2.20] |
| Idle, window closed | 1.43 [1.26–4.47] | 0.46 [0.41–1.47] |
| Recording, window visible | 15.44 [15.24–17.04] | 15.72 [13.04–15.95] |
| Recording, window occluded | 3.64 [1.85–5.32] | 3.77 [2.50–8.11] |
| Recording, window minimized | 2.93 [1.95–3.29] | 2.92 [1.66–3.24] |
| Recording, window closed | 2.86 [1.81–3.33] | 2.75 [1.76–3.16] |
| Physical footprint, median, MiB | 67.4 [67.2–74.4] | 69.0 [65.7–75.3] |
| Physical footprint, peak, MiB | 81.9 [79.5–133.0] | 80.9 [79.7–91.5] |
| Finalization latency, ms | 97 [89–106] | 82 [75–116] |
| Dropped frames, all runs | 0 | 0 |
| Timestamp discontinuities, all runs | 0 | 0 |

The Mac was in use during these runs. The test checks the window's state, and five of the thirteen runs failed one or more of those checks: two baseline and three revised. Three phases measured in the wrong window state are excluded: one visible phase from each build and one occluded phase from the revised build. Footprint was sampled in all but the first run of each build and covers the whole test process.

No regression was found. The ranges overlap in every row, so the lower idle and finalization figures are not claimed as improvements.

Conversion plus full verification of a 10-minute stereo 48 kHz recording. Medians of four measurements:

| Conversion | Baseline | Revised |
| --- | ---: | ---: |
| CAF to native WAV | 0.20 s | 0.21 s |
| CAF to WAV 24-bit | 0.26 s | 0.27 s |
| CAF to FLAC 24-bit | 2.99 s | 3.00 s |
| CAF to FLAC 16-bit | 2.44 s | 2.45 s |
| CAF to ALAC 24-bit | 2.37 s | 2.39 s |
| Trim half and convert to FLAC 24-bit | 1.49 s | 1.50 s |

Peak footprint during conversion was 46 MiB in the baseline and 47 MiB in the revised build.

## The export-collision test failure

This was a fault in the test. `testFailuresCancellationAndCollisionsPreserveSourceAndLeaveNoPartialOutput` assumed that `Clip.wav` and `clip.wav` always collide. The unchanged baseline passes on the normal volume and fails on a case-sensitive one with "did not throw". The corrected test checks the volume's behavior and passes on both.

FLAC and ALAC encoding are available on this Mac. The 13 earlier failures described in `AUDIO-VISUALIZATION.md` were mainly unavailable codecs in a restricted run, and none of them occurred here.

A waveform test was also intermittent: in 25 runs it failed 3 times on the baseline and once on the revised build. The waveform display may skip work when it exceeds its 2 ms budget. The test now accepts a gap only when that skip was counted. Recorded audio is not involved.

## Limitations

- Killing a process does not simulate a power failure. There is no added `fsync` guarantee.
- An interrupted conversion is not resumed. The CAF remains and can be converted from the library. Its hidden partial file is removed by a later cleanup once it is an hour old.
- File identity checks do not detect another program editing a file in place.
- macOS's FLAC encoder rejects recordings shorter than 4,608 frames. The CAF is kept.
- An empty `Replaced Originals` folder can remain.
- After a multichannel recording, the recorder's storage estimate returns to a stereo assumption. The baseline does the same.

## Before release

Unverified, in order of importance:

1. Live interruption by sleep, device removal or a format change. The sleep and invalidated-stream paths are covered by automated tests only.
2. Discord. Only Spotify was used as an ordinary app.
3. The quit dialog shown during a conversion.
4. A long recording with the revised build. The longest live one here was about 35 seconds.
5. Renaming inside the trim sheet, and dragging a selection on the waveform. Renaming is covered by automated tests.
6. External or network volumes, audible playback quality, VoiceOver, and older macOS versions.
7. Distribution signing and notarization, which were outside this phase.
