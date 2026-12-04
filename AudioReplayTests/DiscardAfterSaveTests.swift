import XCTest

/// After a save, audio up to `postSaveOverlapSeconds` before the end of the saved clip
/// is discarded so the next save does not repeat it (CaptureController does this; the
/// tests drive the same steps on the pipelines directly).
final class DiscardAfterSaveTests: XCTestCase {
    private let clock = HostClock.nanoseconds
    private var directory: URL!

    override func setUp() { directory = TestAudio.temporaryDirectory() }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func save(_ pipelines: [SourcePipeline], range: ExportRange = .all) throws -> ExportResult {
        let floor = pipelines.map(\.discardFloor).max() ?? 0
        let request = ExportRequest(range: range, format: .wav, content: .separate, bufferSeconds: 3600,
                                    destination: directory, baseName: "save", notBefore: floor)
        let result = try Exporter.export(system: pipelines[0].snapshot(),
                                         microphone: pipelines.count > 1 ? pipelines[1].snapshot() : [],
                                         request: request, clock: clock)
        let cutoff = clock.adding(seconds: -AudioConstants.postSaveOverlapSeconds, to: result.windowEnd)
        pipelines.forEach { $0.discard(before: cutoff) }
        return result
    }

    func testBufferKeepsOnlyTheOverlapAfterSaving() throws {
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        let feeder = SignalFeeder(pipeline: system, nominalRate: 48_000)
        feeder.feed(seconds: 45) { n, _ in 0.2 * sin(Float(n) * 0.03) }

        let first = try save([system])
        XCTAssertEqual(first.duration, 45, accuracy: 0.1)

        let status = system.status
        let available = clock.interval(status.latestHost!, status.earliestHost!)
        XCTAssertEqual(available, AudioConstants.postSaveOverlapSeconds, accuracy: 0.1)
        // Saved segments are released (one pre-roll segment may remain, plus the partial one).
        XCTAssertLessThanOrEqual(system.snapshot().count, 3)
    }

    func testNextSaveStartsThreeSecondsBeforeThePreviousEnd() throws {
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        let mic = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 3600)
        let sysFeeder = SignalFeeder(pipeline: system, nominalRate: 48_000)
        let micFeeder = SignalFeeder(pipeline: mic, nominalRate: 48_000)
        sysFeeder.feedSilence(seconds: 30)
        micFeeder.feedSilence(seconds: 30)
        _ = try save([system, mic])

        sysFeeder.feedSilence(seconds: 12)
        micFeeder.feedSilence(seconds: 12)

        let second = try save([system, mic], range: .all)
        XCTAssertEqual(second.duration, 12 + AudioConstants.postSaveOverlapSeconds, accuracy: 0.1)
    }

    func testOverlapAudioIsAlignedInTheNextSave() throws {
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        let feeder = SignalFeeder(pipeline: system, nominalRate: 48_000)
        // Click at t = 29.0 s on the test clock (feeder starts at 1.0 s, so 28 s in).
        let clickSeconds = 29.0
        let click = feeder.frame(atHostSeconds: clickSeconds)
        feeder.feed(seconds: 30) { n, _ in n == click ? 0.9 : 0 }
        let first = try save([system])
        feeder.feedSilence(seconds: 10)
        let second = try save([system])

        let url = try XCTUnwrap(second.files.first)
        let samples = try TestAudio.readFile(url).planes[0]
        let windowStart = Double(first.windowEnd) / 1e9 - AudioConstants.postSaveOverlapSeconds
        let expected = Int(((clickSeconds - windowStart) * 48_000).rounded())
        XCTAssertEqual(TestAudio.peakIndex(samples, in: 0..<min(samples.count, 4 * 48_000)), expected, accuracy: 48)
    }

    func testSavingTwiceWithNothingNewOnlyGetsTheOverlap() throws {
        let mic = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 3600)
        SignalFeeder(pipeline: mic, nominalRate: 48_000).feed(seconds: 20) { n, _ in 0.2 * sin(Float(n) * 0.02) }
        let system = TestAudio.makePipeline(kind: .system, bufferSeconds: 3600)
        _ = try save([system, mic])
        let again = try save([system, mic])
        XCTAssertEqual(again.duration, AudioConstants.postSaveOverlapSeconds, accuracy: 0.1)
    }

    func testExportBeforeTheFloorThrows() throws {
        let mic = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 3600)
        SignalFeeder(pipeline: mic, nominalRate: 48_000).feed(seconds: 15) { _, _ in 0.1 }
        let latest = mic.status.latestHost!
        mic.discard(before: clock.adding(seconds: 1, to: latest))
        let request = ExportRequest(range: .all, format: .wav, content: .separate, bufferSeconds: 3600,
                                    destination: directory, baseName: "none", notBefore: mic.discardFloor)
        XCTAssertThrowsError(try Exporter.export(system: [], microphone: mic.snapshot(), request: request, clock: clock))
    }
}
