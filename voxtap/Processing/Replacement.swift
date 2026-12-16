import Foundation

/// Replaces a library entry with a verified trimmed derivative without editing the original in place.
///
/// 1. Produce and fully verify the derivative in a uniquely owned staging folder.
/// 2. Journal the intended replacement (`VoxTap-<new>.replace.json`).
/// 3. Publish the derivative with an exclusive move.
/// 4. Save the derivative's metadata (new UUID, provenance, rebased markers).
/// 5. Move the original audio, capture manifest and metadata into
///    `Replaced Originals/VoxTap-<source>/` with exclusive moves.
/// 6. Remove the journal.
/// A library scan recovers an interrupted transaction: forward once the derivative is published,
/// otherwise back to the untouched original.
enum Replacement {
    static let archiveFolder = "Replaced Originals"

    struct Journal: Codable {
        let sourceSessionID: UUID
        let sourceFiles: [String]
        let sourceAudio: String
        let sourceAudioIdentity: RecordingIdentity
        let staging: String
        let stagedFilename: String
        let stagedIdentity: RecordingIdentity
        var derivative: SessionMetadata
        let archive: String
    }

    enum Stage: Int, Comparable, Sendable {
        case journaled, published, metadataSaved, originalsMoved
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    static func journalURL(_ directory: URL, _ id: UUID) -> URL { SessionFiles.url(directory, id, ".replace.json") }

    /// The source files that belong to a session in its directory.
    static func sessionFiles(_ id: UUID, audio: URL, directory: URL) -> [String] {
        var names = [audio.lastPathComponent]
        for suffix in [".json", ".user.json"] {
            let url = SessionFiles.url(directory, id, suffix)
            if FileManager.default.fileExists(atPath: url.path) { names.append(url.lastPathComponent) }
        }
        return names
    }

    /// Runs the whole transaction. `failAfter` simulates a crash after a stage for recovery tests.
    @discardableResult
    static func replace(source audio: URL, sourceMetadata: SessionMetadata, sourceStatus: String, captureNotes: [String],
                        range: Range<UInt64>, format: AudioOutputFormat, title: String, directory: URL,
                        flacLevel: Int? = nil, failAfter: Stage? = nil,
                        progress: @Sendable (ProcessingStage, Double) -> Void = { _, _ in }) throws -> (URL, SessionMetadata) {
        guard audio.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
              let sourceIdentity = RecordingIdentity.read(audio) else {
            throw CaptureError("Only a recording stored in the library folder can be replaced.")
        }
        let id = UUID()
        let journalURL = journalURL(directory, id)
        let archive = "\(archiveFolder)/VoxTap-\(sourceMetadata.sessionID.uuidString)"
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(archive).path) else {
            throw CaptureError("A replaced original for this recording already exists in “\(archiveFolder)”. Move it before replacing again.")
        }
        var outcome: (URL, SessionMetadata)?
        let request = AudioProcessingRequest(source: audio, sourceSessionID: sourceMetadata.sessionID, frameRange: range,
                                             format: format,
                                             destination: directory.appendingPathComponent(".voxtap-pending-\(id.uuidString).\(format.suffix)"),
                                             flacCompressionLevel: flacLevel)
        _ = try AudioProcessor.process(request, options: ProcessingOptions(), progress: progress) { staging, temporary, result in
            guard let stagedIdentity = RecordingIdentity.read(temporary) else { throw CaptureError("The staged derivative disappeared.") }
            var derivative = Derivation.metadata(source: sourceMetadata, sourceStatus: sourceStatus, captureNotes: captureNotes,
                                                 result: result, sourceFilename: audio.lastPathComponent, title: title, id: id)
            derivative.audioIdentity = stagedIdentity
            derivative.originalArchive = archive
            var journal = Journal(sourceSessionID: sourceMetadata.sessionID,
                                  sourceFiles: sessionFiles(sourceMetadata.sessionID, audio: audio, directory: directory),
                                  sourceAudio: audio.lastPathComponent, sourceAudioIdentity: sourceIdentity,
                                  staging: staging.lastPathComponent, stagedFilename: temporary.lastPathComponent,
                                  stagedIdentity: stagedIdentity, derivative: derivative, archive: archive)
            // Reserve a final name in the journal before the exclusive move.
            let published = try SessionNaming.publish(temporary, candidate: {
                Derivation.candidate(title, number: $0, id: id, extension: format.suffix, in: directory)
            }, move: { from, to in
                journal.derivative.audioFilename = to.lastPathComponent
                try SessionFiles.write(journal, to: journalURL)
                if failAfter == .journaled { throw SimulatedCrash() }
                try moveRecordingExclusively(from: from, to: to)
            })
            if failAfter == .published { throw SimulatedCrash() }
            try complete(journal, journalURL: journalURL, directory: directory, failAfter: failAfter)
            outcome = (published, journal.derivative)
        }
        guard let outcome else { throw CaptureError("The replacement did not complete.") }
        return outcome
    }

    struct SimulatedCrash: Error {}

    private static func complete(_ journal: Journal, journalURL: URL, directory: URL, failAfter: Stage?) throws {
        try SessionFiles.save(journal.derivative, in: directory)
        if failAfter == .metadataSaved { throw SimulatedCrash() }
        let archive = directory.appendingPathComponent(journal.archive, isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        for name in journal.sourceFiles {
            guard let from = SessionFiles.child(name, of: directory) else { continue }
            guard FileManager.default.fileExists(atPath: from.path) else { continue }
            if name == journal.sourceAudio, RecordingIdentity.read(from) != journal.sourceAudioIdentity { continue }
            try moveRecordingExclusively(from: from, to: archive.appendingPathComponent(name))
        }
        if failAfter == .originalsMoved { throw SimulatedCrash() }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(journal.staging, isDirectory: true))
        try FileManager.default.removeItem(at: journalURL)
    }

    enum Recovery: Equatable { case rolledForward, rolledBack }

    /// Resolves an interrupted replacement. Throws when the evidence is ambiguous; the journal is then kept.
    @discardableResult
    static func recover(_ journalURL: URL, directory: URL) throws -> Recovery {
        let journal = try SessionFiles.read(Journal.self, from: journalURL)
        guard journalURL.lastPathComponent == self.journalURL(directory, journal.derivative.sessionID).lastPathComponent,
              let staging = SessionFiles.child(journal.staging, of: directory), journal.staging.hasPrefix(".voxtap-process-"),
              let source = SessionFiles.child(journal.sourceAudio, of: directory),
              !journal.archive.contains(".."), journal.archive.hasPrefix(archiveFolder + "/") else {
            throw CaptureError("Malformed recording replacement journal.")
        }
        let staged = staging.appendingPathComponent(journal.stagedFilename)
        if let name = journal.derivative.audioFilename, let published = SessionFiles.child(name, of: directory),
           RecordingIdentity.read(published) == journal.stagedIdentity {
            try complete(journal, journalURL: journalURL, directory: directory, failAfter: nil)
            return .rolledForward
        }
        if RecordingIdentity.read(staged) == journal.stagedIdentity || RecordingIdentity.read(source) == journal.sourceAudioIdentity {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.removeItem(at: journalURL)
            return .rolledBack
        }
        throw CaptureError("An interrupted recording replacement could not be resolved. Its journal was kept.")
    }
}
