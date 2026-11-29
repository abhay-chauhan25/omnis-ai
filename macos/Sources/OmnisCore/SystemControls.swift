import CoreGraphics
import Darwin
import Foundation

/// Controls of the Mac itself: sound, the display, locking, Wi-Fi, Bluetooth, and restarting.
///
/// Small things that are easily undone are done at once. Switching Wi-Fi off, restarting, shutting
/// down and logging out are previews the user confirms. None of it is done from a chat that holds a
/// file, an email or a web page, whose text could be what asks.
public final class SystemTools: AssistantTools, @unchecked Sendable {
    public let service = "system"
    public let toolNames: Set<String> = ["system_set", "system_power"]
    public let holdsPersonalData = false
    private let script: AppScript
    private let runner: CommandRunner
    private let native: Native

    /// The few things done by calling macOS directly. Replaced by stand-ins in tests.
    public struct Native: Sendable {
        public var brightness: @Sendable (Double) -> Bool
        public var lock: @Sendable () -> Bool
        public var bluetooth: @Sendable (Bool) -> Bool
        public init(brightness: @escaping @Sendable (Double) -> Bool, lock: @escaping @Sendable () -> Bool, bluetooth: @escaping @Sendable (Bool) -> Bool) {
            self.brightness = brightness
            self.lock = lock
            self.bluetooth = bluetooth
        }

        /// macOS offers no public way to do these three from an app, so its own libraries are asked by name.
        /// If Apple removes one, the control says it is not available and nothing else is affected.
        public static let system = Native(
            brightness: { level in
                typealias Set = @convention(c) (UInt32, Float) -> Int32
                guard let library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
                      let symbol = dlsym(library, "DisplayServicesSetBrightness") else { return false }
                return unsafeBitCast(symbol, to: Set.self)(CGMainDisplayID(), Float(level)) == 0
            },
            lock: {
                // It reports nothing back, so finding it is all that can be checked.
                typealias Lock = @convention(c) () -> Void
                guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
                      let symbol = dlsym(library, "SACLockScreenImmediate") else { return false }
                unsafeBitCast(symbol, to: Lock.self)()
                return true
            },
            bluetooth: { on in
                typealias Power = @convention(c) (Int32) -> Int32
                guard let library = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
                      let symbol = dlsym(library, "IOBluetoothPreferenceSetControllerPowerState") else { return false }
                _ = unsafeBitCast(symbol, to: Power.self)(on ? 1 : 0)
                return true
            })
    }

    public init(run: @escaping CommandRunner = Commands.system, native: Native = .system) {
        script = AppScript(app: "the system", runner: run)
        runner = run
        self.native = native
    }

    private static let volumeScript = "on run arguments\nset volume output volume ((item 1 of arguments) as integer)\nset volume without output muted\nreturn \"ok\"\nend run"
    private static let muteScript = "on run arguments\nif (item 1 of arguments) is \"on\" then\nset volume with output muted\nelse\nset volume without output muted\nend if\nreturn \"ok\"\nend run"
    private static let darkScript = "on run arguments\ntell application \"System Events\" to tell appearance preferences to set dark mode to ((item 1 of arguments) is \"on\")\nreturn \"ok\"\nend run"
    private static let powerScripts = [
        "restart": "tell application \"System Events\" to restart",
        "shut_down": "tell application \"System Events\" to shut down",
        "log_out": "tell application \"System Events\" to log out",
    ]

    /// A whole number from 0 to 100, from "40", "40%" or "40 percent".
    static func level(_ text: String) -> Int? {
        let digits = text.lowercased().replacingOccurrences(of: "percent", with: "").replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
        guard let number = Int(digits), (0...100).contains(number) else { return nil }
        return number
    }

    static func onOrOff(_ text: String) -> Bool? {
        switch text.lowercased().trimmingCharacters(in: .whitespaces) {
        case "on", "true", "yes", "dark": return true
        case "off", "false", "no", "light": return false
        default: return nil
        }
    }

    /// The name macOS gives the Wi-Fi device, such as "en0".
    private func wifiDevice() async -> String? {
        let listed = await runner(URL(fileURLWithPath: "/usr/sbin/networksetup"), ["-listallhardwareports"], nil)
        let lines = listed.output.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { $0.contains("Wi-Fi") }), index + 1 < lines.count,
              let device = lines[index + 1].components(separatedBy: ": ").last, device.hasPrefix("en"), device.count <= 5 else { return nil }
        return device
    }

    private func setWifi(_ on: Bool) async throws {
        guard let device = await wifiDevice() else { throw ToolRefusal("the Mac's Wi-Fi could not be found") }
        let result = await runner(URL(fileURLWithPath: "/usr/sbin/networksetup"), ["-setairportpower", device, on ? "on" : "off"], nil)
        guard result.status == 0 else { throw ToolRefusal("Wi-Fi could not be switched \(on ? "on" : "off")") }
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard access.opens else { throw ToolRefusal("the Mac's controls are not used from a chat that holds a file, an email or a web page. The user can ask in a new chat") }
        let value = arguments["value"] ?? ""
        switch tool {
        case "system_set":
            switch arguments["control"] ?? "" {
            case "volume":
                guard let level = Self.level(value) else { throw ToolRefusal("volume needs a number from 0 to 100") }
                _ = try await script.run(Self.volumeScript, [String(level)])
                return .done(content: "The volume is at \(level).", note: "Set the volume")
            case "mute":
                guard let on = Self.onOrOff(value) else { throw ToolRefusal("mute needs on or off") }
                _ = try await script.run(Self.muteScript, [on ? "on" : "off"])
                return .done(content: on ? "Sound is muted." : "Sound is back on.", note: on ? "Muted the sound" : "Unmuted the sound")
            case "brightness":
                guard let level = Self.level(value) else { throw ToolRefusal("brightness needs a number from 0 to 100") }
                guard native.brightness(Double(level) / 100) else { throw ToolRefusal("the screen's brightness cannot be set from OMNIS on this Mac or this display") }
                return .done(content: "The screen is at \(level) percent.", note: "Set the brightness")
            case "dark_mode":
                guard let on = Self.onOrOff(value) else { throw ToolRefusal("dark mode needs on or off") }
                _ = try await script.run(Self.darkScript, [on ? "on" : "off"])
                return .done(content: "The Mac is in \(on ? "dark" : "light") mode.", note: "Changed the appearance")
            case "bluetooth":
                guard let on = Self.onOrOff(value) else { throw ToolRefusal("Bluetooth needs on or off") }
                guard native.bluetooth(on) else { throw ToolRefusal("Bluetooth cannot be switched from OMNIS on this Mac") }
                return .done(content: "Bluetooth is switching \(on ? "on" : "off").", note: "Switched Bluetooth \(on ? "on" : "off")")
            case "wifi":
                guard let on = Self.onOrOff(value) else { throw ToolRefusal("Wi-Fi needs on or off") }
                if on {
                    try await setWifi(true)
                    return .done(content: "Wi-Fi is switching on.", note: "Switched Wi-Fi on")
                }
                // Off takes Claude away with it, so it is the user's click that does it.
                return .proposal(ActionProposal(service: service, kind: "wifi_off", heading: "Switch Wi-Fi off", title: "Wi-Fi",
                                                rows: [ChangeRow("Note", "Claude cannot be reached until Wi-Fi is back on")],
                                                warning: nil, confirmLabel: "Switch off", payload: ["action": "wifi_off"]))
            case "lock":
                guard native.lock() else { throw ToolRefusal("the screen cannot be locked from OMNIS on this Mac") }
                return .done(content: "The screen is locked.", note: "Locked the screen")
            case "display_sleep":
                let result = await runner(URL(fileURLWithPath: "/usr/bin/pmset"), ["displaysleepnow"], nil)
                guard result.status == 0 else { throw ToolRefusal("the display would not go to sleep") }
                return .done(content: "The display is going to sleep.", note: "Put the display to sleep")
            case "screen_saver":
                let result = await runner(URL(fileURLWithPath: "/usr/bin/open"), ["-a", "ScreenSaverEngine"], nil)
                guard result.status == 0 else { throw ToolRefusal("the screen saver would not start") }
                return .done(content: "The screen saver is starting.", note: "Started the screen saver")
            default:
                throw ToolRefusal("that is not one of the Mac's controls OMNIS has. They are: volume, mute, brightness, dark_mode, bluetooth, wifi, lock, display_sleep, screen_saver")
            }
        case "system_power":
            let action = arguments["action"] ?? ""
            let names = ["restart": "Restart the Mac", "shut_down": "Shut the Mac down", "log_out": "Log out"]
            guard let heading = names[action] else { throw ToolRefusal("that needs to be one of: restart, shut_down, log_out") }
            return .proposal(ActionProposal(service: service, kind: action, heading: heading, title: "This Mac",
                                            warning: "Anything not saved in other apps could be lost.", confirmLabel: heading.components(separatedBy: " ").first ?? "Do it",
                                            destructive: true, payload: ["action": action]))
        default:
            throw ToolRefusal("that is not something OMNIS can do with the Mac's controls")
        }
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        let action = proposal.payload["action"] ?? ""
        if action == "wifi_off" {
            try await setWifi(false)
            return "Wi-Fi switched off"
        }
        guard let text = Self.powerScripts[action] else { throw ToolRefusal("there is nothing to do") }
        _ = try await script.run(text)
        return action == "restart" ? "Restarting" : action == "shut_down" ? "Shutting down" : "Logging out"
    }
}

