import AVFoundation

enum ExportFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case m4a
    case wav
    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var displayName: String { self == .m4a ? "M4A (AAC)" : "WAV (PCM 24 bits)" }
}

enum ExportContent: String, CaseIterable, Codable, Sendable, Identifiable {
    case mixed
    case separate
    case both
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .mixed: return "Mixado"
        case .separate: return "Fontes separadas"
        case .both: return "Mixado + separadas"
        }
    }
    var includesMix: Bool { self != .separate }
    var includesSeparate: Bool { self != .mixed }
}

enum ExportRange: Sendable, Equatable, Hashable {
    case last(seconds: Double)
    case all

    static let presets: [ExportRange] = [.last(seconds: 30), .last(seconds: 60), .last(seconds: 300), .all]

    var displayName: String {
        switch self {
        case .all: return "Todo o buffer"
        case .last(let seconds):
            if seconds < 60 { return "Últimos \(Int(seconds)) s" }
            let minutes = Int(seconds / 60)
            return minutes == 1 ? "Último 1 min" : "Últimos \(minutes) min"
        }
    }
}

struct ExportRequest: Sendable {
    var range: ExportRange
    var format: ExportFormat
    var content: ExportContent
    var systemGain: Float = 1
    var microphoneGain: Float = 1
    /// Configured buffer length; `.all` exports at most this much.
    var bufferSeconds: Double
    var destination: URL
    var baseName: String
    /// Audio before this host time is never exported (already saved and discarded).
    var notBefore: UInt64? = nil
}

struct ExportResult: Sendable {
    var files: [URL]
    var duration: Double
    /// Host time of the end of the exported window.
    var windowEnd: UInt64
}

enum ExportError: LocalizedError {
    case nothingToExport
    case cannotCreateFile(String)

    var errorDescription: String? {
        switch self {
        case .nothingToExport: return "Não há áudio no buffer para exportar."
        case .cannotCreateFile(let detail): return "Não foi possível criar o arquivo: \(detail)"
        }
    }
}

/// Builds export files from immutable segment snapshots. Runs on its own queue and never
/// touches the capture pipelines, so exporting never interrupts capture.
enum Exporter {
    static let blockFrames = 65_536

    static func export(system: [Segment], microphone: [Segment], request: ExportRequest,
                       clock: HostClock = .system) throws -> ExportResult {
        let sources = [system, microphone].filter { !$0.isEmpty }
        guard !sources.isEmpty else { throw ExportError.nothingToExport }

        // Window: ends at the newest captured audio, starts `seconds` earlier but never
        // before the oldest audio inside the buffer.
        let latest = sources.compactMap { $0.last?.endHost(clock: clock) }.max()!
        let seconds: Double
        switch request.range {
        case .all: seconds = request.bufferSeconds
        case .last(let s): seconds = min(s, request.bufferSeconds)
        }
        let requestedStart = clock.adding(seconds: -seconds, to: latest)
        let earliest = sources.compactMap { $0.first?.startHost(clock: clock) }.min()!
        let windowStart = max(requestedStart, earliest, request.notBefore ?? 0)
        guard windowStart < latest else { throw ExportError.nothingToExport }
        let totalFrames = Int64((clock.interval(latest, windowStart) * AudioConstants.sampleRate).rounded())
        guard totalFrames > 0 else { throw ExportError.nothingToExport }

        let systemReader = system.isEmpty ? nil
            : TimelineReader(segments: system, windowStart: windowStart, clock: clock, channels: 2)
        let micReader = microphone.isEmpty ? nil
            : TimelineReader(segments: microphone, windowStart: windowStart, clock: clock, channels: 1)

        var outputs: [Output] = []
        do {
            if request.content.includesMix {
                outputs.append(try Output(kind: .mix, channels: 2, request: request))
            }
            if request.content.includesSeparate {
                if systemReader != nil {
                    outputs.append(try Output(kind: .system, channels: 2, request: request))
                }
                if micReader != nil {
                    outputs.append(try Output(kind: .microphone, channels: 1, request: request))
                }
            }

            let block = blockFrames
            let sysL = UnsafeMutablePointer<Float>.allocate(capacity: block)
            let sysR = UnsafeMutablePointer<Float>.allocate(capacity: block)
            let mic = UnsafeMutablePointer<Float>.allocate(capacity: block)
            defer { sysL.deallocate(); sysR.deallocate(); mic.deallocate() }

            var position: Int64 = 0
            while position < totalFrames {
                let frames = Int(min(Int64(block), totalFrames - position))
                if let systemReader {
                    try systemReader.read(into: [sysL, sysR], position: position, frames: frames)
                } else {
                    sysL.update(repeating: 0, count: frames)
                    sysR.update(repeating: 0, count: frames)
                }
                if let micReader {
                    try micReader.read(into: [mic], position: position, frames: frames)
                } else {
                    mic.update(repeating: 0, count: frames)
                }
                for output in outputs {
                    try output.write(systemL: sysL, systemR: sysR, mic: mic, frames: frames,
                                     systemGain: request.systemGain, micGain: request.microphoneGain)
                }
                position += Int64(frames)
            }

            let files = try outputs.map { try $0.finish() }
            outputs.removeAll()
            return ExportResult(files: files, duration: Double(totalFrames) / AudioConstants.sampleRate,
                                windowEnd: latest)
        } catch {
            outputs.forEach { $0.cancel() }
            throw error
        }
    }
}

/// One file being written.
private final class Output {
    enum Kind {
        case mix, system, microphone
        var suffix: String {
            switch self {
            case .mix: return "Mix"
            case .system: return "Sistema"
            case .microphone: return "Microfone"
            }
        }
    }

    let kind: Kind
    let channels: Int
    private var file: AVAudioFile?
    private let buffer: AVAudioPCMBuffer
    private var limiter = Limiter()
    private let temporaryURL: URL
    private let finalURL: URL

    init(kind: Kind, channels: Int, request: ExportRequest) throws {
        self.kind = kind
        self.channels = channels
        let fm = FileManager.default
        try fm.createDirectory(at: request.destination, withIntermediateDirectories: true)
        let ext = request.format.fileExtension
        finalURL = Self.uniqueURL(in: request.destination, name: "\(request.baseName) - \(kind.suffix)", ext: ext)
        temporaryURL = request.destination.appendingPathComponent(".audioreplay-\(UUID().uuidString).\(ext)")

        var settings: [String: Any] = [
            AVSampleRateKey: AudioConstants.sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        switch request.format {
        case .m4a:
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateKey] = channels == 1 ? SourceKind.microphone.bitRate : SourceKind.system.bitRate
        case .wav:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 24
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        }
        do {
            file = try AVAudioFile(forWriting: temporaryURL, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw ExportError.cannotCreateFile(error.localizedDescription)
        }
        guard let format = AACFormat.pcm(channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Exporter.blockFrames)) else {
            throw ExportError.cannotCreateFile("buffer")
        }
        self.buffer = buffer
    }

    func write(systemL: UnsafeMutablePointer<Float>, systemR: UnsafeMutablePointer<Float>,
               mic: UnsafeMutablePointer<Float>, frames: Int, systemGain: Float, micGain: Float) throws {
        let out = buffer.floatChannelData!
        switch kind {
        case .mix:
            let l = out[0], r = out[1]
            for i in 0..<frames {
                let m = mic[i] * micGain
                l[i] = systemL[i] * systemGain + m
                r[i] = systemR[i] * systemGain + m
            }
        case .system:
            for i in 0..<frames {
                out[0][i] = systemL[i] * systemGain
                out[1][i] = systemR[i] * systemGain
            }
        case .microphone:
            for i in 0..<frames {
                out[0][i] = mic[i] * micGain
            }
        }
        limiter.process((0..<channels).map { out[$0] }, frames: frames)
        buffer.frameLength = AVAudioFrameCount(frames)
        try file?.write(from: buffer)
    }

    func finish() throws -> URL {
        closeFile()
        try FileManager.default.moveItem(at: temporaryURL, to: finalURL)
        return finalURL
    }

    func cancel() {
        closeFile()
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    private func closeFile() {
        if #available(macOS 15.0, *) {
            file?.close()
        }
        file = nil   // Releasing the file finalizes it on macOS 14.
    }

    static func uniqueURL(in directory: URL, name: String, ext: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(name).\(ext)")
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name) (\(index)).\(ext)")
            index += 1
        }
        return candidate
    }
}
