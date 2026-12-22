import Foundation

extension AudioRendition {
    init(role: Role, url: URL, result: AudioProcessingResult) {
        id = UUID()
        self.role = role
        filename = url.lastPathComponent
        identity = result.outputIdentity
        format = result.format
        createdAt = Date()
        frames = result.outputFrames
        sampleRate = result.sampleRate
        policy = result.policy
        counters = result.counters
        verification = result.verification
    }
}

extension SessionMarker {
    init(copying marker: SessionMarker, sessionID: UUID, frame: UInt64) {
        id = sessionID == marker.sessionID ? marker.id : UUID()
        self.sessionID = sessionID
        framePosition = frame
        label = marker.label
        createdAt = marker.createdAt
        notes = marker.notes
        estimated = marker.estimated
    }
}

enum Derivation {
    /// Markers inside `[start, end)` move into the derivative at `frame - start`; others are excluded.
    static func rebase(_ markers: [SessionMarker], into range: Range<UInt64>, sessionID: UUID) -> [SessionMarker] {
        markers.filter { range.contains($0.framePosition) }
            .sorted { $0.framePosition < $1.framePosition }
            .map { SessionMarker(copying: $0, sessionID: sessionID, frame: $0.framePosition - range.lowerBound) }
    }

    /// Metadata for a new derivative. Notes, tags and the source application are inherited;
    /// favorite status is not, because a favorite marks the specific item the user chose.
    static func metadata(source: SessionMetadata, sourceStatus: String, captureNotes: [String],
                         result: AudioProcessingResult, sourceFilename: String?, title: String,
                         id: UUID = UUID(), date: Date = Date()) -> SessionMetadata {
        var item = SessionMetadata(sessionID: id, title: title, source: source.sourceApplication, date: date)
        item.notes = source.notes
        item.tags = source.tags
        item.markers = rebase(source.markers, into: result.sourceRange, sessionID: id)
        let whole = result.sourceRange == 0..<result.sourceFrames
        let converted = !result.policy.isExact || result.format.container != containerOf(sourceFilename)
        item.derivation = AudioDerivation(
            sourceSessionID: source.sessionID, sourceTitle: source.titleForDisplay, sourceFilename: sourceFilename,
            sourceFrameRange: result.sourceRange, sourceFrameCount: result.sourceFrames,
            sourceSampleRate: result.sampleRate, sourceCaptureStatus: sourceStatus, sourceCaptureNotes: captureNotes,
            operation: whole ? .convert : (converted ? .trimAndConvert : .trim), outputFormat: result.format,
            outputFrameCount: result.outputFrames, createdAt: date, policy: result.policy,
            quantizationApplied: !result.policy.isExact, counters: result.counters, verification: result.verification,
            flacCompressionLevel: result.flacCompressionLevel, processingComplete: true)
        return item
    }

    static func containerOf(_ filename: String?) -> AudioOutputFormat.Container? {
        switch (filename as NSString?)?.pathExtension.lowercased() {
        case "caf": .caf
        case "wav": .wav
        case "flac": .flac
        case "m4a": .m4a
        default: nil
        }
    }

    /// A unique library filename such as "Conversation practice — Trimmed.flac".
    static func candidate(_ stem: String, number: Int, id: UUID, extension ext: String, in directory: URL) -> URL {
        let suffix = number == 1 ? "" : number == 101 ? " (\(id.uuidString.prefix(8)))" : " (\(number))"
        return directory.appendingPathComponent(SessionNaming.fit(SessionNaming.outputStem(stem), suffix: suffix + "." + ext))
    }

    /// The filename a save will receive now, so the editor shows a collision suffix before saving.
    static func resolvedName(_ stem: String, extension ext: String, in directory: URL, replacing session: SessionMetadata?) -> String {
        for number in 1...100 {
            let url = candidate(stem, number: number, id: UUID(), extension: ext, in: directory)
            let free = session.map { Replacement.canReplace(at: url, session: $0) } ?? !FileManager.default.fileExists(atPath: url.path)
            if free { return url.lastPathComponent }
        }
        return candidate(stem, number: 1, id: UUID(), extension: ext, in: directory).lastPathComponent
    }

    /// Creates a verified derivative as a new recording in `directory`. The source is only read.
    @discardableResult
    static func saveAsNew(source: URL, sourceMetadata: SessionMetadata, sourceStatus: String, captureNotes: [String],
                          range: Range<UInt64>?, format: AudioOutputFormat, title: String, directory: URL,
                          flacLevel: Int? = nil, options: ProcessingOptions = ProcessingOptions(),
                          progress: @Sendable (ProcessingStage, Double) -> Void = { _, _ in }) throws -> (URL, SessionMetadata, AudioProcessingResult) {
        let id = UUID()
        let probe = candidate(title, number: 1, id: id, extension: format.suffix, in: directory)
        var published: URL?
        var saved: SessionMetadata?
        let request = AudioProcessingRequest(source: source, sourceSessionID: sourceMetadata.sessionID,
                                             sourceIdentity: sourceMetadata.audioIdentity, frameRange: range,
                                             format: format, destination: probe.deletingLastPathComponent()
                                                .appendingPathComponent(".voxtap-pending-\(id.uuidString).\(format.suffix)"),
                                             flacCompressionLevel: flacLevel)
        let result = try AudioProcessor.process(request, options: options, progress: progress) { staging, temporary, result in
            defer { try? FileManager.default.removeItem(at: staging) }
            let output = try SessionNaming.publish(temporary) { candidate(title, number: $0, id: id, extension: format.suffix, in: directory) }
            var item = metadata(source: sourceMetadata, sourceStatus: sourceStatus, captureNotes: captureNotes,
                                result: result, sourceFilename: source.lastPathComponent, title: title, id: id)
            item.audioFilename = output.lastPathComponent
            item.audioIdentity = result.outputIdentity
            published = output
            try SessionFiles.save(item, in: directory)
            saved = item
        }
        guard let published, let saved else { throw CaptureError("The derivative was not published.") }
        return (published, saved, result)
    }
}

/// Delivery publication is separate from codec verification and editable metadata.
/// A journal written before the exclusive move provides evidence of ownership on restart.
enum DeliveryPublication {
    /// Transaction boundaries, in order. Tests interrupt the process at each one.
    enum Stage: String, CaseIterable, Sendable {
        case verified, journaled, published, committed, originalTrashed, cleanupRecorded
    }

    struct Intent: Sendable {
        let session: UUID
        let source: URL
        let sourceIdentity: RecordingIdentity
        let destination: URL
        let deleteOriginal: Bool
        var checkpoint: @Sendable (Stage) throws -> Void = { _ in }
        var journalURL: URL { SessionFiles.url(source.deletingLastPathComponent(), session, ".delivery.json") }
    }

    struct Journal: Codable, Sendable {
        let session: UUID
        let source: String
        let sourceIdentity: RecordingIdentity
        let destination: String
        let destinationIdentity: RecordingIdentity
        let rendition: AudioRendition
        let deleteOriginal: Bool
    }

    static func publish(_ intent: Intent, staging: URL, temporary: URL, result: AudioProcessingResult) throws {
        let directory = intent.source.deletingLastPathComponent()
        guard intent.destination.deletingLastPathComponent() == directory,
              result.verification.level == "full", result.verification.containerMatched,
              result.verification.frames == result.outputFrames,
              result.sourceRange == 0..<result.sourceFrames, result.sourceFrames == result.outputFrames,
              RecordingIdentity.read(intent.source) == intent.sourceIdentity,
              RecordingIdentity.read(temporary) == result.outputIdentity else {
            throw CaptureError("Cannot publish a delivery without verified output and an unchanged source.")
        }
        try intent.checkpoint(.verified)
        ProcessingStaging.claim(intent.journalURL)
        var journaled = false
        do {
            guard !FileManager.default.fileExists(atPath: intent.journalURL.path) else {
                throw CaptureError("A previous delivery needs recovery before retrying.")
            }
            var rendition = AudioRendition(role: .delivery, url: temporary, result: result)
            rendition.filename = intent.destination.lastPathComponent
            let journal = Journal(session: intent.session, source: intent.source.lastPathComponent,
                                  sourceIdentity: intent.sourceIdentity, destination: intent.destination.lastPathComponent,
                                  destinationIdentity: result.outputIdentity, rendition: rendition, deleteOriginal: intent.deleteOriginal)
            try SessionFiles.write(journal, to: intent.journalURL)
            journaled = true
            try intent.checkpoint(.journaled)
            try moveRecordingExclusively(from: temporary, to: intent.destination)
            try? FileManager.default.removeItem(at: staging)
        } catch {
            // Nothing was published, so this attempt's journal describes nothing to recover.
            if journaled { try? FileManager.default.removeItem(at: intent.journalURL) }
            ProcessingStaging.release(intent.journalURL)
            throw error
        }
    }

    static func read(_ url: URL, directory: URL) throws -> Journal {
        let journal = try SessionFiles.read(Journal.self, from: url)
        guard url.lastPathComponent == SessionFiles.url(directory, journal.session, ".delivery.json").lastPathComponent,
              SessionFiles.child(journal.source, of: directory) != nil,
              SessionFiles.child(journal.destination, of: directory) != nil,
              journal.source != journal.destination,
              journal.rendition.filename == journal.destination,
              journal.rendition.identity == journal.destinationIdentity,
              journal.rendition.verification.level == "full", journal.rendition.verification.containerMatched,
              journal.rendition.verification.frames == journal.rendition.frames else {
            throw CaptureError("Malformed delivery journal.")
        }
        return journal
    }

    static func attach(_ journal: Journal, directory: URL, to item: inout SessionMetadata, promote: Bool) throws {
        guard item.sessionID == journal.session,
              let source = SessionFiles.child(journal.source, of: directory),
              let destination = SessionFiles.child(journal.destination, of: directory),
              RecordingIdentity.read(destination) == journal.destinationIdentity else {
            throw CaptureError("The verified delivery changed before its metadata could be committed.")
        }
        let canonicalAlreadyDelivered = item.audioIdentity == journal.destinationIdentity && item.audioFilename == journal.destination
        guard canonicalAlreadyDelivered || (item.audioFilename == journal.source && item.audioIdentity == journal.sourceIdentity
                && RecordingIdentity.read(source) == journal.sourceIdentity) else {
            throw CaptureError("The original session changed during delivery. No original was removed.")
        }
        var renditions = item.renditions ?? []
        if !renditions.contains(where: { $0.id == journal.rendition.id || $0.identity == journal.destinationIdentity }) {
            renditions.append(journal.rendition)
        }
        item.renditions = renditions
        if promote && !canonicalAlreadyDelivered {
            item.timelineIdentity = item.timelineIdentity ?? journal.sourceIdentity
            item.retainedOriginal = .init(filename: journal.source, identity: journal.sourceIdentity)
            item.audioFilename = journal.destination
            item.audioIdentity = journal.destinationIdentity
        }
    }

    /// Called during library recovery. Only attach proven published output; never delete on restart.
    static func recover(_ url: URL, directory: URL) throws {
        try SessionFiles.exclusively { try recoverExclusively(url, directory: directory) }
    }

    private static func recoverExclusively(_ url: URL, directory: URL) throws {
        // Another scan may have resolved this journal while we waited.
        guard !ProcessingStaging.isActive(url), FileManager.default.fileExists(atPath: url.path) else { return }
        let journal = try read(url, directory: directory)
        guard let source = SessionFiles.child(journal.source, of: directory),
              let destination = SessionFiles.child(journal.destination, of: directory) else {
            throw CaptureError("Invalid delivery paths.")
        }
        if RecordingIdentity.read(destination) == journal.destinationIdentity {
            var item = try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, journal.session, ".user.json"))
            let before = item
            try attach(journal, directory: directory, to: &item, promote: false)
            // The canonical commit happened and cleanup had begun: the original already left the library.
            if journal.deleteOriginal, item.retainedOriginal?.identity == journal.sourceIdentity,
               !FileManager.default.fileExists(atPath: source.path) {
                item.retainedOriginal = nil
                item.originalArchive = "Trash"
            }
            if item != before {
                item.updatedAt = Date()
                try SessionFiles.save(item, in: directory)
            }
        } else {
            guard RecordingIdentity.read(source) == journal.sourceIdentity else {
                throw CaptureError("Neither the verified delivery nor the expected original could be located.")
            }
            // Publication never completed, or an unrelated file occupied the destination. Leave both alone.
        }
        try FileManager.default.removeItem(at: url)
    }
}

/// Process-wide registry of staging folders owned by running operations.
enum ProcessingStaging {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active = Set<String>()

    static func claim(_ url: URL) { lock.withLock { _ = active.insert(url.standardizedFileURL.path) } }
    static func release(_ url: URL) { lock.withLock { _ = active.remove(url.standardizedFileURL.path) } }
    static func isActive(_ url: URL) -> Bool { lock.withLock { active.contains(url.standardizedFileURL.path) } }

    /// Removes abandoned `.voxtap-process-*` folders: owned by VoxTap by name, not claimed by a running
    /// operation, not referenced by a replacement journal, and older than `age`.
    static func cleanAbandoned(in directory: URL, referenced: Set<String>, age: TimeInterval = 3_600) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(".voxtap-process-") && !referenced.contains(name) {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard !isActive(url),
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate, Date().timeIntervalSince(modified) > age else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
