import Foundation

/// Temporary storage for disk-backed segments.
///
/// Every launch uses a fresh `Sessions/<uuid>` folder inside the app's Caches
/// directory; folders left behind by previous sessions (crash, force quit) are
/// removed at startup.
struct SessionStorage: Sendable {
    let root: URL
    let current: URL

    static func make(fileManager: FileManager = .default) -> SessionStorage {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "AudioReplay"
        let root = caches.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("Sessions", isDirectory: true)
        return make(root: root, fileManager: fileManager)
    }

    static func make(root: URL, fileManager: FileManager = .default) -> SessionStorage {
        let current = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? fileManager.createDirectory(at: current, withIntermediateDirectories: true)
        return SessionStorage(root: root, current: current)
    }

    /// Deletes every session folder except the current one. Returns the number removed.
    @discardableResult
    func removeStaleSessions(fileManager: FileManager = .default) -> Int {
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for item in items where item.standardizedFileURL != current.standardizedFileURL {
            if (try? fileManager.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Removes the current session folder (on quit).
    func removeCurrent(fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: current)
    }

    func directory(for kind: SourceKind) -> URL {
        current.appendingPathComponent(kind.id, isDirectory: true)
    }
}
