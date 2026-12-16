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
        case saving, saved, failed(String)
    }

    private struct Edit {
        var metadata: SessionMetadata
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
        guard metadata != (edits[key]?.metadata ?? original) else { return }
        edits[key] = Edit(metadata: metadata, state: .saving)
        scheduled[key]?.cancel()
        scheduled[key] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            _ = self?.flush(key)
        }
    }

    @discardableResult
    func flush(_ key: Key) -> Bool {
        scheduled.removeValue(forKey: key)?.cancel()
        guard var edit = edits[key], edit.state != .saved else { return true }
        do {
            let item = try SessionFiles.exclusively {
                // A delivery or recovery may have changed the file association since this edit was staged.
                let stored = try? SessionFiles.read(SessionMetadata.self,
                    from: SessionFiles.url(key.directory, edit.metadata.sessionID, ".user.json"))
                var item = stored?.applyingEdits(edit.metadata) ?? edit.metadata
                item.updatedAt = Date()
                try write(item, key.directory)
                return item
            }
            edit = Edit(metadata: item, state: .saved)
            savedRevision += 1
        } catch {
            edit.state = .failed(error.localizedDescription)
        }
        edits[key] = edit
        return edit.state == .saved
    }

    @discardableResult
    func flush() -> Bool {
        var saved = true
        for key in Array(edits.keys) where !flush(key) { saved = false }
        return saved
    }

    func savedEntries(in directory: URL) -> [(Key, SessionMetadata)] {
        edits.compactMap { key, edit in
            key.directory == directory && edit.state == .saved ? (key, edit.metadata) : nil
        }
    }

    /// Adopts metadata written by another component, so later edits start from it.
    func adopt(_ metadata: SessionMetadata, for key: Key) {
        scheduled.removeValue(forKey: key)?.cancel()
        edits[key] = Edit(metadata: metadata, state: .saved)
        savedRevision += 1
    }

    /// Drops saved copies that library recovery or another transaction has since superseded on disk.
    func discardSuperseded(by stored: [SessionMetadata], in directory: URL) {
        for item in stored {
            let key = Key(directory: directory, recording: item.sessionID.uuidString)
            if let edit = edits[key], edit.state == .saved, edit.metadata.updatedAt < item.updatedAt { edits.removeValue(forKey: key) }
        }
    }

    func forgetSaved(_ key: Key) {
        if edits[key]?.state == .saved { edits.removeValue(forKey: key) }
    }
}
