import Foundation

struct SessionMarker: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let sessionID: UUID
    let framePosition: UInt64
    var label: String
    let createdAt: Date
    var notes: String
    let estimated: Bool

    init(sessionID: UUID, frame: UInt64, label: String, estimated: Bool = false) {
        id = UUID()
        self.sessionID = sessionID
        framePosition = frame
        self.label = label
        createdAt = Date()
        notes = ""
        self.estimated = estimated
    }
}

struct RecordingIdentity: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let createdSeconds: Int
    let createdNanos: Int

    static func read(_ url: URL) -> Self? {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return lstat(path, &info)
        }
        guard result == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Self(device: info.st_dev, inode: info.st_ino,
                    createdSeconds: info.st_birthtimespec.tv_sec, createdNanos: info.st_birthtimespec.tv_nsec)
    }
}

struct SessionMetadata: Codable, Sendable, Equatable {
    var metadataSchemaVersion = 1
    let sessionID: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var sourceApplication: String
    var notes = ""
    var tags: [String] = []
    var favorite = false
    var markers: [SessionMarker] = []
    var audioFilename: String?
    var audioIdentity: RecordingIdentity?
    /// Present only for trimmed or converted recordings. Optional keys keep schema version 1 readable.
    var derivation: AudioDerivation?
    /// Verified alternative files of this session's same audio range, such as a FLAC delivery.
    var renditions: [AudioRendition]?
    /// Where the native original went after a verified delivery or replacement, for example "Trash".
    var originalArchive: String?
    struct RetainedOriginal: Codable, Sendable, Equatable {
        let filename: String
        let identity: RecordingIdentity
    }
    /// A committed delivery may retain this CAF if Trash fails or the app stops during cleanup.
    var retainedOriginal: RetainedOriginal?

    init(sessionID: UUID = UUID(), title: String, source: String, date: Date = Date()) {
        self.sessionID = sessionID
        self.title = title
        createdAt = date
        updatedAt = date
        sourceApplication = source
    }

    private enum CodingKeys: String, CodingKey {
        case metadataSchemaVersion, sessionID, title, createdAt, updatedAt, sourceApplication,
             notes, tags, favorite, markers, audioFilename, audioIdentity, derivation, renditions, originalArchive, retainedOriginal
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        metadataSchemaVersion = try values.decodeIfPresent(Int.self, forKey: .metadataSchemaVersion) ?? 1
        sessionID = try values.decode(UUID.self, forKey: .sessionID)
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        sourceApplication = try values.decodeIfPresent(String.self, forKey: .sourceApplication) ?? ""
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
        tags = try values.decodeIfPresent([String].self, forKey: .tags) ?? []
        favorite = try values.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        markers = try values.decodeIfPresent([SessionMarker].self, forKey: .markers) ?? []
        audioFilename = try values.decodeIfPresent(String.self, forKey: .audioFilename)
        audioIdentity = try values.decodeIfPresent(RecordingIdentity.self, forKey: .audioIdentity)
        derivation = try values.decodeIfPresent(AudioDerivation.self, forKey: .derivation)
        renditions = try values.decodeIfPresent([AudioRendition].self, forKey: .renditions)
        originalArchive = try values.decodeIfPresent(String.self, forKey: .originalArchive)
        retainedOriginal = try values.decodeIfPresent(RetainedOriginal.self, forKey: .retainedOriginal)
    }

    mutating func addMarker(frame: UInt64, estimated: Bool = false) {
        let used = Set(markers.map(\.label))
        var number = markers.count + 1
        while used.contains("Marker \(number)") { number += 1 }
        markers.append(SessionMarker(sessionID: sessionID, frame: frame, label: "Marker \(number)", estimated: estimated))
    }

    /// User-editable fields from `edits` over this copy. File associations, versions and provenance
    /// belong to the publication transactions and are never overwritten by a pending inspector edit.
    func applyingEdits(_ edits: SessionMetadata) -> SessionMetadata {
        guard edits.sessionID == sessionID else { return self }
        var item = self
        item.title = edits.title
        item.notes = edits.notes
        item.tags = edits.tags
        item.favorite = edits.favorite
        item.markers = edits.markers
        item.updatedAt = max(updatedAt, edits.updatedAt)
        return item
    }

    var titleForDisplay: String { SessionNaming().displayTitle(title, source: sourceApplication, date: createdAt) }
}

enum SessionFiles {
    private static let renameLock = NSLock()
    /// Serializes read-modify-write of editable metadata between autosave, delivery, replacement and library recovery.
    private static let metadataLock = NSRecursiveLock()

    static func exclusively<T>(_ operation: () throws -> T) rethrows -> T {
        metadataLock.lock()
        defer { metadataLock.unlock() }
        return try operation()
    }
    struct RenameJournal: Codable {
        let previous: String
        let next: SessionMetadata
    }

    static func url(_ directory: URL, _ id: UUID, _ suffix: String) -> URL {
        directory.appendingPathComponent("VoxTap-\(id.uuidString)\(suffix)")
    }

    static func child(_ name: String?, of directory: URL) -> URL? {
        guard let name, !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    static func save(_ item: SessionMetadata, in directory: URL) throws {
        try write(item, to: url(directory, item.sessionID, ".user.json"))
    }

    static func write<T: Encodable>(_ object: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            // The format truncates to milliseconds. Round, so saving an unchanged date again cannot shift it.
            try value.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date.addingTimeInterval(0.0005)))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(object).write(to: url, options: .atomic)
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            let text = try value.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            return try Date.ISO8601FormatStyle().parse(text)
        }
        return try decoder.decode(type, from: Data(contentsOf: url))
    }

    static func move(_ source: URL, directory: URL, metadata: SessionMetadata, naming: SessionNaming,
                     fileExtension: String, afterMove: () throws -> Void = {}) throws -> URL {
        renameLock.lock()
        defer { renameLock.unlock() }
        guard source.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
              let identity = RecordingIdentity.read(source),
              metadata.audioIdentity == nil || metadata.audioIdentity == identity else {
            throw CaptureError("The recording moved or changed before it could be renamed.")
        }
        let journal = url(directory, metadata.sessionID, ".rename.json")
        guard !FileManager.default.fileExists(atPath: journal.path) else {
            throw CaptureError("A recording rename needs recovery. Refresh the library before retrying.")
        }
        var next = metadata
        next.audioIdentity = identity
        let destination = try SessionNaming.publish(source, candidate: { number in
            let suffix = number == 1 ? "" : number == 101 ? " (\(metadata.sessionID.uuidString.prefix(8)))" : " (\(number))"
            return directory.appendingPathComponent(naming.filename(metadata.title, source: metadata.sourceApplication,
                date: metadata.createdAt, suffix: suffix, extension: fileExtension))
        }, move: { from, to in
            next.audioFilename = to.lastPathComponent
            try write(RenameJournal(previous: from.lastPathComponent, next: next), to: journal)
            do {
                try moveRecordingExclusively(from: from, to: to)
            } catch {
                try? FileManager.default.removeItem(at: journal)
                throw error
            }
        })
        next.audioFilename = destination.lastPathComponent
        try afterMove()
        try save(next, in: directory)
        if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
        return destination
    }

    static func recover(_ journalURL: URL, directory: URL) throws {
        renameLock.lock()
        defer { renameLock.unlock() }
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return }
        let journal = try read(RenameJournal.self, from: journalURL)
        guard journalURL.lastPathComponent == url(directory, journal.next.sessionID, ".rename.json").lastPathComponent,
              let next = child(journal.next.audioFilename, of: directory),
              let previous = child(journal.previous, of: directory),
              let identity = journal.next.audioIdentity else { throw CaptureError("Malformed recording rename journal.") }
        if RecordingIdentity.read(next) == identity {
            try save(journal.next, in: directory)
        } else if RecordingIdentity.read(previous) != identity {
            throw CaptureError("A pending recording rename could not be resolved.")
        }
        try FileManager.default.removeItem(at: journalURL)
    }
}

// Capture UI edits and the control queue publish through the same short, session-local serializer.
final class RecordingDraft: @unchecked Sendable {
    let id: UUID
    let directory: URL
    private let naming: SessionNaming
    private let queue = DispatchQueue(label: "VoxTap recording annotations", qos: .utility)
    private let lock = NSLock()
    private var item: SessionMetadata
    private var scheduled = false
    private var sealed = false
    private var failure: String?

    init(title: String, source: String, directory: URL, naming: SessionNaming) {
        let item = SessionMetadata(title: title, source: source)
        id = item.sessionID
        self.item = item
        self.directory = directory
        self.naming = naming
    }

    func update(_ edit: @Sendable (inout SessionMetadata) -> Void) {
        let schedule = lock.withLock {
            guard !sealed else { return false }
            edit(&item)
            item.updatedAt = Date()
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if schedule {
            queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                let next = self.lock.withLock {
                    self.scheduled = false
                    return self.sealed ? nil : self.item
                }
                if let next { self.persist(next) }
            }
        }
    }

    func preview(title: String, date: Date, source: String, fileExtension: String = ".caf") -> String {
        naming.filename(title, source: source, date: date, extension: fileExtension)
    }

    func publish(_ pending: URL, started: Date, fileExtension: String) throws -> URL {
        try queue.sync {
            let named = lock.withLock { item.createdAt = started; return item }
            // Keep capture publication independent of editable metadata availability.
            let output = try SessionNaming.publish(pending, candidate: { number in
                let suffix = number == 1 ? "" : number == 101 ? " (\(id.uuidString.prefix(8)))" : " (\(number))"
                return directory.appendingPathComponent(naming.filename(named.title, source: named.sourceApplication,
                    date: started, suffix: suffix, extension: fileExtension))
            })
            let identity = RecordingIdentity.read(output)
            let updated = lock.withLock {
                item.audioFilename = output.lastPathComponent
                item.audioIdentity = identity
                return item
            }
            persist(updated)
            return output
        }
    }

    func complete(audio: URL?) -> String? {
        queue.sync {
            let identity = audio.flatMap(RecordingIdentity.read)
            let final = lock.withLock {
                if let audio {
                    item.audioFilename = audio.lastPathComponent
                    item.audioIdentity = identity
                }
                sealed = true
                return item
            }
            persist(final)
            return failure
        }
    }

    private func persist(_ metadata: SessionMetadata) {
        do { try SessionFiles.save(metadata, in: directory); failure = nil }
        catch { failure = error.localizedDescription }
    }
}


extension SessionMetadata {
    @discardableResult
    mutating func addTag(_ input: String) -> Bool {
        let tag = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) else { return false }
        tags.append(tag)
        return true
    }
}

enum SessionMarkers {
    static func adjacent(to frame: UInt64, markers: [SessionMarker], frameCount: UInt64, forward: Bool) -> SessionMarker? {
        let reachable = markers.filter { $0.framePosition < frameCount && (forward ? $0.framePosition > frame : $0.framePosition < frame) }
        return forward ? reachable.min { $0.framePosition < $1.framePosition } : reachable.max { $0.framePosition < $1.framePosition }
    }
}
