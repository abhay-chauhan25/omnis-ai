import CoreAudio
import Foundation

/// Listening through the Mac's own microphone while Bluetooth headphones are connected.
///
/// Bluetooth headphones can play in full quality or carry a microphone, not both: the moment any
/// program uses their microphone they drop to call quality. So while OMNIS listens, the Mac's
/// input is pointed at its own microphone, and put back when OMNIS stops. This is the same switch
/// as System Settings > Sound > Input, and other apps see it too while it lasts.
final class MacMicrophone {
    static let key = "OMNISUseMacMicrophone"
    static var wanted: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    /// The input that was in use before OMNIS changed it, to go back to.
    private var before: AudioDeviceID?
    private var chosen: AudioDeviceID?

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultInput() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var where_ = address(kAudioHardwarePropertyDefaultInputDevice)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    static func transport(_ device: AudioDeviceID) -> UInt32 {
        var kind = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var where_ = address(kAudioDevicePropertyTransportType)
        return AudioObjectGetPropertyData(device, &where_, 0, nil, &size, &kind) == noErr ? kind : 0
    }

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        var size = UInt32(0)
        var where_ = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        return AudioObjectGetPropertyDataSize(device, &where_, 0, nil, &size) == noErr && size > 0
    }

    static func builtInMicrophone() -> AudioDeviceID? {
        var size = UInt32(0)
        var where_ = address(kAudioHardwarePropertyDevices)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) }
    }

    @discardableResult
    private static func setDefaultInput(_ device: AudioDeviceID) -> Bool {
        var value = device
        var where_ = address(kAudioHardwarePropertyDefaultInputDevice)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }

    /// True if the kind of device is one that loses quality when its microphone is used.
    static func isBluetooth(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func name(_ device: AudioDeviceID) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var where_ = address(kAudioDevicePropertyDeviceUID)
        guard AudioObjectGetPropertyData(device, &where_, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func device(named wanted: String) -> AudioDeviceID? {
        var size = UInt32(0)
        var where_ = address(kAudioHardwarePropertyDevices)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { name($0) == wanted }
    }

    /// Where the input to go back to is noted, in case OMNIS is stopped before it can put it back.
    static let beforeKey = "OMNISInputBeforeMacMicrophone"
    private var switches: [Date] = []

    /// Called once when OMNIS opens: if it was stopped last time while the input was changed, the input is put back.
    static func recover() {
        let defaults = UserDefaults.standard
        guard let wanted = defaults.string(forKey: beforeKey) else { return }
        defaults.removeObject(forKey: beforeKey)
        guard let old = device(named: wanted), let current = defaultInput(), transport(current) == kAudioDeviceTransportTypeBuiltIn else { return }
        setDefaultInput(old)
    }

    /// Called before the microphone is opened. Returns true if the Mac's own microphone was put in place.
    @discardableResult
    func prepare() -> Bool {
        guard Self.wanted, let current = Self.defaultInput(), Self.isBluetooth(Self.transport(current)),
              let own = Self.builtInMicrophone(), own != current else { return false }
        // If something keeps changing the input back, OMNIS gives up rather than fight over it.
        let now = Date()
        switches = switches.filter { now.timeIntervalSince($0) < 20 }
        guard switches.count < 3, Self.setDefaultInput(own) else { return false }
        switches.append(now)
        // The first input changed away from is the one to go back to, however often listening restarts.
        if before == nil {
            before = current
            UserDefaults.standard.set(Self.name(current), forKey: Self.beforeKey)
        }
        chosen = own
        return true
    }

    /// Called when OMNIS stops listening. The input goes back, unless the user has since chosen another themselves.
    func restore() {
        defer { before = nil; chosen = nil; UserDefaults.standard.removeObject(forKey: Self.beforeKey) }
        guard let before, let chosen, Self.defaultInput() == chosen else { return }
        // Still connected? A device that has gone has no kind.
        guard Self.transport(before) != 0 else { return }
        Self.setDefaultInput(before)
    }
}
