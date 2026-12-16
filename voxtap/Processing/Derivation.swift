import Foundation

extension AudioRendition {
    init(role: Role, url: URL, result: AudioProcessingResult) {
        id = UUID()
        self.role = role
        filename = url.lastPathComponent
        identity = RecordingIdentity.read(url)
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
        id = UUID()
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
        return directory.appendingPathComponent(SessionNaming.fit(SessionNaming.sanitize(stem), suffix: suffix + "." + ext))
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
        let request = AudioProcessingRequest(source: source, sourceSessionID: sourceMetadata.sessionID, frameRange: range,
                                             format: format, destination: probe.deletingLastPathComponent()
                                                .appendingPathComponent(".voxtap-pending-\(id.uuidString).\(format.suffix)"),
                                             flacCompressionLevel: flacLevel)
        let result = try AudioProcessor.process(request, options: options, progress: progress) { staging, temporary, result in
            defer { try? FileManager.default.removeItem(at: staging) }
            let output = try SessionNaming.publish(temporary) { candidate(title, number: $0, id: id, extension: format.suffix, in: directory) }
            var item = metadata(source: sourceMetadata, sourceStatus: sourceStatus, captureNotes: captureNotes,
                                result: result, sourceFilename: source.lastPathComponent, title: title, id: id)
            item.audioFilename = output.lastPathComponent
            item.audioIdentity = RecordingIdentity.read(output)
            published = output
            try SessionFiles.save(item, in: directory)
            saved = item
        }
        guard let published, let saved else { throw CaptureError("The derivative was not published.") }
        return (published, saved, result)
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
