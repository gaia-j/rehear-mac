import Foundation

/// Where finished segments are kept.
enum StorageMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// RAM for short buffers, disk for long ones.
    case automatic
    case memory
    case disk

    var id: String { rawValue }

    func resolved(bufferSeconds: Double) -> StorageMode {
        switch self {
        case .automatic:
            return bufferSeconds <= AudioConstants.automaticRAMLimitSeconds ? .memory : .disk
        case .memory, .disk:
            return self
        }
    }
}

/// Holds the encoded bytes of one segment in RAM or in a file.
/// When the last reference goes away the backing file is deleted, so a segment that
/// expires while an export is still reading it stays valid until the export finishes.
final class PacketStore: @unchecked Sendable {
    private enum Backing {
        case memory(Data)
        case file(URL)
    }

    private let lock = NSLock()
    private var backing: Backing

    init(data: Data) {
        backing = .memory(data)
    }

    deinit {
        if case .file(let url) = backing {
            try? FileManager.default.removeItem(at: url)
        }
    }

    var isOnDisk: Bool {
        lock.withLock {
            if case .file = backing { return true }
            return false
        }
    }

    var fileURL: URL? {
        lock.withLock {
            if case .file(let url) = backing { return url }
            return nil
        }
    }

    func data() throws -> Data {
        let current = lock.withLock { backing }
        switch current {
        case .memory(let data):
            return data
        case .file(let url):
            return try Data(contentsOf: url, options: [.mappedIfSafe])
        }
    }

    /// Writes the bytes to `url` and releases the RAM copy. Runs on the writer queue.
    func moveToDisk(at url: URL) throws {
        let current = lock.withLock { backing }
        guard case .memory(let data) = current else { return }
        try data.write(to: url, options: [.atomic])
        lock.withLock { backing = .file(url) }
    }
}

/// An immutable group of consecutive AAC packets (~10 s) of one source.
///
/// Timing model: inside a run the pipeline keeps PCM frame `k` at host time
/// `runAnchorHost + k / 48000` (drift-corrected). Packet `p` decodes, after the
/// codec delay, to run frames `[p * 1024 - delay, (p + 1) * 1024 - delay)`.
final class Segment: @unchecked Sendable {
    let source: SourceKind
    let runID: UInt64
    let runAnchorHost: UInt64
    let firstPacket: Int64
    let packetSizes: [UInt32]
    let codecDelay: Int
    let magicCookie: Data?
    let store: PacketStore
    let isPartial: Bool

    init(source: SourceKind, runID: UInt64, runAnchorHost: UInt64, firstPacket: Int64,
         packetSizes: [UInt32], codecDelay: Int, magicCookie: Data?, store: PacketStore, isPartial: Bool) {
        self.source = source
        self.runID = runID
        self.runAnchorHost = runAnchorHost
        self.firstPacket = firstPacket
        self.packetSizes = packetSizes
        self.codecDelay = codecDelay
        self.magicCookie = magicCookie
        self.store = store
        self.isPartial = isPartial
    }

    var packetCount: Int { packetSizes.count }
    var endPacket: Int64 { firstPacket + Int64(packetCount) }
    var byteCount: Int { packetSizes.reduce(0) { $0 + Int($1) } }

    /// First run frame represented by this segment (may be negative for the priming packets).
    var startRunFrame: Int64 { firstPacket * Int64(AudioConstants.framesPerPacket) - Int64(codecDelay) }
    var endRunFrame: Int64 { endPacket * Int64(AudioConstants.framesPerPacket) - Int64(codecDelay) }

    var duration: Double { Double(packetCount * AudioConstants.framesPerPacket) / AudioConstants.sampleRate }

    func hostTime(ofRunFrame frame: Int64, clock: HostClock) -> UInt64 {
        clock.adding(seconds: Double(frame) / AudioConstants.sampleRate, to: runAnchorHost)
    }

    func startHost(clock: HostClock) -> UInt64 { hostTime(ofRunFrame: max(0, startRunFrame), clock: clock) }
    func endHost(clock: HostClock) -> UInt64 { hostTime(ofRunFrame: endRunFrame, clock: clock) }

    /// True when `next` continues this segment without a gap in the same encoder run.
    func isContinued(by next: Segment) -> Bool {
        next.runID == runID && next.firstPacket == endPacket
    }
}
