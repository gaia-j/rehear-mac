import XCTest

final class RingBufferTests: XCTestCase {
    private func read(_ ring: AudioRingBuffer, capacity: UInt32 = 4096) -> (ARRecordHeader, [[Float]])? {
        let left = UnsafeMutablePointer<Float>.allocate(capacity: Int(capacity))
        let right = UnsafeMutablePointer<Float>.allocate(capacity: Int(capacity))
        defer { left.deallocate(); right.deallocate() }
        var planes = [left, right]
        var header = ARRecordHeader()
        let ok = planes.withUnsafeMutableBufferPointer { buffer in
            ar_ring_read(ring.raw, &header, UnsafePointer(buffer.baseAddress!), UInt32(ring.channels), capacity)
        }
        guard ok else { return nil }
        let n = Int(header.frameCount)
        var result = [Array(UnsafeBufferPointer(start: left, count: n))]
        if header.channelCount == 2 { result.append(Array(UnsafeBufferPointer(start: right, count: n))) }
        return (header, result)
    }

    func testStereoRoundTripPreservesSamplesAndHeader() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 48_000, channels: 2))
        let l = (0..<300).map { Float($0) }
        let r = (0..<300).map { -Float($0) }
        XCTAssertTrue(ring.write(hostTime: 12345, sampleRate: 44_100, planes: [l, r]))
        let (header, planes) = try XCTUnwrap(read(ring))
        XCTAssertEqual(header.hostTime, 12345)
        XCTAssertEqual(header.sampleRate, 44_100)
        XCTAssertEqual(header.frameCount, 300)
        XCTAssertEqual(planes[0], l)
        XCTAssertEqual(planes[1], r)
        XCTAssertNil(read(ring), "ring should be empty")
    }

    func testMonoOutputAveragesStereoInput() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 48_000, channels: 1))
        XCTAssertTrue(ring.write(hostTime: 1, sampleRate: 48_000, planes: [[1, 1, 0], [0, 1, -1]]))
        let (_, planes) = try XCTUnwrap(read(ring))
        XCTAssertEqual(planes[0], [0.5, 1, -0.5])
    }

    func testStereoOutputDuplicatesMonoInput() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 48_000, channels: 2))
        XCTAssertTrue(ring.write(hostTime: 1, sampleRate: 48_000, planes: [[0.25, -0.25]]))
        let (_, planes) = try XCTUnwrap(read(ring))
        XCTAssertEqual(planes[0], [0.25, -0.25])
        XCTAssertEqual(planes[1], [0.25, -0.25])
    }

    func testInterleavedInputViaStride() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 48_000, channels: 2))
        let interleaved: [Float] = [1, -1, 2, -2, 3, -3]
        var ok = false
        interleaved.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            var planes: [UnsafePointer<Float>?] = [base, base + 1]
            ok = planes.withUnsafeMutableBufferPointer { p in
                ar_ring_write(ring.raw, 7, 48_000, 3, p.baseAddress!, 2, 2, 2, 0)
            }
        }
        XCTAssertTrue(ok)
        let (_, planes) = try XCTUnwrap(read(ring))
        XCTAssertEqual(planes[0], [1, 2, 3])
        XCTAssertEqual(planes[1], [-1, -2, -3])
    }

    func testOverflowDropsWholeRecordsAndCountsThem() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 1_000, channels: 1, seconds: 1))
        let capacity = Int(ar_ring_capacity(ring.raw))
        let chunk = [Float](repeating: 0.1, count: 512)
        var written = 0
        while ring.write(hostTime: UInt64(written), sampleRate: 1_000, planes: [chunk]) {
            written += 1
            XCTAssertLessThan(written * 512 * 4, capacity * 2)
        }
        XCTAssertGreaterThan(written, 0)
        XCTAssertEqual(ring.droppedRecords, 1)
        // Every record that was accepted is intact.
        for i in 0..<written {
            let (header, planes) = try XCTUnwrap(read(ring))
            XCTAssertEqual(header.hostTime, UInt64(i))
            XCTAssertEqual(planes[0], chunk)
        }
        XCTAssertNil(read(ring))
    }

    func testWrapAroundKeepsDataIntact() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 1_000, channels: 2, seconds: 1))
        // Many write/read cycles with odd sizes force records to straddle the end of storage.
        for cycle in 0..<500 {
            let n = 37 + (cycle * 13) % 400
            let l = (0..<n).map { Float(cycle * 1000 + $0) }
            let r = l.map { -$0 }
            XCTAssertTrue(ring.write(hostTime: UInt64(cycle), sampleRate: 48_000, planes: [l, r]))
            let (header, planes) = try XCTUnwrap(read(ring))
            XCTAssertEqual(header.hostTime, UInt64(cycle))
            XCTAssertEqual(planes[0], l)
            XCTAssertEqual(planes[1], r)
        }
    }

    func testConcurrentProducerConsumer() throws {
        let ring = try XCTUnwrap(AudioRingBuffer(sampleRate: 48_000, channels: 1, seconds: 0.5))
        let records = 20_000
        let producer = Thread {
            var i = 0
            while i < records {
                let value = Float(i % 1000)
                if ring.write(hostTime: UInt64(i), sampleRate: 48_000, planes: [[value, value, value]]) {
                    i += 1
                }
            }
        }
        producer.start()
        var expected = 0
        let deadline = Date().addingTimeInterval(20)
        while expected < records && Date() < deadline {
            if let (header, planes) = read(ring) {
                XCTAssertEqual(header.hostTime, UInt64(expected))
                XCTAssertEqual(planes[0], [Float(expected % 1000), Float(expected % 1000), Float(expected % 1000)])
                expected += 1
            }
        }
        XCTAssertEqual(expected, records)
    }
}
