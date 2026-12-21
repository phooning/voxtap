import AppKit
import AudioToolbox
import SwiftUI
import AVFoundation
import Foundation
import XCTest
@testable import voxtap

private func temporaryFixture() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("VoxTap-C-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

private func floatFormat(rate: Double = 48_000) throws -> NativePCM {
    try NativePCM(AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
        mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0))
}

private func fixtureCAF(_ url: URL, _ data: [Float], sampleRate: Double = 48_000) throws {
    var pcm = try floatFormat(rate: sampleRate).asbd
    var file: AudioFileID?
    try HAL.check(AudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &pcm, [], &file), "Create test CAF")
    let handle = try XCTUnwrap(file)
    defer { AudioFileClose(handle) }
    var count = UInt32(data.count / 2)
    try data.withUnsafeBytes {
        try HAL.check(AudioFileWritePackets(handle, false, UInt32($0.count), nil, 0, &count, $0.baseAddress!),
                      "Write test CAF")
    }
    XCTAssertEqual(Int(count), data.count / 2)
}

private func pcmBytes(_ url: URL) throws -> (NativePCM, UInt64, Data) {
    let source = try PCMSource(url)
    let extent = Int(source.frames) * source.format.frameBytes
    let scratch = UnsafeMutableRawPointer.allocate(byteCount: extent, alignment: 16)
    defer { scratch.deallocate() }
    _ = try source.read(from: 0, count: Int(source.frames), into: scratch)
    return (source.format, source.frames, Data(bytes: scratch, count: extent))
}

final class SessionProductTests: XCTestCase {
    func testNamingPreservesInternationalTitlesAndContainsPathCharacters() throws {
        let date = Date(timeIntervalSince1970: 0)
        let naming = SessionNaming(order: .dateFirst, includeSource: false, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(naming.filename("", source: "Discord", date: date), "1970-01-01_00-00-00 — Discord.caf")
        let title = "  ../ Gepräch / bản ghi \\ 👩‍💻 :\n x \u{202e}"
        let filename = naming.filename(title, source: "Discord", date: date)
        XCTAssertTrue(filename.contains("Gepräch bản ghi 👩‍💻"))
        XCTAssertFalse(filename.contains("/"))
        XCTAssertFalse(filename.contains("\\"))
        XCTAssertFalse(filename.contains("\u{202e}"))
        XCTAssertEqual(SessionNaming.sanitize("...."), "Recording")
        XCTAssertEqual(SessionNaming.sanitize("CON"), "Recording — CON")
        let composed = naming.filename("Tu\u{0302}̉", source: "Sample", date: date)
        XCTAssertEqual(composed, composed.precomposedStringWithCanonicalMapping)
        let order = SessionNaming(order: .titleFirst, includeSource: true, timeZone: TimeZone(secondsFromGMT: 0)!)
        let bounded = order.filename(String(repeating: "ễ👩‍💻", count: 500), source: "Studio", date: date,
                                     suffix: " (101)", extension: ".incomplete.caf")
        XCTAssertLessThanOrEqual(bounded.decomposedStringWithCanonicalMapping.utf8.count, 240)
        XCTAssertTrue(bounded.hasSuffix(" — 1970-01-01_00-00-00 (101).incomplete.caf"))
    }

    func testC21ExplicitNamesAndOptionalDates() throws {
        let date = Date(timeIntervalSince1970: 0)
        var preferences = AppPreferences()
        XCTAssertFalse(preferences.appendRecordingDate == true)
        var naming = preferences.naming
        naming.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(naming.filename("Piano Improvisation", source: "Discord", date: date), "Piano Improvisation.caf")
        XCTAssertEqual(naming.filename("Klavier — 琴.FLAC", source: "Discord", date: date, extension: ".flac"), "Klavier — 琴.flac")
        XCTAssertEqual(naming.filename("", source: "Discord", date: date), "1970-01-01_00-00-00 — Discord.caf")
        preferences.appendRecordingDate = true
        preferences.order = SessionNaming.Order.titleFirst.rawValue
        naming = preferences.naming
        naming.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(naming.filename("Practice.wav", source: "Discord", date: date), "Practice — 1970-01-01_00-00-00.caf")
        // A missing key in persisted preferences must not enable destructive cleanup or dating.
        var legacy = preferences
        legacy.appendRecordingDate = nil
        legacy.keepOriginal = nil
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.naming.order, .titleOnly)
        XCTAssertTrue(decoded.keepsOriginal)
    }

    func testConcurrentExclusivePublicationWithCollisions() async throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let occupied = directory.appendingPathComponent("Practice.caf")
        try Data("original".utf8).write(to: occupied)
        let actual = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<12 {
                group.addTask {
                    let source = directory.appendingPathComponent("incoming-\(index).caf")
                    try Data("\(index)".utf8).write(to: source)
                    return try SessionNaming.publish(source) { number in
                        directory.appendingPathComponent(number == 1 ? "Practice.caf" : "Practice (\(number)).caf")
                    }.lastPathComponent
                }
            }
            var names = Set<String>()
            for try await name in group { names.insert(name) }
            return names
        }
        XCTAssertEqual(actual.count, 12)
        XCTAssertTrue(actual.contains("Practice (2).caf"))
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "original")

        let caseFixture = directory.appendingPathComponent("mixed.caf")
        let alternate = directory.appendingPathComponent("MIXED.caf")
        try Data("case".utf8).write(to: caseFixture)
        if FileManager.default.fileExists(atPath: alternate.path) {
            let moving = directory.appendingPathComponent("case-source.caf")
            try Data("selected".utf8).write(to: moving)
            let published = try SessionNaming.publish(moving) { number in
                directory.appendingPathComponent(number == 1 ? "MIXED.caf" : "MIXED (\(number)).caf")
            }
            XCTAssertEqual(published.lastPathComponent, "MIXED (2).caf")
        }
    }

    func testInterruptedRenameRecoversMetadataWithoutRewritingCaptureOrPCM() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let previous = SessionFiles.url(directory, id, ".caf")
        try fixtureCAF(previous, [0.25, -0.25])
        let original = try Data(contentsOf: previous)
        var item = SessionMetadata(sessionID: id, title: "Đức — rehearsal", source: "Discord")
        item.favorite = true
        item.notes = "technical practice"
        item.addMarker(frame: 0, estimated: true)
        item.markers[0].notes = "Opening"
        let journal = SessionFiles.url(directory, id, ".rename.json")
        let capture = SessionFiles.url(directory, id, ".json")
        let manifest = Data("{\"id\":\"\(id.uuidString)\",\"status\":\"complete\",\"target\":{\"name\":\"Discord\"},\"outputFilename\":\"\(previous.lastPathComponent)\",\"duration\":1}".utf8)
        try manifest.write(to: capture)
        XCTAssertThrowsError(try SessionFiles.move(previous, directory: directory, metadata: item,
            naming: SessionNaming(order: .titleOnly), fileExtension: ".caf") { throw CaptureError("Break before metadata commit.") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        // Another annotation save lands after the file move but before rename recovery.
        var stored = item
        stored.title = "Previous title"
        stored.audioFilename = previous.lastPathComponent
        let pending = try SessionFiles.read(SessionFiles.RenameJournal.self, from: journal)
        stored.audioIdentity = pending.next.audioIdentity
        stored.notes = "Saved during recovery"
        try SessionFiles.save(stored, in: directory)
        let post = try XCTUnwrap(RecordingLibrary.scan(directory).first)
        XCTAssertEqual(post.sessionID, id)
        XCTAssertEqual(post.metadata?.title, item.title)
        XCTAssertEqual(post.metadata?.notes, stored.notes)
        let recovered = try XCTUnwrap(post.metadata?.markers.first)
        let originalMarker = try XCTUnwrap(item.markers.first)
        XCTAssertEqual(recovered.id, originalMarker.id)
        XCTAssertEqual(recovered.sessionID, originalMarker.sessionID)
        XCTAssertEqual(recovered.framePosition, originalMarker.framePosition)
        XCTAssertEqual(recovered.label, originalMarker.label)
        XCTAssertEqual(recovered.notes, originalMarker.notes)
        XCTAssertEqual(recovered.estimated, originalMarker.estimated)
        XCTAssertEqual(recovered.createdAt.timeIntervalSince(originalMarker.createdAt), 0, accuracy: 0.002)
        XCTAssertTrue(post.metadata?.favorite == true)
        XCTAssertEqual(post.status, .complete)
        let moved = try XCTUnwrap(post.audio)
        XCTAssertEqual(try Data(contentsOf: moved), original)
        XCTAssertEqual(try Data(contentsOf: capture), manifest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let external = directory.appendingPathComponent("Externally renamed.caf")
        try FileManager.default.moveItem(at: moved, to: external)
        let rescanned = try XCTUnwrap(RecordingLibrary.scan(directory).first)
        XCTAssertEqual(rescanned.audio?.resolvingSymlinksInPath(), external.resolvingSymlinksInPath())
        XCTAssertEqual(rescanned.sessionID, id)
        XCTAssertTrue(rescanned.matches("discord opening") == false)
        XCTAssertTrue(rescanned.matches("discord recovery"))
    }

    func testTitleEditedDuringRecordingAndMarkerChangesPersist() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let draft = RecordingDraft(title: "Beginning", source: "Synthetic", directory: directory,
                                   naming: SessionNaming(order: .titleOnly))
        let staged = SessionFiles.url(directory, draft.id, ".inprogress.caf")
        try fixtureCAF(staged, [0.2, -0.2])
        draft.update {
            $0.title = "Đức / Köln"
            $0.addMarker(frame: 0, estimated: true)
            $0.addMarker(frame: 1, estimated: true)
        }
        let published = try draft.publish(staged, started: Date(), fileExtension: ".caf")
        XCTAssertEqual(published.lastPathComponent, "Đức Köln.caf")
        XCTAssertNil(draft.complete(audio: published, identity: RecordingIdentity.read(published)))
        let metadata = SessionFiles.url(directory, draft.id, ".user.json")
        var value = try SessionFiles.read(SessionMetadata.self, from: metadata)
        XCTAssertEqual(value.title, "Đức / Köln")
        XCTAssertEqual(value.markers.count, 2)
        value.markers[0].label = "Opening"
        value.markers[0].notes = "Retained"
        value.markers.removeLast()
        try SessionFiles.save(value, in: directory)
        let loaded = try SessionFiles.read(SessionMetadata.self, from: metadata)
        XCTAssertEqual(loaded.markers.map(\.label), ["Opening"])
        XCTAssertEqual(loaded.markers.map(\.notes), ["Retained"])
        XCTAssertTrue(loaded.markers[0].estimated)
        XCTAssertEqual(loaded.markers[0].framePosition, 0)
    }

    func testLibraryHandlesLegacyInterruptedCorruptAndMissingFiles() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = UUID()
        let incomplete = UUID()
        let pending = UUID()
        let missing = UUID()
        for (id, suffix) in [(legacy, ".caf"), (incomplete, ".incomplete.caf"), (pending, ".inprogress.caf")] {
            try Data("placeholder".utf8).write(to: SessionFiles.url(directory, id, suffix))
        }
        let manifest = SessionFiles.url(directory, legacy, ".json")
        try Data("{\"id\":\"\(legacy)\",\"target\":{\"name\":\"Studio\"},\"status\":\"complete\",\"duration\":42}".utf8).write(to: manifest)
        try Data("corrupt".utf8).write(to: SessionFiles.url(directory, pending, ".user.json"))
        try SessionFiles.save(SessionMetadata(sessionID: missing, title: "Missing", source: "Studio"), in: directory)
        try Data("unknown".utf8).write(to: directory.appendingPathComponent("Unverified.caf"))
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 5)
        XCTAssertEqual(entries.first { $0.sessionID == legacy }?.status, .complete)
        XCTAssertEqual(entries.first { $0.sessionID == legacy }?.duration, 42)
        XCTAssertEqual(entries.first { $0.sessionID == incomplete }?.status, .incomplete)
        XCTAssertEqual(entries.first { $0.sessionID == pending }?.status, .interrupted)
        XCTAssertNotNil(entries.first { $0.sessionID == pending }?.metadataWarning)
        XCTAssertEqual(entries.first { $0.sessionID == missing }?.status, .missing)
        XCTAssertEqual(entries.first { $0.sessionID == nil }?.status, .unknown)
    }
}

final class ProductPCMTests: XCTestCase {
    func testWaveformPreservesOppositePhaseSilencePartialBinsAndLongFrames() throws {
        let format = try floatFormat()
        var reducer = WaveformReducer(format: format, window: 3)
        let start: UInt64 = 3_100_000_000
        var bins: [WaveformBin] = []
        let first: [Float] = [0, 0, 1, -1]
        let second: [Float] = [-0.5, 0.75, .nan, .infinity]
        first.withUnsafeBytes {
            reducer.append($0.baseAddress!, frames: 2, at: start) { bins.append($0) }
        }
        second.withUnsafeBytes {
            reducer.append($0.baseAddress!, frames: 2, at: start + 2, timingGap: true) { bins.append($0) }
        }
        XCTAssertEqual(bins.count, 1)
        XCTAssertEqual(bins[0].combined, WaveformRange(minimum: -1, maximum: 1))
        XCTAssertEqual(bins[0].left, WaveformRange(minimum: -0.5, maximum: 1))
        XCTAssertEqual(bins[0].right, WaveformRange(minimum: -1, maximum: 0.75))
        XCTAssertTrue(bins[0].timingGap)
        XCTAssertEqual(bins[0].start, start)
        XCTAssertEqual(reducer.partial?.end, start + 4)
        XCTAssertNil(reducer.partial?.combined)
        var history = WaveformHistory(capacity: 4)
        for index in 0..<40 {
            history.append(WaveformBin(start: UInt64(index), end: UInt64(index + 1),
                                      combined: WaveformRange(minimum: 0, maximum: 0), left: nil, right: nil))
        }
        XCTAssertEqual(history.values(after: 0).map(\.start), [36, 37, 38, 39])
        XCTAssertEqual(history.values(after: 38).count, 2)
    }

    func testCacheIdentifiesChangedRecordingContentAtSamePath() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("waveform.caf")
        let cache = directory.appendingPathComponent("cache")
        let id = UUID()
        try fixtureCAF(url, [0.25, -0.25])
        let first = try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cache)
        XCTAssertEqual(first.bins.first?.combined?.peak, 0.25)
        try FileManager.default.removeItem(at: url)
        try fixtureCAF(url, [0.75, -0.75])
        let next = try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cache)
        XCTAssertEqual(next.bins.first?.combined?.peak, 0.75)
    }

    func testNativeWAVAndCAFClipKeepExactFloatBitsAndSource() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.caf")
        let data: [Float] = [0.75, -0.75, -0.0, 1.25, 0.3125, -0.3125, 1.0, -.infinity]
        try fixtureCAF(source, data)
        let before = try Data(contentsOf: source)
        let expected = Array(data[2..<6]).withUnsafeBytes { Data($0) }
        for choice: ExportFormat in [.wav, .caf] {
            let file = directory.appendingPathComponent("clip.\(choice.suffix)")
            try AudioExporter.export(source, to: file, format: choice, range: 1..<3)
            let result = try pcmBytes(file)
            XCTAssertTrue(result.0.isFloat)
            XCTAssertEqual(result.0.rate, 48_000)
            XCTAssertEqual(result.1, 2)
            XCTAssertEqual(result.2, expected)
            XCTAssertThrowsError(try AudioExporter.export(source, to: file, format: choice))
            XCTAssertEqual(try pcmBytes(file).2, expected)
        }
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func test24BitExportClipsAndRoundsAndALACDecodesIdenticalIntegerPCM() throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.caf")
        let values: [Float] = [1.3, -1.3, .nan, 0.5, 0.5 / 8_388_608, -0.5 / 8_388_608]
        try fixtureCAF(source, values)
        let expected = Data([0xff, 0xff, 0x7f, 0x00, 0x00, 0x80, 0, 0, 0, 0, 0, 0x40, 1, 0, 0, 0xff, 0xff, 0xff])
        let wav = directory.appendingPathComponent("integer.wav")
        try AudioExporter.export(source, to: wav, format: .wav24)
        XCTAssertEqual(try pcmBytes(wav).2, expected)
        let alac = directory.appendingPathComponent("integer.m4a")
        try AudioExporter.export(source, to: alac, format: .alac)
        var decoder: ExtAudioFileRef?
        try HAL.check(ExtAudioFileOpenURL(alac as CFURL, &decoder), "Open ALAC")
        let file = try XCTUnwrap(decoder)
        defer { ExtAudioFileDispose(file) }
        var pcm = try pcmBytes(wav).0.asbd
        try HAL.check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                              UInt32(MemoryLayout.size(ofValue: pcm)), &pcm), "Decode ALAC as packed PCM")
        var recovered = Data(count: expected.count)
        var count: UInt32 = 3
        try recovered.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            try HAL.check(ExtAudioFileRead(file, &count, &list), "Read ALAC samples")
        }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(recovered, expected)
    }

    func testCancellationAndInvalidRangeLeaveSourceAndOutputUntouched() async throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.caf")
        try fixtureCAF(source, [0.25, -0.25])
        let output = directory.appendingPathComponent("output.wav")
        let before = try Data(contentsOf: source)
        XCTAssertThrowsError(try AudioExporter.export(source, to: output, format: .wav, range: 0..<3))
        let task = Task.detached {
            try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav, destination: output)) { stage, fraction in
                if stage == .converting && fraction == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["source.caf"])
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    @MainActor
    func testPlaybackSeeksBoundedTimelineAndReadsCAF() async throws {
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("review.caf")
        try fixtureCAF(source, Array(repeating: 0 as Float, count: 96_000))
        let read = try AVAudioFile(forReading: source)
        XCTAssertEqual(read.length, 48_000)
        read.framePosition = 47_999
        XCTAssertEqual(read.framePosition, 47_999)
        let player = PlaybackController()
        player.load(source, duration: 1)
        player.seek(-4)
        XCTAssertEqual(player.position, 0)
        player.seek(1.4)
        XCTAssertEqual(player.position, 1)
        player.seek(0.35)
        let frame = UInt64((player.position * 48_000).rounded())
        let range: Range<UInt64> = 12_345..<23_456
        let detail = try XCTUnwrap(try WaveformAnalyzer.detail(source, range: range))
        XCTAssertEqual(detail.timeline, range)
        XCTAssertEqual(frame, 16_800)
        XCTAssertEqual(WaveformViewport.frame(at: WaveformViewport.fraction(of: frame, in: detail.timeline),
                                              in: detail.timeline), frame)
        if let output = try? HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, HAL.unknown),
           output != HAL.unknown {
            player.configure(speed: 1, volume: 0)
            player.seek(0.25)
            player.play()
            for _ in 0..<40 where player.loading { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertNil(player.error)
            XCTAssertTrue(player.playing)
            try await Task.sleep(for: .milliseconds(190))
            XCTAssertGreaterThan(player.position, 0.25)
            player.seek(0.7)
            XCTAssertEqual(player.position, 0.7, accuracy: 0.001)
            player.pause()
            XCTAssertFalse(player.playing)
        }
        player.close()
        XCTAssertEqual(player.duration, 0)
        XCTAssertFalse(player.playing)
    }
}

final class ProductVisualTests: XCTestCase {
    @MainActor
    func testRenderNativeScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOXTAP_SCREENSHOT_DIR"] else {
            throw XCTSkip("Run explicitly with VOXTAP_SCREENSHOT_DIR to render the native test windows.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let controller = AppController(recordingDirectory: fixture)
        controller.sessionName = "Conversation practice"
        await controller.refresh()
        try await render(ContentView(controller: controller), size: NSSize(width: 920, height: 606),
                         to: output.appendingPathComponent("VoxTap-Recorder.png"))
        try await render(ContentView(controller: controller).preferredColorScheme(.dark),
                         size: NSSize(width: 920, height: 606),
                         to: output.appendingPathComponent("VoxTap-Recorder-Dark.png"), appearance: .darkAqua)

        let id = UUID()
        var item = SessionMetadata(sessionID: id, title: "Conversation practice", source: "Synthetic test source")
        item.favorite = true
        item.notes = "Check the level change after the first marker."
        item.tags = ["practice", "reference"]
        item.addMarker(frame: 31_200)
        item.addMarker(frame: 92_400)
        let audio = SessionFiles.url(fixture, id, ".caf")
        var values: [Float] = []
        for frame in 0..<144_000 {
            let time = Double(frame) / 48_000
            let envelope = (frame / 4800).isMultiple(of: 6) ? 0.01 : abs(sin(6 * time) * 0.5)
            values += [Float(sin(time * 1_000) * envelope), Float(sin(time * 1_570) * envelope * 0.8)]
        }
        try fixtureCAF(audio, values)
        item.audioIdentity = RecordingIdentity.read(audio)
        item.audioFilename = audio.lastPathComponent
        try SessionFiles.save(item, in: fixture)
        try Data("{\"id\":\"\(id)\",\"target\":{\"name\":\"Synthetic test source\"},\"format\":{\"sampleRate\":48000,\"channelCount\":2,\"bitsPerChannel\":32},\"status\":\"complete\",\"duration\":3}".utf8)
            .write(to: SessionFiles.url(fixture, id, ".json"))
        let reviewController = AppController(recordingDirectory: fixture)
        reviewController.showLibrary = true
        reviewController.setWindowVisible(true)
        try await render(RecordingLibraryView(controller: reviewController, requested: id)
            .background(WindowVisibility { reviewController.setWindowVisible($0) }), size: NSSize(width: 1_050, height: 740),
                         to: output.appendingPathComponent("VoxTap-Library.png"),
                         ensureVisible: { reviewController.setWindowVisible(true) })
        reviewController.setWindowVisible(false)
        let zoomed = try await reviewWork { try WaveformAnalyzer.detail(audio, range: 24_000..<105_600) }
        let zoom = WaveformView(data: zoomed, separated: true, playhead: 61_500, markers: item.markers,
                                selection: 44_000..<79_200, selectedMarker: item.markers.first?.id)
        try await render(zoom.padding(16), size: NSSize(width: 700, height: 225),
                         to: output.appendingPathComponent("VoxTap-Zoomed-Selection.png"))
        try await render(RecorderSettings(controller: controller), size: NSSize(width: 570, height: 400),
                         to: output.appendingPathComponent("VoxTap-Settings.png"))
        controller.setWindowVisible(false)
    }

    @MainActor
    func testProfileNativeWindowWithSyntheticCapture() async throws {
        guard let executable = ProcessInfo.processInfo.environment["VOXTAP_GUI_PROFILE_PLAYER"] else {
            throw XCTSkip("Run explicitly with VOXTAP_GUI_PROFILE_PLAYER set to the deterministic signal generator.")
        }
        let directory = try temporaryFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = AppController(recordingDirectory: directory)
        let size = NSSize(width: 920, height: 606)
        let view = NSHostingView(rootView: ContentView(controller: controller).frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "VoxTap — Synthetic Profile"
        window.contentView = view
        window.center()
        window.orderFrontRegardless()
        controller.setWindowVisible(true)
        defer {
            controller.stop()
            controller.setWindowVisible(false)
            window.orderOut(nil)
            window.contentView = nil
        }

        try await Task.sleep(for: .milliseconds(400))
        try await profile("idle_window_open", seconds: 7)
        window.orderOut(nil)
        controller.setWindowVisible(false)
        try await profile("idle_window_closed", seconds: 7)
        window.orderFrontRegardless()
        controller.setWindowVisible(true)

        let player = Process()
        player.executableURL = URL(fileURLWithPath: executable)
        player.arguments = ["play-progress", "90", "42173"]
        try player.run()
        defer { if player.isRunning { player.terminate(); player.waitUntilExit() } }
        for _ in 0..<30 {
            await controller.refresh()
            if let source = controller.sources.first(where: { app in
                app.processes.contains { $0.pid == player.processIdentifier }
            }) {
                controller.sourceID = source.id
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let selected = controller.target?.processes, selected.count == 1,
              selected.first?.pid == player.processIdentifier else {
            XCTFail("The native fixture did not isolate the synthetic player PID.")
            return
        }
        controller.sessionName = "Synthetic review"
        controller.start()
        for _ in 0..<100 where controller.phase != .recording && controller.phase != .failed {
            try await Task.sleep(for: .milliseconds(80))
        }
        guard controller.phase == .recording else {
            XCTFail("Native test-host capture did not start: \(controller.result?.manifest.errors ?? [])")
            return
        }

        try await Task.sleep(for: .milliseconds(700))
        controller.addMarker()
        controller.sessionName = "Synthetic review — named during capture"
        func displayViews(in parent: NSView) -> [DisplayLinkedView] {
            (parent as? DisplayLinkedView).map { [$0] } ?? parent.subviews.flatMap(displayViews(in:))
        }
        let visuals = displayViews(in: view)
        XCTAssertTrue(visuals.contains { $0 is LiveWaveformPlot.Plot })
        var frameTimes = [Double]()
        frameTimes.reserveCapacity(1_200)
        let measuredPlot = visuals.first { $0 is LiveWaveformPlot.Plot }
        measuredPlot?.observeFrame = { frameTimes.append($0) }
        defer { measuredPlot?.observeFrame = nil }
        try await profile("capture_window_open", seconds: 8)
        let intervals = zip(frameTimes, frameTimes.dropFirst()).map { ($1 - $0) * 1_000 }.sorted()
        XCTAssertFalse(intervals.isEmpty)
        if !intervals.isEmpty {
            func quantile(_ fraction: Double) -> Double {
                intervals[Int((Double(intervals.count) * fraction).rounded(.up)) - 1]
            }
            print("waveform_display_link_ms display_max_hz=\(window.screen?.maximumFramesPerSecond ?? 0) n=\(intervals.count) median=\(quantile(0.50)) p95=\(quantile(0.95)) p99=\(quantile(0.99))")
        }

        print("live_visuals=\(controller.live?.visuals != nil) bins=\(controller.live?.visuals?.waveform.bins.count ?? -1) " +
              "skipped=\(controller.live?.writer.waveformFramesSkipped ?? 0) written=\(controller.live?.writer.framesWritten ?? 0) " +
              "presentation=\(String(describing: controller.presentation.current())) library=\(controller.showLibrary) " +
              "occluded=\(!window.occlusionState.contains(.visible)) recorderVisible=\(controller.recorderVisible)")
        XCTAssertTrue(controller.live?.visuals?.waveform.bins.isEmpty == false)
        if let screenshot = ProcessInfo.processInfo.environment["VOXTAP_SCREENSHOT_DIR"] {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: screenshot, isDirectory: true)
                .appendingPathComponent("VoxTap-Live.png"), options: .atomic)
            let folder = URL(fileURLWithPath: screenshot, isDirectory: true)
            try await render(CompactRecorder(controller: controller), size: NSSize(width: 365, height: 255),
                             to: folder.appendingPathComponent("VoxTap-Compact.png"))
        }
        measuredPlot?.observeFrame = nil
        let cover = NSWindow(contentRect: window.frame.insetBy(dx: -8, dy: -8), styleMask: .borderless,
                             backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.backgroundColor = .windowBackgroundColor
        cover.level = .floating
        cover.orderFrontRegardless()
        defer { cover.close() }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(window.occlusionState.contains(.visible))
        XCTAssertNil(controller.live?.visuals)
        try await profile("capture_window_occluded", seconds: 8)
        cover.orderOut(nil)
        window.miniaturize(nil)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(window.isMiniaturized)
        XCTAssertNil(controller.live?.visuals)
        try await profile("capture_window_minimized", seconds: 8)
        window.deminiaturize(nil)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotNil(controller.live?.visuals)
        window.close()
        try await Task.sleep(for: .milliseconds(400))
        try await profile("capture_window_closed", seconds: 8)
        XCTAssertNil(controller.live?.visuals)
        controller.stop()
        for _ in 0..<70 where controller.result == nil {
            try await Task.sleep(for: .milliseconds(75))
        }
        let result = try XCTUnwrap(controller.result)
        print("native_fixture_frames=\(result.manifest.writer.framesWritten) drops=\(result.manifest.capture.framesDropped) " +
              "timestamp_gaps=\(result.manifest.capture.timestampDiscontinuities) health=\(result.manifest.status.rawValue)")
        if let keep = ProcessInfo.processInfo.environment["VOXTAP_KEEP_CAPTURE_DIR"], let audio = result.audioURL {
            try FileManager.default.copyItem(at: audio, to: URL(fileURLWithPath: keep, isDirectory: true)
                .appendingPathComponent("hosted-capture.caf"))
        }
        let recordings = try RecordingLibrary.scan(directory)
        XCTAssertEqual(recordings.first?.metadata?.title, "Synthetic review — named during capture")
        XCTAssertEqual(recordings.first?.metadata?.markers.count, 1)
        XCTAssertEqual(result.manifest.status, .complete)
        XCTAssertLessThan(result.manifest.writer.silentFrames, result.manifest.writer.framesWritten)
    }

    @MainActor
    private func profile(_ label: String, seconds: Int) async throws {
        func secondsUsed(_ usage: rusage) -> Double {
            Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
                Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        var starting = rusage()
        var ending = rusage()
        let start = ContinuousClock.now
        getrusage(RUSAGE_SELF, &starting)
        let mainStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        try await Task.sleep(for: .seconds(seconds))
        let mainCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - mainStart
        getrusage(RUSAGE_SELF, &ending)
        let elapsed = start.duration(to: .now).components
        let wall = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        print("\(label) wall_seconds=\(wall) mean_one_core_percent=\((secondsUsed(ending) - secondsUsed(starting)) / wall * 100) main_one_core_percent=\(Double(mainCPU) / 1e7 / wall) peak_process_rss_mib=\(Double(ending.ru_maxrss) / 1_048_576)")
    }

    @MainActor
    private func render<V: View>(_ content: V, size: NSSize, to url: URL,
                                 appearance: NSAppearance.Name? = nil,
                                 ensureVisible: () -> Void = {}) async throws {
        let view = NSHostingView(rootView: content.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "VoxTap"
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.setContentSize(size)
        window.center()
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(180))
        ensureVisible()
        try await Task.sleep(for: .milliseconds(650))
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }
}
