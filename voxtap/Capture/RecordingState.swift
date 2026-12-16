import Foundation

enum RecordingPhase: String, Sendable {
    case idle = "Idle"
    case preparing = "Preparing"
    case recording = "Recording"
    case finalizing = "Finalizing"
    case completed = "Completed"
    case failed = "Failed"

    var canStart: Bool { self == .idle || self == .completed || self == .failed }
    var canStop: Bool { self == .preparing || self == .recording }
    var isBusy: Bool { !canStart }
}

struct RecordingState {
    enum Event {
        case start, started, stop, complete, fail, clear
    }

    private(set) var phase = RecordingPhase.idle

    @discardableResult
    mutating func apply(_ event: Event) -> Bool {
        switch (phase, event) {
        case (.idle, .start), (.completed, .start), (.failed, .start): phase = .preparing
        case (.preparing, .started): phase = .recording
        case (.preparing, .stop), (.recording, .stop): phase = .finalizing
        case (.finalizing, .complete): phase = .completed
        case (.preparing, .fail), (.recording, .fail), (.finalizing, .fail): phase = .failed
        case (.failed, .clear), (.completed, .clear): phase = .idle
        default: return false
        }
        return true
    }
}

// Queue ownership is external: HAL owns the producer and the writer queue owns the consumer.
final class CaptureBuffer: @unchecked Sendable {
    let pointer: OpaquePointer
    let maxPacket: Int
    private var quarantined = false

    init(format: NativePCM, deviceFrames: UInt32) throws {
        let capacity = Int((format.rate * 10).rounded(.up))
        maxPacket = min(capacity, max(8_192, Int(deviceFrames)))
        guard capacity * format.frameBytes <= 128 * 1024 * 1024,
              let pointer = vt_ring_create(UInt32(capacity), UInt32(maxPacket), UInt32(format.channels),
                                           UInt32(format.sampleBytes), format.isPlanar) else {
            throw CaptureError("Could not allocate ten seconds of PCM capture buffering for this format.")
        }
        self.pointer = pointer
    }

    // A timed-out callback may still own the ring. Keep this one allocation until
    // process exit and disable further capture attempts in the engine.
    func quarantine() {
        quarantined = true
    }

    deinit {
        if !quarantined { vt_ring_destroy(pointer) }
    }
}
