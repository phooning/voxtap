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

struct RecordingFile: Hashable, Sendable {
    let url: URL
    let identity: RecordingIdentity

    var available: Self? { RecordingIdentity.read(url) == identity ? self : nil }
    func check() throws {
        guard available != nil else { throw CaptureError("The recording moved or changed. Refresh the library and try again.") }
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
    /// The original canonical identity when a delivery takes over without changing the timeline.
    var timelineIdentity: RecordingIdentity?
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
             notes, tags, favorite, markers, audioFilename, audioIdentity, timelineIdentity, derivation, renditions, originalArchive, retainedOriginal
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
        timelineIdentity = try values.decodeIfPresent(RecordingIdentity.self, forKey: .timelineIdentity)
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

    struct Edits: Equatable {
        private var title: String?
        private var notes: String?
        private var tags: [String]?
        private var favorite: Bool?
        private var markers: [SessionMarker]?
        private var markerIdentity: RecordingIdentity?
        private var markerDerivation: AudioDerivation?

        mutating func stage(_ edited: SessionMetadata, replacing original: SessionMetadata) {
            if edited.title != original.title { title = edited.title }
            if edited.notes != original.notes { notes = edited.notes }
            if edited.tags != original.tags { tags = edited.tags }
            if edited.favorite != original.favorite { favorite = edited.favorite }
            if edited.markers != original.markers {
                markers = edited.markers
                markerIdentity = original.timelineIdentity ?? original.audioIdentity
                markerDerivation = original.derivation
            }
        }

        /// A rename keeps identity. Delivery can promote a verified rendition on the same timeline.
        /// A trim changes the derivation, so markers from its old timeline cannot be applied.
        @discardableResult
        func apply(to item: inout SessionMetadata) -> Bool {
            if let title { item.title = title }
            if let notes { item.notes = notes }
            if let tags { item.tags = tags }
            if let favorite { item.favorite = favorite }
            guard let markers else { return true }
            guard markerDerivation == item.derivation,
                  markerIdentity == (item.timelineIdentity ?? item.audioIdentity) else { return false }
            item.markers = markers
            return true
        }
    }

    var titleForDisplay: String { SessionNaming().displayTitle(title, source: sourceApplication, date: createdAt) }
}

enum SessionFiles {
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

    static func loadIfPresent(_ id: UUID, in directory: URL) throws -> SessionMetadata? {
        let sidecar = url(directory, id, ".user.json")
        var info = stat()
        let failure: Int32? = try sidecar.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CaptureError("The session metadata path is invalid.") }
            return lstat(path, &info) == 0 ? nil : errno
        }
        if let failure {
            if failure == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw CaptureError("Session metadata is not a regular file.")
        }
        return try load(id, in: directory)
    }

    /// Establishes a canonical reference before a same-session operation can change its files.
    static func establishCanonical(_ source: RecordingFile, fallback: SessionMetadata, in directory: URL,
                                   flushEdits: (() throws -> Void)? = nil) throws -> SessionMetadata {
        try exclusively {
            let id = fallback.sessionID
            let filename = source.url.lastPathComponent
            guard source.url.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath() else {
                throw CaptureError("Only recordings in the library folder have a canonical session file.")
            }
            try source.check()
            var stored = try loadIfPresent(id, in: directory)
            if stored?.audioIdentity == nil {
                try RecordingLibrary.validateLegacySource(source, session: id, metadata: stored, in: directory)
                if stored == nil {
                    guard fallback.derivation == nil, fallback.renditions?.isEmpty != false,
                          fallback.timelineIdentity == nil, fallback.originalArchive == nil,
                          fallback.retainedOriginal == nil else {
                        throw CaptureError("The session metadata disappeared. Refresh the library before retrying.")
                    }
                }
            }
            func validate(_ item: SessionMetadata?) throws {
                guard let identity = item?.audioIdentity else { return }
                guard identity == source.identity,
                      let prior = child(item?.audioFilename, of: directory),
                      prior.lastPathComponent == filename || RecordingIdentity.read(prior) != identity else {
                    throw CaptureError("The canonical recording changed. Refresh the library before retrying.")
                }
            }
            try validate(stored)
            if let flushEdits {
                try flushEdits()
                try source.check()
                stored = try loadIfPresent(id, in: directory)
                try validate(stored)
            }
            var item = stored ?? fallback
            if item.audioIdentity != source.identity || item.audioFilename != filename || stored == nil {
                item.audioIdentity = source.identity
                item.audioFilename = filename
                try save(item, in: directory)
                // Return the persisted representation, including the dates used by provenance and autosave.
                return try load(id, in: directory)
            }
            return item
        }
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

    static func load(_ id: UUID, in directory: URL) throws -> SessionMetadata {
        let item = try read(SessionMetadata.self, from: url(directory, id, ".user.json"))
        guard item.sessionID == id, item.metadataSchemaVersion == 1 else {
            throw CaptureError("The session metadata format or identifier is unsupported.")
        }
        return item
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
        try exclusively {
            try moveExclusively(source, directory: directory, metadata: metadata, naming: naming,
                                fileExtension: fileExtension, afterMove: afterMove)
        }
    }

    private static func moveExclusively(_ source: URL, directory: URL, metadata: SessionMetadata, naming: SessionNaming,
                                        fileExtension: String, afterMove: () throws -> Void) throws -> URL {
        guard source.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
              let identity = RecordingIdentity.read(source),
              metadata.audioIdentity == nil || metadata.audioIdentity == identity else {
            throw CaptureError("The recording moved or changed before it could be renamed.")
        }
        let journal = url(directory, metadata.sessionID, ".rename.json")
        guard !FileManager.default.fileExists(atPath: journal.path) else {
            throw CaptureError("A recording rename needs recovery. Refresh the library before retrying.")
        }
        var next = try loadIfPresent(metadata.sessionID, in: directory) ?? metadata
        guard next.audioIdentity == nil || next.audioIdentity == identity else {
            throw CaptureError("The canonical recording changed before it could be renamed.")
        }
        next.title = metadata.title
        next.updatedAt = Date()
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
        try exclusively { try recoverRenameExclusively(journalURL, directory: directory) }
    }

    private static func recoverRenameExclusively(_ journalURL: URL, directory: URL) throws {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return }
        let journal = try read(RenameJournal.self, from: journalURL)
        guard journalURL.lastPathComponent == url(directory, journal.next.sessionID, ".rename.json").lastPathComponent,
              let next = child(journal.next.audioFilename, of: directory),
              let previous = child(journal.previous, of: directory),
              let identity = journal.next.audioIdentity else { throw CaptureError("Malformed recording rename journal.") }
        if RecordingIdentity.read(next) == identity {
            var item = try loadIfPresent(journal.next.sessionID, in: directory) ?? journal.next
            guard item.audioIdentity == nil || item.audioIdentity == identity else {
                throw CaptureError("A pending rename no longer matches the session's canonical recording.")
            }
            if item.audioIdentity != identity || item.audioFilename != journal.next.audioFilename {
                item.title = journal.next.title
                item.audioFilename = journal.next.audioFilename
                item.audioIdentity = identity
                item.updatedAt = Date()
            }
            try save(item, in: directory)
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

    func complete(audio: URL?, identity: RecordingIdentity?) -> String? {
        queue.sync {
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
