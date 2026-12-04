import Foundation
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var onChange: (() -> Void)?

    var captureEnabled: Bool { didSet { save() } }
    var captureSystem: Bool { didSet { save() } }
    var captureMicrophone: Bool { didSet { save() } }
    /// `nil` follows the system default input.
    var microphoneUID: String? { didSet { save() } }
    var bufferSeconds: Double { didSet { save() } }
    var storageMode: StorageMode { didSet { save() } }
    var systemGain: Double { didSet { save() } }
    var microphoneGain: Double { didSet { save() } }
    var exportFormat: ExportFormat { didSet { save() } }
    var exportContent: ExportContent { didSet { save() } }
    var exportFolderPath: String { didSet { save() } }
    var revealAfterExport: Bool { didSet { save() } }
    var hotKeys: [HotKeyAction: KeyCombo] { didSet { save() } }

    static let defaultFolder: URL = {
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return music.appendingPathComponent("rehear", isDirectory: true)
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        captureEnabled = defaults.object(forKey: Key.captureEnabled) as? Bool ?? true
        captureSystem = defaults.object(forKey: Key.captureSystem) as? Bool ?? true
        captureMicrophone = defaults.object(forKey: Key.captureMicrophone) as? Bool ?? true
        microphoneUID = defaults.string(forKey: Key.microphoneUID)
        let seconds = defaults.object(forKey: Key.bufferSeconds) as? Double ?? 5 * 60
        bufferSeconds = min(max(seconds, AudioConstants.minimumBufferSeconds), AudioConstants.maximumBufferSeconds)
        storageMode = defaults.string(forKey: Key.storageMode).flatMap(StorageMode.init(rawValue:)) ?? .automatic
        systemGain = defaults.object(forKey: Key.systemGain) as? Double ?? 1
        microphoneGain = defaults.object(forKey: Key.microphoneGain) as? Double ?? 1
        exportFormat = defaults.string(forKey: Key.exportFormat).flatMap(ExportFormat.init(rawValue:)) ?? .m4a
        exportContent = defaults.string(forKey: Key.exportContent).flatMap(ExportContent.init(rawValue:)) ?? .mixed
        exportFolderPath = defaults.string(forKey: Key.exportFolder) ?? Self.defaultFolder.path
        revealAfterExport = defaults.object(forKey: Key.revealAfterExport) as? Bool ?? false
        if let data = defaults.data(forKey: Key.hotKeys),
           let decoded = try? JSONDecoder().decode([HotKeyAction: KeyCombo].self, from: data) {
            hotKeys = decoded
        } else {
            hotKeys = KeyCombo.defaults
        }
    }

    var exportFolder: URL { URL(fileURLWithPath: exportFolderPath, isDirectory: true) }

    var captureConfiguration: CaptureConfiguration {
        CaptureConfiguration(enabled: captureEnabled, captureSystem: captureSystem,
                             captureMicrophone: captureMicrophone, microphoneUID: microphoneUID,
                             bufferSeconds: bufferSeconds, storageMode: storageMode)
    }

    private func save() {
        defaults.set(captureEnabled, forKey: Key.captureEnabled)
        defaults.set(captureSystem, forKey: Key.captureSystem)
        defaults.set(captureMicrophone, forKey: Key.captureMicrophone)
        defaults.set(microphoneUID, forKey: Key.microphoneUID)
        defaults.set(bufferSeconds, forKey: Key.bufferSeconds)
        defaults.set(storageMode.rawValue, forKey: Key.storageMode)
        defaults.set(systemGain, forKey: Key.systemGain)
        defaults.set(microphoneGain, forKey: Key.microphoneGain)
        defaults.set(exportFormat.rawValue, forKey: Key.exportFormat)
        defaults.set(exportContent.rawValue, forKey: Key.exportContent)
        defaults.set(exportFolderPath, forKey: Key.exportFolder)
        defaults.set(revealAfterExport, forKey: Key.revealAfterExport)
        defaults.set(try? JSONEncoder().encode(hotKeys), forKey: Key.hotKeys)
        onChange?()
    }

    private enum Key {
        static let captureEnabled = "captureEnabled"
        static let captureSystem = "captureSystem"
        static let captureMicrophone = "captureMicrophone"
        static let microphoneUID = "microphoneUID"
        static let bufferSeconds = "bufferSeconds"
        static let storageMode = "storageMode"
        static let systemGain = "systemGain"
        static let microphoneGain = "microphoneGain"
        static let exportFormat = "exportFormat"
        static let exportContent = "exportContent"
        static let exportFolder = "exportFolder"
        static let revealAfterExport = "revealAfterExport"
        static let hotKeys = "hotKeys"
    }
}

enum Format {
    /// "4:05" / "1:02:03".
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "30 s" / "5 min" / "1 h".
    static func bufferLength(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) s" }
        if seconds >= 3600 { return "60 min" }
        let minutes = seconds / 60
        return minutes == minutes.rounded() ? "\(Int(minutes)) min" : String(format: "%.1f min", minutes)
    }

    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .memory)
    }
}
