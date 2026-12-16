# VoxTap production hardening

## Findings and corrections

- The original callback context was a session ring pointer. Closing its atomic gate prevents new ring work, and waiting for an admitted callback protects the sample copy. A callback delayed before its first atomic operation would still touch the ring’s gate after reclamation if HAL delivered it late. The registration now passes a never-reused generation value. The only object any unadmitted callback can touch is a process-lifetime atomic slot. A successful acquire CAS is required before it can borrow the ring.
- Unregistration failure originally retained one heap context per failed recording and allowed further attempts. Unresolved destruction now requires a restart. If a borrower has yet to leave the slot or producer gate after the quiescence deadline, the engine retains one bounded ring allocation, closes the writer without draining a moving tail, and marks accounting unstable. The restart requirement is shown separately from the last session result, so clearing the result cannot re-enable Start.
- Frame loss could be reported as both an overrun and an unconfirmed writer frame. Producer rejection, accepted but undrained frames, dequeued frames without a successful write, and frames actually stored in the CAF now have distinct counts. A partial write can have written bytes even when its status is an error. A closed partial file is inspected before reporting the number of readable frames.
- File publication now uses an exclusive same-directory rename. Finalization reopens the CAF to verify its format, type, packet count, data byte count, readable tail, and file extent. A sidecar error is shown independently of audio completeness. The UI can export the diagnostics to another destination.
- The app delegate owns the controller for the process lifetime. Windows and the menu bar observe it. Live updates coalesce into a single pending main-queue delivery. Sleep and wake notifications stop any active session. Normal app quit requests a stop and waits for finalization.
- A native route is checked against the selected process destinations, the original stream object and the original device’s nominal rate. A HAL tap format notification ends the session, even if the format switches back before inspection. The existing format poll covers listener installation failures and observed changes on the aggregate. Listener closures carry the originating session ID.

## Resource ownership and failure boundaries

| Resource | Creation point and owner | Borrowers and lifetime | Reclamation and failure behavior |
| --- | --- | --- | --- |
| Session and stop request | `CaptureEngine.start` reserves one request under a lock. A serial control queue owns the session. | The request retains the ring for immediate Stop even while `AudioDeviceStart` runs. The UI receives value snapshots. | One finish transition per session. Invalid or stale callbacks and listeners cannot control a later session. |
| Selected process IDs | The registry resolves the PID and Core Audio object before tap creation. | The capture keeps the original process scope until Stop. The control queue revalidates its members. | Target disappearance ends capture. A replacement process or new helper needs a new selection and Start. |
| Process tap and aggregate | `ProcessTap.create` records each acquired ID immediately. | The IOProc, control queue, and format listener borrow properties from the HAL objects. | After closing admission and quiescing, unregister the IOProc and request aggregate and tap destruction. Report each failed destruction and block new sessions. The SDK says aggregate destruction may complete asynchronously. |
| Callback token and static slot | `ProcessTap.register` binds a strongly owned `CaptureBuffer` before giving HAL the token. | Before entry HAL has only the token value. An admitted callback owns a lease through the slot’s active bit. | Invalidate the token and wait for the acquired lease to clear before reclaiming the ring. Delayed calls with obsolete tokens only touch the static slot. Never reuse a token. |
| Ring samples and packet descriptors | `CaptureBuffer` preallocates both rings and touches their pages before callback entry. | The C producer writes one packet. The Swift writer consumes one packet at a time. The request can close admission. The control queue reads atomic snapshots. | Reclaim after the HAL lease, direct producer gate and writer have ended. A timed-out borrower retains the ring until process exit. The engine makes no attempt to publish the unconfirmed tail as verified audio. |
| Format listener and control timer | Installed on the serial capture control queue. | The listener’s session identifier fences off already-dispatched callbacks. The timer checks health and sends coalesced telemetry. | Cancel the timer and remove the listener. Report removal failures. The listener has a weak engine reference. |
| CAF handle, writer timer and scratch | `PCMWriter` opens an exclusive in-progress CAF and owns one scratch buffer. | The writer queue owns all I/O after initialization. Snapshot locking is outside the real-time callback. | Cancel the timer, drain when stable, and close once. Preserve a partial file after a write, close or rename failure. Reopen in a separate scoped verification handle. |
| Final CAF and JSON sidecar | Finalization builds sibling names with a session UUID. | Once published, they are local user data. | Publish with an exclusive rename. A failed sidecar write does not change the CAF’s health. A diagnostic export through the save panel follows the user’s chosen destination. |

An emergency teardown in `ProcessTap` closes admission if a host releases its engine without normal finalization. This protects memory and stops callback writes. The ordinary quit path remains responsible for draining and publishing the file. Process termination, a kernel stall within a synchronous HAL call, or forced quit can still leave an in-progress artifact.

## C11 publication and callback lifetime

The slot is an atomic generation and flag word. Registration claims an empty slot, writes the ring pointer, then release-publishes a new token. The callback acquires the matching open token and sets its active bit in one CAS. If Stop wins, the CAS fails before the callback reads the pointer. If the callback wins, the close operation preserves the active bit. After use, the callback clears the bit with release ordering. Detach acquires that transition before clearing the pointer and making the slot available. A suspended callback before CAS can resume after a later session binds, compare its obsolete generation, and return without a dereference. A callback suspended after CAS keeps the slot alive until it leaves. The ring’s separate active/closed gate handles immediate Stop before a queued HAL close and gives the direct C test entry point the same ring admission semantics.

The SDK and Apple documentation describe `AudioDeviceStop` as stopping I/O and `AudioDeviceDestroyIOProcID` as destroying the registration. They do not explicitly specify a fence for a function invocation delayed before its first instruction. Ring reclamation therefore depends on VoxTap’s own admission and lease protocol. Stop is balanced only after the engine has attempted to start an actual IOProc. A failed stop can still be followed by successful unregistration. Failed unregistration or object destruction remains visible and requires a restart. [AudioDeviceStop](https://developer.apple.com/documentation/coreaudio/audiodevicestop(_:_:)) · [AudioDeviceDestroyIOProcID](https://developer.apple.com/documentation/coreaudio/audiodevicedestroyioprocid(_:_:))

The producer writes PCM and packet metadata, then release-publishes the packet cursor. The consumer acquires that cursor, copies the packet and every sample, and release-publishes both completed read cursors. The producer acquires both before reuse. A sample slot can be reclaimed once its copy completes, and metadata has its own reuse boundary. Cursor arithmetic is monotonic within the supported session length. Multiplication is bounded by admitted packet size, format width, channel limits, 64-bit allocation arithmetic and the 128 MiB application sample allocation limit. Float32, Float64 and signed packed integer PCM are copied as bytes. The tap supplies the declared `AudioBufferList` storage, and packet shape validates plane count, stride, channel count, byte count and non-null data.

C11 compile-time assertions require lock-free atomics on the arm64 build. The optimized callback uses AArch64 acquire CAS and release clear instructions. Its only PCM work is bounded copying. It has no Swift code, locks, allocations, I/O, logging or scheduling calls. `volatile` is used only to touch pages during preallocation. Live stats come from individually atomic counters and can be momentarily out of phase. Stable final reconciliation occurs after admission closes, the producer exits and the writer finishes. Overlapping HAL entry is treated as evidence of an unsupported producer, with unknown lost frame count. The flag is evidence of overlap, not a count of all simultaneous invocations.

## Completeness and clocks

On a quiesced recording, the manifest accounts for countable audio using these invariants.

```
valid frames received = frames accepted + producer-rejected frames
frames accepted       = frames dequeued + frames still queued
frames dequeued       = frames confirmed by writes + dequeued unconfirmed frames
accepted unconfirmed  = frames still queued + dequeued unconfirmed frames
complete CAF frames   = frames confirmed by writes
complete CAF bytes    = complete CAF frames × packed bytes per frame
```

Producer-rejected frames are the value reported as ring drops. Oversized packets, sample-ring-full events, and metadata-ring-full events are separate and mutually exclusive, in that priority order. Malformed and empty callbacks have separate event counts. Their missing duration cannot be inferred from buffer layout alone. A failed write with unreported partial success can still contribute to CAF readback, while the write acknowledgement stays unconfirmed. A provisional snapshot after a quiescence timeout does not assert these equalities.

Complete requires successful capture, file close, CAF verification and file publication, without known loss, invalid layout, a known route/format change or an unexplained discontinuity. A session can have complete storage with limited timestamp evidence. A valid sample timestamp is checked against the previous valid start plus frame count, within half a frame. Forward gaps, repeated or backward sample positions, missing or unusable sample times, and repeated or backward host clocks have separate diagnostics. An empty or invalid callback breaks adjacency. IEEE-754 positions at or beyond the threshold for sub-frame precision are not treated as verified timing. File duration comes from stored frames when verified. Wall capture, start and finalization intervals use `ContinuousClock`, with civil timestamps retained for human reference.

The optional host/sample clock difference uses paired endpoints over at least ten seconds and requires continuous usable timing evidence. It is an observation in parts per million using the HAL clock relationship, which can include IO scheduling and route behavior. It is not a calibration or a reason to insert, discard or resample data. Complete local storage and bit-exact synthetic verification say nothing about whether a remote application received its original network stream. [AudioTimeStamp and validity flags](https://developer.apple.com/documentation/CoreAudioTypes/AudioTimeStamp)

The nominal sample ring spans ten seconds. Metadata capacity is `sampleCapacity / 32 + 32` packets, so sustained short packets can exhaust it earlier. The effective duration is an estimate based on observed accepted packet sizes. Two capacity limits and high-water marks, along with maximum delay from valid HAL host timestamp to writer dequeue, are in the manifest. The 25 ms writer timer remains in place. It drains outside the callback and the measured short live run did not justify a new wake mechanism.

CAF readback inspects properties and one tail packet. It avoids reading the complete file during normal finalization. `verify-progress` streams the full synthetic capture and checks exact sample bits with unique second markers. A crash or interrupted close can leave a CAF whose declared audio size is unknown. Use a copy for analysis. There is no repair routine, archive checksum, recorder library or automatic resumption. [Audio File properties](https://developer.apple.com/documentation/audiotoolbox/1576499-audio-file-properties) · [CAF format specification](https://developer.apple.com/library/archive/documentation/MusicAudio/Reference/CAFSpec/CAF_spec/CAF_spec.html)

## Reproduce the verification

Commands assume Apple Silicon and Xcode 27.2. The deployment target remains 14.2. Tests on another runtime are separate qualification.

```sh
build_dir=$(mktemp -d /tmp/voxtap-xcode.XXXXXX)
for configuration in Debug Release; do
  xcodebuild -project voxtap.xcodeproj -scheme voxtap -configuration "$configuration" \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
    CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES test
done

xcodebuild -project voxtap.xcodeproj -scheme voxtap -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
  CODE_SIGNING_ALLOWED=NO build
```

The managed shell may block `testmanagerd`. For Debug, build with `build-for-testing`, then use the direct runner documented in the README. The Release testability override above is for the test configuration. Normal Release builds use the project’s production settings.

```sh
xcrun clang -O2 -g -std=c11 -D_DARWIN_C_SOURCE -DVT_STRESS_HOOK \
  -Wall -Wextra -Werror -I voxtap/Capture \
  Tools/RingStress.c voxtap/Capture/VTCapture.c -o /tmp/voxtap-ring-stress
/tmp/voxtap-ring-stress
/tmp/voxtap-ring-stress 174 400000 0 509 47 2 62 600 4 1
/tmp/voxtap-ring-stress 191 400000 0 1024 47 1 1 1600 4 0
/tmp/voxtap-ring-stress 99271 0 8 8191 192 1 208 300 2 1

for sanitizer in address,undefined thread; do
  xcrun clang -O1 -g -std=c11 -D_DARWIN_C_SOURCE -DVT_STRESS_HOOK \
    -fsanitize="$sanitizer" -fno-omit-frame-pointer -I voxtap/Capture \
    Tools/RingStress.c voxtap/Capture/VTCapture.c -o /tmp/voxtap-ring-sanitized
  ASAN_OPTIONS=halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1 TSAN_OPTIONS=halt_on_error=1 \
    /tmp/voxtap-ring-sanitized 42 150000 0 127 32 1 48 400 4 0
  ASAN_OPTIONS=halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1 TSAN_OPTIONS=halt_on_error=1 \
    /tmp/voxtap-ring-sanitized 174 150000 0 509 47 2 62 600 4 1
  ASAN_OPTIONS=halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1 TSAN_OPTIONS=halt_on_error=1 \
    /tmp/voxtap-ring-sanitized 191 150000 0 1024 47 1 1 1600 4 0
done
```

The stress arguments are seed, iteration limit, time limit per round in seconds, sample capacity, admitted packet limit, generated packet minimum and maximum, maximum randomized writer delay in microseconds, rounds, and planar flag. A zero time or iteration limit disables that limit. Odd-numbered rounds also close the ring during production. The executable checks both channels of every accepted packet, timestamp metadata, an independent producer/consumer sequence digest, and counter identities. Each instrumented invocation additionally forces 384 callbacks to pause before admission, after HAL admission, or after the ring producer acquired its gate while another thread tears down the registration. The hook is compiled out of the app.

```sh
# Terminal running in the logged-in macOS audio session
Tools/live-soak.sh 60 overlap
Tools/live-soak.sh 300 active
Tools/live-soak.sh 20 silent
Tools/live-soak.sh 20 idle

# Longer qualification in a disposable location with enough free space
Tools/live-soak.sh 1800 active /path/to/new-30-minute-run
Tools/live-soak.sh 28800 active /path/to/new-8-hour-run
```

The headless runner compiles optimized production sources, resolves only the sibling signal generator by executable path and PID, and stops the test processes on exit. The numbered signal changes every second and uses a distinct seed for the interfering player. The verifier distinguishes missing alignment evidence from mismatches and reports leading coverage gaps and the verified frame count. Reserve roughly 11.1 GB for eight hours of stereo Float32 at 48 kHz. The tool checks available space before recording and writes to a new destination. The managed shell can return no default audio device even on a Mac with working Core Audio outside that shell.

The headless sampler uses process CPU-time deltas divided by monotonic wall time, one-second intervals for peak and approximate p95, task RSS and physical footprint, thread count and context-switch counters. Finalization timing and queue occupancy come from the session manifest. These are process-wide headless readings, not app-window measurements or HAL daemon CPU. To profile the GUI, run the Release app, start only the development generator, and sample the app PID with Activity Monitor or Instruments. Repeat idle, window open, window closed, silence and active cases with the same route and duration. Keep the GUI run’s JSON sidecar and Instruments trace with the results.

## Results and outstanding qualification

### Build, concurrency and storage

The pre-change Debug and Release builds passed on macOS 27.2.1 and Xcode 27.2. The existing 13 tests passed before modifications. The final native Debug and Release test runs each passed all 28 tests, including the original 1,000-session exercise (0.534 seconds in Debug and 0.525 seconds in Release on this machine). The optimized Release executable is 981,064 bytes. The initial Release test build found the test target still included Intel. Pinning the test target to arm64 fixed the mismatch with the product architecture.

The final optimized stress runs executed 132,448,941 producer attempts, including two 8-second timed rounds. They verified 443,486,235 accepted stereo frames with no unexpected loss, disorder, stale metadata or sample mismatch. Rejections were deliberately forced by sample capacity, metadata capacity and the packet-size limit and reconciled exactly. The combined AddressSanitizer/UndefinedBehaviorSanitizer build and the separate ThreadSanitizer build each passed 1.8 million producer attempts across the three seeds. The forced pre-admission, post-admission and in-copy delays also passed in these builds. Sanitizer numbers are verification results.

The XCTest suite verifies the control plane with synthetic HAL acquisition, stop and destroy failures. It also injects ring allocation, file creation, partial write, disk-full status, close, rename and manifest failures. Tests cover output-folder removal, exclusive publication, delayed and stale format notifications, device/route interruption, sleep injection, short and excessive writer backlog, and a Unicode CAF path with a sparse logical payload above 4 GiB. The sparse test validates large offsets and detects a truncated tail. It does not establish uninterrupted disk throughput for a continuously written multi-gigabyte file.

### Live results and performance

These are new measurements on an Apple M5 MacBook Pro running macOS 27.2.1, using optimized production engine sources in a headless runner and the default 48 kHz stereo Float32 route. The original prototype’s 44.1 kHz results are historical.

| Run | Stored frames | Source verification | CPU mean / p95 / peak, one core | Peak sampled RSS / physical footprint | Finalization |
| --- | ---: | --- | --- | --- | ---: |
| 60 seconds, overlapping players | 2,880,512 | 2,859,624 aligned, 99.27% coverage, 0 mismatched samples | 0.94% / 1.12% / 1.26% | 20.45 / 8.99 MiB | 18.1 ms |
| 5 minutes, active | 14,400,512 | 14,362,240 aligned, 99.73% coverage, 0 mismatched samples | 0.99% / 1.25% / 1.38% | 20.39 / 8.94 MiB | 30.1 ms |
| 20 seconds, silent | 960,512 | All stored frames contained zero samples | 1.00% / 1.15% / 1.17% | 20.41 / 9.00 MiB | 17.0 ms |
| 20 seconds, idle headless tool | — | No capture initialized | 0.019% / 0.027% / 0.028% | 6.13 / 2.09 MiB | — |

The live recordings had no countable drops, invalid layouts, marker spacing errors or HAL sample-time gaps. Both active recordings had no unverified trailing frames. Leading frames before the first usable marker were 20,888 and 38,272. The five-minute run wrote 115,204,096 PCM bytes at about 384 kB/s, with a 1,536-frame sample high-water mark, three queued packet slots at peak, and maximum host-to-dequeue delay of 41.6 ms. The sampled physical footprint started at 8.83 MiB and ended at 8.88 MiB. Peak sampled thread counts were eight during overlap, seven in the five-minute and silent runs, and four in the idle tool. The five-minute sample interval recorded 105,229 process context switches.

The five-minute CAF was verified separately after the script was updated during its run and the shell stopped before launching the analyzer. The rebuilt 60-second run completed through the full script. The headless idle result measures the runner, including its sampler. It does not measure the SwiftUI app at idle.



| Priority | Status | Remaining qualification |
| --- | --- | --- |
| P0 | Verified within the tested scope | No observed ownership corruption or silent locally countable loss in the tested ring schedules and live source. Long-duration qualification and third-party routes remain separate gates. |
| P1 | Implemented, partially verified | Exercise first-run grant, deny and recovery with a stable signed app identity. Cover permission revocation, window minimize/close/reopen, menu-bar Stop and actual app quit. Repeat on macOS 14.2. |
| P1 | Manual qualification | Exercise internal speakers, headphone output, Audient EVO4 if connected, explicit nondefault and multi-destination routing, 44.1/48/96 kHz where available, and relevant Discord helpers. Test actual sleep/wake and hardware disruption only when intentionally initiated. |
| P1 | Manual qualification | Run an external disposable volume disconnect and a real write-out-of-space scenario on a size-limited test volume. The automated suite uses injected I/O failures and sparse files. |
| P2 | Pending | Capture GUI measurements with the window open and closed. Run the 30-minute and 8-hour real-time gates and evaluate memory stability and failure behavior over those durations. |
| P3 | Deferred | Optional on-copy recovery, archive checksums, broader persistence tests and distribution signing/notarization workflows. |

**Personal daily use:** reasonable for supervised personal recordings on the tested OS and route, with the manifest checked after important sessions. Validate the permission and menu-bar paths on your own account before depending on it for important recordings.

**Public distribution:** hold release qualification. The runtime matrix, signed permission lifecycle, physical interruptions and extended stability gates remain open.
