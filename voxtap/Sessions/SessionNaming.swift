import Foundation

struct SessionNaming: Sendable {
    enum Order: String, CaseIterable, Identifiable, Sendable {
        case dateFirst = "Date — Title"
        case titleFirst = "Title — Date"
        case titleOnly = "Title only"
        var id: Self { self }
    }

    var order: Order = .titleOnly
    var includeSource = false
    var timeZone = TimeZone.current

    func displayTitle(_ title: String, source: String, date: Date) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(source.isEmpty ? "Recording" : source) — \(stamp(date, "yyyy-MM-dd HH:mm"))" : title
    }

    func stem(_ title: String, source: String, date: Date) -> String {
        let unnamed = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let name = Self.sanitize(unnamed ? source : Self.audioStem(title))
        let named = includeSource && !source.isEmpty && name.caseInsensitiveCompare(Self.sanitize(source)) != .orderedSame
            ? "\(name) — \(Self.sanitize(source))" : name
        let time = stamp(date, "yyyy-MM-dd_HH-mm-ss")
        switch effectiveOrder(title) {
        case .dateFirst: return "\(time) — \(named)"
        case .titleFirst: return "\(named) — \(time)"
        case .titleOnly: return named
        }
    }

    func filename(_ title: String, source: String, date: Date, suffix: String = "", extension ext: String = ".caf") -> String {
        let value = stem(title, source: source, date: date)
        // Preserve a title-first timestamp even when a Unicode title exhausts the byte budget.
        if effectiveOrder(title) == .titleFirst {
            let ending = " — " + stamp(date, "yyyy-MM-dd_HH-mm-ss")
            return Self.fit(String(value.dropLast(ending.count)), suffix: ending + suffix + ext)
        }
        return Self.fit(value, suffix: suffix + ext)
    }

    private func effectiveOrder(_ title: String) -> Order {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && order == .titleOnly {
            return .dateFirst
        }
        return order
    }

    /// The selected format owns the extension, not the user's title.
    static func audioStem(_ title: String) -> String {
        var value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let extensions: Set<String> = ["caf", "wav", "flac", "m4a", "alac"]
        while extensions.contains((value as NSString).pathExtension.lowercased()) {
            let next = (value as NSString).deletingPathExtension
            guard !next.isEmpty, next != value else { break }
            value = next
        }
        return value
    }

    static func outputStem(_ title: String) -> String { sanitize(audioStem(title)) }

    private func stamp(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    static func sanitize(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let bidiControls: Set<UInt32> = [0x061c, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e,
                                         0x2066, 0x2067, 0x2068, 0x2069, 0xfeff]
        var cleaned = ""
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            if bidiControls.contains(scalar.value) { continue }
            if invalid.contains(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) ||
                (CharacterSet.controlCharacters.contains(scalar) && scalar.value != 0x200d) {
                cleaned.append(" ")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let spaced = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let trim = spaced.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !trim.isEmpty else { return "Recording" }
        let key = trim.split(separator: ".").first.map { $0.uppercased() } ?? ""
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        return reserved.contains(key) ? "Recording — \(trim)" : trim
    }

    static func fit(_ stem: String, suffix: String) -> String {
        // Conservative enough for common macOS/external volumes, including decomposed Unicode.
        let limit = 240 - suffix.decomposedStringWithCanonicalMapping.utf8.count
        var prefix = ""
        var occupied = 0
        for character in stem {
            let size = String(character).decomposedStringWithCanonicalMapping.utf8.count
            guard occupied + size <= limit else { break }
            prefix.append(character)
            occupied += size
        }
        prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return (prefix.isEmpty ? "Recording" : prefix) + suffix
    }

    static func publish(_ source: URL, candidate: (Int) -> URL,
                        move: (URL, URL) throws -> Void = { try moveRecordingExclusively(from: $0, to: $1) }) throws -> URL {
        for number in 1...101 {
            let destination = candidate(number)
            if source.standardizedFileURL == destination.standardizedFileURL { return source }
            do {
                try move(source, destination)
                return destination
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {
                continue
            }
        }
        throw CaptureError("Could not reserve a unique recording filename.")
    }
}
