import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RecordingLibraryView: View {
    private enum Section: String, CaseIterable, Identifiable {
        case all = "All Recordings", favorites = "Favorites", recent = "Recent"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .all: "music.note.list"
            case .favorites: "star"
            case .recent: "clock"
            }
        }
    }

    @Bindable var controller: AppController
    let requested: UUID?
    @State private var entries: [LibraryRecording] = []
    @State private var selection = Set<String>()
    @State private var trimSubject: ProcessingSubject?
    @State private var convertSubject: ProcessingSubject?
    @State private var exportSubject: ProcessingSubject?
    @State private var batchEntries: [LibraryRecording]?
    @State private var expandDiagnostics: String?

    private var selected: String? {
        get { selection.count == 1 ? selection.first : nil }
        nonmutating set { selection = newValue.map { [$0] } ?? [] }
    }
    @State private var section = Section.all
    @State private var sort = RecordingLibrary.Sort.date
    @State private var status: LibraryRecording.Status?
    @State private var search = ""
    @State private var loading = false
    @State private var reload = UUID()
    @State private var error: String?
    @State private var renameEntry: LibraryRecording?
    @State private var title = ""
    @AppStorage("LibrarySidebarVisible") private var sidebarVisible = true
    @State private var filteredEntries: [LibraryRecording] = []
    @FocusState private var editingSearch: Bool

    var body: some View {
        HSplitView {
            if sidebarVisible { filters.frame(minWidth: 126, idealWidth: 145, maxWidth: 200) }
            listing.frame(minWidth: 205, idealWidth: 238, maxWidth: 380)
            Group {
                if let entry = entries.first(where: { $0.id == selected }) {
                    RecordingInspector(entry: entry, controller: controller, playback: controller.playback,
                                       save: { save($0, for: entry) }, rename: { beginRename(entry) },
                                       trim: { trimSubject = subject(entry) }, convert: { convertSubject = subject(entry) },
                                       showDiagnostics: expandDiagnostics == entry.id)
                        .id(entry.id)
                } else if selection.count > 1 {
                    let chosen = entries.filter { selection.contains($0.id) && $0.audio != nil }
                    VStack(spacing: 12) {
                        Image(systemName: "square.stack.3d.up").font(.largeTitle).foregroundStyle(.secondary)
                        Text("\(selection.count) recordings selected").font(.title3)
                        Button("Convert \(chosen.count) Recordings…") { batchEntries = chosen }
                            .disabled(chosen.isEmpty || controller.fileWorkBusy || controller.phase.isBusy)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Select a Recording", systemImage: "waveform")
                }
            }
            .frame(minWidth: 318, maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { sidebarVisible.toggle() } label: { Label("Toggle Library Sidebar", systemImage: "sidebar.left") }
            }
        }
        .task(id: reload) { await scan() }
        .task(id: FilterKey(section: section, sort: sort, status: status, search: search, revision: entryRevision)) {
            await filterEntries()
        }
        .onChange(of: controller.metadata.savedRevision) { _, _ in receiveSavedMetadata() }
        .onChange(of: selection) { oldValue, _ in
            for id in oldValue { controller.metadata.flush(.init(directory: controller.directory, recording: id)) }
        }
        .onChange(of: controller.directory) { _, _ in reload = UUID() }
        .onChange(of: controller.libraryRevision) { _, _ in reload = UUID() }
        .onChange(of: controller.libraryRequest) { _, request in if request != nil { reload = UUID() } }
        .sheet(item: $trimSubject) { subject in
            TrimEditor(subject: subject, controller: controller) { id in
                trimSubject = nil
                if let id { controller.libraryRequest = id }
            }
        }
        .sheet(item: $convertSubject) { subject in
            ConvertSheet(subject: subject, controller: controller) { id in
                convertSubject = nil
                if let id { controller.libraryRequest = id }
            }
        }
        .sheet(item: $exportSubject) { subject in
            ConvertSheet(subject: subject, controller: controller, exportOnly: true) { _ in exportSubject = nil }
        }
        .sheet(isPresented: Binding(get: { batchEntries != nil }, set: { if !$0 { batchEntries = nil } })) {
            BatchConvertSheet(entries: batchEntries ?? [], controller: controller) { batchEntries = nil }
        }
        .onDisappear { controller.playback.close() }
        .alert("Recording Library", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: {
            Text(error ?? "")
        }
        .sheet(item: $renameEntry) { entry in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Recording").font(.headline)
                TextField("Title", text: $title)
                Text(controller.preferences.naming.filename(title, source: entry.source, date: entry.date,
                    extension: Self.renameSuffix(entry)))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                HStack {
                    Spacer()
                    Button("Cancel") { renameEntry = nil }.keyboardShortcut(.cancelAction)
                    Button("Rename") { rename(entry) }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 400)
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Section.allCases) { item in
                Button {
                    section = item
                } label: {
                    Label(item.rawValue, systemImage: item.symbol)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .background(section == item ? Color.accentColor.opacity(0.13) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
            Spacer()
            Button {
                NSWorkspace.shared.open(controller.directory)
            } label: { Label("Recording Folder", systemImage: "folder") }
                .buttonStyle(.borderless)
        }
        .padding(12)
        .background(.quaternary.opacity(0.3))
    }

    @State private var entryRevision = 0

    private struct FilterKey: Hashable {
        let section: Section
        let sort: RecordingLibrary.Sort
        let status: LibraryRecording.Status?
        let search: String
        let revision: Int
    }

    private func filterEntries() async {
        let items = entries
        let section = self.section, status = self.status, search = self.search, sort = self.sort
        let recent = Date().addingTimeInterval(-7 * 86_400)
        do {
            if !search.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
            let matching = try await reviewWork {
                let filtered = items.filter { entry in
                    (section != .favorites || entry.metadata?.favorite == true) &&
                    (section != .recent || entry.date >= recent) &&
                    (status == nil || entry.status == status) && entry.matches(search)
                }
                return sort == .date ? filtered : RecordingLibrary.sorted(filtered, by: sort)
            }
            guard !Task.isCancelled else { return }
            filteredEntries = matching
        } catch { }
    }

    private var listing: some View {
        VStack(spacing: 0) {
            VStack(spacing: 7) {
                HStack {
                    Button { editingSearch = true } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).keyboardShortcut("f", modifiers: .command).accessibilityLabel("Search recordings")
                    TextField("Search recordings", text: $search).textFieldStyle(.plain).focused($editingSearch)
                    Button { reload = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).accessibilityLabel("Refresh recordings")
                }.padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                HStack {
                    Picker("Sort", selection: $sort) {
                        ForEach(RecordingLibrary.Sort.allCases) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().accessibilityLabel("Sort recordings")
                    Picker("Status", selection: $status) {
                        Text("Any status").tag(nil as LibraryRecording.Status?)
                        ForEach(LibraryRecording.Status.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }.labelsHidden().accessibilityLabel("Filter by integrity status")
                }.controlSize(.small)
                if let batch = controller.activeBatch { BatchProgressView(controller: controller, batch: batch) }
            }.padding(10)
            Divider()
            if loading && entries.isEmpty {
                Spacer(); ProgressView("Reading recordings…"); Spacer()
            } else {
                let displayed = filteredEntries
                if displayed.isEmpty {
                    Spacer()
                    Text(search.isEmpty ? "No recordings here" : "No matching recordings").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(displayed, selection: $selection) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.title).fontWeight(.medium).lineLimit(1)
                                if entry.metadata?.favorite == true { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
                                if entry.isDerivative {
                                    Image(systemName: "scissors").font(.caption).foregroundStyle(.secondary)
                                        .help("Derived from another recording").accessibilityLabel("Derived recording")
                                }
                                if !entry.renditions.isEmpty {
                                    Image(systemName: "square.on.square").font(.caption).foregroundStyle(.secondary)
                                        .help("\(entry.renditions.count + 1) versions").accessibilityLabel("Has other versions")
                                }
                            }
                            HStack(spacing: 5) {
                                Image(systemName: entry.status.icon).help(entry.status.rawValue)
                                if !entry.source.isEmpty { Text(entry.source).lineLimit(1) }
                                Spacer()
                                if let duration = entry.duration { Text(clockLabel(duration)) }
                            }.font(.caption).foregroundStyle(.secondary)
                            if let format = entry.formatLabel {
                                Text(format).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if entry.date != .distantPast {
                                Text(entry.date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                        .tag(entry.id)
                        .contextMenu {
                            let busy = controller.fileWorkBusy || controller.phase.isBusy
                            if selection.count > 1, selection.contains(entry.id) {
                                Button("Convert \(selection.count) Recordings…") {
                                    batchEntries = entries.filter { selection.contains($0.id) && $0.audio != nil }
                                }.disabled(busy)
                                Divider()
                            }
                            if entry.audio != nil {
                                Button("Play") {
                                    selected = entry.id
                                    controller.playback.load(recording: entry.recordingFile, duration: entry.duration)
                                    controller.playback.play()
                                }.disabled(busy)
                                Button("Trim…") { trimSubject = subject(entry) }.disabled(busy)
                                Button("Convert Format…") { convertSubject = subject(entry) }.disabled(busy)
                                Button("Export Selection…") { exportSubject = subject(entry) }.disabled(busy)
                            }
                            Button("Rename…") { beginRename(entry) }.disabled(controller.fileWorkBusy)
                            Button(entry.metadata?.favorite == true ? "Remove Favorite" : "Favorite") {
                                var item = controller.metadata.value(for: metadataKey(entry)) ?? entry.editable()
                                item.favorite.toggle()
                                save(item, for: entry)
                            }.disabled(controller.fileWorkBusy)
                            if let audio = entry.audio {
                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([audio]) }
                                Button("Copy File Path") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(audio.path, forType: .string)
                                }
                            }
                            Button("Files and Diagnostics") { selected = entry.id; expandDiagnostics = entry.id }
                        }
                    }.listStyle(.inset)
                }
            }
        }
    }

    private func scan() async {
        let directory = controller.directory
        loading = true
        defer { loading = false }
        do {
            let scanned = try await reviewWork { try RecordingLibrary.scan(directory) }
            guard !Task.isCancelled else { return }
            controller.metadata.discardSuperseded(by: scanned.compactMap(\.metadata), in: directory)
            entries = scanned
            entryRevision += 1
            selection = selection.filter { id in scanned.contains { $0.id == id } }
            if let request = controller.libraryRequest, let match = entries.first(where: { $0.sessionID == request }) {
                selected = match.id
                controller.libraryRequest = nil
            } else if selection.isEmpty {
                selected = requested.flatMap { id in entries.first { $0.sessionID == id }?.id }
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func beginRename(_ entry: LibraryRecording) {
        guard !controller.fileWorkBusy else { return }
        guard controller.metadata.flush(metadataKey(entry)) else { return }
        receiveSavedMetadata()
        selected = entry.id
        title = entries.first(where: { $0.id == entry.id })?.title ?? entry.title
        renameEntry = entry
    }

    private func rename(_ entry: LibraryRecording) {
        guard !controller.fileWorkBusy else { return }
        let newTitle = title
        renameEntry = nil
        guard controller.metadata.flush(metadataKey(entry)) else { return }
        var metadata = controller.metadata.value(for: metadataKey(entry)) ??
            entries.first(where: { $0.id == entry.id })?.editable() ?? entry.editable()
        metadata.title = newTitle
        guard let file = entry.recordingFile, entry.status != .interrupted else {
            save(metadata, for: entry)
            return
        }
        guard metadata.audioIdentity == nil || metadata.audioIdentity == file.identity else {
            self.error = "The recording changed before it could be renamed. Refresh the library and try again."
            return
        }
        metadata.audioIdentity = file.identity
        controller.playback.close()
        let directory = controller.directory
        let naming = controller.preferences.naming
        let suffix = Self.renameSuffix(entry)
        metadata.updatedAt = Date()
        let item = metadata
        controller.fileWorkBusy = true
        Task {
            defer { controller.fileWorkBusy = false }
            do {
                _ = try await reviewWork {
                    try SessionFiles.move(file.url, directory: directory, metadata: item, naming: naming, fileExtension: suffix)
                }
                controller.metadata.forgetSaved(metadataKey(entry))
                selected = item.sessionID.uuidString
            } catch { self.error = error.localizedDescription }
            reload = UUID()
        }
    }

    /// Keeps the recording's actual container and incomplete marker when renaming.
    static func renameSuffix(_ entry: LibraryRecording) -> String {
        let ext = entry.audio?.pathExtension.lowercased() ?? "caf"
        let incomplete = entry.audio?.deletingPathExtension().lastPathComponent.hasSuffix(".incomplete") == true
        return (incomplete ? ".incomplete." : ".") + ext
    }

    private func subject(_ entry: LibraryRecording) -> ProcessingSubject? {
        controller.metadata.flush(metadataKey(entry))
        controller.playback.pause()
        return ProcessingSubject(entry: entry, controller: controller)
    }

    private func metadataKey(_ entry: LibraryRecording) -> MetadataAutosave.Key {
        .init(directory: controller.directory, recording: entry.id)
    }

    private func save(_ metadata: SessionMetadata, for entry: LibraryRecording) {
        guard !controller.fileWorkBusy else { return }
        let key = metadataKey(entry)
        controller.metadata.stage(metadata, replacing: controller.metadata.value(for: key) ?? entry.editable(), for: key)
    }

    private func receiveSavedMetadata() {
        for (key, item) in controller.metadata.savedEntries(in: controller.directory) {
            guard let index = entries.firstIndex(where: { $0.id == key.recording }) else { continue }
            if entries[index].id == item.sessionID.uuidString {
                if entries[index].metadata != item {
                    entries[index].metadata = item
                    entryRevision += 1
                }
            } else {
                if selected == key.recording { selected = item.sessionID.uuidString }
                reload = UUID()
            }
        }
    }
}
