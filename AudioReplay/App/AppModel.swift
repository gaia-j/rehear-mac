import AppKit
import AVFoundation
import Observation
import ServiceManagement

/// UI state and actions. Owns the capture controller.
@MainActor
@Observable
final class AppModel {
    let settings: AppSettings
    @ObservationIgnored let controller: CaptureController
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastSystemSignal = Date()
    @ObservationIgnored private var didShutdown = false

    private(set) var capture = CaptureSnapshot()
    private(set) var availableSeconds: Double = 0
    private(set) var systemLevel: Float = 0
    private(set) var microphoneLevel: Float = 0
    private(set) var systemSilentForLong = false
    private(set) var storedBytes = 0
    private(set) var isExporting = false
    private(set) var lastExportMessage: String?
    private(set) var lastExportFiles: [URL] = []
    private(set) var lastExportFailed = false
    private(set) var justSaved = false
    private(set) var inputDevices: [AudioInputDevice] = []
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var launchAtLoginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    private(set) var failedHotKeys: Set<HotKeyAction> = []
    /// True while the menu or settings are visible: status refreshes faster.
    @ObservationIgnored var isUIVisible = false

    init() {
        let storage = SessionStorage.make()
        let removed = storage.removeStaleSessions()
        if removed > 0 { Log.app.info("removed \(removed) stale session folder(s)") }

        let settings = AppSettings()
        self.settings = settings
        self.controller = CaptureController(storage: storage, configuration: settings.captureConfiguration)

        controller.onStateChange = { [weak self] in self?.refreshCaptureState() }
        settings.onChange = { [weak self] in self?.settingsChanged() }

        controller.apply(settings.captureConfiguration)
        configureHotKeys()
        observeWorkspace()
        refreshDevices()
        startStatusLoop()
    }

    // MARK: - Derived state

    var isCapturing: Bool { capture.system.isRunning || capture.microphone.isRunning }

    var hasProblem: Bool {
        switch (capture.system, capture.microphone) {
        case (.unavailable, _), (_, .unavailable), (_, .permissionDenied): return true
        default: return false
        }
    }

    /// SF Symbol for transient states; `nil` shows the rehear. monogram.
    var menuBarSymbol: String? {
        if justSaved { return "checkmark.circle.fill" }
        if isExporting { return "arrow.down.circle" }
        if !settings.captureEnabled { return "pause.circle" }
        if hasProblem { return "exclamationmark.triangle" }
        return nil
    }

    var menuBarText: String {
        settings.captureEnabled && isCapturing ? Format.duration(availableSeconds) : ""
    }

    // MARK: - Actions

    func save(_ range: ExportRange) {
        guard !isExporting else { return }
        isExporting = true
        lastExportFailed = false
        lastExportMessage = "Exportando \(range.displayName.lowercased())…"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let request = ExportRequest(range: range, format: settings.exportFormat, content: settings.exportContent,
                                    systemGain: Float(settings.systemGain), microphoneGain: Float(settings.microphoneGain),
                                    bufferSeconds: settings.bufferSeconds, destination: settings.exportFolder,
                                    baseName: "rehear \(formatter.string(from: Date()))")
        let reveal = settings.revealAfterExport
        controller.export(request) { [weak self] result in
            guard let self else { return }
            self.isExporting = false
            switch result {
            case .success(let export):
                self.lastExportFiles = export.files
                self.lastExportMessage = "Salvo \(Format.duration(export.duration)) — \(export.files.count) arquivo(s)"
                self.flashSaved()
                if reveal { NSWorkspace.shared.activateFileViewerSelecting(export.files) }
            case .failure(let error):
                self.lastExportFailed = true
                self.lastExportMessage = error.localizedDescription
                NSSound.beep()
            }
        }
    }

    func toggleCapture() {
        settings.captureEnabled.toggle()
    }

    func revealLastExport() {
        if lastExportFiles.isEmpty {
            try? FileManager.default.createDirectory(at: settings.exportFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(settings.exportFolder)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(lastExportFiles)
        }
    }

    func openExportFolder() {
        try? FileManager.default.createDirectory(at: settings.exportFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(settings.exportFolder)
    }

    func clearBuffer() {
        controller.clearBuffer()
        refreshStatus()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.app.error("login item: \(error.localizedDescription, privacy: .public)")
        }
        refreshLoginItem()
    }

    func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        launchAtLoginNeedsApproval = status == .requiresApproval
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func openPrivacySettings(_ pane: PrivacyPane) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestMicrophoneAccess() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in self.controller.refreshPermissions() }
            }
        } else {
            openPrivacySettings(.microphone)
        }
    }

    /// Called when the menu or settings appear.
    func uiDidAppear() {
        isUIVisible = true
        refreshDevices()
        refreshLoginItem()
        controller.refreshPermissions()
        refreshStatus()
    }

    func uiDidDisappear() {
        isUIVisible = false
    }

    func refreshDevices() {
        let devices = AudioDevices.inputDevices()
        if devices != inputDevices { inputDevices = devices }
    }

    func quit() {
        shutdown()
        NSApp.terminate(nil)
    }

    func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        statusTask?.cancel()
        controller.shutdown()
        controller.storage.removeCurrent()
    }

    // MARK: - Internals

    private func settingsChanged() {
        controller.apply(settings.captureConfiguration)
        configureHotKeys()
    }

    private func configureHotKeys() {
        HotKeyManager.shared.configure(bindings: settings.hotKeys) { [weak self] action in
            guard let self else { return }
            if let range = action.exportRange {
                self.save(range)
            } else {
                self.toggleCapture()
            }
        }
        failedHotKeys = HotKeyManager.shared.failed
    }

    private func flashSaved() {
        justSaved = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            self.justSaved = false
        }
    }

    private func refreshCaptureState() {
        let snapshot = controller.snapshot()
        if snapshot != capture { capture = snapshot }
        refreshStatus()
    }

    /// Adaptive status loop: 1 s while the buffer is filling or UI is visible,
    /// 5 s otherwise (the menu bar text does not change once the buffer is full).
    private func startStatusLoop() {
        statusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshStatus()
                let filling = self.availableSeconds < self.settings.bufferSeconds - 1
                let interval: Double = (self.isUIVisible || filling) ? 1 : 5
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(interval / 2))
            }
        }
    }

    private func refreshStatus() {
        let (system, microphone) = controller.pipelineStatuses()
        let latest = [system.latestHost, microphone.latestHost].compactMap { $0 }.max()
        let earliest = [system.earliestHost, microphone.earliestHost].compactMap { $0 }.min()
        var seconds: Double = 0
        if let latest, let earliest {
            seconds = min(settings.bufferSeconds, max(0, controller.clock.interval(latest, earliest)))
        }
        let rounded = seconds.rounded(.down)
        if rounded != availableSeconds { availableSeconds = rounded }

        let bytes = system.storedBytes + microphone.storedBytes
        if bytes != storedBytes { storedBytes = bytes }

        if isUIVisible {
            systemLevel = system.peakLevel
            microphoneLevel = microphone.peakLevel
        }
        if system.peakLevel > 0.0001 { lastSystemSignal = Date() }
        let silent = capture.system.isRunning && Date().timeIntervalSince(lastSystemSignal) > 120
        if silent != systemSilentForLong { systemSilentForLong = silent }
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller.suspend() }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controller.resume()
                self?.refreshDevices()
            }
        })
    }
}

enum PrivacyPane {
    case microphone
    case systemAudio

    var anchor: String {
        switch self {
        case .microphone: return "Privacy_Microphone"
        case .systemAudio: return "Privacy_AudioCapture"
        }
    }
}
