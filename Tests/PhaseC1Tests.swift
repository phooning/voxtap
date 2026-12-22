import AudioToolbox
import Foundation
import XCTest
@testable import voxtap

final class PhaseC1Tests: XCTestCase {
    func testFrameViewportAtLargeOffsetsAndSelectionEdges() {
        let end = UInt64.max - 1
        var viewport = WaveformViewport(total: end)
        viewport.fit((end - 2_000)..<end)
        viewport.zoom(inward: true, around: end, minimumSpan: 1)
        XCTAssertEqual(viewport.visible, (end - 1_000)..<end)
        viewport.pan(direction: -1)
        XCTAssertEqual(viewport.visible, (end - 1_250)..<(end - 250))
        XCTAssertEqual(WaveformViewport.frame(at: 0.125, in: viewport.visible), end - 1_125)
        XCTAssertEqual(WaveformViewport.frame(at: 1, in: 0..<end), end)
        XCTAssertEqual(WaveformViewport.fraction(of: end - 100, in: viewport.visible), 1)
        viewport.zoom(inward: false, around: 0, minimumSpan: 1)
        XCTAssertEqual(viewport.visible, 0..<2_000)
    }

    func testColumnReductionPreservesOppositePolarityAndDoesNotFillAnEmptyColumn() throws {
        let first = WaveformRange(minimum: -0.1, maximum: 0.8)
        let second = WaveformRange(minimum: -0.9, maximum: 0.2)
        let field = WaveformData(bins: [
            WaveformBin(start: 20, end: 23, combined: first, left: first, right: second),
            WaveformBin(start: 23, end: 25, combined: second, left: second, right: first, timingGap: true)
        ], timeline: 20..<40, rate: 48_000, channels: 2)
        let output = WaveformViewport.columns(field, count: 2, stereo: true)
        let column = try XCTUnwrap(output[0])
        XCTAssertEqual(column.first, WaveformRange(minimum: -0.9, maximum: 0.8))
        XCTAssertEqual(column.second, column.first)
        XCTAssertTrue(column.timingGap)
        XCTAssertNil(output[1])
    }

    @MainActor
    func testRecorderVisibilityRequestsOnlyOneWaveformAndRestoresAfterClosingCompact() throws {
        let controller = AppController(recordingDirectory: FileManager.default.temporaryDirectory)
        XCTAssertNil(controller.presentation.current().seconds)
        controller.setCompactVisible(true)
        XCTAssertNotNil(controller.presentation.current().seconds)
        XCTAssertFalse(controller.presentation.current().waveform)
        controller.setWindowVisible(true)
        XCTAssertEqual(controller.presentation.current().waveform, controller.preferences.showWaveform != false)
        controller.setCompactVisible(false)
        XCTAssertNotNil(controller.presentation.current().seconds)
        controller.showLibrary = true
        XCTAssertNil(controller.presentation.current().seconds)
        controller.showLibrary = false
        XCTAssertNotNil(controller.presentation.current().seconds)
        controller.setWindowVisible(false)
        XCTAssertNil(controller.presentation.current().seconds)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.recorderTelemetry.visuals)
    }

    @MainActor
    func testSourceGroupsKeepStableSelectionAndDoNotDuplicateSources() {
        let process = AudioProcess(pid: 101, objectID: 12, bundleID: "audio", name: "Audio", outputRunning: true)
        let active = ApplicationSource(id: "a", name: "Audio", bundleID: "audio", icon: nil, processes: [process])
        let quiet = ApplicationSource(id: "b", name: "Quiet", bundleID: "quiet", icon: nil, processes: [])
        let other = ApplicationSource(id: "c", name: "Other", bundleID: nil, icon: nil, processes: [])
        let grouped = ProcessRegistry.sections([active, quiet, other], query: "", activeOnly: false,
                                              favorites: ["audio", "quiet"], recents: ["quiet"])
        XCTAssertEqual(grouped.map(\.id), ["Running output", "Favorites", "Other applications"])
        XCTAssertEqual(grouped.flatMap(\.sources).map(\.id), ["a", "b", "c"])
        let filtered = ProcessRegistry.sections([active, quiet, other], query: "au", activeOnly: true,
                                               favorites: [], recents: [])
        XCTAssertEqual(filtered.flatMap(\.sources).map(\.id), [active.id])
    }

    @MainActor
    func testMetadataDebouncesKeepsFailedDraftAndCanRetryWithoutExtraWrites() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var writes = 0
        var shouldFail = true
        let store = MetadataAutosave { item, directory in
            writes += 1
            if shouldFail { throw CocoaError(.fileWriteNoPermission) }
            try SessionFiles.save(item, in: directory)
        }
        let original = SessionMetadata(title: "Practice", source: "Test")
        let key = MetadataAutosave.Key(directory: directory, recording: original.sessionID.uuidString)
        var item = original
        item.notes = "One"
        store.stage(item, replacing: original, for: key)
        item.notes = "Two"
        XCTAssertTrue(item.addTag("  practice "))
        XCTAssertFalse(item.addTag("Practice"))
        store.stage(item, replacing: original, for: key)
        XCTAssertEqual(store.state(for: key), .saving)
        XCTAssertEqual(writes, 0)
        for _ in 0..<30 where store.state(for: key) == .saving { try await Task.sleep(for: .milliseconds(30)) }
        guard case .failed = store.state(for: key) else { return XCTFail("Expected the failed save to be visible") }
        XCTAssertEqual(store.value(for: key)?.notes, "Two")
        XCTAssertEqual(writes, 1)
        shouldFail = false
        XCTAssertTrue(store.flush())
        XCTAssertEqual(store.state(for: key), .saved)
        XCTAssertTrue(store.flush())
        XCTAssertEqual(writes, 2)
        let persisted = try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, original.sessionID, ".user.json"))
        XCTAssertEqual(persisted.notes, "Two")
        XCTAssertEqual(persisted.tags, ["practice"])
    }

    func testNearestMarkerNavigationPreservesEstimatedAndUnreachablePositions() {
        let id = UUID()
        let unreachable = SessionMarker(sessionID: id, frame: 101, label: "Unreachable", estimated: true)
        let first = SessionMarker(sessionID: id, frame: 10, label: "First", estimated: true)
        let last = SessionMarker(sessionID: id, frame: 90, label: "Last")
        let markers = [unreachable, last, first]
        XCTAssertEqual(SessionMarkers.adjacent(to: 50, markers: markers, frameCount: 100, forward: false), first)
        XCTAssertEqual(SessionMarkers.adjacent(to: 50, markers: markers, frameCount: 100, forward: true), last)
        XCTAssertNil(SessionMarkers.adjacent(to: 90, markers: markers, frameCount: 100, forward: true))
        XCTAssertEqual(unreachable.framePosition, 101)
    }

    @MainActor
    func testPlaybackDropsPendingOpenAfterFileChange() async throws {
        let player = PlaybackController()
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, audio, _) = try c21Session(directory)
        player.load(audio, duration: 1)
        player.play()
        XCTAssertTrue(player.loading)
        player.load(nil, duration: nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(player.loading)
        XCTAssertFalse(player.playing)
        XCTAssertNil(player.error)
        XCTAssertEqual(player.duration, 0)
    }

    func testWaveformCacheRejectsStaleSchemaInvalidBinsAndOversizeFilesAndDetailIsBounded() throws {
        let directory = URL.temporaryDirectory.appendingPathComponent("VoxTap-C1-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 100 Hz keeps the 120-second detail limit cheap to exercise: 12,001 stereo frames.
        let url = directory.appendingPathComponent("bounded.caf")
        var samples = [Float](repeating: 0, count: 24_002)
        samples[0] = 0.25
        samples[1] = -0.25
        var asbd = AudioStreamBasicDescription(mSampleRate: 100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var file: AudioFileID?
        try HAL.check(AudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &asbd, [], &file), "Create test CAF")
        let handle = try XCTUnwrap(file)
        var count = UInt32(samples.count / 2)
        try samples.withUnsafeBytes {
            try HAL.check(AudioFileWritePackets(handle, false, UInt32($0.count), nil, 0, &count, $0.baseAddress!), "Write")
        }
        AudioFileClose(handle)

        let cacheDirectory = directory.appendingPathComponent("cache", isDirectory: true)
        let id = UUID()
        let cache = cacheDirectory.appendingPathComponent("\(id.uuidString).json")
        let built = try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cacheDirectory)
        XCTAssertEqual(built.timeline, 0..<12_001)
        XCTAssertLessThanOrEqual(built.bins.count, 2_048)
        XCTAssertEqual(built.bins.first?.combined?.peak, 0.25)
        let pristine = try Data(contentsOf: cache)

        // Rewrites the stored first-bin maximum so a cache hit is distinguishable from a rebuild.
        func tamper(version: Int, breakBins: Bool = false, padding: Int = 0) throws {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: pristine) as? [String: Any])
            var waveform = try XCTUnwrap(root["waveform"] as? [String: Any])
            var bins = try XCTUnwrap(waveform["bins"] as? [[String: Any]])
            var combined = try XCTUnwrap(bins[0]["combined"] as? [String: Any])
            combined["maximum"] = 0.5
            bins[0]["combined"] = combined
            if breakBins { bins[0]["end"] = (bins[0]["end"] as? Int ?? 0) + 1 }
            waveform["bins"] = bins
            root["waveform"] = waveform
            root["version"] = version
            var data = try JSONSerialization.data(withJSONObject: root)
            data.append(Data(repeating: 0x20, count: padding))
            try data.write(to: cache, options: .atomic)
        }
        try tamper(version: 2)
        XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cacheDirectory)
            .bins.first?.combined?.maximum, 0.5, "A valid current cache should be reused")
        try tamper(version: 1)
        XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cacheDirectory), built)
        try tamper(version: 2, breakBins: true)
        XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cacheDirectory), built)
        try tamper(version: 2, padding: 2_000_001)
        XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: id, cacheDirectory: cacheDirectory), built)
        XCTAssertLessThanOrEqual(try XCTUnwrap(cache.resourceValues(forKeys: [.fileSizeKey]).fileSize), 2_000_000)

        let detail = try XCTUnwrap(WaveformAnalyzer.detail(url, range: 1..<12_001))
        XCTAssertEqual(detail.timeline, 1..<12_001)
        XCTAssertLessThanOrEqual(detail.bins.count, 2_048)
        XCTAssertEqual(detail.bins.first?.start, 1)
        XCTAssertEqual(detail.bins.last?.end, 12_001)
        XCTAssertNil(try WaveformAnalyzer.detail(url, range: 0..<12_001), "More than 120 seconds is refused")
        XCTAssertNil(try WaveformAnalyzer.detail(url, range: 5..<5))
        XCTAssertNil(try WaveformAnalyzer.detail(url, range: 11_000..<12_002))
    }
}
