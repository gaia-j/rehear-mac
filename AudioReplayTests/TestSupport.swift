import AVFoundation
import XCTest

/// Feeds a synthetic source into a `SourcePipeline` the way a real-time producer would:
/// fixed-size records with host timestamps derived from the device's *true* rate, which
/// may differ from its nominal rate (clock drift).
final class SignalFeeder {
    let pipeline: SourcePipeline
    let ring: AudioRingBuffer
    let nominalRate: Double
    let trueRate: Double
    let startHost: UInt64
    let clock: HostClock
    let chunkFrames: Int
    let channels: Int
    private(set) var framesWritten: Int = 0
    private var sinceProcess = 0
    /// Extra host offset added to timestamps (simulates jumps / dropouts).
    var hostOffsetSeconds: Double = 0

    init(pipeline: SourcePipeline, nominalRate: Double, ppm: Double = 0,
         startSeconds: Double = 1, chunkFrames: Int = 512) {
        self.pipeline = pipeline
        self.nominalRate = nominalRate
        self.trueRate = nominalRate * (1 + ppm / 1_000_000)
        self.clock = pipeline.clock
        self.startHost = UInt64(startSeconds * 1_000_000_000)
        self.chunkFrames = chunkFrames
        self.channels = pipeline.kind.channels
        self.ring = pipeline.beginRun(sampleRate: nominalRate, automaticProcessing: false)!
    }

    /// Host time (seconds on the test clock) of source frame `n`.
    func hostSeconds(ofFrame n: Int) -> Double {
        Double(startHost) / 1e9 + Double(n) / trueRate + hostOffsetSeconds
    }

    /// Source frame index whose host time is `seconds`.
    func frame(atHostSeconds seconds: Double) -> Int {
        Int(((seconds - Double(startHost) / 1e9 - hostOffsetSeconds) * trueRate).rounded())
    }

    /// Writes `seconds` of audio produced by `sample(frameIndex, channel)`.
    func feed(seconds: Double, sample: (Int, Int) -> Float) {
        let total = Int(seconds * nominalRate)
        var done = 0
        while done < total {
            let n = min(chunkFrames, total - done)
            var planes = [[Float]](repeating: [Float](repeating: 0, count: n), count: channels)
            for i in 0..<n {
                for ch in 0..<channels {
                    planes[ch][i] = sample(framesWritten + i, ch)
                }
            }
            let host = UInt64((hostSeconds(ofFrame: framesWritten) * 1e9).rounded())
            XCTAssertTrue(ring.write(hostTime: host, sampleRate: nominalRate, planes: planes))
            framesWritten += n
            done += n
            sinceProcess += n
            if Double(sinceProcess) >= nominalRate {
                pipeline.processPending()
                sinceProcess = 0
            }
        }
        pipeline.processPending()
    }

    func feedSilence(seconds: Double) {
        feed(seconds: seconds) { _, _ in 0 }
    }
}

enum TestAudio {
    static func makePipeline(kind: SourceKind, bufferSeconds: Double = 120,
                             storage: StorageMode = .memory, directory: URL? = nil) -> SourcePipeline {
        SourcePipeline(kind: kind, clock: .nanoseconds, codecDelay: AACCodec.codecDelayFrames,
                       bufferSeconds: bufferSeconds, storageMode: storage, directory: directory,
                       writerQueue: DispatchQueue(label: "test.writer"))
    }

    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioReplayTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Reads a whole audio file as de-interleaved Float32.
    static func readFile(_ url: URL) throws -> (planes: [[Float]], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(file.length)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(frames, 1))!
        try file.read(into: buffer)
        var planes: [[Float]] = []
        for ch in 0..<Int(file.processingFormat.channelCount) {
            planes.append(Array(UnsafeBufferPointer(start: buffer.floatChannelData![ch], count: Int(buffer.frameLength))))
        }
        return (planes, file.processingFormat.sampleRate)
    }

    /// Index of the largest absolute sample in `range`.
    static func peakIndex(_ samples: [Float], in range: Range<Int>? = nil) -> Int {
        let r = range ?? 0..<samples.count
        var best = r.lowerBound
        var bestValue: Float = -1
        for i in r where abs(samples[i]) > bestValue {
            bestValue = abs(samples[i])
            best = i
        }
        return best
    }

    /// Earliest start host (seconds) of the given snapshots — the export window start for `.all`.
    static func windowStartSeconds(_ snapshots: [[Segment]]) -> Double {
        let starts = snapshots.compactMap { $0.first?.startHost(clock: .nanoseconds) }
        return Double(starts.min()!) / 1e9
    }
}
