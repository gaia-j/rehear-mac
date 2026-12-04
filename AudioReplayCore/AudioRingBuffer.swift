import Foundation

/// Owns an `ARRing`. The raw pointer is what real-time callbacks capture, so no Swift
/// reference counting or allocation happens on the audio thread.
final class AudioRingBuffer: @unchecked Sendable {
    let raw: OpaquePointer
    let channels: Int

    init?(sampleRate: Double, channels: Int, seconds: Double = AudioConstants.ringSeconds) {
        let headerBytes = Double(MemoryLayout<ARRecordHeader>.size)
        // Assume a pessimistic 64-frame record size to budget header overhead.
        let perFrame = Double(channels * MemoryLayout<Float>.size) + headerBytes / 64
        let bytes = min(Double(UInt32.max / 2), max(65_536, sampleRate * seconds * perFrame))
        guard let ring = ar_ring_create(UInt32(bytes)) else { return nil }
        self.raw = ring
        self.channels = channels
    }

    deinit {
        ar_ring_destroy(raw)
    }

    var droppedRecords: UInt64 { ar_ring_dropped_records(raw) }
    var readableBytes: Int { Int(ar_ring_readable_bytes(raw)) }

    /// Convenience writer for tests and non real-time producers (planar input).
    @discardableResult
    func write(hostTime: UInt64, sampleRate: Double, planes: [[Float]], flags: UInt32 = 0) -> Bool {
        guard let frames = planes.first?.count, frames > 0 else { return false }
        var ok = false
        withPlanePointers(planes) { pointers in
            pointers.withUnsafeBufferPointer { buffer in
                ok = ar_ring_write(raw, hostTime, sampleRate, UInt32(frames),
                                   buffer.baseAddress!, UInt32(planes.count), 1,
                                   UInt32(channels), flags)
            }
        }
        return ok
    }
}

private func withPlanePointers(_ planes: [[Float]], _ body: ([UnsafePointer<Float>?]) -> Void) {
    var pointers: [UnsafePointer<Float>?] = []
    func recurse(_ index: Int) {
        if index == planes.count {
            body(pointers)
            return
        }
        planes[index].withUnsafeBufferPointer { buffer in
            pointers.append(buffer.baseAddress)
            recurse(index + 1)
        }
    }
    recurse(0)
}
