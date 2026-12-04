import AVFoundation

/// Streams decoded PCM of one source onto a common 48 kHz timeline.
///
/// Timeline frame 0 is `windowStart` (a host time). Reads must be monotonic
/// (increasing positions). Only the segments needed for the requested range are
/// decoded, and only a few seconds of PCM are kept in memory at any time, so
/// exporting a 60 minute buffer uses a bounded amount of RAM.
final class TimelineReader {
    /// Packets decoded and discarded before the first needed packet so that the
    /// decoder's overlap-add state is warm (AAC needs the previous packet).
    static let prerollPackets = 3

    private struct Group {
        var segments: [Segment]
        var offset: Int64   // timeline frame = run frame + offset
    }

    private struct Chunk {
        var start: Int64
        var planes: [[Float]]
        var end: Int64 { start + Int64(planes.first?.count ?? 0) }
    }

    let channels: Int
    private var groups: [Group] = []
    private var groupIndex = 0
    private var segmentIndex = 0
    private var decoder: AACDecoder?
    private var decodePosition: Int64 = 0
    private var chunks: [Chunk] = []

    init(segments: [Segment], windowStart: UInt64, clock: HostClock, channels: Int) {
        self.channels = channels
        var current: [Segment] = []
        for segment in segments {
            if let last = current.last, !last.isContinued(by: segment) {
                groups.append(Self.makeGroup(current, windowStart: windowStart, clock: clock))
                current = []
            }
            current.append(segment)
        }
        if !current.isEmpty {
            groups.append(Self.makeGroup(current, windowStart: windowStart, clock: clock))
        }
    }

    private static func makeGroup(_ segments: [Segment], windowStart: UInt64, clock: HostClock) -> Group {
        let anchor = segments[0].runAnchorHost
        let offset = Int64((clock.interval(anchor, windowStart) * AudioConstants.sampleRate).rounded())
        return Group(segments: segments, offset: offset)
    }

    private var hasMoreData: Bool { groupIndex < groups.count }

    /// Writes timeline frames `[position, position + frames)` into `planes`
    /// (`channels` planes). Frames without audio are zero.
    func read(into planes: [UnsafeMutablePointer<Float>], position: Int64, frames: Int) throws {
        for plane in planes.prefix(channels) {
            plane.update(repeating: 0, count: frames)
        }
        let end = position + Int64(frames)
        chunks.removeAll { $0.end <= position }

        while hasMoreData && (chunks.last?.end ?? decodePosition) < end && decodePositionOrNextGroupStart() < end {
            try decodeNext(from: position)
            chunks.removeAll { $0.end <= position }
        }

        for chunk in chunks where chunk.start < end && chunk.end > position {
            let from = max(chunk.start, position)
            let to = min(chunk.end, end)
            let count = Int(to - from)
            let src = Int(from - chunk.start)
            let dst = Int(from - position)
            for ch in 0..<channels {
                chunk.planes[ch].withUnsafeBufferPointer { buffer in
                    (planes[ch] + dst).update(from: buffer.baseAddress! + src, count: count)
                }
            }
        }
    }

    /// Timeline position of the next audio this reader would produce.
    private func decodePositionOrNextGroupStart() -> Int64 {
        guard hasMoreData else { return .max }
        if decoder != nil { return decodePosition }
        let group = groups[groupIndex]
        return max(group.segments[segmentIndex].startRunFrame, 0) + group.offset
    }

    private func decodeNext(from position: Int64) throws {
        let group = groups[groupIndex]

        if decoder == nil {
            // Skip segments that end before the requested position.
            while segmentIndex < group.segments.count - 1,
                  group.segments[segmentIndex].endRunFrame + group.offset <= position {
                segmentIndex += 1
            }
            let segment = group.segments[segmentIndex]
            let decoder = try AACDecoder(channels: channels, magicCookie: segment.magicCookie)
            self.decoder = decoder
            var prerollCount = 0
            if segmentIndex > 0 {
                prerollCount = min(Self.prerollPackets, group.segments[segmentIndex - 1].packetCount)
            }
            // Output frame j of a cold-started decoder fed from packet q maps to
            // run frame q * 1024 + j - codecDelay.
            let firstPacket = segment.firstPacket - Int64(prerollCount)
            decodePosition = firstPacket * Int64(AudioConstants.framesPerPacket)
                - Int64(segment.codecDelay) + group.offset
            if prerollCount > 0 {
                let previous = group.segments[segmentIndex - 1]
                let data = try previous.store.data()
                let sizes = previous.packetSizes.suffix(prerollCount)
                let skip = previous.packetSizes.dropLast(prerollCount).reduce(0) { $0 + Int($1) }
                try data.withUnsafeBytes { raw in
                    let slice = UnsafeRawBufferPointer(rebasing: raw[skip...])
                    try decoder.decode(data: slice, sizes: sizes, emit: collect)
                }
            }
        }

        let segment = group.segments[segmentIndex]
        let data = try segment.store.data()
        try data.withUnsafeBytes { raw in
            try decoder!.decode(data: raw, sizes: segment.packetSizes[...], emit: collect)
        }
        segmentIndex += 1
        if segmentIndex >= group.segments.count {
            decoder = nil
            groupIndex += 1
            segmentIndex = 0
        }
    }

    private func collect(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let data = buffer.floatChannelData else { return }
        var planes: [[Float]] = []
        planes.reserveCapacity(channels)
        for ch in 0..<channels {
            planes.append(Array(UnsafeBufferPointer(start: data[ch], count: count)))
        }
        chunks.append(Chunk(start: decodePosition, planes: planes))
        decodePosition += Int64(count)
    }
}
