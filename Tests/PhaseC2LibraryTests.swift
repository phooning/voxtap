import AudioToolbox
import Foundation
import XCTest
@testable import voxtap

private func session(_ directory: URL, frames: Int = 48_000, status: String = "complete", title: String = "Conversation practice",
                     warnings: [String] = []) throws -> (SessionMetadata, URL, [UInt8]) {
    let id = UUID()
    var item = SessionMetadata(sessionID: id, title: title, source: "Synthetic source")
    item.notes = "Notes survive"
    item.tags = ["practice"]
    item.favorite = true
    item.addMarker(frame: 1_000)
    item.addMarker(frame: 30_000, estimated: true)
    item.addMarker(frame: UInt64(frames - 1))
    item.addMarker(frame: UInt64(frames + 500), estimated: true)
    let audio = directory.appendingPathComponent(status == "incomplete" ? "\(title).incomplete.caf" : "\(title).caf")
    let bytes = c2FloatBytes(c2Signal(frames: frames, channels: 2, seed: 77))
    try c2WritePCM(audio, format: c2Float(), bytes: bytes)
    item.audioFilename = audio.lastPathComponent
    item.audioIdentity = RecordingIdentity.read(audio)
    try SessionFiles.save(item, in: directory)
    let warningsJSON = warnings.map { "\"\($0)\"" }.joined(separator: ",")
    try Data("""
    {"id":"\(id)","target":{"name":"Synthetic source"},"format":{"sampleRate":48000,"channelCount":2,"bitsPerChannel":32,"sampleRepresentation":"Float32"},"status":"\(status)","duration":\(Double(frames) / 48_000),"outputFilename":"\(audio.lastPathComponent)","warnings":[\(warningsJSON)],"sampleContinuityObserved":\(status == "complete")}
    """.utf8).write(to: SessionFiles.url(directory, id, ".json"))
    return (item, audio, bytes)
}

func c21Session(_ directory: URL, frames: Int = 48_000, title: String = "Practice") throws -> (SessionMetadata, URL, [UInt8]) {
    let (item, audio, bytes) = try session(directory, frames: frames, title: title)
    // Stored dates have millisecond precision, so compare against what is on disk.
    return (try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, item.sessionID, ".user.json")), audio, bytes)
}

final class DerivativeLibraryTests: XCTestCase {
    func testMarkerRebasingUsesIntegerFramesAndPreservesEstimates() {
        let id = UUID()
        var item = SessionMetadata(sessionID: UUID(), title: "Source", source: "App")
        item.addMarker(frame: 120 * 48_000)
        item.addMarker(frame: 30 * 48_000 - 1)
        item.addMarker(frame: 30 * 48_000, estimated: true)
        item.addMarker(frame: 200 * 48_000)
        let rebased = Derivation.rebase(item.markers, into: (30 * 48_000)..<(200 * 48_000), sessionID: id)
        XCTAssertEqual(rebased.map(\.framePosition), [0, 90 * 48_000])
        XCTAssertEqual(rebased.map(\.estimated), [true, false])
        XCTAssertEqual(rebased.map(\.label), ["Marker 3", "Marker 1"])
        XCTAssertTrue(rebased.allSatisfy { $0.sessionID == id })
        XCTAssertTrue(Set(rebased.map(\.id)).isDisjoint(with: Set(item.markers.map(\.id))))
        let late: UInt64 = 10 * 3_600 * 192_000 + 17
        var long = SessionMetadata(sessionID: UUID(), title: "Long", source: "App")
        long.addMarker(frame: late)
        XCTAssertEqual(Derivation.rebase(long.markers, into: (late - 5)..<(late + 1), sessionID: id).first?.framePosition, 5)
    }

    func testSaveAsNewCreatesIndependentVerifiedDerivativeAndKeepsSourceUnchanged() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, bytes) = try session(directory, status: "incomplete", warnings: ["A forward sample-time gap was detected."])
        let before = try Data(contentsOf: audio)
        let beforeMetadata = try Data(contentsOf: SessionFiles.url(directory, source.sessionID, ".user.json"))
        let beforeManifest = try Data(contentsOf: SessionFiles.url(directory, source.sessionID, ".json"))
        let (output, derived, result) = try Derivation.saveAsNew(
            source: audio, sourceMetadata: source, sourceStatus: "Incomplete", captureNotes: ["A forward sample-time gap was detected."],
            range: 900..<40_000, format: .flac24, title: "Conversation practice — Trimmed", directory: directory)
        XCTAssertEqual(output.lastPathComponent, "Conversation practice — Trimmed.flac")
        XCTAssertNotEqual(derived.sessionID, source.sessionID)
        XCTAssertEqual(derived.derivation?.sourceSessionID, source.sessionID)
        XCTAssertEqual(derived.derivation?.operation, .trimAndConvert)
        XCTAssertEqual(derived.derivation?.sourceFrameRange, 900..<40_000)
        XCTAssertEqual(derived.derivation?.outputFrameCount, 39_100)
        XCTAssertEqual(derived.derivation?.quantizationApplied, true)
        XCTAssertEqual(derived.derivation?.sourceCaptureStatus, "Incomplete")
        XCTAssertEqual(derived.markers.map(\.framePosition), [100, 29_100])
        XCTAssertEqual(derived.markers.map(\.estimated), [false, true])
        XCTAssertEqual(derived.notes, "Notes survive")
        XCTAssertEqual(derived.tags, ["practice"])
        XCTAssertFalse(derived.favorite)
        XCTAssertEqual(result.verification.level, "full")
        XCTAssertEqual(try Data(contentsOf: audio), before)
        XCTAssertEqual(try Data(contentsOf: SessionFiles.url(directory, source.sessionID, ".user.json")), beforeMetadata)
        XCTAssertEqual(try Data(contentsOf: SessionFiles.url(directory, source.sessionID, ".json")), beforeManifest)

        // Same name again receives a collision suffix; a trim-only CAF stays bit exact.
        let (second, trimOnly, _) = try Derivation.saveAsNew(
            source: audio, sourceMetadata: source, sourceStatus: "Incomplete", captureNotes: [],
            range: 0..<1, format: .caf, title: "Conversation practice — Trimmed", directory: directory)
        XCTAssertEqual(second.lastPathComponent, "Conversation practice — Trimmed.caf")
        XCTAssertEqual(trimOnly.derivation?.operation, .trim)
        XCTAssertEqual(try c2Decode(second).1, Array(bytes[0..<8]))
        let (third, _, _) = try Derivation.saveAsNew(
            source: audio, sourceMetadata: source, sourceStatus: "Incomplete", captureNotes: [],
            range: 5..<6, format: .caf, title: "Conversation practice — Trimmed", directory: directory)
        XCTAssertEqual(third.lastPathComponent, "Conversation practice — Trimmed (2).caf")

        let entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 4)
        let original = try XCTUnwrap(entries.first { $0.sessionID == source.sessionID })
        XCTAssertEqual(original.status, .incomplete)
        XCTAssertFalse(original.isDerivative)
        XCTAssertEqual(original.formatLabel, "CAF Float32 · 48 kHz")
        let trimmed = try XCTUnwrap(entries.first { $0.sessionID == derived.sessionID })
        XCTAssertTrue(trimmed.isDerivative)
        XCTAssertEqual(trimmed.status, .incomplete, "A derivative must not hide its source's incomplete capture")
        XCTAssertEqual(trimmed.formatLabel, "FLAC 24-bit · 48 kHz")
        XCTAssertEqual(trimmed.duration ?? 0, 39_100 / 48_000, accuracy: 1e-9)
        XCTAssertEqual(trimmed.derivation?.sourceCaptureNotes, ["A forward sample-time gap was detected."])
    }

    func testInterruptedReplacementRecoversAtEveryStage() throws {
        for stage: Replacement.Stage? in [.journaled, .published, .metadataSaved, .originalsMoved, nil] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, bytes) = try session(directory)
            let sourceFiles = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
            let originalAudio = try Data(contentsOf: audio)
            var derivativeID: UUID?
            do {
                let (_, derived) = try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete",
                                                           captureNotes: [], range: 4_800..<43_200, format: .wav,
                                                           title: "Conversation practice — Trimmed", directory: directory,
                                                           failAfter: stage)
                XCTAssertNil(stage)
                derivativeID = derived.sessionID
            } catch is Replacement.SimulatedCrash {
                XCTAssertNotNil(stage)
            }
            let journals = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".replace.json") }
            XCTAssertEqual(journals.count, stage == nil ? 0 : 1, "\(String(describing: stage))")
            if let journal = journals.first {
                derivativeID = try SessionFiles.read(Replacement.Journal.self, from: directory.appendingPathComponent(journal)).derivative.sessionID
            }
            let entries = try RecordingLibrary.scan(directory)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(remaining.contains { $0.hasSuffix(".replace.json") })
            XCTAssertFalse(remaining.contains { $0.hasPrefix(".voxtap-") })
            let archive = directory.appendingPathComponent("Replaced Originals/VoxTap-\(source.sessionID.uuidString)")
            if stage == .journaled {
                // Rolled back: the original is untouched and still in the library; no derivative exists.
                XCTAssertEqual(Set(remaining), sourceFiles)
                XCTAssertEqual(try Data(contentsOf: audio), originalAudio)
                XCTAssertEqual(entries.map(\.sessionID), [source.sessionID])
            } else {
                // Rolled forward: the derivative replaced the entry, the original is preserved intact.
                XCTAssertEqual(entries.count, 1)
                let entry = try XCTUnwrap(entries.first)
                XCTAssertEqual(entry.sessionID, derivativeID)
                XCTAssertEqual(entry.derivation?.sourceSessionID, source.sessionID)
                XCTAssertEqual(entry.metadata?.originalArchive, "Replaced Originals/VoxTap-\(source.sessionID.uuidString)")
                XCTAssertEqual(try c2Decode(try XCTUnwrap(entry.audio)).1, Array(bytes[4_800 * 8..<43_200 * 8]))
                XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent(audio.lastPathComponent)), originalAudio)
                XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("VoxTap-\(source.sessionID.uuidString).json").path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("VoxTap-\(source.sessionID.uuidString).user.json").path))
                XCTAssertEqual(entry.metadata?.markers.map(\.framePosition), [25_200])
            }
        }
    }

    func testC21SameSessionReplacementAndRecovery() throws {
        for stage: Replacement.Stage? in [.journaled, .published, .metadataSaved, .originalsMoved, nil] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            var (source, audio, bytes) = try session(directory)
            source.favorite = true
            try SessionFiles.save(source, in: directory)
            do {
                let (_, result) = try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete",
                    captureNotes: [], range: 4_800..<43_200, format: .wav, title: "Practice.wav", directory: directory,
                    failAfter: stage, preservingSession: true)
                XCTAssertNil(stage)
                XCTAssertEqual(result.sessionID, source.sessionID)
            } catch is Replacement.SimulatedCrash { XCTAssertNotNil(stage) }
            let entries = try RecordingLibrary.scan(directory)
            XCTAssertEqual(entries.count, 1)
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(entry.sessionID, source.sessionID)
            XCTAssertEqual(entry.metadata?.favorite, true)
            XCTAssertEqual(entry.metadata?.notes, source.notes)
            if stage != .journaled {
                XCTAssertEqual(entry.audio?.lastPathComponent, "Practice.wav")
                XCTAssertEqual(try c2Decode(try XCTUnwrap(entry.audio)).1, Array(bytes[4_800 * 8..<43_200 * 8]))
                XCTAssertEqual(entry.metadata?.markers.map(\.framePosition), [25_200])
            } else {
                XCTAssertEqual(entry.audio, audio)
            }
            XCTAssertEqual(try RecordingLibrary.scan(directory).map(\.sessionID), [source.sessionID])
        }
    }

    func testC21PublishedDeliveryRecoveryKeepsOriginalAndGroupsOutput() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try session(directory)
        let identity = try XCTUnwrap(RecordingIdentity.read(audio))
        let destination = directory.appendingPathComponent("Practice.wav")
        let intent = DeliveryPublication.Intent(session: source.sessionID, source: audio, sourceIdentity: identity,
                                                destination: destination, deleteOriginal: true)
        let request = AudioProcessingRequest(source: audio, sourceSessionID: source.sessionID, format: .wav, destination: destination)
        _ = try AudioProcessor.process(request, options: ProcessingOptions(), progress: { _, _ in }) { staging, temporary, result in
            try DeliveryPublication.publish(intent, staging: staging, temporary: temporary, result: result)
        }
        ProcessingStaging.release(intent.journalURL) // simulate process exit before metadata commit
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.audio, audio)
        XCTAssertEqual(entries.first?.renditions.first?.url, destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: intent.journalURL.path))
        XCTAssertEqual(try RecordingLibrary.scan(directory).count, 1)
    }

    func testC21DeliveryPromotionRequiresOriginalIdentityAndPreservesMetadata() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try session(directory)
        let identity = try XCTUnwrap(RecordingIdentity.read(audio))
        let destination = directory.appendingPathComponent("Practice.wav")
        let intent = DeliveryPublication.Intent(session: source.sessionID, source: audio, sourceIdentity: identity,
                                                destination: destination, deleteOriginal: true)
        let request = AudioProcessingRequest(source: audio, sourceSessionID: source.sessionID, format: .wav, destination: destination)
        _ = try AudioProcessor.process(request, options: ProcessingOptions(), progress: { _, _ in }) { staging, temporary, result in
            try DeliveryPublication.publish(intent, staging: staging, temporary: temporary, result: result)
        }
        defer { ProcessingStaging.release(intent.journalURL) }
        let journal = try DeliveryPublication.read(intent.journalURL, directory: directory)
        var wrong = SessionMetadata(title: "Unrelated", source: "Other")
        XCTAssertThrowsError(try DeliveryPublication.attach(journal, directory: directory, to: &wrong, promote: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        var committed = source
        try DeliveryPublication.attach(journal, directory: directory, to: &committed, promote: true)
        try SessionFiles.save(committed, in: directory)
        XCTAssertEqual(committed.audioFilename, destination.lastPathComponent)
        XCTAssertEqual(committed.notes, source.notes)
        XCTAssertEqual(committed.markers, source.markers)
        XCTAssertEqual(committed.favorite, source.favorite)
        ProcessingStaging.release(intent.journalURL)
        let entries = try RecordingLibrary.scan(directory) // simulated interruption BEFORE Trash
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.audio, destination)
        XCTAssertEqual(entries.first?.retainedOriginal, audio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: intent.journalURL.path))
    }

    func testAmbiguousReplacementJournalIsKeptAndReported() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try session(directory)
        XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete", captureNotes: [],
                                                     range: 0..<10_000, format: .caf, title: "Trim", directory: directory,
                                                     failAfter: .journaled))
        try FileManager.default.removeItem(at: audio)
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".replace.json") })
        XCTAssertTrue(entries.contains { $0.metadataWarning?.contains("replacement needs attention") == true })
    }

    func testLibraryGroupsRenditionsAndRecognizesLegacyAndMissingFiles() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try session(directory)
        let flac = directory.appendingPathComponent("Conversation practice.flac")
        let result = try AudioProcessor.process(AudioProcessingRequest(source: audio, format: .flac24, destination: flac))
        let wav = directory.appendingPathComponent("Conversation practice.wav")
        let wavResult = try AudioProcessor.process(AudioProcessingRequest(source: audio, format: .wav, destination: wav))
        var item = try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, source.sessionID, ".user.json"))
        item.renditions = [AudioRendition(role: .delivery, url: flac, result: result),
                           AudioRendition(role: .alternative, url: wav, result: wavResult)]
        try SessionFiles.save(item, in: directory)
        // A legacy CAF without metadata, a loose FLAC, and a session whose audio is missing.
        try c2WritePCM(directory.appendingPathComponent("VoxTap-\(UUID().uuidString).caf"), format: c2Float(), bytes: [0, 0, 0, 0, 0, 0, 0, 0])
        try AudioProcessor.process(AudioProcessingRequest(source: audio, format: .flac16,
                                                          destination: directory.appendingPathComponent("Loose.flac")))
        let missing = SessionMetadata(title: "Gone", source: "App")
        try SessionFiles.save(missing, in: directory)

        var entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 4)
        let grouped = try XCTUnwrap(entries.first { $0.sessionID == source.sessionID })
        XCTAssertEqual(grouped.audio?.lastPathComponent, "Conversation practice.caf")
        XCTAssertEqual(grouped.renditions.map(\.rendition.format), [.flac24, .wav])
        XCTAssertEqual(grouped.renditions.map { $0.url?.lastPathComponent }, ["Conversation practice.flac", "Conversation practice.wav"])
        XCTAssertEqual(entries.first { $0.sessionID == missing.sessionID }?.status, .missing)
        XCTAssertEqual(entries.first { $0.audio?.lastPathComponent == "Loose.flac" }?.formatLabel, "FLAC")
        XCTAssertEqual(entries.first { $0.audio?.lastPathComponent == "Loose.flac" }?.status, .unknown)

        // A missing rendition stays listed without a file; deleting the original leaves the session missing.
        try FileManager.default.removeItem(at: wav)
        entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.first { $0.sessionID == source.sessionID }?.renditions.map { $0.url == nil }, [false, true])

        // Older readers ignore the new keys; newer readers default them for old metadata.
        let legacy = try JSONDecoder().decode(SessionMetadata.self, from: Data(#"{"sessionID":"\#(UUID())"}"#.utf8))
        XCTAssertNil(legacy.derivation)
        XCTAssertNil(legacy.renditions)
    }

    @MainActor
    func testQueueRunsSequentiallyDefersDuringRecordingAndIsolatesFailures() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, audio, _) = try session(directory, frames: 96_000)
        let queue = ProcessingQueue()
        queue.pause()
        let batch = UUID()
        var finished: [String] = []
        let names = ["a.flac", "b.wav", "c.wav", "d.flac"]
        for (index, name) in names.enumerated() {
            let destination = directory.appendingPathComponent(name)
            if index == 2 { try Data("occupied".utf8).write(to: destination) }
            queue.enqueue(AudioProcessingRequest(source: audio, format: name.hasSuffix("flac") ? .flac24 : .wav, destination: destination),
                          title: name, kind: .batch, batch: batch) { job, _ in finished.append(job.title) }
        }
        XCTAssertTrue(queue.jobs.allSatisfy { $0.state == .deferred })
        queue.resume()
        queue.cancel(queue.jobs[3].id)
        while queue.hasWork { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(finished, ["d.flac", "a.flac", "b.wav", "c.wav"])
        if case .complete(let warning) = queue.jobs[0].state { XCTAssertNotNil(warning) } else { XCTFail() }
        XCTAssertEqual(queue.jobs[1].state, .complete(nil))
        if case .failed(let message) = queue.jobs[2].state { XCTAssertTrue(message.contains("already exists")) } else { XCTFail() }
        XCTAssertEqual(queue.jobs[3].state, .cancelled)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("c.wav")), Data("occupied".utf8))
        XCTAssertEqual(try c2Decode(directory.appendingPathComponent("a.flac")).0.frames, 96_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("d.flac").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".voxtap-") })
    }

    @MainActor
    func testRecordingStartDefersRunningConversionAndRestartsItAfterwards() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, audio, _) = try session(directory, frames: 48_000 * 60)
        let queue = ProcessingQueue()
        let output = directory.appendingPathComponent("delivery.flac")
        var outcomes = 0
        queue.enqueue(AudioProcessingRequest(source: audio, format: .flac24, destination: output), title: "delivery", kind: .delivery) { _, _ in
            outcomes += 1
        }
        try await Task.sleep(for: .milliseconds(30))
        queue.pause()
        XCTAssertEqual(queue.jobs.first?.state, .deferred)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(outcomes, 0)
        queue.resume()
        while queue.hasWork { try await Task.sleep(for: .milliseconds(20)) }
        if case .complete = queue.jobs.first?.state {} else { XCTFail("Expected completion") }
        XCTAssertEqual(outcomes, 1)
        XCTAssertEqual(try c2Decode(output).0.frames, 48_000 * 60)
    }

    @MainActor
    func testDeliveryRecordsRenditionAndFailureKeepsNativeRecording() async throws {
        // AppController persists preferences to the app's real defaults; restore them afterwards.
        let defaults = UserDefaults.standard
        let saved = defaults.data(forKey: "PhaseCPreferences")
        defer { if let saved { defaults.set(saved, forKey: "PhaseCPreferences") } else { defaults.removeObject(forKey: "PhaseCPreferences") } }
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try session(directory)
        let controller = AppController(recordingDirectory: directory)
        controller.preferences.deliveryFormat = .flac16
        controller.enqueueDelivery(audio, session: source.sessionID, title: "Conversation practice")
        while controller.processing.hasWork { try await Task.sleep(for: .milliseconds(20)) }
        guard case .complete(let warning) = controller.deliveryState else { return XCTFail("Delivery did not complete") }
        XCTAssertTrue(warning?.contains("saturated") == true, "Full-scale float samples saturate in 16-bit FLAC")
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].renditions.first?.rendition.role, .delivery)
        XCTAssertEqual(entries[0].renditions.first?.url?.lastPathComponent, "Conversation practice.flac")
        XCTAssertEqual(entries[0].audio?.lastPathComponent, "Conversation practice.caf")
        XCTAssertEqual(entries[0].metadata?.notes, "Notes survive")

        // A failed conversion leaves the native recording and its metadata as they were.
        let blocked = directory.appendingPathComponent("Conversation practice.wav")
        controller.preferences.deliveryFormat = .wav
        controller.processing.options = ProcessingOptions(fault: .finalize)
        controller.enqueueDelivery(audio, session: source.sessionID, title: "Conversation practice")
        while controller.processing.hasWork { try await Task.sleep(for: .milliseconds(20)) }
        if case .failed = controller.deliveryState {} else { XCTFail("Expected a failed delivery") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.path))
    }
}
