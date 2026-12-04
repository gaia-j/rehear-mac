import AppKit
import Carbon.HIToolbox

enum HotKeyAction: String, CaseIterable, Codable, Sendable, Identifiable {
    case save30
    case save60
    case save300
    case saveAll
    case toggleCapture

    var id: String { rawValue }

    var title: String {
        switch self {
        case .save30: return "Salvar últimos 30 s"
        case .save60: return "Salvar último 1 min"
        case .save300: return "Salvar últimos 5 min"
        case .saveAll: return "Salvar todo o buffer"
        case .toggleCapture: return "Pausar / retomar captura"
        }
    }

    var exportRange: ExportRange? {
        switch self {
        case .save30: return .last(seconds: 30)
        case .save60: return .last(seconds: 60)
        case .save300: return .last(seconds: 300)
        case .saveAll: return .all
        case .toggleCapture: return nil
        }
    }

    var carbonID: UInt32 { UInt32(Self.allCases.firstIndex(of: self)! + 1) }
}

/// A key plus Carbon modifier mask.
struct KeyCombo: Codable, Hashable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32
    var keyLabel: String

    static let defaults: [HotKeyAction: KeyCombo] = {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        return [
            .save30: KeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: mods, keyLabel: "1"),
            .save60: KeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: mods, keyLabel: "2"),
            .save300: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: mods, keyLabel: "3"),
            .saveAll: KeyCombo(keyCode: UInt32(kVK_ANSI_0), modifiers: mods, keyLabel: "0"),
        ]
    }()

    var displayString: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + keyLabel
    }

    /// Builds a combo from a key-down event; requires ⌘, ⌃ or ⌥.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        guard mods & UInt32(cmdKey | optionKey | controlKey) != 0 else { return nil }
        self.keyCode = UInt32(event.keyCode)
        self.modifiers = mods
        self.keyLabel = KeyCombo.label(for: event)
    }

    init(keyCode: UInt32, modifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    private static func label(for event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Espaço"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1...kVK_F20:
            let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                         kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
            if let index = fKeys.firstIndex(of: Int(event.keyCode)) { return "F\(index + 1)" }
            return "F?"
        default:
            return (event.charactersIgnoringModifiers ?? "?").uppercased()
        }
    }
}

/// System-wide shortcuts through Carbon `RegisterEventHotKey`, which needs no
/// Accessibility or Input Monitoring permission.
@MainActor
final class HotKeyManager {
    static let shared = HotKeyManager()

    private var references: [HotKeyAction: EventHotKeyRef] = [:]
    private var handler: ((HotKeyAction) -> Void)?
    private var eventHandler: EventHandlerRef?
    private var bindings: [HotKeyAction: KeyCombo] = [:]
    private(set) var failed: Set<HotKeyAction> = []
    private var suspended = false

    private init() {}

    func configure(bindings: [HotKeyAction: KeyCombo], handler: @escaping (HotKeyAction) -> Void) {
        self.handler = handler
        self.bindings = bindings
        installEventHandlerIfNeeded()
        if !suspended { registerAll() }
    }

    /// Temporarily releases every shortcut (while recording a new one).
    func suspend() {
        suspended = true
        unregisterAll()
    }

    func resume() {
        suspended = false
        registerAll()
    }

    private func registerAll() {
        unregisterAll()
        failed = []
        for (action, combo) in bindings {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4152_5059), id: action.carbonID) // 'ARPY'
            let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, id, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                references[action] = ref
            } else {
                failed.insert(action)
                Log.app.error("hotkey \(action.rawValue, privacy: .public) unavailable (\(status))")
            }
        }
    }

    private func unregisterAll() {
        for ref in references.values { UnregisterEventHotKey(ref) }
        references.removeAll()
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr else { return status }
            let id = hotKeyID.id
            // Carbon delivers hot key events on the main thread.
            MainActor.assumeIsolated {
                HotKeyManager.shared.fire(carbonID: id)
            }
            return noErr
        }, 1, &eventType, nil, &eventHandler)
    }

    private func fire(carbonID: UInt32) {
        guard let action = HotKeyAction.allCases.first(where: { $0.carbonID == carbonID }) else { return }
        handler?(action)
    }
}
