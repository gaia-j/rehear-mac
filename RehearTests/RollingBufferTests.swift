import XCTest

final class RollingBufferTests: XCTestCase {
    func testCodecDelayIsMeasured() {
        let delay = AACCodec.measureDelay()
        XCTAssertNotNil(delay)
        XCTAssertGreaterThan(delay ?? 0, 0)
        XCTAssertLessThan(delay ?? .max, 8192)
    }

    func testSegmentsAreTenSecondsAndContiguous() {
        let pipeline = TestAudio.makePipeline(kind: .microphone)
        let feeder = SignalFeeder(pipeline: pipeline, nominalRate: 48_000)
        feeder.feed(seconds: 35) { n, _ in 0.2 * sin(Float(n) * 0.05) }
        let segments = pipeline.snapshot()
        let complete = segments.filter { !$0.isPartial }
        XCTAssertEqual(complete.count, 3)
        for segment in complete {
            XCTAssertEqual(segment.packetCount, AudioConstants.packetsPerSegment)
            XCTAssertEqual(segment.duration, 10, accuracy: 0.01)
        }
        for (a, b) in zip(segments, segments.dropFirst()) {
            XCTAssertTrue(a.isContinued(by: b), "segments must be contiguous inside a run")
        }
        XCTAssertTrue(segments.last!.isPartial)
    }

    func testExpiredSegmentsAreDropped() {
        let pipeline = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 30)
        let feeder = SignalFeeder(pipeline: pipeline, nominalRate: 48_000)
        feeder.feed(seconds: 95) { _, _ in 0.1 }
        let segments = pipeline.snapshot().filter { !$0.isPartial }
        // 30 s window + one pre-roll segment, each 10 s: at most 4 complete segments.
        XCTAssertLessThanOrEqual(segments.count, 4)
        XCTAssertGreaterThanOrEqual(segments.count, 3)

        let clock = HostClock.nanoseconds
        let newest = segments.last!.endHost(clock: clock)
        let oldestKept = segments.first!.startHost(clock: clock)
        let span = clock.interval(newest, oldestKept)
        XCTAssertGreaterThanOrEqual(span, 30)
        XCTAssertLessThanOrEqual(span, 41)

        let status = pipeline.status
        let available = clock.interval(status.latestHost!, status.earliestHost!)
        XCTAssertEqual(available, 30, accuracy: 0.1)
    }

    func testShrinkingBufferEvictsImmediately() {
        let pipeline = TestAudio.makePipeline(kind: .microphone, bufferSeconds: 120)
        let feeder = SignalFeeder(pipeline: pipeline, nominalRate: 48_000)
        feeder.feed(seconds: 90) { _, _ in 0.1 }
        XCTAssertGreaterThanOrEqual(pipeline.snapshot().filter { !$0.isPartial }.count, 8)
        pipeline.configure(bufferSeconds: 30, storageMode: .memory)
        XCTAssertLessThanOrEqual(pipeline.snapshot().filter { !$0.isPartial }.count, 4)
    }

    func testDiskModeWritesFilesAndDeletesExpiredOnes() throws {
        let directory = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = DispatchQueue(label: "test.writer")
        let pipeline = SourcePipeline(kind: .system, clock: .nanoseconds, codecDelay: AACCodec.codecDelayFrames,
                                      bufferSeconds: 30, storageMode: .disk, directory: directory, writerQueue: writer)
        let feeder = SignalFeeder(pipeline: pipeline, nominalRate: 48_000)
        feeder.feed(seconds: 80) { n, ch in ch == 0 ? 0.1 : -0.1 }
        writer.sync {}

        let segments = pipeline.snapshot().filter { !$0.isPartial }
        XCTAssertTrue(segments.allSatisfy { $0.store.isOnDisk })
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        // Only retained segments still have files; expired ones were deleted.
        XCTAssertEqual(files.count, segments.count)
        for segment in segments {
            let data = try segment.store.data()
            XCTAssertEqual(data.count, segment.byteCount)
        }
    }

    func testExpiredSegmentSurvivesWhileReferenced() throws {
        let directory = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = DispatchQueue(label: "test.writer")
        let pipeline = SourcePipeline(kind: .microphone, clock: .nanoseconds, codecDelay: AACCodec.codecDelayFrames,
                                      bufferSeconds: 30, storageMode: .disk, directory: directory, writerQueue: writer)
        let feeder = SignalFeeder(pipeline: pipeline, nominalRate: 48_000)
        feeder.feed(seconds: 25) { _, _ in 0.1 }
        writer.sync {}
        let held = try XCTUnwrap(pipeline.snapshot().first { !$0.isPartial })
        let url = try XCTUnwrap(held.store.fileURL)
        feeder.feed(seconds: 80) { _, _ in 0.1 }   // `held` expires from the pipeline
        writer.sync {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "file must live while an export holds it")
        XCTAssertNoThrow(try held.store.data())
    }

    func testStorageModeResolution() {
        XCTAssertEqual(StorageMode.automatic.resolved(bufferSeconds: 60), .memory)
        XCTAssertEqual(StorageMode.automatic.resolved(bufferSeconds: 600), .memory)
        XCTAssertEqual(StorageMode.automatic.resolved(bufferSeconds: 601), .disk)
        XCTAssertEqual(StorageMode.disk.resolved(bufferSeconds: 30), .disk)
        XCTAssertEqual(StorageMode.memory.resolved(bufferSeconds: 3600), .memory)
    }

    func testStaleSessionFoldersAreRemoved() throws {
        let root = TestAudio.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old1 = root.appendingPathComponent("old-1")
        let old2 = root.appendingPathComponent("old-2")
        try FileManager.default.createDirectory(at: old1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: old2, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: old1.appendingPathComponent("1-0.aacseg"))
        let session = SessionStorage.make(root: root)
        XCTAssertEqual(session.removeStaleSessions(), 2)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(remaining, [session.current.lastPathComponent])
    }

    func testRealtimeOverflowIsReportedNotFatal() {
        let pipeline = TestAudio.makePipeline(kind: .microphone)
        let ring = pipeline.beginRun(sampleRate: 48_000, automaticProcessing: false)!
        let chunk = [Float](repeating: 0, count: 4800)
        var host: UInt64 = 1_000_000_000
        // Write far more than the ring holds without processing.
        for _ in 0..<200 {
            ring.write(hostTime: host, sampleRate: 48_000, planes: [chunk])
            host += 100_000_000
        }
        XCTAssertGreaterThan(ring.droppedRecords, 0)
        pipeline.processPending()
        XCTAssertGreaterThan(pipeline.status.droppedRecords, 0)
        XCTAssertFalse(pipeline.snapshot().isEmpty)
    }
}
