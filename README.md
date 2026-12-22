# VoxTap

VoxTap is a local macOS recorder for the digital output of selected apps and Core Audio processes. It captures uncompressed linear PCM to CAF and session diagnostics to JSON, and can then deliver verified WAV, FLAC or ALAC copies and trimmed recordings without touching the capture. Get appropriate consent from participants before recording a conversation.

## Requirements and use

- Apple Silicon. The deployment target is macOS 14.2 and the project uses Xcode 27 and Swift 6. The hardening checks ran on macOS 27.2.1 with Xcode 27.2. Runtime qualification of macOS 14.2 remains open. [Apple’s Core Audio tap sample](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)
- Open `voxtap.xcodeproj`, choose the **voxtap** scheme and run it on **My Mac**. Select a source. The speaker icon indicates that the HAL reports running output. If a source has no audio process yet, play audio in it and refresh.
- Choose **All registered processes** for an app and its recognized helpers, or pick an individual process by PID. Choose an output folder if you want a destination other than `~/Movies/VoxTap`.
- Click **Start Recording**. On the first attempt macOS asks for system audio access using `NSAudioCaptureUsageDescription`. If needed, open System Settings → Privacy & Security → Screen & System Audio Recording, allow VoxTap and relaunch. Labels can vary by macOS release. The project disables App Sandbox for the direct HAL build and requests system audio access through macOS. It has no microphone or screen capture workflow. [Apple’s usage description documentation](https://developer.apple.com/documentation/bundleresources/information-property-list/nsaudiocaptureusagedescription)
- Enter an optional session name before or during recording. VoxTap previews the output filename and publishes it only after finalization. Use **Add Marker** in the recorder or menu bar. Quit waits for finalization.
- Open **Library** to search, filter, rename, favorite or review recordings. Click the waveform to seek and drag it to select a clip. WAV, FLAC, ALAC and CAF exports leave the archival CAF untouched, and every exported or converted file is decoded and compared sample by sample before it is published. The inspector also exports markers and capture diagnostics.
- Choose an **Output format** in the recorder before recording: CAF, WAV (native, 24-bit or 16-bit), FLAC (24-bit or 16-bit) or ALAC. VoxTap always captures native PCM to CAF first and converts afterwards, so a conversion problem never affects the recording. Use **Trim…** and **Convert Format…** in the completion view or the library, or select several recordings and choose **Convert N Recordings…**. Trimmed recordings are saved as new library items unless you explicitly replace the original, which then moves to the Trash or stays in `Replaced Originals`, as you choose. See [AUDIO-PROCESSING.md](AUDIO-PROCESSING.md) and [RECORDING-LIFECYCLE.md](RECORDING-LIFECYCLE.md).
- Use **VoxTap → Settings** to choose the filename convention, waveform and meter display, storage warning, playback settings, export format and the Output tab’s delivery options (default format and bit depth, automatic conversion, keeping the original CAF, FLAC compression level). Command–R starts recording, Command–Shift–R stops, and Command–Shift–M adds a marker. The menu-bar icon continues to indicate an active recording after closing the window.

## Build and test

Run these commands from the repository root. Run the app from Xcode with a stable signing identity for testing system permission across launches.

```sh
build_dir=/tmp/voxtap-derived
xcodebuild -project voxtap.xcodeproj -scheme voxtap -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project voxtap.xcodeproj -scheme voxtap \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
  CODE_SIGNING_ALLOWED=NO test
```

If a managed shell blocks `testmanagerd`, build the same test bundle and invoke Apple’s XCTest runner directly.

```sh
xcodebuild -project voxtap.xcodeproj -scheme voxtap \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" \
  CODE_SIGNING_ALLOWED=NO build-for-testing

app="$build_dir/Build/Products/Debug/voxtap.app"
xctest_bin="$(xcrun --find xctest)"
DYLD_LIBRARY_PATH="$app/Contents/MacOS" \
  "$xctest_bin" "$app/Contents/PlugIns/voxtapTests.xctest"
```

## Capture and integrity

The Core Audio registry enumerates HAL process objects and validates each selected PID and object ID before capture. It associates helpers with a running app through an enclosing bundle path or a unique matching bundle identifier. Unmatched or ambiguous processes remain individually selectable. Each tap uses a fixed set of process objects. A new helper or relaunched source needs a new recording to enter that set.

A private, unmuted process tap feeds a tap-only private aggregate device and a C IOProc. When the selected processes resolve to a single device stream, VoxTap selects that stream’s native layout. A quiet source with no reported destination uses the default output if it has one stream. If the destinations cannot resolve to one stream, VoxTap uses Core Audio’s stereo mixdown and shows that choice in telemetry and the manifest. It stops a native capture if a selected process changes to another output route. VoxTap takes the format from `kAudioTapPropertyFormat` and checks the aggregate’s input stream against it. The aggregate supplies no physical subdevice or explicit clock source and uses no sub-tap drift correction. Core Audio can mix selected processes together and can apply upstream format and routing changes before exposing PCM. This is application-level audio, including any mixing Discord has already performed.

The C IOProc copies into preallocated sample and metadata rings. It uses lock-free C11 atomics and an opaque registration token to fence off late callbacks. The writer queue passes packed PCM to AudioToolbox and interleaves planar channels by copying sample bytes. VoxTap applies no resampling, normalization, gain or encoding. The sample ring holds roughly ten seconds of PCM. Short packets can make the separately bounded metadata ring fill sooner. The manifest reports both limits and their high-water marks.

- Finalization closes admission, quiesces the callback, drains accepted PCM and verifies the closed CAF’s stored frame count and format. Complete files use `.caf`. So does a recording that you stopped yourself and whose file verified, even if capture reported gaps: it is shown as **Complete with warnings** and the manifest keeps the errors. A recording ended by a failure, sleep or a lost device uses `.incomplete.caf` when it can be verified and published. Failed writes, close failures and interrupted sessions can leave `.inprogress.caf` for inspection. [Apple’s CAF specification](https://developer.apple.com/library/archive/documentation/MusicAudio/Reference/CAFSpec/CAF_spec/CAF_spec.html)
- The manifest distinguishes source frames, ring rejections, accepted frames, writer acknowledgements and stored frames. It also reports timestamp evidence, clock observations and format or route changes. An all-zero file gets a warning because the same samples can represent silence or a zero-filled capture path. A sidecar write failure is shown separately and you can export diagnostics to another folder.
- VoxTap stops on an incompatible route, format or device change, process disconnect, or observed sleep interruption. A failed teardown that leaves uncertain ownership requires an app restart. The app does not automatically resume a recording. [Apple’s workspace notifications](https://developer.apple.com/documentation/appkit/nsworkspace)

For the recorder refinements, waveform review architecture and Phase C.1 measurements, see [PRODUCT-REFINEMENT.md](PRODUCT-REFINEMENT.md). Its qualification section lists what Phase C.1 verified on 15 December 2026, the matched standalone measurements and the remaining manual checks. Visible-waveform CPU has not yet been measured under controlled conditions. [PHASE-C.md](PHASE-C.md) records the earlier product implementation and its historical results. The callback ownership audit and sanitizer commands are in [HARDENING.md](HARDENING.md). Trimming, format conversion, the native FLAC probe, fidelity rules, Phase C.2 measurements and its verification status are in [AUDIO-PROCESSING.md](AUDIO-PROCESSING.md).

The live meter and waveform design, engineering measurements, and desktop qualification are in [AUDIO-VISUALIZATION.md](AUDIO-VISUALIZATION.md).

## Review and compact recording

Use the source search to find an application. The speaker symbol means Core Audio reports running output. Open **Process selection** if you need to scope capture to one helper. The menu bar can open the full or compact recorder while capture continues. To change waveform history, the meter display or title reuse, open Settings with Command–Comma.

In the library, click the waveform to seek, drag to select a clip, or drag a selection edge to refine it. Use the waveform controls to zoom, fit or jump between markers. Left and Right pan a focused waveform, and Space toggles playback. **Play Selection** previews the range and **Export Audio** can extract the selected frames. Notes and tag changes save automatically, with the current save state beside Notes.

## Development verification

Run these commands in a logged-in macOS session that exposes Core Audio. Each live run captures only a synthetic test player. The script prints its disposable artifact directory and stops the players at the end.

```sh
Tools/live-soak.sh 60 overlap
VOXTAP_MEASURE_WAVEFORM=1 Tools/live-soak.sh 300 active
Tools/live-soak.sh 20 silent
VOXTAP_MEASURE_WAVEFORM=1 Tools/contention-soak.sh cpu 60
```

For a GUI check, first run `Tools/live-soak.sh 60 build` and use the displayed tools directory.

```sh
tools_dir=/path/printed/as/TOOLS
"$tools_dir/voxtap-signal" play-progress 120 42173
```

Select the listed **voxtap-signal** process in VoxTap and make a short recording. Use the generator’s printed sample rate when verifying the CAF.

```sh
"$tools_dir/voxtap-signal" verify-progress "/path/to/recording.caf" 48000 42173
```

`play`, `reference` and `verify` also remain available for the legacy five-second tone, silence and impulse pattern. The continuous verifier uses uniquely numbered second markers to report exact aligned matches, the unverified portions and any marker or sample errors.

## Manual checks on your Mac

| Scenario | Check |
| --- | --- |
| Allow and deny access | Deny on a first run, check the UI and manifest, then enable system audio access, reopen VoxTap and try the deterministic test. Verify macOS asks only for system audio access. |
| Process isolation | Play the generator alongside a second app. Capture only the generator, confirm both sources remain audible and run the verifier on the CAF. Then check Discord’s application entry and any listed helper PIDs. |
| Quiet and idle targets | Record both the generator’s quiet section and a target that stops playing without exiting. Compare zero samples, target output status, elapsed audio and any empty callbacks. |
| Target exit and relaunch | End the generator during recording. Check for an incomplete file and a new PID after relaunch. Start a fresh recording. |
| Route, format and sleep | Switch output devices and change the sample rate in Audio MIDI Setup during capture. Inspect diagnostics for device and format changes. Manually put the Mac to sleep and verify an incomplete session when the sleep notification is delivered before suspension. |
| Window and app lifecycle | Minimize and close the window during recording. Stop from the menu bar, reopen the window and verify the CAF. Try rapid repeated clicks, repeated recordings and quit during capture. |
| Storage failures | Use a disposable, size-limited volume to test an unwritable destination and a full disk during recording. Check the file suffix, finalization status and frame counts. |
| Visible waveform cost | Profile the Phase C and Phase C.1 Release bundles with the recorder unobscured on an idle desktop, using `Tools/StandaloneProfile.swift`. Collect stacks with `sample` in a separate recording, because sampling can interrupt the HAL I/O thread. |
| Live performance | Run Release with Instruments’ Time Profiler and Allocations for 30 minutes, then 8 hours. Record hardware, format, elapsed time and whether the window was open. Inspect drops, high-water mark and timestamp gaps. Repeat on macOS 14.2 before claiming deployment coverage. |

Speech recognition, participant isolation, microphone recording, destructive in-place editing, cut and splice editing, effects, normalization, lossy formats, automatic recording, cloud features and commercial distribution are outside this milestone.
