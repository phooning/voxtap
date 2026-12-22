import AudioToolbox
import Foundation
import XCTest
@testable import voxtap

/// Delivery, recovery and same-session replacement on disposable synthetic recordings.
final class RecordingLifecycleTests: XCTestCase {
    private struct Interrupted: Error {}
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var hits: [DeliveryPublication.Stage] = []
        func hit(_ stage: DeliveryPublication.Stage) { lock.withLock { hits.append(stage) } }
        var stages: [DeliveryPublication.Stage] { lock.withLock { hits } }
    }

    private func names(_ directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }
    private func metadata(_ id: UUID, _ directory: URL) throws -> SessionMetadata {
        try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, id, ".user.json"))
    }
    @MainActor private func settle(_ controller: AppController) async throws {
        for _ in 0..<1_000 where controller.processing.hasWork { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(controller.processing.hasWork)
    }

    @MainActor
    func testDeliveryInEveryFormatAndRetentionModeHasOneCorrectEntry() async throws {
        for format in AudioOutputFormat.available where format != .caf {
            for delete in [false, true] {
                let directory = try c2Fixture()
                defer { try? FileManager.default.removeItem(at: directory) }
                let (source, audio, bytes) = try c21Session(directory)
                let controller = AppController(recordingDirectory: directory)
                controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: format, deleteOriginal: delete, flacLevel: 5)
                try await settle(controller)
                XCTAssertNil(controller.exportError)
                let output = directory.appendingPathComponent("Practice.\(format.suffix)")
                let entries = try RecordingLibrary.scan(directory)
                XCTAssertEqual(entries.count, 1, "\(format) \(delete)")
                let entry = try XCTUnwrap(entries.first)
                XCTAssertEqual(entry.audio, delete ? output : audio)
                XCTAssertEqual(entry.renditions.map(\.url), [output])
                XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), !delete)
                XCTAssertEqual(entry.metadata?.notes, source.notes)
                XCTAssertEqual(entry.metadata?.markers, source.markers)
                XCTAssertNil(entry.retainedOriginal)
                XCTAssertFalse(try names(directory).contains { $0.hasSuffix(".delivery.json") || $0.hasPrefix(".voxtap-") })
                let (reader, decoded) = try c2Decode(output)
                XCTAssertEqual(reader.frames, 48_000)
                if format == .wav { XCTAssertEqual(decoded, bytes) }
            }
        }
    }

    /// Errors (not process death) at each boundary. Process death is covered by Tools/recovery-matrix.sh.
    @MainActor
    func testFailureAtEveryDeliveryBoundaryRecoversIdempotently() async throws {
        for delete in [false, true] {
            for stage in DeliveryPublication.Stage.allCases where delete || stage != .originalTrashed {
                let directory = try c2Fixture()
                defer { try? FileManager.default.removeItem(at: directory) }
                let (source, audio, bytes) = try c21Session(directory)
                let decoy = directory.appendingPathComponent("Practice (2).wav")
                try Data("unrelated".utf8).write(to: decoy)
                let controller = AppController(recordingDirectory: directory)
                controller.deliveryCheckpoint = { if $0 == stage { throw Interrupted() } }
                controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: delete)
                try await settle(controller)
                let output = directory.appendingPathComponent("Practice.wav")
                let label = "\(stage) delete=\(delete)"
                let published = stage != .verified && stage != .journaled
                XCTAssertEqual(FileManager.default.fileExists(atPath: output.path), published, label)
                var previous: [String]?
                for _ in 0..<3 {
                    let entries = try RecordingLibrary.scan(directory).filter { $0.sessionID != nil }
                    XCTAssertEqual(entries.count, 1, label)
                    let entry = try XCTUnwrap(entries.first)
                    XCTAssertNil(entry.metadataWarning, label)
                    XCTAssertEqual(try c2Decode(try XCTUnwrap(entry.audio)).1, bytes, label)
                    XCTAssertEqual(entry.renditions.compactMap(\.url), published ? [output] : [], label)
                    let gone = delete && (stage == .originalTrashed || stage == .cleanupRecorded)
                    XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), !gone, label)
                    if delete && stage == .committed { XCTAssertEqual(entry.retainedOriginal, audio) } else { XCTAssertNil(entry.retainedOriginal, label) }
                    if gone { XCTAssertEqual(entry.metadata?.originalArchive, "Trash", label) }
                    let state = try names(directory).sorted()
                    XCTAssertFalse(state.contains { $0.hasSuffix(".delivery.json") }, label)
                    if let previous { XCTAssertEqual(state, previous, label) }
                    previous = state
                }
                XCTAssertEqual(try Data(contentsOf: decoy), Data("unrelated".utf8))
            }
        }
    }

    @MainActor
    func testConversionFailureKeepsSourceAndLeavesNoJournal() async throws {
        for fault: ProcessingFault in [.encoderWrite(afterFrames: 9_000), .finalize, .verificationMismatch, .insufficientSpace] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, bytes) = try c21Session(directory)
            let before = try names(directory)
            let controller = AppController(recordingDirectory: directory)
            controller.processing.options = ProcessingOptions(fault: fault)
            controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav24, deleteOriginal: true)
            try await settle(controller)
            guard case .failed = controller.deliveryState else { return XCTFail("\(fault)") }
            XCTAssertEqual(try names(directory), before)
            XCTAssertEqual(try c2Decode(audio).1, bytes)
            XCTAssertEqual(try metadata(source.sessionID, directory), source)
        }
    }

    @MainActor
    func testRepeatedAndCollidingDeliveriesNeverOverwrite() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try c21Session(directory)
        let controller = AppController(recordingDirectory: directory)
        controller.processing.pause()
        for _ in 0..<3 { controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: true) }
        controller.processing.resume()
        try await settle(controller)
        XCTAssertEqual(controller.processing.jobs.filter { if case .complete = $0.state { true } else { false } }.count, 1)
        controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: true)
        XCTAssertFalse(controller.processing.hasWork, "The original is gone, so there is nothing to deliver again")
        var entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.audio?.lastPathComponent, "Practice.wav")

        // An unrelated file appears at the destination after verification.
        let (second, secondAudio, secondBytes) = try c21Session(directory, title: "Second")
        let output = directory.appendingPathComponent("Second.wav")
        controller.deliveryCheckpoint = { if $0 == .journaled { try Data("unrelated".utf8).write(to: output) } }
        controller.enqueueDelivery(secondAudio, session: second.sessionID, title: "Second", format: .wav, deleteOriginal: true)
        try await settle(controller)
        guard case .failed = controller.deliveryState else { return XCTFail("Expected a collision") }
        XCTAssertEqual(try Data(contentsOf: output), Data("unrelated".utf8))
        XCTAssertEqual(try c2Decode(secondAudio).1, secondBytes)
        entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.first { $0.sessionID == second.sessionID }?.audio, secondAudio)
        XCTAssertFalse(try names(directory).contains { $0.hasSuffix(".delivery.json") })
    }

    @MainActor
    func testRecordingStartAroundPublicationDeliversExactlyOnce() async throws {
        for delay in [0, 5, 15, 30, 60] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, _) = try c21Session(directory, frames: 480_000)
            let controller = AppController(recordingDirectory: directory)
            let gate = Gate()
            controller.deliveryCheckpoint = { stage in
                gate.hit(stage)
                // Hold the worker between journal and publication while recording starts.
                if stage == .journaled { Thread.sleep(forTimeInterval: 0.03) }
            }
            controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: true)
            if delay == 0 { for _ in 0..<500 where !gate.stages.contains(.journaled) { try await Task.sleep(for: .milliseconds(2)) } }
            else { try await Task.sleep(for: .milliseconds(delay)) }
            controller.processing.pause()
            try await Task.sleep(for: .milliseconds(80))
            controller.processing.resume()
            try await settle(controller)
            XCTAssertNil(controller.exportError)
            XCTAssertEqual(gate.stages.filter { $0 == .cleanupRecorded }.count, 1)
            guard case .complete = controller.deliveryState else { return XCTFail("delay \(delay): \(String(describing: controller.deliveryState))") }
            let entries = try RecordingLibrary.scan(directory)
            XCTAssertEqual(entries.map { $0.audio?.lastPathComponent }, ["Practice.wav"])
        }
    }

    @MainActor
    func testPendingNotesSurviveDeliveryAndRecoveryWithoutRevertingTheFile() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try c21Session(directory)
        let controller = AppController(recordingDirectory: directory)
        let key = MetadataAutosave.Key(directory: directory, recording: source.sessionID.uuidString)
        // An edit based on the pre-delivery metadata is still unsaved when delivery commits.
        var edited = source
        edited.notes = "Typed during conversion"
        controller.metadata.stage(edited, replacing: source, for: key)
        controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: true)
        try await settle(controller)
        var stored = try metadata(source.sessionID, directory)
        XCTAssertEqual(stored.notes, "Typed during conversion")
        XCTAssertEqual(stored.audioFilename, "Practice.wav")
        // Another stale copy of the original metadata arrives afterwards.
        edited.notes = "Typed later"
        controller.metadata.stage(edited, replacing: source, for: key)
        XCTAssertTrue(controller.metadata.flush(key))
        stored = try metadata(source.sessionID, directory)
        XCTAssertEqual(stored.notes, "Typed later")
        XCTAssertEqual(stored.audioFilename, "Practice.wav")
        XCTAssertEqual(stored.audioIdentity, RecordingIdentity.read(directory.appendingPathComponent("Practice.wav")))
        XCTAssertEqual(stored.renditions?.count, 1)
    }

    @MainActor
    func testCompletionAndTrimRejectReusedNativePathAfterDeliveryIsMissing() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try c21Session(directory)
        let manifest = ProcessingVisualTests.manifest(id: source.sessionID, frames: 48_000, audio: audio)
        let result = SessionResult(manifest: manifest, audioURL: audio, manifestURL: nil, audioIdentity: source.audioIdentity)
        let controller = AppController(recordingDirectory: directory)
        controller.receive(.finished(result))
        XCTAssertEqual(controller.completionFiles.canonical, audio)
        let pendingTrim = try XCTUnwrap(ProcessingSubject(result: result, directory: directory))
        controller.deliveryCheckpoint = { if $0 == .committed { throw Interrupted() } }
        controller.enqueueDelivery(audio, session: source.sessionID, title: source.title, format: .wav, deleteOriginal: true)
        try await settle(controller)
        let delivered = try XCTUnwrap(controller.completionFiles.canonical)
        XCTAssertEqual(delivered.lastPathComponent, "Practice.wav")
        // The deletion commitment is real. Simulate Trash with a move inside the disposable fixture.
        try FileManager.default.moveItem(at: audio, to: directory.appendingPathComponent("archived-original"))
        try FileManager.default.removeItem(at: delivered)
        let (other, reused, _) = try c21Session(directory, frames: 8_000)
        XCTAssertEqual(reused, audio)
        XCTAssertNotEqual(other.audioIdentity, source.audioIdentity)

        controller.refreshCompletionFiles()
        XCTAssertNil(controller.completionFiles.canonical)
        XCTAssertNil(controller.completionFiles.final)
        XCTAssertNil(ProcessingSubject(result: result, directory: directory))
        controller.playback.load(recording: pendingTrim.file, duration: 1)
        controller.playback.play()
        XCTAssertFalse(controller.playback.loading)
        XCTAssertNotNil(controller.playback.error)
        let output = directory.appendingPathComponent("Unexpected.wav")
        XCTAssertThrowsError(try AudioProcessor.process(.init(source: pendingTrim.url, sourceIdentity: pendingTrim.file.identity,
                                                              format: .wav, destination: output)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    @MainActor
    func testStaleNotesPreserveRecoveredReplacementTitleAndMarkerTimeline() throws {
        for stageBeforeRecovery in [false, true] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, _) = try c21Session(directory)
            let autosave = MetadataAutosave()
            let key = MetadataAutosave.Key(directory: directory, recording: source.sessionID.uuidString)
            var edited = source
            edited.notes = "Notes from the old inspector"
            if stageBeforeRecovery { autosave.stage(edited, replacing: source, for: key) }
            XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete",
                captureNotes: [], range: 4_800..<43_200, format: .caf, title: "Recovered trim", directory: directory,
                failAfter: .published, preservingSession: true))
            let recovered = try XCTUnwrap(RecordingLibrary.scan(directory).first?.metadata)
            if !stageBeforeRecovery { autosave.stage(edited, replacing: source, for: key) }
            XCTAssertTrue(autosave.flush(key))

            let stored = try metadata(source.sessionID, directory)
            XCTAssertEqual(stored.notes, edited.notes)
            XCTAssertEqual(stored.title, "Recovered trim")
            XCTAssertEqual(stored.markers, recovered.markers)
            XCTAssertEqual(stored.markers.map(\.framePosition), [25_200])
            XCTAssertEqual(stored.audioIdentity, recovered.audioIdentity)

            var staleMarkers = edited
            staleMarkers.addMarker(frame: 45_000)
            staleMarkers.favorite = false
            autosave.stage(staleMarkers, replacing: edited, for: key)
            XCTAssertTrue(autosave.flush(key))
            XCTAssertEqual(autosave.state(for: key), .savedWithMarkerConflict)
            let afterConflict = try metadata(source.sessionID, directory)
            XCTAssertFalse(afterConflict.favorite)
            XCTAssertEqual(afterConflict.markers, recovered.markers)
        }
    }

    @MainActor
    func testKeepOriginalDeliveryUsesNativeTimelineAndAcceptsEditsAcrossPromotion() async throws {
        for promote in [false, true] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, _) = try c21Session(directory)
            let manifest = ProcessingVisualTests.manifest(id: source.sessionID, frames: 48_000, audio: audio)
            let result = SessionResult(manifest: manifest, audioURL: audio, manifestURL: nil, audioIdentity: source.audioIdentity)
            let controller = AppController(recordingDirectory: directory)
            controller.receive(.finished(result))
            controller.deliveryCheckpoint = { if $0 == .committed && promote { throw Interrupted() } }
            controller.enqueueDelivery(audio, session: source.sessionID, title: source.title, format: .wav16, deleteOriginal: promote)
            try await settle(controller)
            let delivered = try XCTUnwrap(controller.completionFiles.delivered)
            XCTAssertEqual(controller.completionFiles.final, delivered)
            XCTAssertEqual(controller.completionFiles.canonical, promote ? delivered : audio)
            XCTAssertEqual(ProcessingSubject(result: result, directory: directory)?.url, promote ? delivered : audio)
            if promote {
                // Simulate completed Trash cleanup while testing edits captured before promotion.
                try FileManager.default.removeItem(at: audio)
                try controller.updateSession(source.sessionID, in: directory) { $0.retainedOriginal = nil }
            }
            var edited = source
            edited.addMarker(frame: 9_000)
            let key = MetadataAutosave.Key(directory: directory, recording: source.sessionID.uuidString)
            controller.metadata.stage(edited, replacing: source, for: key)
            XCTAssertTrue(controller.metadata.flush(key))
            XCTAssertEqual(controller.metadata.state(for: key), .saved)
            let markers = try metadata(source.sessionID, directory).markers
            XCTAssertEqual(markers.map(\.id), edited.markers.map(\.id))
            XCTAssertEqual(markers.map(\.framePosition), edited.markers.map(\.framePosition))
        }
    }

    @MainActor
    func testConcurrentScansDuringDeliveryNeverShowADuplicateOrWarning() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = AppController(recordingDirectory: directory)
        controller.deliveryCheckpoint = { _ in Thread.sleep(forTimeInterval: 0.01) }
        let sessions = try (0..<4).map { try c21Session(directory, title: "Take \($0)") }
        for (source, audio, _) in sessions {
            controller.enqueueDelivery(audio, session: source.sessionID, title: "Take", format: .wav, deleteOriginal: true)
        }
        var scans = 0
        while controller.processing.hasWork {
            async let first = reviewWork { try RecordingLibrary.scan(directory) }
            async let second = reviewWork { try RecordingLibrary.scan(directory) }
            for entries in try await [first, second] {
                XCTAssertEqual(entries.compactMap(\.metadataWarning), [])
                XCTAssertTrue(entries.allSatisfy { $0.metadata != nil }, "A delivery appeared as a separate recording")
                scans += 1
            }
        }
        XCTAssertGreaterThan(scans, 4)
        XCTAssertEqual(try RecordingLibrary.scan(directory).compactMap { $0.audio?.pathExtension }, ["wav", "wav", "wav", "wav"])
    }

    func testConcurrentScansRecoverOneJournalOnce() async throws {
        for _ in 0..<20 {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (source, audio, _) = try c21Session(directory, frames: 8_000)
            XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete", captureNotes: [],
                range: 100..<7_000, format: .caf, title: "Practice", directory: directory, failAfter: .published, preservingSession: true))
            try await withThrowingTaskGroup(of: [String].self) { group in
                for _ in 0..<4 { group.addTask { try await reviewWork { try RecordingLibrary.scan(directory).compactMap(\.metadataWarning) } } }
                for try await warnings in group { XCTAssertEqual(warnings, []) }
            }
            XCTAssertEqual(try RecordingLibrary.scan(directory).first?.metadata?.markers.map(\.framePosition), [900])
        }
    }

    @MainActor
    func testDeliveryReleasesOnlyAPlayerHoldingTheOriginal() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try c21Session(directory)
        let (_, other, _) = try c21Session(directory, title: "Other")
        let controller = AppController(recordingDirectory: directory)
        controller.playback.load(other, duration: 1)
        controller.playback.seek(0.4)
        controller.enqueueDelivery(audio, session: source.sessionID, title: "Practice", format: .wav, deleteOriginal: true)
        try await settle(controller)
        XCTAssertEqual(controller.playback.position, 0.4, "Playback of another recording must continue")
        let (third, thirdAudio, _) = try c21Session(directory, title: "Third")
        controller.playback.load(thirdAudio, duration: 1)
        controller.playback.seek(0.4)
        controller.enqueueDelivery(thirdAudio, session: third.sessionID, title: "Third", format: .wav, deleteOriginal: true)
        try await settle(controller)
        XCTAssertEqual(controller.playback.position, 0)
    }

    func testSameNameReplacementIsExactAndRecoversAtEveryStage() throws {
        for format: AudioOutputFormat in [.caf, .wav] {
            for stage: Replacement.Stage? in [.journaled, .displaced, .published, .metadataSaved, .originalsMoved, nil] {
                let directory = try c2Fixture()
                defer { try? FileManager.default.removeItem(at: directory) }
                var (source, audio, bytes) = try c21Session(directory)
                // With .wav the requested name belongs to this session's own delivery, not to its primary file.
                let occupied = directory.appendingPathComponent("Practice.\(format.suffix)")
                if format == .wav {
                    let result = try AudioProcessor.process(AudioProcessingRequest(source: audio, format: .wav, destination: occupied))
                    source.renditions = [AudioRendition(role: .delivery, url: occupied, result: result)]
                    try SessionFiles.save(source, in: directory)
                }
                let original = try Data(contentsOf: occupied)
                let before = try names(directory)
                let label = "\(format) \(String(describing: stage))"
                do {
                    let (output, _) = try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete",
                        captureNotes: [], range: 4_800..<43_200, format: format, title: "Practice", directory: directory,
                        failAfter: stage, preservingSession: true)
                    XCTAssertNil(stage)
                    XCTAssertEqual(output, occupied)
                } catch is Replacement.SimulatedCrash { XCTAssertNotNil(stage) }
                for _ in 0..<2 {
                    let entries = try RecordingLibrary.scan(directory)
                    XCTAssertEqual(entries.count, 1, label)
                    let entry = try XCTUnwrap(entries.first)
                    XCTAssertNil(entry.metadataWarning, label)
                    let archive = directory.appendingPathComponent("Replaced Originals/VoxTap-\(source.sessionID.uuidString)")
                    if stage == .journaled || stage == .displaced {
                        XCTAssertEqual(entry.audio, audio, label)
                        XCTAssertEqual(try Data(contentsOf: occupied), original, label)
                        XCTAssertEqual(try names(directory).subtracting(["Replaced Originals"]), before, label)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path), label)
                        XCTAssertEqual(entry.metadata?.markers, source.markers)
                    } else {
                        XCTAssertEqual(entry.audio, occupied, label)
                        XCTAssertEqual(try c2Decode(occupied).1, Array(bytes[4_800 * 8..<43_200 * 8]), label)
                        XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent(occupied.lastPathComponent)), original, label)
                        XCTAssertEqual(try c2Decode(archive.appendingPathComponent(audio.lastPathComponent)).1, bytes, label)
                        XCTAssertEqual(entry.metadata?.createdAt.timeIntervalSince1970 ?? 0, source.createdAt.timeIntervalSince1970, accuracy: 0.01)
                        let kept = source.markers.filter { (4_800..<43_200).contains($0.framePosition) }
                        XCTAssertEqual(entry.metadata?.markers.map(\.id), kept.map(\.id))
                        XCTAssertEqual(entry.metadata?.markers.map(\.framePosition), kept.map { $0.framePosition - 4_800 })
                        XCTAssertEqual(entry.duration ?? 0, 38_400 / 48_000, accuracy: 1e-9)
                    }
                    XCTAssertFalse(try names(directory).contains { $0.hasSuffix(".replace.json") }, label)
                }
            }
        }
    }

    func testDisplacedOriginalIsNeverOverwrittenByAnUnrelatedFile() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, bytes) = try c21Session(directory)
        XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete", captureNotes: [],
            range: 0..<20_000, format: .caf, title: "Practice", directory: directory, failAfter: .displaced, preservingSession: true))
        try Data("unrelated".utf8).write(to: audio)
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertTrue(entries.contains { $0.metadataWarning?.contains("original is safe") == true })
        XCTAssertEqual(try Data(contentsOf: audio), Data("unrelated".utf8))
        let archived = directory.appendingPathComponent("Replaced Originals/VoxTap-\(source.sessionID.uuidString)/Practice.caf")
        XCTAssertEqual(try c2Decode(archived).1, bytes)
        // Once the conflict is gone the next scan restores the original.
        try FileManager.default.removeItem(at: audio)
        XCTAssertEqual(try RecordingLibrary.scan(directory).map(\.audio), [audio])
        XCTAssertEqual(try c2Decode(audio).1, bytes)
    }

    func testRepeatedReplacementKeepsIdentityMarkersAndEveryOriginal() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("Waveforms", isDirectory: true)
        let (source, audio, bytes) = try c21Session(directory)
        var current = source, url = audio, start = 0, end = 48_000
        XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: source.sessionID, cacheDirectory: cache).timeline.upperBound, 48_000)
        for pass in 1...3 {
            let range = UInt64(1_000)..<UInt64(end - start - 1_000)
            let expected = current.markers.filter { range.contains($0.framePosition) }
            (url, current) = try Replacement.replace(source: url, sourceMetadata: current, sourceStatus: "Complete", captureNotes: [],
                range: range, format: .caf, title: "Practice", directory: directory, preservingSession: true)
            start += 1_000; end -= 1_000
            XCTAssertEqual(url.lastPathComponent, "Practice.caf", "pass \(pass)")
            XCTAssertEqual(current.sessionID, source.sessionID)
            XCTAssertEqual(current.markers.map(\.id), expected.map(\.id))
            XCTAssertEqual(try c2Decode(url).1, Array(bytes[start * 8..<end * 8]))
            XCTAssertEqual(try WaveformAnalyzer.load(url, sessionID: source.sessionID, cacheDirectory: cache).timeline.upperBound, UInt64(end - start))
            let entries = try RecordingLibrary.scan(directory)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.metadata?.notes, source.notes)
            XCTAssertEqual(entries.first?.metadata?.tags, source.tags)
            XCTAssertEqual(entries.first?.metadata?.favorite, true)
            XCTAssertEqual(entries.first?.duration ?? 0, Double(end - start) / 48_000, accuracy: 1e-9)
        }
        let archives = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Replaced Originals").path)
        XCTAssertEqual(archives.count, 3)
        let first = directory.appendingPathComponent("Replaced Originals/VoxTap-\(source.sessionID.uuidString)/Practice.caf")
        XCTAssertEqual(try c2Decode(first).1, bytes)
    }

    func testReplacementNameUsesASuffixOnlyForUnrelatedFiles() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, audio, _) = try c21Session(directory)
        XCTAssertEqual(Derivation.resolvedName("Practice", extension: "caf", in: directory, replacing: source), "Practice.caf")
        XCTAssertEqual(Derivation.resolvedName("Practice", extension: "caf", in: directory, replacing: nil), "Practice (2).caf")
        let unrelated = directory.appendingPathComponent("Other.caf")
        try Data("unrelated".utf8).write(to: unrelated)
        XCTAssertEqual(Derivation.resolvedName("Other", extension: "caf", in: directory, replacing: source), "Other (2).caf")
        let (output, _) = try Replacement.replace(source: audio, sourceMetadata: source, sourceStatus: "Complete", captureNotes: [],
            range: 0..<20_000, format: .caf, title: "Other", directory: directory, preservingSession: true)
        XCTAssertEqual(output.lastPathComponent, "Other (2).caf")
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("unrelated".utf8))
        // A case-only rename: the same file on a case-insensitive volume, a free name on a case-sensitive one.
        let item = try metadata(source.sessionID, directory)
        let (renamed, _) = try Replacement.replace(source: output, sourceMetadata: item, sourceStatus: "Complete", captureNotes: [],
            range: 0..<10_000, format: .caf, title: "OTHER (2)", directory: directory, preservingSession: true)
        XCTAssertEqual(renamed.lastPathComponent, "OTHER (2).caf")
        XCTAssertEqual(try RecordingLibrary.scan(directory).filter { $0.metadata != nil }.map(\.audio), [renamed])
    }
}

extension RecordingLifecycleTests {
    private enum SourceCase {
        case manifestOnly, uuidOnly, identitylessSidecar, modern
    }

    private func legacyFixture(_ kind: SourceCase, in directory: URL) throws -> (SessionMetadata, URL, [UInt8]) {
        var (item, audio, pcm) = try c21Session(directory)
        let sidecar = SessionFiles.url(directory, item.sessionID, ".user.json")
        let manifest = SessionFiles.url(directory, item.sessionID, ".json")
        switch kind {
        case .manifestOnly:
            try FileManager.default.removeItem(at: sidecar)
            let original = try Data(contentsOf: manifest)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            fields["startedAt"] = "2026-12-21T21:00:00.000Z"
            try JSONSerialization.data(withJSONObject: fields).write(to: manifest)
        case .uuidOnly:
            let named = SessionFiles.url(directory, item.sessionID, ".caf")
            try FileManager.default.moveItem(at: audio, to: named)
            try FileManager.default.removeItem(at: manifest)
            try FileManager.default.removeItem(at: sidecar)
            audio = named
        case .identitylessSidecar:
            item.audioIdentity = nil
            try SessionFiles.save(item, in: directory)
        case .modern: break
        }
        return (item, audio, pcm)
    }

    @MainActor
    private func trimSubject(_ id: UUID, controller: AppController) throws -> ProcessingSubject {
        let entry = try XCTUnwrap(RecordingLibrary.scan(controller.directory).first { $0.sessionID == id })
        let subject = try XCTUnwrap(ProcessingSubject(entry: entry, controller: controller))
        XCTAssertTrue(subject.inLibrary)
        return subject
    }

    @MainActor
    private func verifyReplacement(_ kind: SourceCase) throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (item, audio, pcm) = try legacyFixture(kind, in: directory)
        let controller = AppController(recordingDirectory: directory)
        let subject = try trimSubject(item.sessionID, controller: controller)
        let expected = try SessionFiles.loadIfPresent(item.sessionID, in: directory) ?? subject.metadata
        if kind == .manifestOnly {
            XCTAssertEqual(expected.createdAt, Date(timeIntervalSince1970: 1_797_886_800))
            XCTAssertEqual(expected.sourceApplication, item.sourceApplication)
        }
        let prepared = try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory)
        let range: Range<UInt64> = 4_800..<43_200
        let original = try Data(contentsOf: audio)
        let (output, result) = try Replacement.replace(source: subject.url, sourceMetadata: prepared,
            sourceStatus: subject.captureStatus, captureNotes: subject.captureNotes, range: range, format: .caf,
            title: audio.deletingPathExtension().lastPathComponent, directory: directory, preservingSession: true)
        let persisted = try SessionFiles.load(item.sessionID, in: directory)
        let (reader, actual) = try c2Decode(output)
        XCTAssertEqual(output, audio)
        XCTAssertEqual(reader.frames, UInt64(range.count))
        XCTAssertEqual(actual, Array(pcm[4_800 * 8..<43_200 * 8]))
        XCTAssertEqual(persisted.sessionID, item.sessionID)
        XCTAssertEqual(persisted.createdAt.timeIntervalSince1970, expected.createdAt.timeIntervalSince1970, accuracy: 0.00051)
        XCTAssertEqual(persisted.sourceApplication, expected.sourceApplication)
        XCTAssertEqual(persisted.audioFilename, output.lastPathComponent)
        XCTAssertEqual(persisted.audioIdentity, RecordingIdentity.read(output))
        XCTAssertNotEqual(persisted.audioIdentity, subject.file.identity)
        XCTAssertEqual(persisted.notes, expected.notes)
        XCTAssertEqual(persisted.tags, expected.tags)
        XCTAssertEqual(persisted.favorite, expected.favorite)
        let markers = expected.markers.filter { range.contains($0.framePosition) }
        XCTAssertEqual(persisted.markers.map(\.id), markers.map(\.id))
        XCTAssertEqual(persisted.markers.map(\.framePosition), markers.map { $0.framePosition - range.lowerBound })
        let archive = directory.appendingPathComponent(try XCTUnwrap(result.originalArchive))
        XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent(audio.lastPathComponent)), original)
        XCTAssertEqual(try SessionFiles.load(item.sessionID, in: archive), prepared)
        let entries = try RecordingLibrary.scan(directory)
        XCTAssertEqual(entries.map(\.id), [item.sessionID.uuidString])
        XCTAssertNil(entries.first?.metadataWarning)
        XCTAssertFalse(try names(directory).contains { $0.hasSuffix(".replace.json") || $0.hasPrefix(".voxtap-process-") })
    }

    @MainActor func testReplaceManifestOnlyLegacyCAF() throws { try verifyReplacement(.manifestOnly) }
    @MainActor func testReplaceUUIDNamedCAFWithoutSidecar() throws { try verifyReplacement(.uuidOnly) }
    @MainActor func testReplaceIdentitylessSidecarPreservesAnnotations() throws { try verifyReplacement(.identitylessSidecar) }
    @MainActor func testReplaceModernSidecarWithMatchingIdentity() throws { try verifyReplacement(.modern) }

    @MainActor
    func testLegacyPreparationIsIdempotentAndFlushesPendingEdits() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (original, _, _) = try legacyFixture(.identitylessSidecar, in: directory)
        let controller = AppController(recordingDirectory: directory)
        let subject = try trimSubject(original.sessionID, controller: controller)
        var edited = original
        edited.notes = "Saved just before replacing"
        edited.tags = ["current"]
        edited.favorite = false
        edited.markers[1].label = "Current marker"
        let key = MetadataAutosave.Key(directory: directory, recording: subject.id)
        controller.metadata.stage(edited, replacing: original, for: key)
        let prepared = try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory)
        let sidecar = SessionFiles.url(directory, original.sessionID, ".user.json")
        let before = try Data(contentsOf: sidecar)
        XCTAssertEqual(prepared.notes, edited.notes)
        XCTAssertEqual(prepared.tags, edited.tags)
        XCTAssertEqual(prepared.favorite, edited.favorite)
        XCTAssertEqual(prepared.markers, edited.markers)
        XCTAssertEqual(try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory), prepared)
        XCTAssertEqual(try Data(contentsOf: sidecar), before)

        let (_, replaced) = try Replacement.replace(source: subject.url, sourceMetadata: prepared, sourceStatus: "Complete",
            captureNotes: [], range: 4_800..<43_200, format: .caf, title: "Practice", directory: directory,
            preservingSession: true)
        XCTAssertEqual(replaced.notes, edited.notes)
        XCTAssertEqual(replaced.tags, edited.tags)
        XCTAssertEqual(replaced.favorite, edited.favorite)
        XCTAssertEqual(replaced.markers.map(\.id), [edited.markers[1].id])
        XCTAssertEqual(replaced.markers.map(\.label), ["Current marker"])
        XCTAssertEqual(replaced.markers.map(\.framePosition), [25_200])
    }

    @MainActor
    func testRejectConflictingCanonicalIdentityAfterEditorOpens() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var (item, audio, _) = try legacyFixture(.modern, in: directory)
        let controller = AppController(recordingDirectory: directory)
        let subject = try trimSubject(item.sessionID, controller: controller)
        let (_, other, _) = try c21Session(directory, title: "Unrelated")
        item.audioIdentity = RecordingIdentity.read(other)
        item.audioFilename = other.lastPathComponent
        try SessionFiles.save(item, in: directory)
        let sidecar = SessionFiles.url(directory, item.sessionID, ".user.json")
        let state = try [sidecar, audio, other].map { try Data(contentsOf: $0) }
        XCTAssertThrowsError(try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory))
        XCTAssertEqual(try [sidecar, audio, other].map { try Data(contentsOf: $0) }, state)
    }

    @MainActor
    func testRejectRemovedOrReusedSourceAfterEditorOpens() throws {
        for reuse in [false, true] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (item, audio, _) = try legacyFixture(.manifestOnly, in: directory)
            let controller = AppController(recordingDirectory: directory)
            let subject = try trimSubject(item.sessionID, controller: controller)
            let moved = directory.appendingPathComponent("Moved.caf")
            let original = try Data(contentsOf: audio)
            try FileManager.default.moveItem(at: audio, to: moved)
            let unrelated = Data("Unrelated audio path contents".utf8)
            if reuse { try unrelated.write(to: audio) }
            let before = try names(directory)
            XCTAssertThrowsError(try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory))
            XCTAssertEqual(try names(directory), before)
            XCTAssertEqual(try Data(contentsOf: moved), original)
            if reuse { XCTAssertEqual(try Data(contentsOf: audio), unrelated) }
        }
    }

    @MainActor
    func testRejectInvalidOrUnreadableSidecarWithoutOverwriting() throws {
        for payload in ["not JSON", #"{"sessionID":"wrong identifier"}"#, "Unreadable", "Unsupported"] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (item, audio, _) = try legacyFixture(.manifestOnly, in: directory)
            let controller = AppController(recordingDirectory: directory)
            let subject = try trimSubject(item.sessionID, controller: controller)
            let sidecar = SessionFiles.url(directory, item.sessionID, ".user.json")
            if payload == "Unsupported" {
                var unsupported = item
                unsupported.metadataSchemaVersion = 2
                try SessionFiles.save(unsupported, in: directory)
            } else {
                try Data(payload.utf8).write(to: sidecar)
            }
            let bytes = try Data(contentsOf: sidecar)
            let original = try Data(contentsOf: audio)
            if payload == "Unreadable" {
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sidecar.path)
                XCTAssertThrowsError(try Data(contentsOf: sidecar))
            }
            XCTAssertThrowsError(try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory))
            if payload == "Unreadable" { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar.path) }
            XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
            XCTAssertEqual(try Data(contentsOf: audio), original)
        }
    }

    @MainActor
    func testRejectAmbiguousLegacySource() throws {
        for competingSession in [false, true] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (item, audio, _) = try legacyFixture(.manifestOnly, in: directory)
            let controller = AppController(recordingDirectory: directory)
            let subject = try trimSubject(item.sessionID, controller: controller)
            if competingSession {
                var other = SessionMetadata(title: "Other session", source: "Fixture")
                other.audioFilename = audio.lastPathComponent
                try SessionFiles.save(other, in: directory)
            } else {
                try FileManager.default.copyItem(at: audio, to: SessionFiles.url(directory, item.sessionID, ".caf"))
            }
            let before = try names(directory)
            let original = try Data(contentsOf: audio)
            XCTAssertThrowsError(try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory))
            XCTAssertEqual(try names(directory), before)
            XCTAssertEqual(try Data(contentsOf: audio), original)
        }
    }

    @MainActor
    func testReplacementRejectsCanonicalChangeDuringConversion() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (item, audio, _) = try legacyFixture(.manifestOnly, in: directory)
        let controller = AppController(recordingDirectory: directory)
        let subject = try trimSubject(item.sessionID, controller: controller)
        let prepared = try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory)
        let delivered = directory.appendingPathComponent("Delivered.wav")
        let result = try AudioProcessor.process(.init(source: audio, format: .wav, destination: delivered))
        var promotion = prepared
        promotion.audioIdentity = result.outputIdentity
        promotion.audioFilename = delivered.lastPathComponent
        promotion.timelineIdentity = prepared.audioIdentity
        let promoted = promotion
        let original = try Data(contentsOf: audio)
        let before = try names(directory)
        XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: prepared, sourceStatus: "Complete",
            captureNotes: [], range: 4_800..<43_200, format: .caf, title: "Practice", directory: directory,
            preservingSession: true, progress: { stage, value in
                if stage == .converting && value == 1 {
                    try? SessionFiles.exclusively { try SessionFiles.save(promoted, in: directory) }
                }
            }))
        XCTAssertEqual(try SessionFiles.load(item.sessionID, in: directory), promoted)
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try names(directory), before)
    }

    @MainActor
    func testInterruptedLegacyReplacementRollsBackOrCommits() throws {
        for stage: Replacement.Stage in [.displaced, .published] {
            let directory = try c2Fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let (item, audio, pcm) = try legacyFixture(.identitylessSidecar, in: directory)
            let controller = AppController(recordingDirectory: directory)
            let subject = try trimSubject(item.sessionID, controller: controller)
            let prepared = try controller.metadata.establishCanonical(subject.file, fallback: subject.metadata, in: directory)
            XCTAssertThrowsError(try Replacement.replace(source: audio, sourceMetadata: prepared, sourceStatus: "Complete",
                captureNotes: [], range: 4_800..<43_200, format: .caf, title: "Practice", directory: directory,
                failAfter: stage, preservingSession: true)) { error in
                XCTAssertTrue(error is Replacement.SimulatedCrash)
            }
            for _ in 0..<2 {
                let entries = try RecordingLibrary.scan(directory)
                XCTAssertEqual(entries.map(\.id), [item.sessionID.uuidString])
                XCTAssertNil(entries.first?.metadataWarning)
                let saved = try SessionFiles.load(item.sessionID, in: directory)
                XCTAssertEqual(saved.notes, item.notes)
                XCTAssertEqual(saved.createdAt, item.createdAt)
                XCTAssertEqual(saved.audioIdentity, RecordingIdentity.read(audio))
                XCTAssertEqual(try c2Decode(audio).1, stage == .displaced ? pcm : Array(pcm[4_800 * 8..<43_200 * 8]))
                if stage == .published {
                    XCTAssertEqual(saved.markers.map(\.id), [item.markers[1].id])
                    let archive = directory.appendingPathComponent(try XCTUnwrap(saved.originalArchive))
                    XCTAssertEqual(try c2Decode(archive.appendingPathComponent(audio.lastPathComponent)).1, pcm)
                } else { XCTAssertEqual(saved, prepared) }
                XCTAssertFalse(try names(directory).contains { $0.hasSuffix(".replace.json") || $0.hasPrefix(".voxtap-process-") })
            }
        }
    }

    @MainActor
    func testWholeFileConversionLinksRenditionToLegacySession() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (item, audio, pcm) = try legacyFixture(.identitylessSidecar, in: directory)
        let controller = AppController(recordingDirectory: directory)
        let subject = try trimSubject(item.sessionID, controller: controller)
        let output = directory.appendingPathComponent("Converted.wav")
        let result = try AudioProcessor.process(.init(source: audio, sourceIdentity: subject.file.identity, format: .wav, destination: output))
        controller.recordRendition(result, at: output, source: subject.file, fallback: subject.metadata, directory: directory)
        XCTAssertNil(controller.exportError)
        let saved = try SessionFiles.load(item.sessionID, in: directory)
        XCTAssertEqual(saved.audioIdentity, subject.file.identity)
        XCTAssertEqual(saved.notes, item.notes)
        XCTAssertEqual(saved.renditions?.map(\.filename), [output.lastPathComponent])
        XCTAssertEqual(try c2Decode(output).1, pcm)
        XCTAssertEqual(try RecordingLibrary.scan(directory).map(\.id), [item.sessionID.uuidString])
    }
}
