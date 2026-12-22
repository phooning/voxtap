import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class PlaybackController {
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var playing = false
    private(set) var loading = false
    private(set) var error: String?

    private var file: RecordingFile?
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var finishAt: Double?
    private var speed: Double = 1
    private var volume = 0.85

    // The worker creates the player and hands it off once. All playback and later mutation are main-actor owned.
    private struct PreparedPlayer: @unchecked Sendable {
        let audio: AVAudioPlayer
    }

    func load(_ url: URL?, duration: Double?) {
        let file = url.flatMap { url in RecordingIdentity.read(url).map { RecordingFile(url: url, identity: $0) } }
        load(recording: file, duration: duration)
    }

    func load(recording file: RecordingFile?, duration: Double?) {
        if self.file != file {
            close()
            self.file = file
        }
        if player == nil { self.duration = duration ?? 0 }
    }

    func configure(speed: Double, volume: Double) {
        self.speed = max(0.5, min(2, speed))
        self.volume = max(0, min(1, volume))
        player?.rate = Float(self.speed)
        player?.volume = Float(self.volume)
    }

    func toggle() {
        if playing || loading { pause() }
        else { play() }
    }

    func play(range: Range<Double>? = nil) {
        guard let file else { return }
        guard file.available != nil else {
            close()
            error = "The recording moved or changed. Refresh the library and try again."
            return
        }
        if let player {
            begin(player, range: range)
            return
        }
        preparation?.cancel()
        loading = true
        error = nil
        preparation = Task { [weak self] in
            do {
                let prepared = try await reviewWork {
                    try file.check()
                    let audio = try AVAudioPlayer(contentsOf: file.url)
                    try file.check()
                    return PreparedPlayer(audio: audio)
                }
                guard !Task.isCancelled, let self else { return }
                let audio = prepared.audio
                loading = false
                preparation = nil
                audio.enableRate = true
                audio.rate = Float(speed)
                audio.volume = Float(volume)
                duration = audio.duration
                player = audio
                begin(audio, range: range)
            } catch {
                guard !Task.isCancelled, let self else { return }
                loading = false
                preparation = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func begin(_ player: AVAudioPlayer, range: Range<Double>?) {
        if let range {
            let end = min(duration, range.upperBound)
            guard range.lowerBound.isFinite, end > max(0, range.lowerBound) else { return }
            seek(range.lowerBound)
            finishAt = end
        } else {
            finishAt = nil
            if duration > 0 && position >= duration { seek(0) }
        }
        player.currentTime = position
        guard player.play() else {
            error = "The current audio output could not start playback."
            pause()
            return
        }
        playing = true
        error = nil
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
                guard let self, let player = self.player else { return }
                if let end = finishAt, player.currentTime >= end {
                    player.pause()
                    seek(end)
                    playing = false
                    self.finishAt = nil
                    timer = nil
                    return
                }
                if !player.isPlaying {
                    position = duration
                    playing = false
                    finishAt = nil
                    timer = nil
                    return
                }
                position = player.currentTime
            }
        }
    }

    func pause() {
        preparation?.cancel()
        preparation = nil
        if loading { loading = false }
        timer?.cancel()
        timer = nil
        if let player, playing { position = player.currentTime }
        player?.pause()
        finishAt = nil
        if playing { playing = false }
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite else { return }
        position = max(0, min(seconds, duration))
        player?.currentTime = position
    }

    func close(ifPlaying url: URL) {
        if file?.url.standardizedFileURL == url.standardizedFileURL { close() }
    }

    func close() {
        pause()
        player?.stop()
        player = nil
        file = nil
        error = nil
        position = 0
        duration = 0
    }
}
