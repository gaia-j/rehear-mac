import XCTest

/// Verifies that independent sources end up aligned on the host clock after
/// resampling, drift correction, AAC encoding, segmenting and export.
final class SyncTests: XCTestCase {
    private let tolerance = 48   // 1 ms at 48 kHz

    private func exportSeparate(system: SourcePipeline, mic: SourcePipeline,
                                directory: URL) throws -> (sys: [Float], mic: [Float], windowStart: Double) {
        let sysSnap = system.snapshot()
        let micSnap = mic.snapshot()
        let request = ExportRequest(range: .all, format: .wav, content: .separate,
                                    bufferSeconds: 3600, destination: directory, baseName: "sync")
        let result = try Exporter.export(system: sysSnap, microphone: micSnap, request: request, clock: .nanoseconds)
        XCTAssertEqual(result.files.count, 2)
        let sysURL = try XCTUnwrap(result.files.first { $0.lastPathComponent.contains("Sistema") })
        let micURL = try XCTUnwrap(result.files.first { $0.lastPathComponent.contains("Microfone") })
        let sys = try TestAudio.readFile(sysURL)
        let micData = try TestAudio.readFile(micURL)
        XCTAssertEqual(sys.sampleRate, 48_000)
        XCTAssertEqual(micData.sampleRate, 48_000)
        return (sys.planes[0], micData.planes[0], TestAudio.windowStartSeconds([sysSnap, micSnap]))
    }

    func testDifferentRatesAndStartTimesAlignOnHostClock() throws {
        let directory = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let system = TestAudio.makePipeline(kind: .system)
        let mic = TestAudio.makePipeline(kind: .microphone)
        // System at 44.1 kHz starting at t=1.0 s, mic at 48 kHz starting at t=1.37 s.
        let sysFeeder = SignalFeeder(pipeline: system, nominalRate: 44_100, startSeconds: 1.0, chunkFrames: 441)
        let micFeeder = SignalFeeder(pipeline: mic, nominalRate: 48_000, startSeconds: 1.37, chunkFrames: 480)

        let clickTimes = [4.0, 13.5, 21.25]
        let sysClicks = Set(clickTimes.map { sysFeeder.frame(atHostSeconds: $0) })
        let micClicks = Set(clickTimes.map { micFeeder.frame(atHostSeconds: $0) })
        sysFeeder.feed(seconds: 25) { n, _ in sysClicks.contains(n) ? 0.9 : 0 }
        micFeeder.feed(seconds: 25) { n, _ in micClicks.contains(n) ? 0.9 : 0 }

        let (sys, micSamples, windowStart) = try exportSeparate(system: system, mic: mic, directory: directory)
        for t in clickTimes {
            let expected = Int(((t - windowStart) * 48_000).rounded())
            let range = max(0, expected - 2400)..<min(sys.count, expected + 2400)
            let sysPeak = TestAudio.peakIndex(sys, in: range)
            let micPeak = TestAudio.peakIndex(micSamples, in: range)
            XCTAssertEqual(sysPeak, expected, accuracy: tolerance, "system click at \(t) s")
            XCTAssertEqual(micPeak, expected, accuracy: tolerance, "mic click at \(t) s")
            XCTAssertEqual(sysPeak, micPeak, accuracy: tolerance, "sources aligned at \(t) s")
        }
    }

    func testClockDriftIsCorrected() throws {
        let directory = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let system = TestAudio.makePipeline(kind: .system)
        let mic = TestAudio.makePipeline(kind: .microphone)
        // Mic device runs 400 ppm fast, system device 250 ppm slow: without correction they
        // would be ~58 ms apart after 90 s.
        let sysFeeder = SignalFeeder(pipeline: system, nominalRate: 48_000, ppm: -250, startSeconds: 1.0)
        let micFeeder = SignalFeeder(pipeline: mic, nominalRate: 48_000, ppm: 400, startSeconds: 1.0)

        let clickTimes = [5.0, 45.0, 88.0]
        let sysClicks = Set(clickTimes.map { sysFeeder.frame(atHostSeconds: $0) })
        let micClicks = Set(clickTimes.map { micFeeder.frame(atHostSeconds: $0) })
        sysFeeder.feed(seconds: 90) { n, _ in sysClicks.contains(n) ? 0.9 : 0 }
        micFeeder.feed(seconds: 90) { n, _ in micClicks.contains(n) ? 0.9 : 0 }

        let (sys, micSamples, windowStart) = try exportSeparate(system: system, mic: mic, directory: directory)
        for t in clickTimes {
            let expected = Int(((t - windowStart) * 48_000).rounded())
            let range = max(0, expected - 4800)..<min(sys.count, expected + 4800)
            let sysPeak = TestAudio.peakIndex(sys, in: range)
            let micPeak = TestAudio.peakIndex(micSamples, in: range)
            XCTAssertEqual(sysPeak, expected, accuracy: tolerance, "system click at \(t) s")
            XCTAssertEqual(micPeak, expected, accuracy: tolerance, "mic click at \(t) s")
        }
    }

    func testDropoutGapIsFilledWithSilenceKeepingSync() throws {
        let directory = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let system = TestAudio.makePipeline(kind: .system)
        let mic = TestAudio.makePipeline(kind: .microphone)
        let sysFeeder = SignalFeeder(pipeline: system, nominalRate: 48_000, startSeconds: 1.0)
        let micFeeder = SignalFeeder(pipeline: mic, nominalRate: 48_000, startSeconds: 1.0)

        sysFeeder.feedSilence(seconds: 10)
        micFeeder.feedSilence(seconds: 10)
        // The mic device drops out for 700 ms (no callbacks), then resumes.
        micFeeder.hostOffsetSeconds = 0.7
        let t = 15.0
        let sysClick = sysFeeder.frame(atHostSeconds: t)
        let micClick = micFeeder.frame(atHostSeconds: t)
        let sysStart = sysFeeder.framesWritten
        let micStart = micFeeder.framesWritten
        sysFeeder.feed(seconds: 10) { n, _ in sysStart + n - sysStart == sysClick ? 0.9 : 0 }
        micFeeder.feed(seconds: 9.3) { n, _ in micStart + n - micStart == micClick ? 0.9 : 0 }

        let (sys, micSamples, windowStart) = try exportSeparate(system: system, mic: mic, directory: directory)
        let expected = Int(((t - windowStart) * 48_000).rounded())
        let range = max(0, expected - 4800)..<min(sys.count, expected + 4800)
        XCTAssertEqual(TestAudio.peakIndex(sys, in: range), expected, accuracy: tolerance)
        XCTAssertEqual(TestAudio.peakIndex(micSamples, in: range), expected, accuracy: tolerance)
    }

    func testDriftCorrectorDecisions() {
        var corrector = DriftCorrector()
        XCTAssertEqual(corrector.evaluate(error: 0, recordFrames: 512), .none)
        XCTAssertEqual(corrector.evaluate(error: 3_000, recordFrames: 512), .insertSilence(3_000))
        XCTAssertEqual(corrector.evaluate(error: -3_000, recordFrames: 512), .discard(3_000))
        XCTAssertEqual(corrector.evaluate(error: 10 * 48_000, recordFrames: 512), .restart)

        corrector.reset()
        // A persistent +30 frame error eventually triggers single-sample duplication.
        var decisions: [DriftCorrector.Decision] = []
        for _ in 0..<200 { decisions.append(corrector.evaluate(error: 30, recordFrames: 512)) }
        XCTAssertTrue(decisions.contains(.duplicateSample))
        XCTAssertFalse(decisions.contains(.dropSample))

        corrector.reset()
        for _ in 0..<200 { decisions.append(corrector.evaluate(error: -30, recordFrames: 512)) }
        XCTAssertTrue(decisions.contains(.dropSample))
    }
}
