import AppKit
import QuartzCore
import SwiftUI

struct LiveWaveformPlot: NSViewRepresentable {
    let snapshot: CaptureVisuals?
    let separated: Bool
    let markers: [SessionMarker]

    func makeNSView(context: Context) -> Plot { Plot() }

    func updateNSView(_ view: Plot, context: Context) {
        view.update(snapshot, separated: separated, markers: markers)
    }

    static func dismantleNSView(_ view: Plot, coordinator: ()) {
        view.stopPresentation()
    }

    final class Plot: DisplayLinkedView {
        private let grid = CAShapeLayer()
        private let reveal = CALayer()
        private let content = CALayer()
        private let envelope = CAShapeLayer()
        private let missing = CAShapeLayer()
        private let timingGaps = CAShapeLayer()
        private let markersLayer = CAShapeLayer()
        private let estimatedMarkers = CAShapeLayer()
        private let edge = CALayer()
        private let ruler = (0..<5).map { _ in CATextLayer() }
        private var tracking: NSTrackingArea?
        private var rulerStart: UInt64?
        private var displayedStart = 0.0
        private var displayedEnd = 0.0
        private var snapshot: CaptureVisuals?
        private var markers: [SessionMarker] = []
        private var separated = false
        private var clock = LiveWaveformClock()
        private var geometryOrigin: UInt64 = 0
        private var span: UInt64 = 0
        private var size = CGSize.zero
        private var chartHeight: CGFloat { max(0, size.height - 16) }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            [grid, reveal, edge].forEach { layer?.addSublayer($0) }
            reveal.anchorPoint = .zero
            reveal.masksToBounds = true
            reveal.addSublayer(content)
            content.anchorPoint = .zero
            [missing, envelope, timingGaps, markersLayer, estimatedMarkers].forEach { content.addSublayer($0) }
            estimatedMarkers.lineDashPattern = [3, 3]
            for (index, label) in ruler.enumerated() {
                label.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
                label.fontSize = 10
                label.alignmentMode = index == 0 ? .left : (index == ruler.count - 1 ? .right : .center)
                layer?.addSublayer(label)
            }
            edge.anchorPoint = .zero
            for shape in [grid, envelope, timingGaps, markersLayer, estimatedMarkers] { shape.fillColor = nil }
            envelope.lineWidth = 1
            timingGaps.lineDashPattern = [3, 3]
            timingGaps.lineWidth = 1.5
            updateColors()
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        private func updateColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                updateLayers {
                    grid.strokeColor = NSColor.secondaryLabelColor.withAlphaComponent(0.23).cgColor
                    envelope.strokeColor = NSColor.controlAccentColor.cgColor
                    missing.fillColor = NSColor.secondaryLabelColor.withAlphaComponent(0.15).cgColor
                    timingGaps.strokeColor = NSColor.systemOrange.cgColor
                    markersLayer.strokeColor = NSColor.systemOrange.cgColor
                    estimatedMarkers.strokeColor = NSColor.systemOrange.cgColor
                    for label in ruler { label.foregroundColor = NSColor.secondaryLabelColor.cgColor }
                    edge.backgroundColor = NSColor.labelColor.withAlphaComponent(0.75).cgColor
                }
            }
        }

        func update(_ next: CaptureVisuals?, separated: Bool, markers: [SessionMarker]) {
            let moved = next?.timestamp != snapshot?.timestamp
            let before = snapshot?.waveform
            let after = next?.waveform
            let changed = before?.timeline != after?.timeline || before?.observedEnd != after?.observedEnd
                || before?.bins.last?.end != after?.bins.last?.end || self.separated != separated || self.markers != markers
            self.separated = separated
            self.markers = markers
            snapshot = next
            if moved, let next, let end = next.waveform.observedEnd {
                clock.observe(end: end, at: next.timestamp)
            } else if next == nil { clock = LiveWaveformClock() }
            if changed { rebuild() }
            presenting = (next?.waveform.observedEnd ?? 0) > 0
        }

        override func layout() {
            super.layout()
            if size != bounds.size { rebuild() }
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateLayers {
                for label in ruler { label.contentsScale = window?.backingScaleFactor ?? 1 }
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }

        override func mouseMoved(with event: NSEvent) {
            let x = convert(event.locationInWindow, from: nil).x
            let width = size.width
            let marker = markers.first {
                let frame = Double($0.framePosition)
                guard span > 0, frame >= displayedStart, frame <= displayedEnd else { return false }
                return abs((frame - displayedStart) * width / Double(span) - x) < 5
            }
            if toolTip != marker?.label { toolTip = marker?.label }
        }

        override func mouseExited(with event: NSEvent) { toolTip = nil }

        override func presentationPaused() {
            clock = LiveWaveformClock()
            if let snapshot, let end = snapshot.waveform.observedEnd {
                clock.observe(end: end, at: snapshot.timestamp)
            }
        }

        private func rebuild() {
            size = bounds.size
            let data = snapshot?.waveform
            let lanes = separated && data?.channels == 2 ? 2 : 1
            let laneHeight = chartHeight / CGFloat(lanes)
            let guardFrames = data.map { UInt64($0.rate) } ?? 0
            rulerStart = nil
            let gridPath = CGMutablePath()
            for tick in 0...4 { line(gridPath, x: size.width * CGFloat(tick) / 4) }
            for lane in 0..<lanes {
                let y = 16 + laneHeight * (CGFloat(lane) + 0.5)
                gridPath.move(to: CGPoint(x: 0, y: y))
                gridPath.addLine(to: CGPoint(x: size.width, y: y))
            }
            let waves = CGMutablePath()
            let gaps = CGMutablePath()
            let unavailable = CGMutablePath()
            let annotations = CGMutablePath()
            let approximate = CGMutablePath()
            span = data.map { $0.timeline.upperBound - $0.timeline.lowerBound } ?? 0
            if let data, span > 0, size.width > 0 {
                geometryOrigin = data.timeline.lowerBound
                let scale = size.width / Double(span)
                func x(_ frame: UInt64) -> CGFloat {
                    frame >= geometryOrigin ? Double(frame - geometryOrigin) * scale
                        : -Double(geometryOrigin - frame) * scale
                }
                // One discrete min/max bar per committed bin, positioned in frame space.
                // The window transform never changes a committed bin's dimensions.
                let earliest = geometryOrigin - min(geometryOrigin, guardFrames)
                var covered = earliest
                for bin in data.bins {
                    if bin.start > covered {
                        let first = x(covered)
                        unavailable.addRect(CGRect(x: first, y: 16, width: x(bin.start) - first, height: chartHeight))
                    }
                    covered = bin.end
                    let position = x(bin.start) + Double(bin.end - bin.start) * scale / 2
                    if bin.timingGap { line(gaps, x: position) }
                    for lane in 0..<lanes {
                        guard let range = lanes == 1 ? bin.combined : (lane == 0 ? bin.left : bin.right) else { continue }
                        let center = size.height - laneHeight * (CGFloat(lane) + 0.5)
                        let low = CGFloat(max(-1, min(1, range.minimum)))
                        let high = CGFloat(max(-1, min(1, range.maximum)))
                        waves.move(to: CGPoint(x: position, y: center + low * laneHeight * 0.45))
                        waves.addLine(to: CGPoint(x: position, y: center + high * laneHeight * 0.45 + 0.75))
                    }
                }
                let gapEnd = snapshot?.pendingStart ?? data.observedEnd ?? covered
                if gapEnd > covered {
                    let first = x(covered)
                    unavailable.addRect(CGRect(x: first, y: 16, width: x(gapEnd) - first, height: chartHeight))
                }
                for marker in markers where marker.framePosition >= earliest && marker.framePosition <= data.timeline.upperBound {
                    line(marker.estimated ? approximate : annotations, x: x(marker.framePosition))
                }
            }
            updateLayers {
                let plotBounds = CGRect(origin: .zero, size: size)
                for shape in [grid, missing, envelope, timingGaps, markersLayer, estimatedMarkers] { shape.frame = plotBounds }
                grid.path = gridPath
                envelope.path = waves
                timingGaps.path = gaps
                missing.path = unavailable
                markersLayer.path = annotations
                estimatedMarkers.path = approximate
                for (index, label) in ruler.enumerated() {
                    let labelWidth = min(64, size.width / 5)
                    let center = size.width * CGFloat(index) / 4
                    label.frame = CGRect(x: max(0, min(size.width - labelWidth, center - labelWidth / 2)),
                                         y: 0, width: labelWidth, height: 13)
                    label.contentsScale = window?.backingScaleFactor ?? 1
                }
                positionLayers(at: visualizationTime())
            }
        }

        private func line(_ path: CGMutablePath, x: CGFloat) {
            path.move(to: CGPoint(x: x, y: 16))
            path.addLine(to: CGPoint(x: x, y: size.height))
        }

        override func present(at time: Double) {
            let frame = clock.frame(at: time)
            if frame != displayedEnd { updateLayers { positionLayers(at: time) } }
        }

        private func positionLayers(at time: Double) {
            guard span > 0, let data = snapshot?.waveform else {
                reveal.isHidden = true
                edge.isHidden = true
                for label in ruler { label.string = nil }
                return
            }
            let frame = clock.frame(at: time)
            let start = max(0, frame - Double(span))
            displayedStart = start
            displayedEnd = frame
            updateRuler(start: start, rate: data.rate)
            let scale = size.width / Double(span)
            let x = min(size.width, max(0, (frame - start) * scale))
            reveal.isHidden = false
            edge.isHidden = x == 0
            reveal.bounds = CGRect(x: 0, y: 0, width: x, height: size.height)
            content.position = CGPoint(x: (Double(geometryOrigin) - start) * scale, y: 0)
            edge.frame = CGRect(x: min(x, max(0, size.width - 1)), y: 16, width: 1, height: chartHeight)
        }

        private func updateRuler(start: Double, rate: Double) {
            let fractional = Double(span) / rate < 20
            let ticksPerSecond = fractional ? 10.0 : 1.0
            let current = UInt64(start / rate * ticksPerSecond)
            guard rulerStart != current else { return }
            rulerStart = current
            for (index, label) in ruler.enumerated() {
                let time = (start + Double(span) * Double(index) / 4) / rate
                let text = time < 60 ? time.formatted(.number.precision(.fractionLength(fractional ? 1 : 0))) + " s"
                    : clockLabel(time, fractional: fractional)
                if label.string as? String != text { label.string = text }
            }
        }
    }
}
