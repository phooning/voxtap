import AudioToolbox
import XCTest
@testable import voxtap

extension PresentationAccess {
    func takeForTest() -> (batch: MeterBatch?, clipping: UInt32) {
        var batch = MeterBatch(channels: 2)
        let reading = take(into: &batch)
        return (reading.available ? batch : nil, reading.clipping)
    }
}

final class LiveVisualizationTests: XCTestCase {
    private func measure(_ pcm: [Float]) -> MeterBatch {
        var batch = MeterBatch(channels: 2)
        let frames = UInt32(pcm.count / 2)
        let signal = pcm.withUnsafeBytes { bytes in
            batch.channels.withUnsafeMutableBufferPointer {
                vt_pcm_measure_channels(bytes.baseAddress!, frames, 2, 4, true, false, $0.baseAddress)
            }
        }
        batch.sumSquares = signal.sumSquares
        batch.sampleCount = UInt64(pcm.count) - signal.nonfiniteSamples
        return batch
    }

    func testContinuousSineMeasuresIndependentPeaksAndRMS() throws {
        let pcm: [Float] = (0..<4_800).flatMap { frame in
            let sample = Float(sin(Double(frame) * 2 * .pi / 48))
            return [sample * 0.5, -sample * 0.25]
        }
        for begin in stride(from: 0, to: pcm.count, by: 960) {
            let batch = measure(Array(pcm[begin..<(begin + 960)]))
            XCTAssertEqual(batch.channels.map(\.peak), [0.5, 0.25])
            XCTAssertEqual(try XCTUnwrap(batch.rms), sqrt((0.25 + 0.0625) / 4), accuracy: 1e-7)
            XCTAssertFalse(batch.channels.contains(where: \.clipped))
        }
    }

    func testSilenceClippingAndInvalidSamples() throws {
        let silence = measure([0, -0.0, -0.0, 0])
        XCTAssertEqual(silence.channels.map(\.peak), [0, 0])
        XCTAssertEqual(silence.rms, 0)
        XCTAssertFalse(silence.channels.contains(where: \.clipped))
        XCTAssertNil(measure([.nan, .infinity]).rms)
        let rails = measure([1, -1.125, 0, 0])
        XCTAssertEqual(rails.channels.map(\.peak), [1, 1.125])
        XCTAssertTrue(rails.channels.allSatisfy(\.clipped))
        let integer = [Int16.max - 1, Int16.max]
        var peaks = Array(repeating: VTChannelPeak(), count: 2)
        _ = integer.withUnsafeBytes { bytes in
            peaks.withUnsafeMutableBufferPointer {
                vt_pcm_measure_channels(bytes.baseAddress!, 1, 2, 2, false, false, $0.baseAddress)
            }
        }
        XCTAssertFalse(peaks[0].clipped)
        XCTAssertTrue(peaks[1].clipped)
    }

    func testImpulseSurvivesSkippedPresentationAndFollowingSilence() throws {
        let feed = PresentationAccess()
        feed.configure(seconds: 15)
        let settings = feed.current()
        let silence = measure([0, 0])
        let impulse = measure([0.25, 1.25])
        for i in 0..<100 {
            XCTAssertTrue(feed.publish(i == 1 ? impulse : silence, at: Double(i) / 40,
                                       peak: 1.25, clipping: i >= 1 ? 2 : 0, reset: settings.reset, revision: settings.revision))
        }
        let captured = feed.takeForTest()
        let batch = try XCTUnwrap(captured.batch)
        XCTAssertEqual(batch.channels.map(\.peak), [0.25, 1.25])
        XCTAssertEqual(batch.sampleCount, 200)
        XCTAssertEqual(try XCTUnwrap(batch.rms), sqrt((0.0625 + 1.5625) / 200), accuracy: 1e-12)
        XCTAssertEqual(captured.clipping, 2)
        XCTAssertNil(feed.takeForTest().batch)
        XCTAssertTrue(feed.publish(silence, at: 3, peak: 1.25, clipping: 2,
                                   reset: settings.reset, revision: settings.revision))
        XCTAssertEqual(feed.takeForTest().batch?.channels.map(\.peak), [0, 0])
        feed.resetHolds()
        XCTAssertEqual(feed.takeForTest().clipping, 0)
        // A writer drain that began before Reset Hold cannot relatch the old clip.
        XCTAssertTrue(feed.publish(impulse, at: 4, peak: 1.25, clipping: 2,
                                   reset: settings.reset, revision: settings.revision))
        XCTAssertNil(feed.takeForTest().batch)
    }

    func testHideClearsPendingAndRejectsOldVisibilityEpoch() {
        let feed = PresentationAccess()
        feed.configure(seconds: 15)
        let old = feed.current()
        let signal = measure([0.316, 0.125])
        XCTAssertTrue(feed.publish(signal, at: 1, peak: 0.316, clipping: 0, reset: old.reset, revision: old.revision))
        feed.configure(seconds: nil)
        feed.configure(seconds: 15)
        XCTAssertTrue(feed.publish(signal, at: 2, peak: 0.316, clipping: 0, reset: old.reset, revision: old.revision))
        XCTAssertNil(feed.takeForTest().batch)
    }

    func testAttackReleaseAndDroppedFramesAtDifferentDisplayCadences() {
        var direct = MeterMotion()
        direct.advance(toward: 1, elapsed: 0.010)
        XCTAssertEqual(direct.level, 1 - exp(-1), accuracy: 1e-12)
        direct.advance(toward: 1, elapsed: 0.09)
        let peak = direct.level
        direct.advance(toward: 0, elapsed: 0.20)
        for rate in [30.0, 60, 120] {
            var stepped = MeterMotion()
            for _ in 0..<Int(rate / 10) { stepped.advance(toward: 1, elapsed: 1 / rate) }
            XCTAssertEqual(stepped.level, peak, accuracy: 1e-12)
            // A delayed callback processes the exact elapsed time of four nominal frames.
            stepped.advance(toward: 0, elapsed: 4 / rate)
            for _ in 4..<Int(rate / 5) { stepped.advance(toward: 0, elapsed: 1 / rate) }
            XCTAssertEqual(stepped.level, direct.level, accuracy: 1e-12)
            stepped.advance(toward: 0, elapsed: 0.15)
            XCTAssertEqual(stepped.level, 0)
        }
    }

    func testPeakHoldExpiresWithTimeAndEqualSignalRenewsHold() {
        var meter = MeterMotion()
        meter.observe(0.316, at: 10)
        meter.observe(0, at: 10.5)
        meter.expire(at: 10.89)
        XCTAssertEqual(meter.held, 0.316)
        meter.observe(0.316, at: 10.89)
        meter.expire(at: 11)
        XCTAssertEqual(meter.held, 0.316)
        meter.observe(0.125, at: 11.75)
        meter.expire(at: 11.80)
        XCTAssertEqual(meter.held, 0.125)
        meter.expire(at: 12.66)
        XCTAssertEqual(meter.held, 0)
        XCTAssertEqual(MeterMotion.position(0), 0)
        XCTAssertEqual(MeterMotion.position(0.001), 0)
        XCTAssertEqual(MeterMotion.position(1), 1)
    }

    func testLiveClockUsesConfirmedFrameEndpointsAndRecoversDroppedFrames() {
        var clock = LiveWaveformClock()
        let start: UInt64 = 48_000 * 3600 * 240
        for tick in 0..<2_000 {
            let frame = start + UInt64(tick * 4_800)
            let time = 40_000 + Double(tick) * 0.1
            clock.observe(end: frame, at: time)
            if tick > 0 {
                let halfway = clock.frame(at: time + LiveWaveformClock.delay - 0.05)
                XCTAssertEqual(halfway, Double(frame - 2_400), accuracy: 0.001)
                XCTAssertEqual(clock.frame(at: time + 3), Double(frame))
            }
        }
        clock.observe(end: 100, at: 50_000)
        XCTAssertEqual(clock.frame(at: 50_000.5), 100)
    }

    func testWaveformHistoryIsBoundedAndChronologicalAfterHours() {
        var history = WaveformHistory(capacity: 3_105)
        for index in 0..<360_000 {
            let start = UInt64(index) * 480
            history.append(WaveformBin(start: start, end: start + 480, combined: nil, left: nil, right: nil))
        }
        let bins = history.values(after: 0)
        XCTAssertEqual(bins.count, 3_105)
        XCTAssertTrue(zip(bins, bins.dropFirst()).allSatisfy { $0.end == $1.start })
        XCTAssertEqual(bins.last?.end, 172_800_000)
    }
}
