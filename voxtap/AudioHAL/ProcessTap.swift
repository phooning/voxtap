import CoreAudio
import Foundation

protocol CaptureHardware: AnyObject {
    var hasRegisteredIOProc: Bool { get }
    var isAlive: Bool { get }
    var formatWarning: String? { get }
    func create(for target: CaptureTarget) throws -> NativePCM
    func currentFormat() throws -> AudioStreamBasicDescription
    func verifyRoute() throws
    func deviceFormat() throws -> AudioStreamBasicDescription
    func bufferFrameSize() throws -> UInt32
    func register(_ buffer: CaptureBuffer) throws
    func watchFormat(on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> String?
    func start() throws
    func detachCallback() -> Bool
    func quarantineOwnership()
    func stop() -> [String]
    func destroy() -> [String]
}

extension CaptureHardware {
    func detachCallback() -> Bool { true }
    func quarantineOwnership() {}
}

// Accessed serially by CaptureEngine's control queue.
final class ProcessTap: CaptureHardware {
    private var tap = HAL.unknown
    private var device = HAL.unknown
    private var ioProc: AudioDeviceIOProcID?
    private var callbackToken: UnsafeMutableRawPointer?
    private var callbackBuffer: CaptureBuffer?
    private var teardownSettled = false
    private var registrationUncertain = false
    private var attemptedStart = false
    private var selectedProcesses: [AudioProcess] = []
    private var nativeDevice: AudioObjectID?
    private var nativeStream: AudioObjectID?
    private var nativeRate: Double?
    private var usedDefaultForQuietSource = false
    private(set) var formatWarning: String?
    private var formatListener: (DispatchQueue, AudioObjectPropertyListenerBlock)?

    var hasRegisteredIOProc: Bool { ioProc != nil }

    func create(for target: CaptureTarget) throws -> NativePCM {
        guard !target.processes.isEmpty else { throw CaptureError("Select an active Core Audio process.") }
        try target.processes.forEach { try $0.validateCurrent() }

        selectedProcesses = target.processes
        let processIDs = target.processes.map(\.objectID)
        let destinations = try outputDevices()
        let singleDevice: AudioObjectID?
        if destinations.isEmpty {
            let defaultDevice = try HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, HAL.unknown)
            singleDevice = defaultDevice == HAL.unknown ? nil : defaultDevice
            usedDefaultForQuietSource = singleDevice != nil
        } else {
            singleDevice = destinations.count == 1 ? destinations.first : nil
        }

        let description: CATapDescription
        let outputStreams = try singleDevice.map {
            try HAL.objects($0, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        } ?? []
        if let singleDevice, outputStreams.count == 1,
           let uid = try HAL.string(singleDevice, kAudioDevicePropertyDeviceUID), !uid.isEmpty {
            description = CATapDescription(processes: processIDs, deviceUID: uid, stream: 0)
            nativeDevice = singleDevice
            nativeStream = outputStreams.first
            nativeRate = try HAL.read(singleDevice, kAudioDevicePropertyNominalSampleRate, Double(0))
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: processIDs)
            formatWarning = "The selected processes did not resolve to one native output stream. Core Audio provided a stereo mixdown."
        }
        description.name = "VoxTap · \(target.name)"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try HAL.check(AudioHardwareCreateProcessTap(description, &tap), "Create the private application audio tap")
        guard tap != HAL.unknown else {
            throw CaptureError("Core Audio did not return a tap for this output route.")
        }
        let format = try NativePCM(currentFormat())
        guard let uid = try HAL.string(tap, kAudioTapPropertyUID), !uid.isEmpty else {
            throw CaptureError("The process tap has no Core Audio UID.")
        }
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VoxTap Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            // The device must be able to start when the target is quiet.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: uid,
                kAudioSubTapDriftCompensationKey: false
            ]]
        ]
        try HAL.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device),
                      "Create the private tap-only aggregate device")
        guard device != HAL.unknown else { throw CaptureError("Core Audio did not return an aggregate device.") }
        return format
    }

    private func outputDevices() throws -> Set<AudioObjectID> {
        let devices = try selectedProcesses.flatMap {
            try HAL.objects($0.objectID, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
        }
        return Set(devices.filter { $0 != HAL.unknown })
    }

    func verifyRoute() throws {
        guard let nativeDevice, let nativeStream, let nativeRate else { return }
        let destinations = try outputDevices()
        if destinations.isEmpty, usedDefaultForQuietSource,
           try HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, HAL.unknown) != nativeDevice {
            throw CaptureError("The default output changed while the selected processes had no explicit route.")
        }
        let streams = try HAL.objects(nativeDevice, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let rate = try HAL.read(nativeDevice, kAudioDevicePropertyNominalSampleRate, Double(0))
        guard (destinations.isEmpty || destinations == [nativeDevice]), streams == [nativeStream],
              rate == nativeRate else {
            throw CaptureError("The selected output route, stream or nominal sample rate changed. Start a new recording.")
        }
    }

    func currentFormat() throws -> AudioStreamBasicDescription {
        try HAL.read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
    }

    var isAlive: Bool {
        ((try? HAL.read(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0))) ?? 0) != 0
    }

    func deviceFormat() throws -> AudioStreamBasicDescription {
        let streams = try HAL.objects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        guard streams.count == 1, let stream = streams.first else {
            throw CaptureError("The tap-only aggregate device must expose exactly one input stream.")
        }
        return try HAL.read(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
    }

    func bufferFrameSize() throws -> UInt32 {
        try HAL.read(device, kAudioDevicePropertyBufferFrameSize, UInt32(0))
    }

    func watchFormat(on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> String? {
        var address = HAL.address(kAudioTapPropertyFormat)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(tap, &address, queue, listener)
        guard status == noErr else {
            return "The tap format listener could not be installed. Device and tap formats are polled."
        }
        formatListener = (queue, listener)
        return nil
    }

    func register(_ buffer: CaptureBuffer) throws {
        guard let token = vt_callback_bind(buffer.pointer) else {
            throw CaptureError("The process already owns a capture callback slot.")
        }
        callbackToken = token
        callbackBuffer = buffer
        let status = AudioDeviceCreateIOProcID(device, vt_hal_io, token, &ioProc)
        registrationUncertain = status == noErr && ioProc == nil
        try HAL.check(status, "Register the capture IOProc")
        guard ioProc != nil else { throw CaptureError("Core Audio returned no capture IOProc.") }
    }

    func detachCallback() -> Bool {
        guard let token = callbackToken else { return true }
        guard vt_callback_detach(token) else { return false }
        callbackToken = nil
        callbackBuffer = nil
        return true
    }

    func start() throws {
        guard let ioProc else { throw CaptureError("No Core Audio callback is registered.") }
        attemptedStart = true
        try HAL.check(AudioDeviceStart(device, ioProc),
                      "Start system audio capture. If access was denied, check System Audio Recording in System Settings")
    }

    func stop() -> [String] {
        var errors: [String] = []
        if attemptedStart, let ioProc {
            attemptedStart = false
            errors += cleanupStatus(AudioDeviceStop(device, ioProc), "Stop the capture IOProc")
        }
        if let (queue, listener) = formatListener {
            var address = HAL.address(kAudioTapPropertyFormat)
            errors += cleanupStatus(AudioObjectRemovePropertyListenerBlock(tap, &address, queue, listener),
                                    "Remove tap format listener")
            formatListener = nil
        }
        return errors
    }

    func quarantineOwnership() {
        callbackBuffer?.quarantine()
        teardownSettled = true
    }

    func destroy() -> [String] {
        guard !teardownSettled else { return [] }
        guard detachCallback() else {
            quarantineOwnership()
            return ["The runtime callback lease survived teardown."]
        }
        teardownSettled = true
        var errors: [String] = registrationUncertain ? ["HAL reported registration without an IOProc identifier."] : []
        if let proc = ioProc {
            let status = AudioDeviceDestroyIOProcID(device, proc)
            errors += cleanupStatus(status, "Unregister the capture IOProc")
            if status == noErr { ioProc = nil }
        }
        if device != HAL.unknown {
            let status = AudioHardwareDestroyAggregateDevice(device)
            errors += cleanupStatus(status, "Destroy the private aggregate device")
            if status == noErr { device = HAL.unknown }
        }
        if tap != HAL.unknown {
            let status = AudioHardwareDestroyProcessTap(tap)
            errors += cleanupStatus(status, "Destroy the private process tap")
            if status == noErr { tap = HAL.unknown }
        }
        return errors
    }

    deinit {
        // The control plane normally owns teardown. Even if a host discards the engine,
        // the registration strongly owns its ring until admission is closed and drained.
        if !teardownSettled {
            if let callbackBuffer { vt_ring_close(callbackBuffer.pointer) }
            _ = detachCallback()
            _ = stop()
            _ = destroy()
        }
    }

    private func cleanupStatus(_ status: OSStatus, _ operation: String) -> [String] {
        status == noErr ? [] : [CaptureError(operation, status: status).localizedDescription]
    }
}
