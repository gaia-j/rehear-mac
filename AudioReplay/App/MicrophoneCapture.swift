import AVFoundation
import CoreAudio

/// Captures a microphone with AVAudioEngine. The tap block only copies samples into
/// the lock-free ring; resampling and encoding happen on the pipeline queue.
final class MicrophoneCapture: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var ring: AudioRingBuffer?
    private var configurationObserver: NSObjectProtocol?
    private let planes = UnsafeMutablePointer<UnsafePointer<Float>?>.allocate(capacity: RealtimeContext.maxPlanes)
    private(set) var isRunning = false
    private(set) var activeDeviceUID: String?

    deinit {
        planes.deallocate()
    }

    /// - Parameters:
    ///   - deviceUID: preferred input device; `nil` or a missing device uses the system default.
    ///   - onConfigurationChange: called when the engine's I/O configuration changes
    ///     (device removed, sample rate change...).
    func start(deviceUID: String?, pipeline: SourcePipeline,
               onConfigurationChange: @escaping @Sendable () -> Void) throws {
        stop(pipeline: pipeline)

        let engine = AVAudioEngine()
        let input = engine.inputNode

        var selectedUID: String?
        if let deviceUID, let device = AudioDevices.device(forUID: deviceUID) {
            do {
                try input.auAudioUnit.setDeviceID(device)
                selectedUID = deviceUID
            } catch {
                Log.capture.error("cannot select mic \(deviceUID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if selectedUID == nil, let device = AudioDevices.defaultInputDevice() {
            selectedUID = AudioDevices.uid(of: device)
        }

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CoreAudioError.noDevice("Nenhum microfone disponível")
        }

        guard let ring = pipeline.beginRun(sampleRate: format.sampleRate,
                                           latencySeconds: input.presentationLatency) else {
            throw CoreAudioError.noDevice("Falha ao iniciar o pipeline do microfone")
        }
        self.ring = ring
        let context = RealtimeContext(ring: ring.raw, planes: planes, outChannels: 1, sampleRate: format.sampleRate)

        // ~100 ms buffers: fewer wake-ups than the default.
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format) { buffer, when in
            MicrophoneCapture.handle(buffer: buffer, when: when, context: context)
        }

        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            onConfigurationChange()
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.engine = engine
            stop(pipeline: pipeline)
            throw error
        }
        self.engine = engine
        activeDeviceUID = selectedUID
        isRunning = true
        Log.capture.info("mic capture started at \(format.sampleRate) Hz, \(format.channelCount) ch")
    }

    func stop(pipeline: SourcePipeline) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        if ring != nil {
            pipeline.endRun()
            ring = nil
        }
        isRunning = false
        activeDeviceUID = nil
    }

    private static func handle(buffer: AVAudioPCMBuffer, when: AVAudioTime, context: RealtimeContext) {
        let frames = buffer.frameLength
        guard frames > 0, let data = buffer.floatChannelData else { return }
        let channels = Int(buffer.format.channelCount)
        var planeCount: UInt32
        var stride: UInt32 = 1
        if buffer.format.isInterleaved {
            let base = data[0]
            let used = min(channels, 2)
            for ch in 0..<used { context.planes[ch] = UnsafePointer(base + ch) }
            planeCount = UInt32(used)
            stride = UInt32(channels)
        } else {
            let used = min(channels, RealtimeContext.maxPlanes)
            for ch in 0..<used { context.planes[ch] = UnsafePointer(data[ch]) }
            planeCount = UInt32(used)
        }
        var flags: UInt32 = 0
        var host = when.isHostTimeValid ? when.hostTime : 0
        if host == 0 {
            // Estimate the capture time of the first frame.
            let seconds = Double(frames) / context.sampleRate
            host = HostClock.system.adding(seconds: -seconds, to: mach_absolute_time())
            flags |= UInt32(ARRecordFlagHostTimeEstimated)
        }
        _ = ar_ring_write(context.ring, host, context.sampleRate, frames,
                          context.planes, planeCount, stride, context.outChannels, flags)
    }
}
