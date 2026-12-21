import Foundation

/// Phase C export entry point, now a thin wrapper over the shared streamed `AudioProcessor`.
enum AudioExporter {
    static let maximumWAVBytes = AudioProcessor.maximumWAVBytes

    @discardableResult
    static func export(_ input: URL, to destination: URL, format choice: ExportFormat,
                       range: Range<UInt64>? = nil, sourceIdentity: RecordingIdentity? = nil,
                       progress: @Sendable (Double) -> Void = { _ in }) throws -> AudioProcessingResult {
        try AudioProcessor.process(AudioProcessingRequest(source: input, sourceIdentity: sourceIdentity, frameRange: range, format: choice,
                                                          destination: destination)) { stage, value in
            progress(stage == .converting ? value * 0.75 : 0.75 + value * 0.25)
        }
    }
}
