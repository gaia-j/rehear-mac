import AVFoundation
import Accelerate

/// Snapshot of a pipeline, safe to read from any thread.
struct PipelineStatus: Sendable, Equatable {
    var isRunning = false
    var earliestHost: UInt64?
    var latestHost: UInt64?
    var segmentCount = 0
    var storedBytes = 0
    var droppedRecords: UInt64 = 0
    var peakLevel: Float = 0
    var lastError: String?
}

/// Turns the raw real-time stream of one source into a rolling buffer of AAC segments.
///
/// Threading:
///  - The capture callback only writes into an `AudioRingBuffer` (lock free).
///  - Everything else (draining, resampling to 48 kHz, drift correction, AAC encoding,
///    segmenting, expiry) runs on `queue`, woken by a coalescing timer once per second.
///  - Disk writes run on a separate writer queue.
final class SourcePipeline: @unchecked Sendable {
    let kind: SourceKind
    let clock: HostClock
    let codecDelay: Int
    let queue: DispatchQueue
    private let writerQueue: DispatchQueue
    private let directory: URL?

    // Configuration (queue confined).
    private var bufferSeconds: Double
    private var storageMode: StorageMode

    // Run state (queue confined).
    private var ring: AudioRingBuffer?
    private var run: RunState?
    private var nextRunID: UInt64 = 1
    private var timer: DispatchSourceTimer?
    private var segments: [Segment] = []
    /// Audio before this host time was already saved and is no longer exportable.
    private var floorHost: UInt64 = 0
    private var peakSinceLastStatus: Float = 0
    private var lastError: String?

    // Status shared with the UI.
    private let statusLock = NSLock()
    private var _status = PipelineStatus()

    init(kind: SourceKind,
         clock: HostClock = .system,
         codecDelay: Int = AACCodec.codecDelayFrames,
         bufferSeconds: Double,
         storageMode: StorageMode,
         directory: URL?,
         writerQueue: DispatchQueue) {
        self.kind = kind
        self.clock = clock
        self.codecDelay = codecDelay
        self.bufferSeconds = bufferSeconds
        self.storageMode = storageMode
        self.directory = directory
        self.writerQueue = writerQueue
        self.queue = DispatchQueue(label: "AudioReplay.pipeline.\(kind.id)", qos: .utility)
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    deinit {
        timer?.cancel()
    }

    var status: PipelineStatus {
        statusLock.withLock { _status }
    }

    // MARK: - Configuration

    func configure(bufferSeconds: Double, storageMode: StorageMode) {
        queue.async {
            self.bufferSeconds = bufferSeconds
            self.storageMode = storageMode
            self.evictExpired()
            self.publishStatus()
        }
    }

    // MARK: - Run control

    /// Starts a new capture run and returns the ring the real-time producer must write to.
    /// - Parameters:
    ///   - sampleRate: native rate of the producer.
    ///   - latencySeconds: subtracted from every timestamp (e.g. input latency).
    ///   - automaticProcessing: false in unit tests, which call `processPending()` manually.
    func beginRun(sampleRate: Double, latencySeconds: Double = 0, automaticProcessing: Bool = true) -> AudioRingBuffer? {
        queue.sync {
            finishRunLocked()
            guard let ring = AudioRingBuffer(sampleRate: sampleRate, channels: kind.channels) else {
                lastError = "Falha ao alocar buffer de áudio"
                return nil
            }
            do {
                run = try RunState(kind: kind, sourceRate: sampleRate, latencySeconds: latencySeconds, runID: nextRunID)
                nextRunID += 1
            } catch {
                lastError = "Falha ao criar codificador: \(error)"
                Log.pipeline.error("\(self.kind.id, privacy: .public): cannot create run: \(String(describing: error), privacy: .public)")
                return nil
            }
            self.ring = ring
            lastError = nil
            if automaticProcessing {
                startTimer()
            }
            publishStatus(running: true)
            return ring
        }
    }

    /// Ends the current run: drains the ring, flushes the encoder and closes the segment.
    func endRun() {
        queue.sync {
            finishRunLocked()
            publishStatus(running: false)
        }
    }

    /// Drains the ring now (used by tests and before exporting).
    func processPending() {
        queue.sync { processLocked() }
    }

    /// Returns every stored segment plus a partial segment with the audio encoded so far.
    func snapshot() -> [Segment] {
        queue.sync {
            processLocked()
            if let run, run.flushStaging(pipeline: self) == false {
                Log.pipeline.error("\(self.kind.id, privacy: .public): staging flush failed")
            }
            var result = segments
            if let partial = run?.partialSegment(codecDelay: codecDelay) {
                result.append(partial)
            }
            return result
        }
    }

    /// Drops all stored audio.
    func clear() {
        queue.sync {
            segments.removeAll()
            publishStatus()
        }
    }

    /// Discards audio before `host` (used after a save). Whole segments that end
    /// before it are dropped; the rest is hidden from exports through `discardFloor`.
    func discard(before host: UInt64) {
        queue.sync {
            floorHost = max(floorHost, host)
            evictExpired()
            publishStatus()
        }
    }

    /// Earliest host time that may still be exported (0 when nothing was discarded).
    var discardFloor: UInt64 {
        queue.sync { floorHost }
    }

    // MARK: - Processing

    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = AudioConstants.processingInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 300)))
        timer.setEventHandler { [weak self] in
            self?.processLocked()
        }
        timer.resume()
        self.timer = timer
    }

    private func finishRunLocked() {
        timer?.cancel()
        timer = nil
        processLocked()
        if let run {
            run.finish(pipeline: self)
            if let segment = run.takeSegment(codecDelay: codecDelay, partial: false) {
                appendSegment(segment)
            }
        }
        run = nil
        ring = nil
    }

    private func processLocked() {
        guard let ring, let run else { return }
        var header = ARRecordHeader()
        while ar_ring_peek_header(ring.raw, &header) {
            if header.sampleRate != run.sourceRate || header.channelCount != UInt32(kind.channels) {
                // Producer format changed without a new run: discard the record.
                _ = ar_ring_read(ring.raw, &header, run.readPlanes, 0, 0)
                continue
            }
            let ok = ar_ring_read(ring.raw, &header, run.readPlanes,
                                  UInt32(kind.channels), run.readBuffer.frameCapacity)
            guard ok else { continue }
            run.readBuffer.frameLength = header.frameCount
            let decision = run.ingest(header: header, clock: clock)
            if decision == .restart {
                restartRun(at: header)
                continue
            }
            peakSinceLastStatus = max(peakSinceLastStatus, run.lastPeak)
        }
        // Encode once per batch to minimise converter calls.
        _ = run.flushStaging(pipeline: self)
        while let segment = run.takeSegmentIfFull(codecDelay: codecDelay) {
            appendSegment(segment)
        }
        if run.encoderFailed {
            lastError = "Falha na codificação AAC"
        }
        publishStatus(running: true, dropped: ring.droppedRecords)
    }

    /// A timestamp jump too large to bridge: close the run and start another anchored
    /// at the current record (which is still in `readBuffer`).
    private func restartRun(at header: ARRecordHeader) {
        guard let old = run else { return }
        old.finish(pipeline: self)
        if let segment = old.takeSegment(codecDelay: codecDelay, partial: false) {
            appendSegment(segment)
        }
        do {
            let fresh = try RunState(kind: kind, sourceRate: old.sourceRate, latencySeconds: old.latencySeconds, runID: nextRunID)
            nextRunID += 1
            // Re-ingest the record that triggered the restart.
            fresh.readBuffer.frameLength = old.readBuffer.frameLength
            for ch in 0..<kind.channels {
                fresh.readPlanes[ch].update(from: old.readPlanes[ch], count: Int(old.readBuffer.frameLength))
            }
            _ = fresh.ingest(header: header, clock: clock)
            run = fresh
        } catch {
            run = nil
            lastError = "Falha ao reiniciar codificador"
        }
    }

    fileprivate func appendSegment(_ segment: Segment) {
        segments.append(segment)
        if storageMode.resolved(bufferSeconds: bufferSeconds) == .disk, let directory {
            let url = directory.appendingPathComponent("\(segment.runID)-\(segment.firstPacket).aacseg")
            writerQueue.async {
                do {
                    try segment.store.moveToDisk(at: url)
                } catch {
                    Log.pipeline.error("disk write failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        evictExpired()
    }

    private func evictExpired() {
        guard let newest = segments.last?.endHost(clock: clock) else { return }
        let limit = max(clock.adding(seconds: -bufferSeconds, to: newest), floorHost)
        // Keep every segment that still overlaps the buffer window plus one older
        // segment, used as decoder pre-roll for the first kept one.
        var firstNeeded = segments.firstIndex { $0.endHost(clock: clock) > limit } ?? segments.count
        firstNeeded = max(0, firstNeeded - 1)
        if firstNeeded > 0 {
            segments.removeFirst(firstNeeded)
        }
    }

    private func publishStatus(running: Bool? = nil, dropped: UInt64? = nil) {
        let peak = peakSinceLastStatus
        let latest = run?.currentEndHost(clock: clock) ?? segments.last?.endHost(clock: clock)
        let earliest = availableStart(latest: latest)
        let count = segments.count
        let bytes = segments.reduce(0) { $0 + $1.byteCount }
        let error = lastError
        statusLock.withLock {
            if let running { _status.isRunning = running }
            if let dropped { _status.droppedRecords = dropped }
            _status.earliestHost = earliest
            _status.latestHost = latest ?? _status.latestHost
            _status.segmentCount = count
            _status.storedBytes = bytes
            _status.peakLevel = max(_status.peakLevel * 0.5, peak)
            _status.lastError = error
        }
        peakSinceLastStatus = 0
    }

    /// Earliest host time that is inside the configured buffer duration.
    private func availableStart(latest: UInt64?) -> UInt64? {
        guard let latest else { return nil }
        guard let first = segments.first?.startHost(clock: clock) ?? run?.anchor else { return nil }
        let limit = clock.adding(seconds: -bufferSeconds, to: latest)
        return min(max(first, limit, floorHost), latest)
    }

}

// MARK: - Run state

/// Everything that belongs to one continuous capture run.
private final class RunState {
    let kind: SourceKind
    let runID: UInt64
    let sourceRate: Double
    let latencySeconds: Double
    let readBuffer: AVAudioPCMBuffer
    let readPlanes: UnsafePointer<UnsafeMutablePointer<Float>>

    private let resampler: AVAudioConverter?
    private let resampled: AVAudioPCMBuffer
    private let staging: AVAudioPCMBuffer
    private let encoder: AACEncoder
    private var drift = DriftCorrector()

    private var anchorHost: UInt64?
    var anchor: UInt64? { anchorHost }
    private var consumedSourceFrames: Double = 0   // in source frames
    private var correctionFrames: Double = 0       // inserted (+) / removed (-) at 48 kHz
    private(set) var lastPeak: Float = 0
    private(set) var encoderFailed = false

    // Segment builder.
    private var packetData = Data()
    private var packetSizes: [UInt32] = []
    private var segmentFirstPacket: Int64 = 0
    private var totalPackets: Int64 = 0

    init(kind: SourceKind, sourceRate: Double, latencySeconds: Double, runID: UInt64) throws {
        self.kind = kind
        self.runID = runID
        self.sourceRate = sourceRate
        self.latencySeconds = latencySeconds
        guard let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate,
                                               channels: AVAudioChannelCount(kind.channels), interleaved: false),
              let targetFormat = AACFormat.pcm(channels: kind.channels),
              let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(sourceRate)),
              let resampled = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                               frameCapacity: AVAudioFrameCount(AudioConstants.sampleRate * 1.1) + 64),
              let staging = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                             frameCapacity: AVAudioFrameCount(AudioConstants.sampleRate * 2))
        else {
            throw AACCodecError.cannotCreateConverter
        }
        self.readBuffer = readBuffer
        self.readPlanes = UnsafePointer(readBuffer.floatChannelData!)
        self.resampled = resampled
        self.staging = staging
        if sourceRate != AudioConstants.sampleRate {
            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                throw AACCodecError.cannotCreateConverter
            }
            converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
            self.resampler = converter
        } else {
            self.resampler = nil
        }
        self.encoder = try AACEncoder(channels: kind.channels, bitRate: kind.bitRate)
        packetData.reserveCapacity(kind.bitRate / 8 * Int(AudioConstants.segmentSeconds) + 16_384)
        packetSizes.reserveCapacity(AudioConstants.packetsPerSegment)
    }

    /// Processes the record currently held in `readBuffer`.
    func ingest(header: ARRecordHeader, clock: HostClock) -> DriftCorrector.Decision {
        let host = clock.adding(seconds: -latencySeconds, to: header.hostTime)
        let frames = Int(header.frameCount)
        guard let anchor = anchorHost else {
            anchorHost = host
            consumedSourceFrames = 0
            appendResampled(frames: frames, edit: .none)
            return .none
        }
        let rateRatio = AudioConstants.sampleRate / sourceRate
        let expected = clock.interval(host, anchor) * AudioConstants.sampleRate
        let produced = consumedSourceFrames * rateRatio + correctionFrames
        let decision = drift.evaluate(error: expected - produced, recordFrames: frames)
        switch decision {
        case .restart:
            return .restart
        case .insertSilence(let count):
            appendSilence(count)
            correctionFrames += Double(count)
            appendResampled(frames: frames, edit: .none)
        case .discard(let count):
            // Drop the overlapping part (in 48 kHz frames) of this record.
            let dropSource = min(frames, Int((Double(count) / rateRatio).rounded()))
            consumedSourceFrames += Double(dropSource)
            correctionFrames -= Double(dropSource) * rateRatio
            if dropSource < frames {
                shiftReadBuffer(by: dropSource)
                appendResampled(frames: frames - dropSource, edit: .none)
            }
        case .duplicateSample:
            appendResampled(frames: frames, edit: .duplicate)
            correctionFrames += 1
        case .dropSample:
            appendResampled(frames: frames, edit: .drop)
            correctionFrames -= 1
        case .none:
            appendResampled(frames: frames, edit: .none)
        }
        return decision
    }

    /// Host time just after the last frame written in this run.
    func currentEndHost(clock: HostClock) -> UInt64? {
        guard let anchorHost else { return nil }
        let frames = consumedSourceFrames * AudioConstants.sampleRate / sourceRate + correctionFrames
        return clock.adding(seconds: frames / AudioConstants.sampleRate, to: anchorHost)
    }

    private enum Edit { case none, duplicate, drop }

    private func shiftReadBuffer(by count: Int) {
        let remaining = Int(readBuffer.frameLength) - count
        for ch in 0..<kind.channels {
            let plane = readPlanes[ch]
            plane.update(from: plane + count, count: remaining)
        }
        readBuffer.frameLength = AVAudioFrameCount(remaining)
    }

    private func appendResampled(frames: Int, edit: Edit) {
        readBuffer.frameLength = AVAudioFrameCount(frames)
        consumedSourceFrames += Double(frames)
        let source: AVAudioPCMBuffer
        if let resampler {
            resampled.frameLength = 0
            var fed = false
            var error: NSError?
            let status = resampler.convert(to: resampled, error: &error) { _, outStatus in
                if fed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return self.readBuffer
            }
            if status == .error {
                Log.pipeline.error("resampler error: \(error?.localizedDescription ?? "?", privacy: .public)")
                return
            }
            source = resampled
        } else {
            source = readBuffer
        }
        var count = Int(source.frameLength)
        guard count > 0, let planes = source.floatChannelData else { return }

        var peak: Float = 0
        for ch in 0..<kind.channels {
            var channelPeak: Float = 0
            vDSP_maxmgv(planes[ch], 1, &channelPeak, vDSP_Length(count))
            peak = max(peak, channelPeak)
        }
        lastPeak = peak

        var start = 0
        switch edit {
        case .none:
            break
        case .drop:
            start = 1
            count -= 1
        case .duplicate:
            appendFrames(from: planes, start: 0, count: 1)
        }
        appendFrames(from: planes, start: start, count: count)
    }

    private func appendSilence(_ frames: Int) {
        var remaining = frames
        while remaining > 0 {
            if staging.frameLength == staging.frameCapacity { encodeStaging() }
            let space = Int(staging.frameCapacity - staging.frameLength)
            let n = min(space, remaining)
            let offset = Int(staging.frameLength)
            for ch in 0..<kind.channels {
                (staging.floatChannelData![ch] + offset).update(repeating: 0, count: n)
            }
            staging.frameLength += AVAudioFrameCount(n)
            remaining -= n
        }
    }

    private func appendFrames(from planes: UnsafePointer<UnsafeMutablePointer<Float>>, start: Int, count: Int) {
        var copied = 0
        while copied < count {
            if staging.frameLength == staging.frameCapacity { encodeStaging() }
            let space = Int(staging.frameCapacity - staging.frameLength)
            let n = min(space, count - copied)
            let offset = Int(staging.frameLength)
            for ch in 0..<kind.channels {
                (staging.floatChannelData![ch] + offset).update(from: planes[ch] + start + copied, count: n)
            }
            staging.frameLength += AVAudioFrameCount(n)
            copied += n
        }
    }

    private func encodeStaging() {
        guard staging.frameLength > 0 else { return }
        do {
            try encoder.encode(staging) { packet in self.appendPacket(packet) }
        } catch {
            encoderFailed = true
        }
        staging.frameLength = 0
    }

    private func appendPacket(_ packet: UnsafeRawBufferPointer) {
        packetData.append(contentsOf: packet)
        packetSizes.append(UInt32(packet.count))
        totalPackets += 1
    }

    @discardableResult
    func flushStaging(pipeline: SourcePipeline) -> Bool {
        encodeStaging()
        return !encoderFailed
    }

    func finish(pipeline: SourcePipeline) {
        encodeStaging()
        do {
            try encoder.finish { packet in self.appendPacket(packet) }
        } catch {
            encoderFailed = true
        }
    }

    func takeSegmentIfFull(codecDelay: Int) -> Segment? {
        guard packetSizes.count >= AudioConstants.packetsPerSegment else { return nil }
        return takeSegment(codecDelay: codecDelay, partial: false, limit: AudioConstants.packetsPerSegment)
    }

    func takeSegment(codecDelay: Int, partial: Bool, limit: Int? = nil) -> Segment? {
        guard let anchorHost, !packetSizes.isEmpty else { return nil }
        let count = min(limit ?? packetSizes.count, packetSizes.count)
        let sizes = Array(packetSizes[0..<count])
        let bytes = sizes.reduce(0) { $0 + Int($1) }
        let data = packetData.prefix(bytes)
        let segment = Segment(source: kind, runID: runID, runAnchorHost: anchorHost,
                              firstPacket: segmentFirstPacket, packetSizes: sizes,
                              codecDelay: codecDelay, magicCookie: encoder.magicCookie,
                              store: PacketStore(data: Data(data)), isPartial: partial)
        packetSizes.removeFirst(count)
        packetData = Data(packetData.dropFirst(bytes))
        packetData.reserveCapacity(kind.bitRate / 8 * Int(AudioConstants.segmentSeconds) + 16_384)
        segmentFirstPacket += Int64(count)
        return segment
    }

    /// A copy of the packets of the segment being built (not removed).
    func partialSegment(codecDelay: Int) -> Segment? {
        guard let anchorHost, !packetSizes.isEmpty else { return nil }
        return Segment(source: kind, runID: runID, runAnchorHost: anchorHost,
                       firstPacket: segmentFirstPacket, packetSizes: packetSizes,
                       codecDelay: codecDelay, magicCookie: encoder.magicCookie,
                       store: PacketStore(data: packetData), isPartial: true)
    }
}
