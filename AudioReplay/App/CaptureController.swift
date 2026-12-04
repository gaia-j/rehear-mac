import AVFoundation
import CoreAudio

enum SourceState: Equatable, Sendable {
    case off
    case starting
    case running
    case permissionDenied
    case unavailable(String)

    var isRunning: Bool { self == .running }
}

struct CaptureSnapshot: Equatable, Sendable {
    var system: SourceState = .off
    var microphone: SourceState = .off
    var systemStatus = PipelineStatus()
    var microphoneStatus = PipelineStatus()
    var activeMicrophoneUID: String?
}

struct CaptureConfiguration: Equatable, Sendable {
    var enabled = true
    var captureSystem = true
    var captureMicrophone = true
    var microphoneUID: String?
    var bufferSeconds: Double = 5 * 60
    var storageMode: StorageMode = .automatic
}

/// Owns both sources and their pipelines and reacts to system events.
///
/// All start/stop work happens on a serial control queue so that slow Core Audio calls
/// never block the UI; exports run on their own queue and only read immutable snapshots.
final class CaptureController: @unchecked Sendable {
    let clock = HostClock.system
    let storage: SessionStorage
    let systemPipeline: SourcePipeline
    let microphonePipeline: SourcePipeline

    private let control = DispatchQueue(label: "AudioReplay.control", qos: .userInitiated)
    private let exportQueue = DispatchQueue(label: "AudioReplay.export", qos: .utility)
    private let writerQueue = DispatchQueue(label: "AudioReplay.writer", qos: .utility)

    private let system = SystemAudioCapture()
    private let microphone = MicrophoneCapture()

    // Control-queue state.
    private var configuration = CaptureConfiguration()
    private var suspended = false
    private var systemState: SourceState = .off
    private var microphoneState: SourceState = .off
    private var systemListeners: [PropertyListener] = []
    private var restartSystemWork: DispatchWorkItem?
    private var restartMicWork: DispatchWorkItem?

    private let stateLock = NSLock()
    private var publishedState = CaptureSnapshot()

    /// Called on the main queue whenever a source state changes.
    var onStateChange: (@MainActor @Sendable () -> Void)?

    init(storage: SessionStorage, configuration: CaptureConfiguration) {
        self.storage = storage
        self.configuration = configuration
        systemPipeline = SourcePipeline(kind: .system, bufferSeconds: configuration.bufferSeconds,
                                        storageMode: configuration.storageMode,
                                        directory: storage.directory(for: .system), writerQueue: writerQueue)
        microphonePipeline = SourcePipeline(kind: .microphone, bufferSeconds: configuration.bufferSeconds,
                                            storageMode: configuration.storageMode,
                                            directory: storage.directory(for: .microphone), writerQueue: writerQueue)
        control.async { self.installSystemListeners() }
    }

    // MARK: - Public API (any thread)

    /// Never waits for the control queue (which can be blocked by a pending permission
    /// prompt inside Core Audio), so the UI stays responsive.
    func snapshot() -> CaptureSnapshot {
        var snapshot = stateLock.withLock { publishedState }
        snapshot.systemStatus = systemPipeline.status
        snapshot.microphoneStatus = microphonePipeline.status
        return snapshot
    }

    /// Cheap status read for the UI timer (does not touch the control queue).
    func pipelineStatuses() -> (system: PipelineStatus, microphone: PipelineStatus) {
        (systemPipeline.status, microphonePipeline.status)
    }

    func apply(_ newConfiguration: CaptureConfiguration) {
        control.async {
            let old = self.configuration
            self.configuration = newConfiguration
            if old.bufferSeconds != newConfiguration.bufferSeconds || old.storageMode != newConfiguration.storageMode {
                self.systemPipeline.configure(bufferSeconds: newConfiguration.bufferSeconds,
                                              storageMode: newConfiguration.storageMode)
                self.microphonePipeline.configure(bufferSeconds: newConfiguration.bufferSeconds,
                                                  storageMode: newConfiguration.storageMode)
            }
            let systemChanged = old.enabled != newConfiguration.enabled || old.captureSystem != newConfiguration.captureSystem
            let micChanged = old.enabled != newConfiguration.enabled
                || old.captureMicrophone != newConfiguration.captureMicrophone
                || old.microphoneUID != newConfiguration.microphoneUID
            if systemChanged || self.systemState == .off { self.reconcileSystem() }
            if micChanged || self.microphoneState == .off { self.reconcileMicrophone(force: micChanged) }
        }
    }

    /// Stops capture before sleep; the buffer is kept.
    func suspend() {
        control.async {
            self.suspended = true
            self.stopSystem(state: .off)
            self.stopMicrophone(state: .off)
        }
    }

    func resume() {
        control.asyncAfter(deadline: .now() + 1.5) {
            self.suspended = false
            self.reconcileSystem()
            self.reconcileMicrophone(force: true)
        }
    }

    /// Stops both sources. Bounded wait so quitting never hangs on a stuck device.
    func shutdown() {
        let done = DispatchSemaphore(value: 0)
        control.async {
            self.stopSystem(state: .off)
            self.stopMicrophone(state: .off)
            self.systemListeners.removeAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
        writerQueue.sync {}
    }

    /// Re-checks microphone authorization (permission can be revoked at any time).
    func refreshPermissions() {
        control.async { self.reconcileMicrophone(force: false) }
    }

    func clearBuffer() {
        systemPipeline.clear()
        microphonePipeline.clear()
    }

    /// Exports without interrupting capture. `completion` runs on the main queue.
    /// After a successful save, audio older than `postSaveOverlapSeconds` before the
    /// end of the saved clip is discarded, so the next save does not repeat it.
    func export(_ request: ExportRequest, completion: @escaping @MainActor @Sendable (Result<ExportResult, Error>) -> Void) {
        exportQueue.async {
            var request = request
            request.notBefore = max(self.systemPipeline.discardFloor, self.microphonePipeline.discardFloor)
            let result = Result {
                try Exporter.export(system: self.systemPipeline.snapshot(),
                                    microphone: self.microphonePipeline.snapshot(),
                                    request: request, clock: self.clock)
            }
            if case .success(let export) = result {
                let cutoff = self.clock.adding(seconds: -AudioConstants.postSaveOverlapSeconds, to: export.windowEnd)
                self.systemPipeline.discard(before: cutoff)
                self.microphonePipeline.discard(before: cutoff)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - System source

    private func reconcileSystem() {
        let wanted = configuration.enabled && configuration.captureSystem && !suspended
        if wanted && !system.isRunning {
            startSystem()
        } else if !wanted && system.isRunning {
            stopSystem(state: .off)
        } else if !wanted {
            setSystemState(.off)
        }
    }

    private func startSystem() {
        setSystemState(.starting)
        do {
            try system.start(pipeline: systemPipeline, listenerQueue: control) { [weak self] in
                self?.scheduleSystemRestart(reason: "tap format changed")
            }
            setSystemState(.running)
        } catch {
            Log.capture.error("system capture failed: \(error.localizedDescription, privacy: .public)")
            setSystemState(.unavailable(error.localizedDescription))
        }
    }

    private func stopSystem(state: SourceState) {
        system.stop(pipeline: systemPipeline)
        setSystemState(state)
    }

    private func scheduleSystemRestart(reason: String) {
        restartSystemWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Log.capture.info("restarting system capture: \(reason, privacy: .public)")
            if self.system.isRunning { self.system.stop(pipeline: self.systemPipeline) }
            self.reconcileSystem()
        }
        restartSystemWork = work
        control.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: - Microphone source

    private func reconcileMicrophone(force: Bool) {
        let wanted = configuration.enabled && configuration.captureMicrophone && !suspended
        guard wanted else {
            if microphone.isRunning { stopMicrophone(state: .off) } else { setMicrophoneState(.off) }
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            if force || !microphone.isRunning { startMicrophone() }
        case .notDetermined:
            setMicrophoneState(.starting)
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.control.async { self.reconcileMicrophone(force: true) }
            }
        case .denied, .restricted:
            if microphone.isRunning { microphone.stop(pipeline: microphonePipeline) }
            setMicrophoneState(.permissionDenied)
        @unknown default:
            setMicrophoneState(.permissionDenied)
        }
    }

    private func startMicrophone() {
        setMicrophoneState(.starting)
        do {
            try microphone.start(deviceUID: configuration.microphoneUID, pipeline: microphonePipeline) { [weak self] in
                self?.scheduleMicRestart(reason: "engine configuration changed")
            }
            setMicrophoneState(.running)
        } catch {
            Log.capture.error("mic capture failed: \(error.localizedDescription, privacy: .public)")
            setMicrophoneState(.unavailable(error.localizedDescription))
        }
    }

    private func stopMicrophone(state: SourceState) {
        microphone.stop(pipeline: microphonePipeline)
        setMicrophoneState(state)
    }

    private func scheduleMicRestart(reason: String) {
        restartMicWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Log.capture.info("restarting mic capture: \(reason, privacy: .public)")
            self.reconcileMicrophone(force: true)
        }
        restartMicWork = work
        control.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: - Device listeners

    private func installSystemListeners() {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let outputChanged = PropertyListener(object: systemObject, selector: kAudioHardwarePropertyDefaultOutputDevice,
                                             queue: control) { [weak self] in
            self?.scheduleSystemRestart(reason: "default output changed")
        }
        let inputChanged = PropertyListener(object: systemObject, selector: kAudioHardwarePropertyDefaultInputDevice,
                                            queue: control) { [weak self] in
            guard let self else { return }
            // Only relevant when following the system default microphone.
            if self.configuration.microphoneUID == nil { self.scheduleMicRestart(reason: "default input changed") }
        }
        let devicesChanged = PropertyListener(object: systemObject, selector: kAudioHardwarePropertyDevices,
                                              queue: control) { [weak self] in
            guard let self else { return }
            // The selected microphone came back, or the one in use disappeared.
            if let uid = self.configuration.microphoneUID {
                let present = AudioDevices.device(forUID: uid) != nil
                if present != (self.microphone.activeDeviceUID == uid) {
                    self.scheduleMicRestart(reason: "device list changed")
                }
            }
            self.notifyStateChange()
        }
        systemListeners = [outputChanged, inputChanged, devicesChanged].compactMap { $0 }
    }

    // MARK: - State

    private func setSystemState(_ state: SourceState) {
        guard systemState != state else { return }
        systemState = state
        notifyStateChange()
    }

    private func setMicrophoneState(_ state: SourceState) {
        guard microphoneState != state else { return }
        microphoneState = state
        notifyStateChange()
    }

    private func notifyStateChange() {
        let system = systemState, mic = microphoneState, uid = microphone.activeDeviceUID
        stateLock.withLock {
            publishedState.system = system
            publishedState.microphone = mic
            publishedState.activeMicrophoneUID = uid
        }
        guard let onStateChange else { return }
        DispatchQueue.main.async { onStateChange() }
    }
}
