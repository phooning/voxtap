import AppKit
import CoreAudio

@MainActor
struct ApplicationSource: Identifiable, Equatable {
    let id: String
    let name: String
    let bundleID: String?
    let icon: NSImage?
    var processes: [AudioProcess]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.bundleID == rhs.bundleID && lhs.processes == rhs.processes
    }

    var preferenceKey: String? { bundleID }
    var outputRunning: Bool { processes.contains(where: \.outputRunning) }
}

@MainActor
enum ProcessRegistry {
    struct Section: Identifiable {
        let id: String
        let sources: [ApplicationSource]
    }

    static func sections(_ sources: [ApplicationSource], query: String, activeOnly: Bool,
                         favorites: [String], recents: [String]) -> [Section] {
        let filtered = sources.filter { source in
            (!activeOnly || source.outputRunning) &&
            (query.isEmpty || source.name.localizedStandardContains(query))
        }
        let grouped = Dictionary(grouping: filtered) { source in
            if source.outputRunning { return "Running output" }
            if let key = source.preferenceKey {
                if favorites.contains(key) { return "Favorites" }
                if recents.contains(key) { return "Recently recorded" }
            }
            return "Other applications"
        }
        return ["Running output", "Favorites", "Recently recorded", "Other applications"].compactMap { name in
            grouped[name].map { Section(id: name, sources: $0) }
        }
    }

    static func group(_ processes: [AudioProcess], applications: [NSRunningApplication]) -> [ApplicationSource] {
        let apps = applications.filter {
            $0.processIdentifier != getpid() && $0.activationPolicy == .regular
        }
        var sources: [pid_t: ApplicationSource] = [:]
        for app in apps {
            sources[app.processIdentifier] = ApplicationSource(
                id: "app-\(app.processIdentifier)", name: app.localizedName ?? "Application \(app.processIdentifier)",
                bundleID: app.bundleIdentifier, icon: app.icon, processes: [])
        }

        var standalone: [ApplicationSource] = []
        let bundles = apps.compactMap { app in
            app.bundleURL.map { (pid: app.processIdentifier, path: $0.resolvingSymlinksInPath().path + "/") }
        }.sorted { $0.path.count > $1.path.count }

        for process in processes {
            let executable = AudioProcess.executablePath(process.pid).map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
            }
            let pathOwners = bundles.filter { executable?.hasPrefix($0.path) == true }
            let bundleOwners = apps.filter { process.bundleID != nil && $0.bundleIdentifier == process.bundleID }
            let owner: pid_t?
            if sources[process.pid] != nil {
                owner = process.pid
            } else if let nearest = pathOwners.first {
                owner = pathOwners.dropFirst().first?.path.count == nearest.path.count ? nil : nearest.pid
            } else {
                owner = bundleOwners.count == 1 ? bundleOwners.first?.processIdentifier : nil
            }
            if let owner, sources[owner] != nil {
                sources[owner]?.processes.append(process)
            } else {
                let app = NSRunningApplication(processIdentifier: process.pid)
                standalone.append(ApplicationSource(id: "process-\(process.pid)-\(process.objectID)",
                    name: app?.localizedName ?? process.name, bundleID: process.bundleID,
                    icon: app?.icon, processes: [process]))
            }
        }

        return (Array(sources.values) + standalone).map { source in
            var sorted = source
            sorted.processes.sort { lhs, rhs in
                if lhs.outputRunning != rhs.outputRunning { return lhs.outputRunning }
                return lhs.pid < rhs.pid
            }
            return sorted
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
