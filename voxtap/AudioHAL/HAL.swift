import CoreAudio
import Foundation

struct CaptureError: LocalizedError {
    let message: String
    let status: OSStatus?

    init(_ message: String, status: OSStatus? = nil) {
        self.message = message
        self.status = status
    }

    var errorDescription: String? {
        guard let status else { return message }
        let bits = UInt32(bitPattern: status)
        let bytes = [UInt8(bits >> 24), UInt8(truncatingIfNeeded: bits >> 16),
                     UInt8(truncatingIfNeeded: bits >> 8), UInt8(truncatingIfNeeded: bits)]
        let code = bytes.allSatisfy { (32...126).contains($0) }
            ? " ('" + String(decoding: bytes, as: UTF8.self) + "')" : ""
        return "\(message) [OSStatus \(status)\(code)]"
    }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw CaptureError(operation, status: status) }
    }

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ initial: T) throws -> T {
        var property = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutablePointer(to: &value) {
            try check(AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0),
                      "Read Core Audio property \(selector) on object \(object)")
        }
        guard size == MemoryLayout<T>.size else { throw CaptureError("Unexpected Core Audio property size.") }
        return value
    }

    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var property = address(selector, scope: scope)
        let stride = MemoryLayout<AudioObjectID>.stride
        for _ in 0..<3 {
            var size: UInt32 = 0
            try check(AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size), "Size Core Audio object list")
            guard size > 0 else { return [] }
            guard Int(size) % stride == 0 else { throw CaptureError("Unexpected Core Audio object list size.") }
            var result = [AudioObjectID](repeating: unknown, count: Int(size) / stride)
            let status = result.withUnsafeMutableBufferPointer {
                AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
            }
            if status == kAudioHardwareBadPropertySizeError { continue }
            try check(status, "Read Core Audio object list")
            guard Int(size) % stride == 0, Int(size) / stride <= result.count else {
                throw CaptureError("Core Audio returned an invalid object list.")
            }
            return Array(result.prefix(Int(size) / stride))
        }
        throw CaptureError("Core Audio object list changed during refresh.")
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String? {
        let value = try read(object, selector, Optional<Unmanaged<CFString>>.none)
        return value.map { $0.takeRetainedValue() as String }
    }

    static func processObject(for process: pid_t) throws -> AudioObjectID {
        var pid = process
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var object = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object),
                  "Resolve Core Audio process for PID \(pid)")
        guard size == MemoryLayout<AudioObjectID>.size else { throw CaptureError("Unexpected process ID property size.") }
        return object
    }
}

struct AudioProcess: Identifiable, Codable, Sendable, Equatable {
    var id: AudioObjectID { objectID }
    let pid: pid_t
    let objectID: AudioObjectID
    let bundleID: String?
    let name: String
    let outputRunning: Bool

    static func discover() throws -> [Self] {
        try HAL.objects(HAL.system, kAudioHardwarePropertyProcessObjectList).compactMap { object in
            guard let pid = try? HAL.read(object, kAudioProcessPropertyPID, pid_t(0)),
                  pid > 0, pid != getpid() else { return nil }
            let bundle = try? HAL.string(object, kAudioProcessPropertyBundleID)
            let running = (try? HAL.read(object, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0
            let executable = executablePath(pid)
            return Self(pid: pid, objectID: object, bundleID: bundle,
                        name: executable.map { URL(fileURLWithPath: $0).lastPathComponent }
                            ?? bundle ?? "Process \(pid)", outputRunning: running != 0)
        }
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBufferPointer { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    func validateCurrent() throws {
        guard try HAL.processObject(for: pid) == objectID,
              try HAL.read(objectID, kAudioProcessPropertyPID, pid_t(0)) == pid else {
            throw CaptureError("Core Audio process \(objectID) no longer belongs to PID \(pid).")
        }
    }

    func isCurrent() -> Bool { (try? validateCurrent()) != nil }

    var isRunningOutput: Bool {
        ((try? HAL.read(objectID, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0) != 0
    }
}

struct CaptureTarget: Codable, Sendable {
    let name: String
    let bundleID: String?
    let processes: [AudioProcess]
}
