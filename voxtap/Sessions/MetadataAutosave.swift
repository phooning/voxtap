import Foundation
import Observation

@MainActor
@Observable
final class MetadataAutosave {
    struct Key: Hashable {
        let directory: URL
        let recording: String
    }

    enum State: Equatable {
        case saving, saved, savedWithMarkerConflict, failed(String)

        var isSaved: Bool { self == .saved || self == .savedWithMarkerConflict }
    }

    private struct Edit {
        var metadata: SessionMetadata
        var changes = SessionMetadata.Edits()
        var state: State
    }

    private var edits: [Key: Edit] = [:]
    private(set) var savedRevision = 0
    @ObservationIgnored private var scheduled: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored private let write: (SessionMetadata, URL) throws -> Void

    init(write: @escaping (SessionMetadata, URL) throws -> Void = { try SessionFiles.save($0, in: $1) }) {
        self.write = write
    }

    func value(for key: Key) -> SessionMetadata? { edits[key]?.metadata }
    func state(for key: Key) -> State? { edits[key]?.state }

    func stage(_ metadata: SessionMetadata, replacing original: SessionMetadata, for key: Key) {
        guard metadata.sessionID == original.sessionID else { return }
        var edit = edits[key] ?? Edit(metadata: original, state: .saved)
        let previous = edit.changes
        edit.changes.stage(metadata, replacing: original)
        guard edit.changes != previous else { return }
        edit.changes.apply(to: &edit.metadata)
        edit.state = .saving
        edits[key] = edit
        scheduled[key]?.cancel()
        scheduled[key] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            _ = self?.flush(key)
        }
    }

    @discardableResult
    func flush(_ key: Key) -> Bool {
        scheduled.removeValue(forKey: key)?.cancel()
        guard var edit = edits[key], !edit.state.isSaved else { return true }
        do {
            let (item, markersApplied) = try SessionFiles.exclusively {
                let stored = try SessionFiles.loadIfPresent(edit.metadata.sessionID, in: key.directory)
                if stored == nil {
                    if let identity = edit.metadata.audioIdentity,
                       let file = SessionFiles.child(edit.metadata.audioFilename, of: key.directory) {
                        try RecordingFile(url: file, identity: identity).check()
                    }
                }
                var item = stored ?? edit.metadata
                let markersApplied = edit.changes.apply(to: &item)
                item.updatedAt = Date()
                try write(item, key.directory)
                return (item, markersApplied)
            }
            edit = Edit(metadata: item, state: markersApplied ? .saved : .savedWithMarkerConflict)
            savedRevision += 1
        } catch {
            edit.state = .failed(error.localizedDescription)
        }
        edits[key] = edit
        return edit.state.isSaved
    }

    /// Validate the source before flushing edits, while legacy markers still use their original timeline.
    func establishCanonical(_ source: RecordingFile, fallback: SessionMetadata, in directory: URL) throws -> SessionMetadata {
        let key = Key(directory: directory, recording: fallback.sessionID.uuidString)
        let flushEdits: (() throws -> Void)?
        if state(for: key)?.isSaved == false {
            flushEdits = {
                guard self.flush(key) else { throw CaptureError("Save pending session edits before changing the recording.") }
            }
        } else { flushEdits = nil }
        let item = try SessionFiles.establishCanonical(source, fallback: fallback, in: directory, flushEdits: flushEdits)
        if value(for: key) != nil, value(for: key) != item { adopt(item, for: key) }
        return item
    }

    @discardableResult
    func flush() -> Bool {
        var saved = true
        for key in Array(edits.keys) where !flush(key) { saved = false }
        return saved
    }

    func savedEntries(in directory: URL) -> [(Key, SessionMetadata)] {
        edits.compactMap { key, edit in
            key.directory == directory && edit.state.isSaved ? (key, edit.metadata) : nil
        }
    }

    /// Adopts metadata written by another component, so later edits start from it.
    func adopt(_ metadata: SessionMetadata, for key: Key) {
        scheduled.removeValue(forKey: key)?.cancel()
        let state: State = edits[key]?.state == .savedWithMarkerConflict ? .savedWithMarkerConflict : .saved
        edits[key] = Edit(metadata: metadata, state: state)
        savedRevision += 1
    }

    /// Drops saved copies that library recovery or another transaction has since superseded on disk.
    func discardSuperseded(by stored: [SessionMetadata], in directory: URL) {
        for item in stored {
            let key = Key(directory: directory, recording: item.sessionID.uuidString)
            if let edit = edits[key], edit.state.isSaved, edit.metadata.updatedAt < item.updatedAt { edits.removeValue(forKey: key) }
        }
    }

    func forgetSaved(_ key: Key) {
        if edits[key]?.state.isSaved == true { edits.removeValue(forKey: key) }
    }
}
