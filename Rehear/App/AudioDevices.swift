import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum CoreAudioError: LocalizedError {
    case status(OSStatus, String)
    case noDevice(String)

    var errorDescription: String? {
        switch self {
        case .status(let status, let what): return "\(what) (OSStatus \(status))"
        case .noDevice(let what): return what
        }
    }
}

/// Small typed wrappers around the Core Audio property API.
enum AudioDevices {
    static let aggregateUIDPrefix = "io.github.gaia-j.rehear.aggregate."

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       default value: T) throws -> T {
        var addr = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var result = value
        let status = withUnsafeMutableBytes(of: &result) { bytes in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, bytes.baseAddress!)
        }
        guard status == noErr else { throw CoreAudioError.status(status, "Leitura de propriedade de áudio") }
        return result
    }

    static func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func defaultOutputDevice() throws -> AudioDeviceID {
        let id: AudioDeviceID = try get(AudioObjectID(kAudioObjectSystemObject),
                                        kAudioHardwarePropertyDefaultOutputDevice,
                                        default: kAudioObjectUnknown)
        guard id != kAudioObjectUnknown else { throw CoreAudioError.noDevice("Nenhum dispositivo de saída") }
        return id
    }

    static func defaultInputDevice() -> AudioDeviceID? {
        let id: AudioDeviceID? = try? get(AudioObjectID(kAudioObjectSystemObject),
                                          kAudioHardwarePropertyDefaultInputDevice,
                                          default: kAudioObjectUnknown)
        return id == kAudioObjectUnknown ? nil : id
    }

    static func uid(of device: AudioDeviceID) -> String? {
        getString(device, kAudioDevicePropertyDeviceUID)
    }

    static func name(of device: AudioDeviceID) -> String? {
        getString(device, kAudioObjectPropertyName)
    }

    static func device(forUID uid: String) -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func allDevices() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
            return []
        }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
            return []
        }
        return devices
    }

    static func inputChannelCount(of device: AudioDeviceID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Physical and virtual input devices, excluding our own private aggregates.
    static func inputDevices() -> [AudioInputDevice] {
        allDevices().compactMap { id in
            guard inputChannelCount(of: id) > 0, let uid = uid(of: id),
                  !uid.hasPrefix(aggregateUIDPrefix) else { return nil }
            return AudioInputDevice(id: id, uid: uid, name: name(of: id) ?? uid)
        }
    }

    /// Core Audio process object of this app (used to exclude ourselves from the tap).
    static func currentProcessObject() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }
}

/// RAII wrapper for a Core Audio property listener block.
final class PropertyListener: @unchecked Sendable {
    private let object: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock
    private var installed = false

    init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        self.object = object
        self.addr = AudioDevices.address(selector, scope: scope)
        self.queue = queue
        self.block = { _, _ in handler() }
        installed = AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr
        if !installed { return nil }
    }

    func remove() {
        guard installed else { return }
        AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block)
        installed = false
    }

    deinit { remove() }
}
