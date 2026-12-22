import Foundation
import Observation

/// A bounded, sequential queue for automatic delivery and batch conversion. It runs one job at a time
/// on a utility worker, defers work while a recording is active, and never touches the capture engine.
@MainActor
@Observable
final class ProcessingQueue {
    enum Kind: Equatable, Sendable {
        case delivery, batch
    }

    enum State: Equatable, Sendable {
        case pending
        case deferred
        case running(ProcessingStage, Double)
        case complete(String?)
        case failed(String)
        case cancelled

        var isFinished: Bool {
            switch self {
            case .complete, .failed, .cancelled: true
            default: false
            }
        }
    }

    typealias Publication = @Sendable (URL, URL, AudioProcessingResult) throws -> Void

    struct Job: Identifiable, Sendable {
        let id = UUID()
        let kind: Kind
        let batch: UUID?
        let title: String
        let request: AudioProcessingRequest
        let staged: Publication?
        var state: State = .pending
        var output: URL?
    }

    typealias Completion = @MainActor (Job, Result<AudioProcessingResult, Error>) -> Void

    private(set) var jobs: [Job] = []
    private(set) var paused = false
    @ObservationIgnored private var completions: [UUID: Completion] = [:]
    @ObservationIgnored private var running: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var draining: Task<Void, Never>?
    @ObservationIgnored var options = ProcessingOptions()

    var active: Job? { jobs.first { if case .running = $0.state { true } else { false } } }
    var hasDelivery: Bool { jobs.contains { $0.kind == .delivery && !$0.state.isFinished } }
    var hasWork: Bool { jobs.contains { !$0.state.isFinished } }

    func jobs(in batch: UUID) -> [Job] { jobs.filter { $0.batch == batch } }

    @discardableResult
    func enqueue(_ request: AudioProcessingRequest, title: String, kind: Kind, batch: UUID? = nil,
                 completion: @escaping Completion = { _, _ in }, staged: Publication? = nil) -> UUID {
        var job = Job(kind: kind, batch: batch, title: title, request: request, staged: staged)
        if paused { job.state = .deferred }
        jobs.append(job)
        completions[job.id] = completion
        pump()
        return job.id
    }

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), !jobs[index].state.isFinished else { return }
        if running?.id == id { running?.task.cancel() }
        else { finish(index, .failure(CancellationError())) }
    }

    func cancel(batch: UUID) { for job in jobs where job.batch == batch { cancel(job.id) } }

    func clearFinished() { jobs.removeAll { $0.state.isFinished } }

    /// Called when recording begins: cancel the running job (its staged output is discarded) and defer
    /// it with the pending jobs. Conversion restarts from the finalized source after capture.
    func pause() {
        guard !paused else { return }
        paused = true
        if let running {
            self.running = nil
            running.task.cancel()
            draining = running.task
            if let index = jobs.firstIndex(where: { $0.id == running.id }) { jobs[index].state = .deferred }
        }
        for index in jobs.indices where jobs[index].state == .pending { jobs[index].state = .deferred }
    }

    func resume() {
        guard paused else { return }
        paused = false
        for index in jobs.indices where jobs[index].state == .deferred { jobs[index].state = .pending }
        pump()
    }

    private func pump() {
        if let draining {
            // A cancelled job finishes cleaning its staging folder before work restarts.
            Task { [weak self] in
                await draining.value
                guard let self, self.draining == draining else { return }
                self.draining = nil
                self.pump()
            }
            return
        }
        guard !paused, running == nil, let index = jobs.firstIndex(where: { $0.state == .pending }) else { return }
        let job = jobs[index]
        jobs[index].state = .running(.converting, 0)
        let options = self.options
        let stream = AsyncStream<(ProcessingStage, Double)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = job.id
        let task = Task { [weak self] in
            let observer = Task { @MainActor [weak self] in
                for await (stage, value) in stream.stream { self?.update(id, .running(stage, value)) }
            }
            let outcome: Result<AudioProcessingResult, Error>
            do {
                let request = job.request
                outcome = .success(try await reviewWork {
                    try AudioProcessor.process(request, options: options,
                                               progress: { stream.continuation.yield(($0, $1)) }, staged: job.staged)
                })
            } catch { outcome = .failure(error) }
            stream.continuation.finish()
            observer.cancel()
            guard let self else { return }
            // pause() can race the final exclusive publication. A successful job already owns
            // its output and must finish exactly once rather than rerun against that file.
            guard self.running?.id == id else {
                if case .success = outcome, let index = self.jobs.firstIndex(where: { $0.id == id && !$0.state.isFinished }) {
                    self.finish(index, outcome)
                }
                return
            }
            self.running = nil
            if let index = self.jobs.firstIndex(where: { $0.id == id }) { self.finish(index, outcome) }
            self.pump()
        }
        running = (id, task)
    }

    private func update(_ id: UUID, _ state: State) {
        guard running?.id == id, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state
    }

    private func finish(_ index: Int, _ outcome: Result<AudioProcessingResult, Error>) {
        switch outcome {
        case .success(let result):
            jobs[index].state = .complete(result.warning)
            jobs[index].output = jobs[index].request.destination
        case .failure(let error) where error is CancellationError:
            jobs[index].state = .cancelled
        case .failure(let error):
            jobs[index].state = .failed(error.localizedDescription)
        }
        let job = jobs[index]
        completions.removeValue(forKey: job.id)?(job, outcome)
    }
}
