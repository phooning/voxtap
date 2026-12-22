import Foundation

struct CaptureIndex: Decodable, Sendable {
    struct Source: Decodable, Sendable { let name: String }
    struct Format: Decodable, Sendable {
        let sampleRate: Double
        let channelCount: Int
        let bitsPerChannel: UInt32?
        let sampleRepresentation: String?
    }
    struct Verification: Decodable, Sendable { let storedFrames: UInt64 }
    struct Writer: Decodable, Sendable { let framesWritten: UInt64 }
    let id: UUID
    let startedAt: Date?
    let attemptedAt: Date?
    let outputFilename: String?
    let target: Source?
    let format: Format?
    let status: String?
    let duration: Double?
    let fileVerification: Verification?
    let writer: Writer?
    let errors: [String]?
    let warnings: [String]?
    let sampleContinuityObserved: Bool?
    let termination: String?

    /// Mirrors `SessionManifest.finishedNormally` for a capture whose errors did not end the recording.
    var finishedWithCaptureErrors: Bool {
        status == "incomplete" && termination == "user" && (writer?.framesWritten ?? 0) > 0 &&
            fileVerification?.storedFrames == writer?.framesWritten
    }
}

struct LibraryRecording: Identifiable, Sendable {
    enum Status: String, CaseIterable, Identifiable, Sendable {
        case complete = "Complete", warnings = "Complete with warnings", incomplete = "Incomplete", interrupted = "Interrupted",
             failed = "Failed", unknown = "Unknown", missing = "Missing file"
        var id: Self { self }
        var icon: String {
            switch self {
            case .complete: "checkmark.circle"
            case .warnings, .incomplete, .interrupted, .failed: "exclamationmark.triangle"
            case .unknown: "questionmark.circle"
            case .missing: "questionmark.folder"
            }
        }
    }

    let id: String
    var metadata: SessionMetadata?
    let capture: CaptureIndex?
    let audio: URL?
    var audioIdentity: RecordingIdentity? = nil
    let diagnostics: URL?
    let date: Date
    let bytes: Int64
    let status: Status
    let metadataWarning: String?
    var renditions: [LinkedRendition] = []
    var retainedOriginal: URL?

    struct LinkedRendition: Sendable, Identifiable {
        let rendition: AudioRendition
        let url: URL?
        var id: UUID { rendition.id }
    }

    var derivation: AudioDerivation? { metadata?.derivation }
    var recordingFile: RecordingFile? {
        guard let audio, let audioIdentity else { return nil }
        return RecordingFile(url: audio, identity: audioIdentity)
    }
    var isDerivative: Bool { derivation != nil }

    /// The native capture format when known, for example "Float32".
    var captureRepresentation: String? {
        guard let format = capture?.format else { return nil }
        if let representation = format.sampleRepresentation { return representation }
        return format.bitsPerChannel.map { "\($0)-bit" }
    }

    /// A compact description such as "FLAC 24-bit · 48 kHz", derived without reading audio.
    var formatLabel: String? {
        guard let audio else { return nil }
        let ext = audio.pathExtension.lowercased()
        let rate = capture?.format?.sampleRate ?? derivation?.sourceSampleRate
        let kind: String
        if let rendition = metadata?.renditions?.first(where: { $0.filename == audio.lastPathComponent }) {
            kind = rendition.format.shortLabel
        } else if let derivation, derivation.outputFormat.suffix == ext {
            kind = derivation.outputFormat == .caf || derivation.outputFormat == .wav
                ? "\(ext.uppercased()) \(captureRepresentation ?? "PCM")" : derivation.outputFormat.shortLabel
        } else if ext == "caf" || ext == "wav", let representation = captureRepresentation {
            kind = "\(ext.uppercased()) \(representation)"
        } else {
            kind = ext == "m4a" ? "M4A" : ext.uppercased()
        }
        return [kind, rate.map { AudioReader.rateLabel($0) }].compactMap { $0 }.joined(separator: " · ")
    }

    var sessionID: UUID? { metadata?.sessionID ?? capture?.id ?? UUID(uuidString: id) }
    var source: String { metadata?.sourceApplication ?? capture?.target?.name ?? "" }
    var duration: Double? {
        if let duration = capture?.duration, !isDerivative { return duration }
        guard let derivation, derivation.sourceSampleRate > 0 else { return capture?.duration }
        return Double(derivation.outputFrameCount) / derivation.sourceSampleRate
    }

    /// Integrity of the original capture; for a derivative, its source's capture at derivation time.
    var captureStatusLabel: String { derivation?.sourceCaptureStatus ?? status.rawValue }
    var title: String {
        if let metadata { return metadata.titleForDisplay }
        if let capture, let source = capture.target?.name {
            return SessionNaming().displayTitle("", source: source, date: date)
        }
        return audio?.deletingPathExtension().lastPathComponent ?? "Recording"
    }

    func editable() -> SessionMetadata {
        if let metadata { return metadata }
        var item = SessionMetadata(sessionID: sessionID ?? UUID(), title: title, source: source, date: date)
        if let audio {
            item.audioFilename = audio.lastPathComponent
            item.audioIdentity = audioIdentity
        }
        return item
    }

    func processingMetadata() -> SessionMetadata {
        var item = editable()
        if let audio, let audioIdentity {
            item.audioFilename = audio.lastPathComponent
            item.audioIdentity = audioIdentity
        }
        return item
    }

    func matches(_ query: String) -> Bool {
        let tokens = query.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        let content = [title, source, metadata?.notes ?? "", metadata?.tags.joined(separator: " ") ?? ""].joined(separator: "\n")
        return tokens.allSatisfy { content.localizedStandardContains($0) }
    }
}

enum RecordingLibrary {
    enum Sort: String, Identifiable, CaseIterable {
        case date = "Date", title = "Title", duration = "Duration", source = "Source", size = "Size", status = "Status"
        var id: Self { self }
    }

    private struct AudioEntry {
        let url: URL
        let date: Date
        let bytes: Int64
        let identity: RecordingIdentity
    }

    static func scan(_ directory: URL) throws -> [LibraryRecording] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.creationDateKey, .fileSizeKey]
        let names = try fm.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") }
        var captures: [UUID: (CaptureIndex, URL)] = [:]
        var metadata: [UUID: SessionMetadata] = [:]
        var problems: [UUID: String] = [:]
        var audio: [String: AudioEntry] = [:]
        var byIdentity: [RecordingIdentity: String] = [:]
        var identities = Set<UUID>()
        var journals = [URL]()

        for name in names where name.hasSuffix(".rename.json") && sessionID(name) != nil {
            let url = directory.appendingPathComponent(name)
            if RecordingIdentity.read(url) != nil { journals.append(url) }
        }
        for url in journals {
            do { try SessionFiles.recover(url, directory: directory) }
            catch { if let id = sessionID(url.lastPathComponent) { problems[id] = error.localizedDescription } }
        }
        var referencedStaging = Set<String>()
        var replacements = [URL]()
        for name in names where name.hasSuffix(".replace.json") && sessionID(name) != nil {
            let url = directory.appendingPathComponent(name)
            if RecordingIdentity.read(url) != nil && !ProcessingStaging.isActive(url) { replacements.append(url) }
        }
        for url in replacements {
            do { try Replacement.recover(url, directory: directory) }
            catch {
                if let journal = try? SessionFiles.read(Replacement.Journal.self, from: url) {
                    referencedStaging.insert(journal.staging)
                    problems[journal.sourceSessionID] = "A recording replacement needs attention. \(error.localizedDescription)"
                }
            }
        }
        let deliveries = names.filter { $0.hasSuffix(".delivery.json") && sessionID($0) != nil }
        for name in deliveries {
            let url = directory.appendingPathComponent(name)
            guard RecordingIdentity.read(url) != nil else { continue }
            do { try DeliveryPublication.recover(url, directory: directory) }
            catch { if let id = sessionID(name) { problems[id] = "A delivery needs attention. \(error.localizedDescription)" } }
        }
        ProcessingStaging.cleanAbandoned(in: directory, referenced: referencedStaging)
        let refreshed = journals.isEmpty && replacements.isEmpty && deliveries.isEmpty ? names
            : try fm.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") }

        for name in refreshed {
            try Task.checkCancellation()
            autoreleasepool {
                let url = directory.appendingPathComponent(name, isDirectory: false)
                if audioExtensions.contains(url.pathExtension.lowercased()), let identity = RecordingIdentity.read(url) {
                    let properties = try? url.resourceValues(forKeys: keys)
                    let plainURL = URL(fileURLWithPath: url.path, isDirectory: false)
                    let entry = AudioEntry(url: plainURL, date: properties?.creationDate ?? .distantPast,
                                           bytes: Int64(properties?.fileSize ?? 0), identity: identity)
                    audio[name] = entry
                    byIdentity[identity] = name
                    if let id = sessionID(name) { identities.insert(id) }
                } else if let id = sessionID(name), url.pathExtension == "json", !name.hasSuffix(".rename.json"),
                          !name.hasSuffix(".replace.json"), !name.hasSuffix(".delivery.json"),
                          RecordingIdentity.read(url) != nil {
                    identities.insert(id)
                    do {
                        if name.hasSuffix(".user.json") {
                            let item = try SessionFiles.read(SessionMetadata.self, from: url)
                            guard item.sessionID == id, item.metadataSchemaVersion == 1 else {
                                throw CaptureError("The session metadata format or identifier is unsupported.")
                            }
                            metadata[id] = item
                        } else if name == SessionFiles.url(directory, id, ".json").lastPathComponent {
                            let report = try SessionFiles.read(CaptureIndex.self, from: url)
                            guard report.id == id else { throw CaptureError("The capture manifest identifier does not match its filename.") }
                            captures[id] = (report, url)
                        }
                    } catch {
                        problems[id] = "An associated sidecar could not be read. \(error.localizedDescription)"
                    }
                }
            }
        }

        var entries: [LibraryRecording] = []
        var linked = Set<String>()
        for id in identities.sorted(by: { $0.uuidString < $1.uuidString }) {
            try Task.checkCancellation()
            let details = metadata[id]
            let report = captures[id]?.0
            let knownNames = sessionAudioNames(id, metadata: details, capture: report)
            let linkedAudio: AudioEntry?
            if let identity = details?.audioIdentity {
                linkedAudio = knownNames.compactMap { audio[$0] }.first { $0.identity == identity }
                    ?? byIdentity[identity].flatMap { audio[$0] }
            } else { linkedAudio = knownNames.compactMap { audio[$0] }.first }

            let file: AudioEntry?
            if let linkedAudio, linked.insert(linkedAudio.url.lastPathComponent).inserted { file = linkedAudio }
            else { file = nil }
            let state: LibraryRecording.Status
            if let file { state = status(file.url, report: report, derivation: details?.derivation) }
            else { state = report?.status == "failed" ? .failed : .missing }
            var linkedRenditions: [LibraryRecording.LinkedRendition] = []
            for rendition in details?.renditions ?? [] {
                var match = audio[rendition.filename].flatMap { entry in
                    rendition.identity == nil || rendition.identity == entry.identity ? entry : nil
                }
                if match == nil, let identity = rendition.identity { match = byIdentity[identity].flatMap { audio[$0] } }
                if let found = match, file?.url.lastPathComponent != found.url.lastPathComponent,
                   !linked.insert(found.url.lastPathComponent).inserted { match = nil }
                linkedRenditions.append(.init(rendition: rendition, url: match?.url))
            }
            var entry = LibraryRecording(id: id.uuidString, metadata: details, capture: report, audio: file?.url,
                                         diagnostics: captures[id]?.1,
                                         date: report?.startedAt ?? details?.createdAt ?? report?.attemptedAt ?? file?.date ?? .distantPast,
                                         bytes: file?.bytes ?? 0, status: state, metadataWarning: problems[id])
            entry.audioIdentity = file?.identity
            entry.renditions = linkedRenditions
            if let retained = details?.retainedOriginal,
               let name = byIdentity[retained.identity], let original = audio[name],
               linked.insert(name).inserted {
                entry.retainedOriginal = original.url
            }
            entries.append(entry)
        }
        // The same holds for a replacement whose output is published but not yet committed.
        for name in names where name.hasSuffix(".replace.json") && sessionID(name) != nil {
            let url = directory.appendingPathComponent(name)
            guard ProcessingStaging.isActive(url), let journal = try? SessionFiles.read(Replacement.Journal.self, from: url),
                  let output = journal.derivative.audioFilename, audio[output]?.identity == journal.stagedIdentity else { continue }
            linked.insert(output)
        }
        for name in deliveries {
            let url = directory.appendingPathComponent(name)
            guard ProcessingStaging.isActive(url), let journal = try? DeliveryPublication.read(url, directory: directory),
                  let entry = audio[journal.destination], entry.identity == journal.destinationIdentity else { continue }
            linked.insert(journal.destination)
        }
        for (name, item) in audio where !linked.contains(name) {
            let identity = item.identity
            let key = "file-\(identity.device)-\(identity.inode)-\(identity.createdSeconds)-\(identity.createdNanos)"
            entries.append(LibraryRecording(id: key, metadata: nil, capture: nil, audio: item.url, audioIdentity: identity,
                                            diagnostics: nil, date: item.date, bytes: item.bytes,
                                            status: status(item.url, report: nil, derivation: nil), metadataWarning: nil))
        }
        return sorted(entries, by: .date)
    }

    /// Checks the library's existing legacy naming evidence before persisting an observed identity.
    static func validateLegacySource(_ source: RecordingFile, session: UUID, metadata: SessionMetadata?,
                                     in directory: URL) throws {
        let filename = source.url.lastPathComponent
        func capture(_ id: UUID) throws -> CaptureIndex? {
            let url = SessionFiles.url(directory, id, ".json")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            guard RecordingIdentity.read(url) != nil else { throw CaptureError("The capture manifest is not a regular file.") }
            let index = try SessionFiles.read(CaptureIndex.self, from: url)
            guard index.id == id else { throw CaptureError("The capture manifest identifier does not match the session.") }
            return index
        }
        let candidates = sessionAudioNames(session, metadata: metadata, capture: try capture(session))
        guard (sessionID(filename) ?? session) == session, candidates.contains(filename),
              metadata?.audioFilename == nil || metadata?.audioFilename == filename else {
            throw CaptureError("The file is not associated with this legacy session.")
        }
        let available = Set(candidates.compactMap { name -> String? in
            guard let url = SessionFiles.child(name, of: directory), RecordingIdentity.read(url) != nil else { return nil }
            return name
        })
        guard available == [filename] else { throw CaptureError("This legacy session has multiple possible source files.") }

        // Legacy paths carry no owner. Check competing session claims only when first assigning an identity.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let others = Set(names.compactMap { name -> UUID? in
            guard let id = sessionID(name), id != session,
                  name == SessionFiles.url(directory, id, ".user.json").lastPathComponent ||
                  name == SessionFiles.url(directory, id, ".json").lastPathComponent else { return nil }
            return id
        })
        for id in others {
            let other = try? SessionFiles.loadIfPresent(id, in: directory)
            if let identity = other?.audioIdentity {
                guard identity != source.identity else { throw CaptureError("Another session owns this recording.") }
            } else {
                let claims = sessionAudioNames(id, metadata: other, capture: try? capture(id))
                let overlaps = claims.contains { name in
                    guard let url = SessionFiles.child(name, of: directory) else { return false }
                    return RecordingIdentity.read(url) == source.identity
                }
                guard !overlaps else { throw CaptureError("Multiple sessions claim this legacy recording.") }
            }
        }
    }

    private static func sessionAudioNames(_ id: UUID, metadata: SessionMetadata?, capture: CaptureIndex?) -> [String] {
        let prefix = "VoxTap-\(id.uuidString)"
        return [metadata?.audioFilename, capture?.outputFilename, prefix + ".caf",
                prefix + ".incomplete.caf", prefix + ".inprogress.caf"].compactMap { $0 }
    }

    static func sorted(_ entries: [LibraryRecording], by field: Sort) -> [LibraryRecording] {
        entries.sorted {
            switch field {
            case .date: break
            case .title:
                let result = $0.title.localizedStandardCompare($1.title)
                if result != .orderedSame { return result == .orderedAscending }
            case .duration:
                if $0.duration != $1.duration { return ($0.duration ?? -1) > ($1.duration ?? -1) }
            case .source:
                let result = $0.source.localizedStandardCompare($1.source)
                if result != .orderedSame { return result == .orderedAscending }
            case .size:
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            case .status:
                if $0.status != $1.status { return $0.status.rawValue < $1.status.rawValue }
            }
            return $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }
    }

    static let audioExtensions: Set<String> = ["caf", "wav", "flac", "m4a"]

    private static func status(_ url: URL, report: CaptureIndex?, derivation: AudioDerivation?) -> LibraryRecording.Status {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".inprogress.caf") { return .interrupted }
        if name.hasSuffix(".incomplete.caf"), report?.status == nil { return .incomplete }
        if report == nil, let derivation {
            // A derivative keeps its source's capture integrity; it is never presented as a new capture.
            let source = derivation.sourceCaptureStatus.lowercased()
            return LibraryRecording.Status.allCases.first { $0.rawValue.lowercased() == source } ?? .unknown
        }
        switch report?.status {
        case "complete": return .complete
        case "incomplete":
            return report?.finishedWithCaptureErrors == true && !name.hasSuffix(".incomplete.caf") ? .warnings : .incomplete
        case "failed": return .failed
        default: return .unknown
        }
    }

    private static func sessionID(_ name: String) -> UUID? {
        guard name.hasPrefix("VoxTap-") else { return nil }
        return UUID(uuidString: String(name.dropFirst(7).prefix(36)))
    }
}

func reviewWork<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .utility) { try autoreleasepool(invoking: operation) }
    return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
}
