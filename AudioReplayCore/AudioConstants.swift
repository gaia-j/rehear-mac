import AVFoundation
import os

/// Fixed audio parameters of the rolling buffer.
enum AudioConstants {
    /// Internal sample rate of every stored stream.
    static let sampleRate: Double = 48_000
    /// AAC-LC frames per packet.
    static let framesPerPacket = 1024
    /// Nominal segment length.
    static let segmentSeconds: Double = 10
    /// Packets per segment (~10.005 s).
    static let packetsPerSegment = Int((segmentSeconds * sampleRate / Double(framesPerPacket)).rounded(.up))

    static let minimumBufferSeconds: Double = 30
    static let maximumBufferSeconds: Double = 60 * 60
    /// In `.automatic` storage mode buffers up to this length stay in RAM.
    static let automaticRAMLimitSeconds: Double = 10 * 60
    /// After a save, audio older than this many seconds before the end of the saved
    /// clip is discarded. The short tail keeps a following save from starting on a hard cut.
    static let postSaveOverlapSeconds: Double = 3

    /// How often the processing queues drain the real-time rings. Larger values mean
    /// fewer wake-ups (less energy); the rings are sized to hold several intervals.
    static let processingInterval: Double = 1.0
    /// Seconds of audio each real-time ring can hold.
    static let ringSeconds: Double = 4.0
}

/// Description of one captured source.
struct SourceKind: Sendable, Hashable, CustomStringConvertible {
    let id: String
    let displayName: String
    let channels: Int
    let bitRate: Int

    static let system = SourceKind(id: "system", displayName: "Sistema", channels: 2, bitRate: 192_000)
    static let microphone = SourceKind(id: "mic", displayName: "Microfone", channels: 1, bitRate: 96_000)

    var description: String { id }
}

enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "AudioReplay"
    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let pipeline = Logger(subsystem: subsystem, category: "pipeline")
    static let export = Logger(subsystem: subsystem, category: "export")
    static let app = Logger(subsystem: subsystem, category: "app")
}
