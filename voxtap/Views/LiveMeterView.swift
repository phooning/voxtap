import AppKit
import QuartzCore
import SwiftUI

private struct MeterReadout: Equatable {
    var peaks: [Double]? = nil
    var rms: Double? = nil
    var sessionPeak: Double? = nil
    var clipping: UInt32 = 0
}

struct AudioMeterView: View {
    let access: PresentationAccess
    let channels: Int
    let showRMS: Bool
    @State private var readout = MeterReadout()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Sample Peaks").font(.subheadline.weight(.medium))
                Spacer()
                if showRMS {
                    Text("RMS \(readout.rms.map(Self.db) ?? "—")").foregroundStyle(.secondary)
                }
                Button("Reset Hold") { access.resetHolds() }.controlSize(.small)
            }
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(0..<channels, id: \.self) { channel in
                        Text(channels == 2 ? (channel == 0 ? "L" : "R") : "\(channel + 1)")
                            .frame(width: 22, height: 16, alignment: .leading)
                    }
                }.accessibilityHidden(true)
                MeterPlot(access: access, channels: channels) { next in
                    if readout != next { readout = next }
                }
                .frame(height: CGFloat(channels * 20 - 4))
                .accessibilityHidden(true)
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(0..<channels, id: \.self) { channel in
                        let value = readout.peaks.flatMap { $0.indices.contains(channel) ? $0[channel] : nil }
                        let clipped = readout.clipping & (UInt32(1) << channel) != 0
                        Text(value.map(Self.db) ?? "—")
                            .frame(width: 84, height: 16, alignment: .trailing)
                            .foregroundStyle(clipped ? Color.red : Color.secondary)
                            .accessibilityLabel(channels == 2 ? (channel == 0 ? "Left peak hold" : "Right peak hold") : "Channel \(channel + 1) peak hold")
                            .accessibilityValue(clipped ? "\(value.map(Self.db) ?? "Unavailable"), full scale reached" : value.map(Self.db) ?? "Unavailable")
                    }
                }
            }
            HStack(spacing: 0) {
                Color.clear.frame(width: 30, height: 1)
                GeometryReader { geometry in
                    ForEach([-60, -48, -36, -24, -12, -6, 0], id: \.self) { db in
                        Text("\(db)").fixedSize()
                            .position(x: geometry.size.width * CGFloat(db + 60) / 60, y: 6)
                    }
                }.frame(height: 12)
                Color.clear.frame(width: 92, height: 1)
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary).accessibilityHidden(true)
            HStack {
                if readout.clipping != 0 { Text("Full scale reached").foregroundStyle(.red) }
                else { Text("Peak hold · 0.9 s") }
                Spacer()
                Text("Session max \(readout.sessionPeak.map(Self.db) ?? "—")")
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
    }

    static func db(_ value: Double) -> String {
        guard value > 0 else { return "−∞ dBFS" }
        return (20 * log10(value)).formatted(.number.precision(.fractionLength(1))) + " dBFS"
    }
}

private struct MeterPlot: NSViewRepresentable {
    let access: PresentationAccess
    let channels: Int
    let report: (MeterReadout) -> Void

    func makeNSView(context: Context) -> Plot { Plot(access: access, channels: channels) }

    func updateNSView(_ view: Plot, context: Context) {
        view.report = report
        view.presenting = true
    }

    static func dismantleNSView(_ view: Plot, coordinator: ()) {
        view.stopPresentation()
        view.report = nil
    }

    final class Plot: DisplayLinkedView {
        private struct Row {
            let track = CALayer()
            let fill = CALayer()
            let hold = CALayer()

            init() {
                track.cornerRadius = 3.5
                fill.cornerRadius = 3.5
                hold.cornerRadius = 0.75
                hold.isHidden = true
            }
        }

        private let rows: [Row]
        private let access: PresentationAccess
        private var motion: [MeterMotion]
        private var target: [Double]
        private var lastFrame: Double?
        private var lastSample: Double?
        private var lastReadout: Double?
        private var readoutWindow: MeterBatch
        private var incoming: MeterBatch
        private var resumed = false
        private var reset = -1
        private var palette: [CGColor] = []
        private var clipped = CGColor(gray: 0.5, alpha: 1)
        private var holdColor = CGColor(gray: 0.5, alpha: 1)
        var report: ((MeterReadout) -> Void)?

        override var isFlipped: Bool { true }

        init(access: PresentationAccess, channels: Int) {
            self.access = access
            rows = (0..<channels).map { _ in Row() }
            motion = Array(repeating: MeterMotion(), count: channels)
            target = Array(repeating: 0, count: channels)
            readoutWindow = MeterBatch(channels: channels)
            incoming = MeterBatch(channels: channels)
            super.init(frame: .zero)
            wantsLayer = true
            for row in rows {
                [row.track, row.fill, row.hold].forEach { layer?.addSublayer($0) }
            }
            updateColors()
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        private func updateColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let accent = NSColor.controlAccentColor
                palette = (0...8).map { step in
                    (accent.blended(withFraction: Double(step) / 8, of: .systemOrange) ?? accent).cgColor
                }
                clipped = NSColor.systemRed.cgColor
                holdColor = NSColor.labelColor.withAlphaComponent(0.8).cgColor
                updateLayers {
                    for row in rows {
                        row.track.backgroundColor = NSColor.quaternaryLabelColor.cgColor
                    }
                }
            }
        }

        override func presentationPaused() {
            lastFrame = nil
            lastSample = nil
            lastReadout = nil
            readoutWindow.clear()
            for index in motion.indices {
                motion[index] = MeterMotion()
                target[index] = 0
            }
        }

        override func presentationResumed() {
            if resumed { access.discardPending() }
            resumed = true
        }

        override func present(at time: Double) {
            let sample = access.take(into: &incoming)
            if reset != sample.reset {
                presentationPaused()
                reset = sample.reset
            }
            let previous = min(time, lastFrame ?? (time - MeterMotion.attack))
            if sample.available {
                let boundary = min(time, max(previous, sample.time))
                advance(from: previous, to: boundary)
                lastSample = sample.time
                readoutWindow.merge(incoming)
                for index in motion.indices {
                    let peak = incoming.channels[index].peak
                    target[index] = MeterMotion.position(peak)
                    motion[index].observe(peak, at: time)
                }
                advance(from: boundary, to: time)
            } else {
                advance(from: previous, to: time)
            }
            lastFrame = time
            for index in motion.indices { motion[index].expire(at: time) }
            updateLayers { draw(clipping: sample.clipping) }

            if lastReadout.map({ time - $0 >= MeterMotion.readoutInterval }) ?? true {
                let available = lastSample.map { time - $0 <= MeterMotion.freshness } ?? false
                report?(MeterReadout(peaks: available ? motion.map(\.held) : nil, rms: readoutWindow.rms,
                                    sessionPeak: lastSample == nil ? nil : sample.peak, clipping: sample.clipping))
                readoutWindow.clear()
                lastReadout = time
            }
        }

        private func advance(from start: Double, to end: Double) {
            let timeout = (lastSample ?? start) + 0.075
            let activeTime = max(0, min(end, timeout) - start)
            for index in motion.indices {
                motion[index].advance(toward: target[index], elapsed: activeTime)
                motion[index].advance(toward: 0, elapsed: end - start - activeTime)
            }
        }

        private func draw(clipping: UInt32) {
            let width = bounds.width
            for index in rows.indices {
                let row = rows[index]
                let y = CGFloat(index * 20) + 4.5
                let level = motion[index].level
                let hold = MeterMotion.position(motion[index].held)
                let frame = CGRect(x: 0, y: y, width: width, height: 7)
                if row.track.frame != frame { row.track.frame = frame }
                let fill = CGRect(x: 0, y: y, width: width * level, height: 7)
                if row.fill.frame != fill { row.fill.frame = fill }
                // Blend from the accent to orange over the last 3 dB. A latched
                // clip remains a separate indicator and does not recolor quiet audio.
                let elevated = max(0, min(1, (level - 0.95) / 0.05))
                let color = palette[Int((elevated * 8).rounded())]
                if row.fill.backgroundColor != color { row.fill.backgroundColor = color }
                let didClip = clipping & (UInt32(1) << index) != 0
                let marker = didClip ? 1 : hold
                let markerColor = didClip ? clipped : holdColor
                if row.hold.backgroundColor != markerColor { row.hold.backgroundColor = markerColor }
                row.hold.isHidden = marker == 0
                if marker > 0 {
                    row.hold.frame = CGRect(x: max(0, min(width - 1.5, width * marker)), y: y - 1, width: 1.5, height: 9)
                }
            }
        }
    }
}
