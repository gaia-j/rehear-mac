import AVFoundation
import XCTest

final class ExportTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = TestAudio.temporaryDirectory()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSources(seconds: Double, sysAmplitude: Float = 0.5, micAmplitude: Float = 0.5)
        -> (SourcePipeline, SourcePipeline) {
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        let mic = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 3600)
        let sysFeeder = SignalFeeder(pipeline: system, nominalRate: 48_000)
        let micFeeder = SignalFeeder(pipeline: mic, nominalRate: 48_000)
        sysFeeder.feed(seconds: seconds) { n, _ in sysAmplitude * sin(Float(n) * 2 * .pi * 440 / 48_000) }
        micFeeder.feed(seconds: seconds) { n, _ in micAmplitude * sin(Float(n) * 2 * .pi * 440 / 48_000) }
        return (system, mic)
    }

    private func request(_ range: ExportRange, _ format: ExportFormat, _ content: ExportContent,
                         sysGain: Float = 1, micGain: Float = 1, buffer: Double = 3600) -> ExportRequest {
        ExportRequest(range: range, format: format, content: content, systemGain: sysGain, microphoneGain: micGain,
                      bufferSeconds: buffer, destination: directory, baseName: "test")
    }

    func testMixedM4AHasRequestedDurationAndFormat() throws {
        let (system, mic) = makeSources(seconds: 40)
        let result = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                         request: request(.last(seconds: 30), .m4a, .mixed), clock: .nanoseconds)
        XCTAssertEqual(result.files.count, 1)
        XCTAssertEqual(result.duration, 30, accuracy: 0.01)
        let file = try AVAudioFile(forReading: result.files[0])
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(file.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(file.fileFormat.channelCount, 2)
        XCTAssertEqual(Double(file.length) / 48_000, 30, accuracy: 0.1)
        XCTAssertEqual(result.files[0].pathExtension, "m4a")
    }

    func testSeparateWAVFilesHaveCorrectChannelLayout() throws {
        let (system, mic) = makeSources(seconds: 15)
        let result = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                         request: request(.all, .wav, .separate), clock: .nanoseconds)
        XCTAssertEqual(result.files.count, 2)
        for url in result.files {
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatLinearPCM)
            XCTAssertEqual(file.fileFormat.sampleRate, 48_000)
            let expectedChannels: AVAudioChannelCount = url.lastPathComponent.contains("Microfone") ? 1 : 2
            XCTAssertEqual(file.fileFormat.channelCount, expectedChannels)
        }
    }

    func testBothProducesThreeFiles() throws {
        let (system, mic) = makeSources(seconds: 12)
        let result = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                         request: request(.last(seconds: 60), .m4a, .both), clock: .nanoseconds)
        XCTAssertEqual(result.files.count, 3)
        // Asking for more than available exports what exists.
        XCTAssertLessThan(result.duration, 13)
        XCTAssertGreaterThan(result.duration, 11)
    }

    func testMixNeverClips() throws {
        // Two full-scale in-phase sines with 2x gain each would reach 4.0 without limiting.
        let (system, mic) = makeSources(seconds: 12, sysAmplitude: 0.99, micAmplitude: 0.99)
        let result = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                         request: request(.all, .wav, .mixed, sysGain: 2, micGain: 2),
                                         clock: .nanoseconds)
        let (planes, _) = try TestAudio.readFile(result.files[0])
        let peak = planes.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 0.9)
        XCTAssertGreaterThan(peak, 0.8, "limiter should keep level close to the ceiling")
    }

    func testGainIsApplied() throws {
        let (system, mic) = makeSources(seconds: 12, sysAmplitude: 0.4, micAmplitude: 0.4)
        let result = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                         request: request(.all, .wav, .separate, sysGain: 0.5, micGain: 0),
                                         clock: .nanoseconds)
        let sysURL = result.files.first { $0.lastPathComponent.contains("Sistema") }!
        let micURL = result.files.first { $0.lastPathComponent.contains("Microfone") }!
        let sysPeak = try TestAudio.readFile(sysURL).planes[0].dropFirst(48_000).map { abs($0) }.max()!
        let micPeak = try TestAudio.readFile(micURL).planes[0].map { abs($0) }.max()!
        XCTAssertEqual(sysPeak, 0.2, accuracy: 0.03)
        XCTAssertEqual(micPeak, 0, accuracy: 0.0001)
    }

    func testExportWithOnlyOneSource() throws {
        let system = TestAudio.makePipeline(kind: .system)
        SignalFeeder(pipeline: system, nominalRate: 48_000).feed(seconds: 12) { n, _ in 0.3 * sin(Float(n) * 0.06) }
        let result = try Exporter.export(system: system.snapshot(), microphone: [],
                                         request: request(.all, .m4a, .both), clock: .nanoseconds)
        XCTAssertEqual(result.files.count, 2)   // mix + system
    }

    func testEmptyBufferThrows() {
        XCTAssertThrowsError(try Exporter.export(system: [], microphone: [],
                                                 request: request(.all, .m4a, .mixed), clock: .nanoseconds))
    }

    func testDecodedAudioMatchesSourceAcrossSegmentBoundaries() throws {
        // A slow ramp makes any discontinuity at segment boundaries (pre-roll errors,
        // missing packets) visible as a jump.
        let mic = TestAudio.makePipeline(kind: .microphone)
        let feeder = SignalFeeder(pipeline: mic, nominalRate: 48_000)
        feeder.feed(seconds: 32) { n, _ in 0.5 * sin(Float(n) * 2 * .pi * 200 / 48_000) }
        let result = try Exporter.export(system: [], microphone: mic.snapshot(),
                                         request: request(.last(seconds: 25), .wav, .separate), clock: .nanoseconds)
        let samples = try TestAudio.readFile(result.files[0]).planes[0]
        // Skip the first few ms (decoder warm-up at window start) and compare the envelope.
        var maxJump: Float = 0
        for i in 2_400..<(samples.count - 2_400) {
            maxJump = max(maxJump, abs(samples[i] - samples[i - 1]))
        }
        // Max slope of a 200 Hz 0.5 sine is ~0.013 per sample; allow codec noise.
        XCTAssertLessThan(maxJump, 0.05)
        let rms = sqrt(samples[2_400..<(samples.count - 2_400)].map { $0 * $0 }.reduce(0, +) / Float(samples.count - 4_800))
        XCTAssertEqual(rms, 0.5 / sqrt(2), accuracy: 0.02)
    }

    func testExportDoesNotInterruptCapture() throws {
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        let feeder = SignalFeeder(pipeline: system, nominalRate: 48_000)
        feeder.feed(seconds: 30) { n, _ in 0.3 * sin(Float(n) * 0.05) }

        let exportDone = expectation(description: "export")
        let snapshot = system.snapshot()
        let req = request(.all, .wav, .mixed)
        DispatchQueue.global().async {
            let result = Result { try Exporter.export(system: snapshot, microphone: [], request: req, clock: .nanoseconds) }
            if case .failure(let error) = result { XCTFail("export failed: \(error)") }
            exportDone.fulfill()
        }
        // Capture keeps running while the export reads the snapshot.
        feeder.feed(seconds: 20) { n, _ in 0.3 * sin(Float(n) * 0.05) }
        wait(for: [exportDone], timeout: 60)
        let status = system.status
        XCTAssertEqual(HostClock.nanoseconds.interval(status.latestHost!, status.earliestHost!), 50, accuracy: 0.2)
        XCTAssertEqual(system.status.droppedRecords, 0)
    }

    func testFileNamesAreUnique() throws {
        let (system, mic) = makeSources(seconds: 11)
        let a = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                    request: request(.all, .m4a, .mixed), clock: .nanoseconds)
        let b = try Exporter.export(system: system.snapshot(), microphone: mic.snapshot(),
                                    request: request(.all, .m4a, .mixed), clock: .nanoseconds)
        XCTAssertNotEqual(a.files[0], b.files[0])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".") }
        XCTAssertTrue(leftovers.isEmpty, "temporary files must be renamed or removed")
    }

    func testLimiterOnSyntheticOvers() {
        var limiter = Limiter()
        let n = 10_000
        let left = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { left.deallocate(); right.deallocate() }
        for i in 0..<n {
            left[i] = 3 * sin(Float(i) * 0.01)
            right[i] = -2.5 * sin(Float(i) * 0.013)
        }
        limiter.process([left, right], frames: n)
        for i in 0..<n {
            XCTAssertLessThanOrEqual(abs(left[i]), limiter.ceiling + 1e-6)
            XCTAssertLessThanOrEqual(abs(right[i]), limiter.ceiling + 1e-6)
        }
    }
}
