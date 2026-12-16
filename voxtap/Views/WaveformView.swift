import SwiftUI

struct WaveformView: View {
    let data: WaveformData?
    var separated = false
    var playhead: UInt64?
    var markers: [SessionMarker] = []
    var selection: Range<UInt64>?
    var selectedMarker: UUID?
    var seek: ((UInt64) -> Void)?
    var select: ((Range<UInt64>?) -> Void)?
    var pan: ((Int) -> Void)?
    var chooseMarker: ((SessionMarker) -> Void)?
    /// Trim mode: the retained range, drawn with handles; drags near a handle move it, clicks seek.
    var trim: Range<UInt64>? = nil
    var adjustTrim: ((TrimEdge, UInt64) -> Void)? = nil
    var trimStep: UInt64 = 1
    @GestureState private var dragRange: Range<UInt64>?
    @State private var hoveredFrame: UInt64?
    @State private var activeEdge: TrimEdge?

    enum TrimEdge: Sendable { case start, end }

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { geometry in
                ZStack {
                    WaveformPlot(data: data, separated: separated).equatable()
                    Canvas { context, size in
                        guard let timeline = data?.timeline, !timeline.isEmpty else { return }
                        func x(_ frame: UInt64) -> CGFloat {
                            size.width * WaveformViewport.fraction(of: frame, in: timeline)
                        }
                        if let trim {
                            let first = x(max(trim.lowerBound, timeline.lowerBound))
                            let last = x(min(trim.upperBound, timeline.upperBound))
                            let shade = GraphicsContext.Shading.color(.black.opacity(0.42))
                            if trim.lowerBound > timeline.lowerBound {
                                context.fill(Path(CGRect(x: 0, y: 0, width: first, height: size.height)), with: shade)
                            }
                            if trim.upperBound < timeline.upperBound {
                                context.fill(Path(CGRect(x: last, y: 0, width: size.width - last, height: size.height)), with: shade)
                            }
                            for (edge, frame) in [(TrimEdge.start, trim.lowerBound), (.end, trim.upperBound)] where timeline.contains(frame) || frame == timeline.upperBound {
                                let position = x(frame)
                                let color = Color.yellow.opacity(activeEdge == edge ? 1 : 0.9)
                                context.fill(Path(CGRect(x: position - 1.5, y: 0, width: 3, height: size.height)), with: .color(color))
                                let knob = CGRect(x: edge == .start ? position - 1.5 : position - 8.5, y: size.height / 2 - 14, width: 10, height: 28)
                                context.fill(Path(roundedRect: knob, cornerRadius: 3), with: .color(color))
                            }
                        } else if let active = dragRange ?? selection, active.overlaps(timeline) {
                            let first = x(active.lowerBound), last = x(active.upperBound)
                            context.fill(Path(CGRect(x: first, y: 0, width: last - first, height: size.height)),
                                         with: .color(.accentColor.opacity(0.18)))
                            for edge in [first, last] {
                                context.fill(Path(CGRect(x: edge - 1, y: 0, width: 2, height: size.height)),
                                             with: .color(.accentColor))
                            }
                        }
                        var lines = Path()
                        for marker in markers where timeline.contains(marker.framePosition) {
                            let position = x(marker.framePosition)
                            var line = Path()
                            line.move(to: CGPoint(x: position, y: 0))
                            line.addLine(to: CGPoint(x: position, y: size.height))
                            if marker.estimated || marker.id == selectedMarker {
                                context.stroke(line, with: .color(.orange),
                                               style: StrokeStyle(lineWidth: marker.id == selectedMarker ? 2 : 1,
                                                                  dash: marker.estimated ? [3, 3] : []))
                            } else { lines.addPath(line) }
                        }
                        context.stroke(lines, with: .color(.orange))
                        if let playhead, playhead >= timeline.lowerBound, playhead <= timeline.upperBound {
                            let position = min(size.width - 1, x(playhead))
                            context.fill(Path(CGRect(x: position, y: 0, width: 1.5, height: size.height)),
                                         with: .color(.primary.opacity(0.8)))
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if activeEdge == nil, abs(value.translation.width) < 1, abs(value.translation.height) < 1 {
                            activeEdge = trimEdge(at: value.startLocation.x, width: geometry.size.width)
                        }
                        if let edge = activeEdge, let frame = frame(at: value.location.x, width: geometry.size.width) {
                            adjustTrim?(edge, frame)
                        }
                    }
                    .onEnded { value in
                        defer { activeEdge = nil }
                        guard activeEdge == nil, abs(value.translation.width) <= 5,
                              let frame = frame(at: value.location.x, width: geometry.size.width) else { return }
                        seek?(frame)
                    }, including: trim == nil ? .none : .all)
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($dragRange) { value, preview, _ in
                        preview = editedRange(value, width: geometry.size.width)
                    }
                    .onEnded { value in
                        if let range = editedRange(value, width: geometry.size.width) {
                            select?(range)
                        } else if let marker = marker(at: value.location.x, width: geometry.size.width),
                                  let chooseMarker {
                            chooseMarker(marker)
                        } else if let frame = frame(at: value.location.x, width: geometry.size.width) {
                            seek?(frame)
                        }
                    }, including: seek == nil || trim != nil ? .none : .all)
                .onContinuousHover { phase in
                    if case let .active(location) = phase {
                        hoveredFrame = marker(at: location.x, width: geometry.size.width)?.framePosition
                    } else { hoveredFrame = nil }
                }
                .overlay(alignment: .topLeading) {
                    if let hoveredFrame, let marker = markers.first(where: { $0.framePosition == hoveredFrame }) {
                        Text(marker.label).font(.caption).padding(5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                            .padding(4).allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary).allowsHitTesting(false))
            }
            ruler
        }
        .overlay {
            if let trim, let adjustTrim {
                HStack {
                    trimAccessibility("Trim start", frame: trim.lowerBound) { adjustTrim(.start, $0) }
                    trimAccessibility("Trim end", frame: trim.upperBound) { adjustTrim(.end, $0) }
                }
            }
        }
        .accessibilityLabel("Recording waveform")
        .accessibilityHint(trim == nil ? "Click to seek or drag to select a range" : "Drag a yellow handle to trim; click to seek")
        .onKeyPress(.leftArrow) { if let pan { pan(-1); return .handled }; return .ignored }
        .onKeyPress(.rightArrow) { if let pan { pan(1); return .handled }; return .ignored }
    }

    private func trimAccessibility(_ label: String, frame: UInt64, move: @escaping (UInt64) -> Void) -> some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(data.map { TrimRange.timestamp(frame, rate: $0.rate) } ?? "\(frame)")
            .accessibilityHint("Adjust to move the trim handle")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(frame.addingReportingOverflow(trimStep).partialValue)
                case .decrement: move(frame - min(frame, trimStep))
                @unknown default: break
                }
            }
            .allowsHitTesting(false)
    }

    private func trimEdge(at x: CGFloat, width: CGFloat) -> TrimEdge? {
        guard let trim, let timeline = data?.timeline, width > 0 else { return nil }
        let start = WaveformViewport.fraction(of: trim.lowerBound, in: timeline) * width
        let end = WaveformViewport.fraction(of: trim.upperBound, in: timeline) * width
        let nearStart = abs(start - x), nearEnd = abs(end - x)
        guard min(nearStart, nearEnd) <= 10 else { return nil }
        return nearStart <= nearEnd ? .start : .end
    }

    private var ruler: some View {
        HStack {
            ForEach(0..<5) { tick in
                if tick > 0 { Spacer(minLength: 2) }
                if let data {
                    let frame = WaveformViewport.frame(at: Double(tick) / 4, in: data.timeline)
                    Text(rulerLabel(Double(frame) / data.rate))
                } else { Text("—") }
            }
        }
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func rulerLabel(_ time: Double) -> String {
        guard let data else { return "—" }
        let span = Double(data.timeline.upperBound - data.timeline.lowerBound) / data.rate
        if time < 60 { return time.formatted(.number.precision(.fractionLength(span < 20 ? 1 : 0))) + " s" }
        return clockLabel(time, fractional: span < 20)
    }

    private func frame(at x: CGFloat, width: CGFloat) -> UInt64? {
        guard let timeline = data?.timeline, width > 0 else { return nil }
        return WaveformViewport.frame(at: x / width, in: timeline)
    }

    private func marker(at x: CGFloat, width: CGFloat) -> SessionMarker? {
        guard let timeline = data?.timeline else { return nil }
        return markers.first {
            timeline.contains($0.framePosition) && abs(WaveformViewport.fraction(of: $0.framePosition, in: timeline) * width - x) < 5
        }
    }

    private func editedRange(_ drag: DragGesture.Value, width: CGFloat) -> Range<UInt64>? {
        guard abs(drag.translation.width) > 5, let start = frame(at: drag.startLocation.x, width: width),
              let end = frame(at: drag.location.x, width: width), let timeline = data?.timeline else { return nil }
        var anchor = start
        if let selection {
            let edges = [selection.lowerBound, selection.upperBound]
            for (index, edge) in edges.enumerated() where edge >= timeline.lowerBound && edge <= timeline.upperBound {
                let edgeX = WaveformViewport.fraction(of: edge, in: timeline) * width
                if abs(edgeX - drag.startLocation.x) <= 5 {
                    anchor = edges[1 - index]
                    break
                }
            }
        }
        return anchor == end ? nil : min(anchor, end)..<max(anchor, end)
    }
}

private struct WaveformPlot: View, Equatable {
    let data: WaveformData?
    let separated: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.separated == rhs.separated && lhs.data == rhs.data
    }

    var body: some View {
        Canvas { context, size in
            guard size.width >= 1, size.height >= 1 else { return }
            let stereo = separated && data?.channels == 2
            let lanes = stereo ? 2 : 1
            let height = size.height / CGFloat(lanes)
            var grid = Path()
            for tick in 0...4 {
                let x = size.width * CGFloat(tick) / 4
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for lane in 0..<lanes {
                let y = height * (CGFloat(lane) + 0.5)
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.23)))
            guard let data, !data.timeline.isEmpty else { return }
            let width = min(2_048, max(1, Int(size.width.rounded(.up))))
            let columns = WaveformViewport.columns(data, count: width, stereo: stereo)
            var waves = Path()
            var gaps = Path()
            for (column, entry) in columns.enumerated() {
                guard let entry else { continue }
                let x = (CGFloat(column) + 0.5) * size.width / CGFloat(width)
                for lane in 0..<lanes {
                    guard let range = lane == 0 ? entry.first : entry.second else { continue }
                    let center = height * (CGFloat(lane) + 0.5)
                    let low = CGFloat(max(-1, min(1, range.minimum)))
                    let high = CGFloat(max(-1, min(1, range.maximum)))
                    waves.move(to: CGPoint(x: x, y: center - high * height * 0.45))
                    waves.addLine(to: CGPoint(x: x, y: center - low * height * 0.45 + 0.75))
                }
                if entry.timingGap {
                    gaps.move(to: CGPoint(x: x, y: 0))
                    gaps.addLine(to: CGPoint(x: x, y: size.height))
                }
            }
            context.stroke(waves, with: .color(.accentColor), lineWidth: 1)
            context.stroke(gaps, with: .color(.orange), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
        }
    }
}

func clockLabel(_ seconds: Double, fractional: Bool = false) -> String {
    let tenths = Int(max(0, seconds.isFinite ? min(seconds, 1e12) : 0) * 10)
    let whole = tenths / 10
    let base = String(format: "%02d:%02d:%02d", whole / 3600, whole % 3600 / 60, whole % 60)
    return fractional ? base + ".\(tenths % 10)" : base
}
