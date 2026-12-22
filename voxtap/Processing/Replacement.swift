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
        // nil for legacy journals. A new transaction ID distinguishes repeated replacements.
        var transactionID: UUID? = nil
        var previousMetadata: SessionMetadata? = nil
        var additionalOriginals: [String: RecordingIdentity]? = nil
        /// One of this session's own files that occupies the requested name. It moves into the archive
        /// before publication, and recovery returns it if publication never happened.
        var displaced: String? = nil

        func originalIdentity(_ name: String) -> RecordingIdentity? {
            name == sourceAudio ? sourceAudioIdentity : additionalOriginals?[name]
        }
    }

    enum Stage: Int, Comparable, Sendable {
        case journaled, displaced, published, metadataSaved, originalsMoved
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
                        flacLevel: Int? = nil, failAfter: Stage? = nil, preservingSession: Bool = false,
                        checkpoint: @escaping (Stage) throws -> Void = { _ in },
                        progress: @Sendable (ProcessingStage, Double) -> Void = { _, _ in }) throws -> (URL, SessionMetadata) {
        guard audio.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
              let sourceIdentity = RecordingIdentity.read(audio) else {
            throw CaptureError("Only a recording stored in the library folder can be replaced.")
        }
        func reached(_ stage: Stage) throws {
            try checkpoint(stage)
            if failAfter == stage { throw SimulatedCrash() }
        }
        let id = UUID()
        let journalURL = journalURL(directory, id)
        ProcessingStaging.claim(journalURL)
        defer { ProcessingStaging.release(journalURL) }
        if preservingSession {
            guard sourceMetadata.audioFilename == audio.lastPathComponent, sourceMetadata.audioIdentity == sourceIdentity else {
                throw CaptureError("Only the session's current canonical recording can be replaced.")
            }
        }
        var outcome: (URL, SessionMetadata)?
        let request = AudioProcessingRequest(source: audio, sourceSessionID: sourceMetadata.sessionID,
                                             sourceIdentity: sourceMetadata.audioIdentity ?? sourceIdentity, frameRange: range,
                                             format: format,
                                             destination: directory.appendingPathComponent(".voxtap-pending-\(id.uuidString).\(format.suffix)"),
                                             flacCompressionLevel: flacLevel)
        _ = try AudioProcessor.process(request, options: ProcessingOptions(), progress: progress) { staging, temporary, result in
            // Encoding and verification run outside the lock. Revalidate and reserve publication
            // against the current canonical association before any original can be displaced.
            try SessionFiles.exclusively {
                try RecordingFile(url: audio, identity: sourceIdentity).check()
                let current: SessionMetadata
                if preservingSession {
                    guard let stored = try SessionFiles.loadIfPresent(sourceMetadata.sessionID, in: directory),
                          stored.audioIdentity == sourceIdentity, stored.audioFilename == audio.lastPathComponent else {
                        throw CaptureError("The canonical recording changed while the replacement was processing.")
                    }
                    current = stored
                    guard !FileManager.default.fileExists(atPath: SessionFiles.url(directory, current.sessionID, ".rename.json").path),
                          !FileManager.default.fileExists(atPath: SessionFiles.url(directory, current.sessionID, ".delivery.json").path) else {
                        throw CaptureError("Recover the pending rename or delivery before replacing this recording.")
                    }
                } else { current = sourceMetadata }
                let baseArchive = "\(archiveFolder)/VoxTap-\(sourceMetadata.sessionID.uuidString)"
                let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent(baseArchive).path)
                guard !exists || preservingSession else {
                    throw CaptureError("A replaced original for this recording already exists in “\(archiveFolder)”. Move it before replacing again.")
                }
                let archive = exists ? baseArchive + "-" + id.uuidString : baseArchive
                let stagedIdentity = result.outputIdentity
                var derivative = Derivation.metadata(source: current, sourceStatus: sourceStatus, captureNotes: captureNotes,
                                                     result: result, sourceFilename: audio.lastPathComponent, title: title,
                                                     id: preservingSession ? sourceMetadata.sessionID : id)
                if preservingSession {
                    derivative.favorite = current.favorite
                    derivative.createdAt = current.createdAt
                }
                derivative.audioIdentity = stagedIdentity
                derivative.originalArchive = archive
                var journal = Journal(sourceSessionID: sourceMetadata.sessionID,
                                      sourceFiles: sessionFiles(sourceMetadata.sessionID, audio: audio, directory: directory),
                                      sourceAudio: audio.lastPathComponent, sourceAudioIdentity: sourceIdentity,
                                      staging: staging.lastPathComponent, stagedFilename: temporary.lastPathComponent,
                                      stagedIdentity: stagedIdentity, derivative: derivative, archive: archive)
                if preservingSession {
                    journal.transactionID = id
                    journal.previousMetadata = current
                    var originals: [String: RecordingIdentity] = [:]
                    for rendition in current.renditions ?? [] {
                        if let identity = rendition.identity, rendition.filename != audio.lastPathComponent {
                            originals[rendition.filename] = identity
                        }
                    }
                    if let retained = current.retainedOriginal { originals[retained.filename] = retained.identity }
                    journal.additionalOriginals = originals
                }
                // Reserve a final name in the journal before the exclusive move.
                let published = try SessionNaming.publish(temporary, candidate: {
                    Derivation.candidate(title, number: $0, id: id, extension: format.suffix, in: directory)
                }, move: { from, to in
                    journal.derivative.audioFilename = to.lastPathComponent
                    journal.displaced = preservingSession ? ownFile(at: to, journal: journal) : nil
                    try SessionFiles.write(journal, to: journalURL)
                    try reached(.journaled)
                    if journal.displaced != nil {
                        try FileManager.default.createDirectory(at: directory.appendingPathComponent(archive, isDirectory: true),
                                                                withIntermediateDirectories: true)
                        try displace(journal, directory: directory)
                        try reached(.displaced)
                    }
                    do { try moveRecordingExclusively(from: from, to: to) } catch {
                        try restoreDisplaced(journal, directory: directory)
                        throw error
                    }
                })
                try reached(.published)
                outcome = (published, try complete(journal, journalURL: journalURL, directory: directory, reached: reached))
            }
        }
        guard let outcome else { throw CaptureError("The replacement did not complete.") }
        return outcome
    }

    struct SimulatedCrash: Error {}

    /// The session's own file at `url`, matched by identity so case variants on a case-insensitive volume count.
    private static func ownFile(at url: URL, journal: Journal) -> String? {
        guard let occupant = RecordingIdentity.read(url) else { return nil }
        if occupant == journal.sourceAudioIdentity { return journal.sourceAudio }
        return journal.additionalOriginals?.first { $0.value == occupant }?.key
    }

    /// Whether `url` is free for a replacement of this session: unused, or held by one of its own files.
    static func canReplace(at url: URL, session: SessionMetadata) -> Bool {
        guard let occupant = RecordingIdentity.read(url) else { return !FileManager.default.fileExists(atPath: url.path) }
        return occupant == session.audioIdentity || occupant == session.retainedOriginal?.identity
            || session.renditions?.contains { $0.identity == occupant } == true
    }

    private static func displace(_ journal: Journal, directory: URL) throws {
        guard let name = journal.displaced, let identity = journal.originalIdentity(name),
              let from = SessionFiles.child(name, of: directory),
              let to = SessionFiles.child(name, of: directory.appendingPathComponent(journal.archive, isDirectory: true)),
              RecordingIdentity.read(from) == identity else {
            throw CaptureError("The original changed before it could be archived. Nothing was replaced.")
        }
        do { try moveRecordingExclusively(from: from, to: to) }
        // A name collision inside the archive is a failure, not a reason to try another output name.
        catch { throw CaptureError("The original could not be archived, so nothing was replaced. \(error.localizedDescription)") }
    }

    /// Returns a displaced original to its name after an unpublished replacement. Never overwrites: if the
    /// name is taken, the original stays in the archive, the journal is kept and the conflict is reported.
    private static func restoreDisplaced(_ journal: Journal, directory: URL) throws {
        guard let name = journal.displaced, let identity = journal.originalIdentity(name),
              let home = SessionFiles.child(name, of: directory) else { return }
        let archive = directory.appendingPathComponent(journal.archive, isDirectory: true)
        guard RecordingIdentity.read(home) != identity, let archived = SessionFiles.child(name, of: archive),
              RecordingIdentity.read(archived) == identity else { return }
        do { try moveRecordingExclusively(from: archived, to: home) } catch {
            throw CaptureError("The original is safe in “\(journal.archive)” but could not return to the library. \(error.localizedDescription)")
        }
        rmdir(archive.path) // Removes only an empty folder.
    }

    @discardableResult
    private static func complete(_ journal: Journal, journalURL: URL, directory: URL, reached: (Stage) throws -> Void) throws -> SessionMetadata {
        if let previous = journal.previousMetadata {
            return try SessionFiles.exclusively {
                try completePreservingSession(journal, previous: previous, journalURL: journalURL, directory: directory, reached: reached)
            }
        }
        try SessionFiles.save(journal.derivative, in: directory)
        try reached(.metadataSaved)
        let archive = directory.appendingPathComponent(journal.archive, isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        for name in journal.sourceFiles {
            guard let from = SessionFiles.child(name, of: directory) else { continue }
            guard FileManager.default.fileExists(atPath: from.path) else { continue }
            if name == journal.sourceAudio, RecordingIdentity.read(from) != journal.sourceAudioIdentity { continue }
            try moveRecordingExclusively(from: from, to: archive.appendingPathComponent(name))
        }
        try reached(.originalsMoved)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(journal.staging, isDirectory: true))
        try FileManager.default.removeItem(at: journalURL)
        return journal.derivative
    }

    /// Same-session replacement: save a recoverable copy of old metadata first, commit the new
    /// canonical metadata, then archive only identity-matched audio files. Keep the capture
    /// manifest unchanged in the active session; the archive gets a copy for provenance.
    private static func completePreservingSession(_ journal: Journal, previous: SessionMetadata,
                                                   journalURL: URL, directory: URL, reached: (Stage) throws -> Void) throws -> SessionMetadata {
        guard previous.sessionID == journal.sourceSessionID, journal.derivative.sessionID == previous.sessionID,
              let output = SessionFiles.child(journal.derivative.audioFilename, of: directory),
              RecordingIdentity.read(output) == journal.stagedIdentity else {
            throw CaptureError("The published replacement no longer matches its journal.")
        }
        guard var current = try SessionFiles.loadIfPresent(previous.sessionID, in: directory) else {
            throw CaptureError("The session metadata disappeared before replacement could commit.")
        }
        let committed = current.audioIdentity == journal.stagedIdentity
        guard committed || (current.audioIdentity == journal.sourceAudioIdentity && current.audioFilename == journal.sourceAudio) else {
            throw CaptureError("The recording changed while a replacement was pending.")
        }
        let archive = directory.appendingPathComponent(journal.archive, isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let archivedMetadata = SessionFiles.url(archive, previous.sessionID, ".user.json")
        if FileManager.default.fileExists(atPath: archivedMetadata.path) {
            let archived = try SessionFiles.read(SessionMetadata.self, from: archivedMetadata)
            guard archived.sessionID == previous.sessionID, archived.audioIdentity == previous.audioIdentity else {
                throw CaptureError("The replacement archive contains unrelated metadata.")
            }
        } else { try SessionFiles.save(committed ? previous : current, in: archive) }
        let manifest = SessionFiles.url(directory, previous.sessionID, ".json")
        let archivedManifest = SessionFiles.url(archive, previous.sessionID, ".json")
        if FileManager.default.fileExists(atPath: manifest.path), !FileManager.default.fileExists(atPath: archivedManifest.path) {
            try FileManager.default.copyItem(at: manifest, to: archivedManifest)
        }
        if !committed {
            // Keep annotations saved while the replacement was processing. The title is the one just chosen.
            var next = journal.derivative
            next.notes = current.notes
            next.tags = current.tags
            next.favorite = current.favorite
            if let derivation = next.derivation {
                next.markers = Derivation.rebase(current.markers, into: derivation.sourceFrameRange, sessionID: current.sessionID)
            }
            next.updatedAt = Date()
            try SessionFiles.save(next, in: directory)
            current = next
        }
        try reached(.metadataSaved)
        var originals = journal.additionalOriginals ?? [:]
        originals[journal.sourceAudio] = journal.sourceAudioIdentity
        for (name, identity) in originals {
            guard let from = SessionFiles.child(name, of: directory), let to = SessionFiles.child(name, of: archive),
                  from != output || name == journal.displaced else { continue }
            if RecordingIdentity.read(from) == identity {
                try moveRecordingExclusively(from: from, to: to)
            } else if name == journal.displaced, RecordingIdentity.read(to) != identity {
                throw CaptureError("The archived original could not be verified. The journal was kept.")
            } else if RecordingIdentity.read(to) != identity, FileManager.default.fileExists(atPath: from.path) {
                throw CaptureError("An original changed before archival. No unrelated file was removed.")
            }
        }
        try reached(.originalsMoved)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(journal.staging, isDirectory: true))
        try FileManager.default.removeItem(at: journalURL)
        return current
    }

    enum Recovery: Equatable { case rolledForward, rolledBack }

    /// Resolves an interrupted replacement. Throws when the evidence is ambiguous; the journal is then kept.
    @discardableResult
    static func recover(_ journalURL: URL, directory: URL) throws -> Recovery? {
        try SessionFiles.exclusively { try recoverExclusively(journalURL, directory: directory) }
    }

    private static func recoverExclusively(_ journalURL: URL, directory: URL) throws -> Recovery? {
        // Another scan may have resolved this journal while we waited.
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return nil }
        let journal = try SessionFiles.read(Journal.self, from: journalURL)
        guard journalURL.lastPathComponent == self.journalURL(directory, journal.transactionID ?? journal.derivative.sessionID).lastPathComponent,
              let staging = SessionFiles.child(journal.staging, of: directory), journal.staging.hasPrefix(".voxtap-process-"),
              let source = SessionFiles.child(journal.sourceAudio, of: directory),
              !journal.archive.contains(".."), journal.archive.hasPrefix(archiveFolder + "/") else {
            throw CaptureError("Malformed recording replacement journal.")
        }
        if let name = journal.derivative.audioFilename, let published = SessionFiles.child(name, of: directory),
           RecordingIdentity.read(published) == journal.stagedIdentity {
            try complete(journal, journalURL: journalURL, directory: directory, reached: { _ in })
            return .rolledForward
        }
        try restoreDisplaced(journal, directory: directory)
        // Discard the staged derivative only while the original is verifiably in place.
        if RecordingIdentity.read(source) == journal.sourceAudioIdentity {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.removeItem(at: journalURL)
            return .rolledBack
        }
        throw CaptureError("An interrupted recording replacement could not be resolved. Its journal was kept.")
    }
}
