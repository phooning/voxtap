import AudioToolbox
import CryptoKit
import Darwin
import Foundation

// Real process-death recovery matrix. One process runs a transaction and SIGKILLs itself at a named
// boundary; a fresh process then scans the library twice and checks every invariant.
// Run it through Tools/recovery-matrix.sh, in a disposable folder only.

private struct Expectation: Codable {
    let session: UUID
    let source: String
    let identity: RecordingIdentity
    let pcm: String
    let trimmed: String
    let created: Date
    let markers: [SessionMarker]
}

private let frames = 20 * 48_000
private let trim: Range<UInt64> = 48_000..<UInt64(15 * 48_000)
private let decoyBytes = Data("unrelated file".utf8)

private func fail(_ message: String) -> Never {
    print("  FAIL \(message)")
    exit(1)
}
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private func die() -> Never {
    kill(getpid(), SIGKILL)
    while true { pause() }
}
private func digest(_ bytes: ArraySlice<UInt8>) -> String {
    SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
}
private func pcm(_ url: URL) throws -> String {
    let reader = try AudioReader(url)
    var bytes = [UInt8](repeating: 0, count: Int(reader.frames) * reader.format.frameBytes)
    let count = try bytes.withUnsafeMutableBytes { try reader.read(from: 0, count: Int(reader.frames), into: $0.baseAddress!) }
    expect(UInt64(count) == reader.frames, "short read of \(url.lastPathComponent)")
    return digest(bytes[...])
}
private func expectationURL(_ directory: URL) -> URL {
    directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".expected.json")
}

private func prepare(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    var state: UInt64 = 0xC21
    var samples = [Float](repeating: 0, count: frames * 2)
    for index in samples.indices {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        samples[index] = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max) * 0.8
    }
    let bytes = samples.withUnsafeBytes { Array($0) }
    var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
        mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    let audio = directory.appendingPathComponent("Practice.caf")
    var file: AudioFileID?
    try HAL.check(AudioFileCreateWithURL(audio as CFURL, kAudioFileCAFType, &format, [], &file), "Create fixture")
    var count = UInt32(frames)
    try HAL.check(AudioFileWritePackets(file!, false, UInt32(bytes.count), nil, 0, &count, bytes), "Write fixture")
    try HAL.check(AudioFileClose(file!), "Close fixture")
    var item = SessionMetadata(sessionID: UUID(), title: "Practice", source: "Synthetic source")
    item.notes = "Notes survive"
    item.tags = ["practice"]
    item.favorite = true
    item.addMarker(frame: 1_000)
    item.addMarker(frame: 100_000)
    item.audioFilename = audio.lastPathComponent
    item.audioIdentity = RecordingIdentity.read(audio)
    try SessionFiles.save(item, in: directory)
    try Data("""
    {"id":"\(item.sessionID)","target":{"name":"Synthetic source"},"format":{"sampleRate":48000,"channelCount":2,"bitsPerChannel":32,"sampleRepresentation":"Float32"},"status":"complete","duration":\(frames / 48_000),"outputFilename":"Practice.caf","warnings":[],"sampleContinuityObserved":true}
    """.utf8).write(to: SessionFiles.url(directory, item.sessionID, ".json"))
    try decoyBytes.write(to: directory.appendingPathComponent("Practice (2).wav"))
    let stored = try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, item.sessionID, ".user.json"))
    try SessionFiles.write(Expectation(session: item.sessionID, source: audio.lastPathComponent, identity: item.audioIdentity!,
        pcm: digest(bytes[...]), trimmed: digest(bytes[Int(trim.lowerBound) * 8..<Int(trim.upperBound) * 8]),
        created: stored.createdAt, markers: stored.markers), to: expectationURL(directory))
}

/// Kills the process once the staged output holds data, so the codec really is mid-file.
private func dieDuringConversion(_ directory: URL) {
    Thread.detachNewThread {
        while true {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(".voxtap-process-") {
                let staging = directory.appendingPathComponent(name)
                for child in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] {
                    let size = (try? FileManager.default.attributesOfItem(atPath: staging.appendingPathComponent(child).path)[.size]) as? Int ?? 0
                    if size > 65_536 { die() }
                }
            }
            usleep(50)
        }
    }
}

@MainActor private func deliver(_ directory: URL, stage: String, delete: Bool) async throws {
    let expected = try SessionFiles.read(Expectation.self, from: expectationURL(directory))
    let controller = AppController(recordingDirectory: directory)
    controller.deliveryCheckpoint = { if $0.rawValue == stage { die() } }
    if stage == "queued" { controller.processing.pause() }
    if stage == "converting" { dieDuringConversion(directory) }
    controller.enqueueDelivery(directory.appendingPathComponent(expected.source), session: expected.session, title: "Practice",
                               format: .wav, deleteOriginal: delete)
    if stage == "queued" { die() }
    while controller.processing.hasWork { try await Task.sleep(for: .milliseconds(5)) }
    if let error = controller.exportError { fail(error) }
    expect(stage == "none", "the process was not interrupted at \(stage)")
}

private func replace(_ directory: URL, stage: String, sameName: Bool) throws {
    let expected = try SessionFiles.read(Expectation.self, from: expectationURL(directory))
    let source = try SessionFiles.read(SessionMetadata.self, from: SessionFiles.url(directory, expected.session, ".user.json"))
    if stage == "converting" { dieDuringConversion(directory) }
    try Replacement.replace(source: directory.appendingPathComponent(expected.source), sourceMetadata: source,
        sourceStatus: "Complete", captureNotes: [], range: trim, format: sameName ? .caf : .wav, title: "Practice",
        directory: directory, preservingSession: true, checkpoint: { if String(describing: $0) == stage { die() } })
    expect(stage == "none", "the process was not interrupted at \(stage)")
}

private func listing(_ directory: URL) -> [String] {
    var result: [String] = []
    for case let url as URL in FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) ?? .init() {
        guard let identity = RecordingIdentity.read(url) else { continue }
        result.append("\(url.path) \(identity.inode)")
    }
    return result.sorted()
}

private func check(_ directory: URL, kind: String, stage: String, option: String) throws {
    let expected = try SessionFiles.read(Expectation.self, from: expectationURL(directory))
    let source = directory.appendingPathComponent(expected.source)
    var previous: [String]?
    var summary = ""
    for pass in 1...2 {
        // Anything that is not one of this session's entries must be the untouched decoy.
        let entries = try RecordingLibrary.scan(directory)
        let mine = entries.filter { $0.sessionID == expected.session }
        expect(mine.count == 1, "pass \(pass): \(mine.count) entries for the session")
        expect(entries.filter { $0.sessionID != expected.session }.allSatisfy { $0.audio?.lastPathComponent == "Practice (2).wav" },
               "pass \(pass): unexpected entries \(entries.compactMap { $0.audio?.lastPathComponent })")
        let entry = mine[0]
        expect(entry.metadataWarning == nil, "pass \(pass): \(entry.metadataWarning ?? "")")
        guard let audio = entry.audio, let item = entry.metadata else { fail("pass \(pass): no audio or metadata") }
        expect(item.notes == "Notes survive" && item.tags == ["practice"] && item.favorite && item.createdAt == expected.created,
               "pass \(pass): annotations or creation date changed")
        expect(item.audioIdentity == RecordingIdentity.read(audio), "pass \(pass): metadata names a different file")

        let sourceHere = RecordingIdentity.read(source) == expected.identity
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        expect(!names.contains { $0.hasSuffix(".delivery.json") || $0.hasSuffix(".replace.json") }, "pass \(pass): journal left behind")
        if kind == "deliver" {
            expect(try pcm(audio) == expected.pcm, "pass \(pass): library audio differs from the recording")
            expect(item.markers == expected.markers, "pass \(pass): markers changed")
            let published = !["queued", "converting", "verified", "journaled"].contains(stage)
            let output = directory.appendingPathComponent("Practice.wav")
            expect(FileManager.default.fileExists(atPath: output.path) == published, "pass \(pass): output presence")
            expect(entry.renditions.compactMap(\.url) == (published ? [output] : []), "pass \(pass): renditions")
            let trashed = option == "delete" && ["originalTrashed", "cleanupRecorded", "none"].contains(stage)
            expect(sourceHere == !trashed, "pass \(pass): original presence")
            if trashed {
                expect(item.originalArchive == "Trash" && item.retainedOriginal == nil, "pass \(pass): Trash not recorded")
                expect(try inTrash(expected, directory), "pass \(pass): original not recoverable from Trash")
            } else {
                expect(try pcm(source) == expected.pcm, "pass \(pass): original changed")
            }
            summary = "\(audio.lastPathComponent), original \(trashed ? "in Trash" : "in library")"
        } else {
            let forward = ["published", "metadataSaved", "originalsMoved", "none"].contains(stage)
            expect(try pcm(audio) == (forward ? expected.trimmed : expected.pcm), "pass \(pass): library audio is wrong")
            expect(item.markers.map(\.framePosition) == (forward ? [100_000 - trim.lowerBound] : [1_000, 100_000]), "pass \(pass): markers")
            expect(item.markers.map(\.id) == (forward ? [expected.markers[1].id] : expected.markers.map(\.id)), "pass \(pass): marker identity")
            if forward {
                expect(audio.lastPathComponent == (option == "same" ? "Practice.caf" : "Practice.wav"), "pass \(pass): name \(audio.lastPathComponent)")
                let archived = directory.appendingPathComponent("Replaced Originals/VoxTap-\(expected.session.uuidString)/\(expected.source)")
                expect(RecordingIdentity.read(archived) == expected.identity, "pass \(pass): original not archived")
                expect(try pcm(archived) == expected.pcm, "pass \(pass): archived original changed")
            } else { expect(sourceHere, "pass \(pass): original not in place") }
            summary = "\(audio.lastPathComponent), \(forward ? "original archived" : "original in library")"
        }
        expect(try Data(contentsOf: directory.appendingPathComponent("Practice (2).wav")) == decoyBytes, "pass \(pass): unrelated file changed")
        let state = listing(directory)
        if let previous { expect(previous == state, "second recovery changed the folder") }
        previous = state
        if pass == 2, names.contains(where: { $0.hasPrefix(".voxtap-process-") }) { summary += ", partial output awaits hourly cleanup" }
    }
    print("  PASS \(summary)")
}

private func inTrash(_ expected: Expectation, _ directory: URL) throws -> Bool {
    let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: directory, create: false)
    for name in try FileManager.default.contentsOfDirectory(atPath: trash.path) {
        let url = trash.appendingPathComponent(name)
        if RecordingIdentity.read(url) == expected.identity { return try pcm(url) == expected.pcm }
    }
    return false
}

@main
struct RecoveryMatrix {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else { fail("Use Tools/recovery-matrix.sh") }
        let directory = URL(fileURLWithPath: args[2], isDirectory: true)
        switch args[1] {
        case "prepare": try prepare(directory)
        case "deliver": try await deliver(directory, stage: args[3], delete: args[4] == "delete")
        case "replace": try replace(directory, stage: args[3], sameName: args[4] == "same")
        case "check": try check(directory, kind: args[3], stage: args[4], option: args[5])
        default: fail("Unknown command \(args[1])")
        }
    }
}
