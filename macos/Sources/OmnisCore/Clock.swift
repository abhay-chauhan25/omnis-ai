import Foundation

/// Timers and alarms in Apple's Clock app.
///
/// The Clock app cannot be asked directly by another program, but the Shortcuts app can start its
/// timers and make its alarms. So OMNIS runs one of two shortcuts of the user's, named below, and
/// hands it a single value: a number of minutes, or a time of day. Nothing a model writes reaches
/// the command line except that one checked value, and it travels in a file, not as an argument.
public final class ClockTools: AssistantTools, Sendable {
    public static let timerShortcut = "OMNIS Timer"
    public static let alarmShortcut = "OMNIS Alarm"
    public let service = "clock"
    public let toolNames: Set<String> = ["clock_timer", "clock_alarm"]
    /// A timer or an alarm reads nothing of the user's.
    public let holdsPersonalData = false
    private let shortcuts: URL
    private let runner: CommandRunner
    private let scratch: URL

    public init(shortcuts: URL = URL(fileURLWithPath: "/usr/bin/shortcuts"), scratch: URL = FileManager.default.temporaryDirectory,
                run: @escaping CommandRunner = Commands.system) {
        self.shortcuts = shortcuts
        self.scratch = scratch
        self.runner = run
    }

    /// Whole minutes from what a model gave: "25", "25 minutes", "1 hour 30 minutes", "2h30m", "120 seconds".
    /// Nil unless every part is understood and it comes to a whole number of minutes from 1 to 1,440.
    public static func minutes(_ text: String) -> Int? {
        let lowered = text.lowercased().replacingOccurrences(of: " and ", with: " ").replacingOccurrences(of: ",", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !lowered.isEmpty, lowered.count <= 40 else { return nil }
        if let bare = Int(lowered) { return (1...1_440).contains(bare) ? bare : nil }
        guard let part = try? NSRegularExpression(pattern: #"\s*(\d{1,4}(?:\.\d)?)\s*(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z])"#) else { return nil }
        var seconds = 0.0
        var position = 0
        let whole = lowered as NSString
        while position < whole.length {
            guard let match = part.firstMatch(in: lowered, options: [.anchored], range: NSRange(location: position, length: whole.length - position)),
                  let number = Double(whole.substring(with: match.range(at: 1))) else { return nil }
            let unit = whole.substring(with: match.range(at: 2))
            seconds += number * (unit.hasPrefix("h") ? 3_600 : unit.hasPrefix("m") ? 60 : 1)
            position = match.range.location + match.range.length
        }
        // The Clock shortcut is handed whole minutes, so nothing is rounded behind the user's back.
        guard seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 else { return nil }
        let minutes = Int(seconds / 60)
        return (1...1_440).contains(minutes) ? minutes : nil
    }

    /// A time of day as hour and minute, from "7:30", "07:30", "7:30 pm", "7pm", "19:05". Nil if it is not one.
    static func time(_ text: String) -> (hour: Int, minute: Int)? {
        let lowered = text.lowercased().replacingOccurrences(of: ".", with: "").trimmingCharacters(in: .whitespaces)
        guard let match = lowered.range(of: #"^(\d{1,2})(:(\d{2}))?\s*(am|pm)?$"#, options: .regularExpression), match == lowered.startIndex..<lowered.endIndex else { return nil }
        let half = lowered.hasSuffix("am") ? "am" : lowered.hasSuffix("pm") ? "pm" : ""
        let digits = lowered.replacingOccurrences(of: half.isEmpty ? "\u{0}" : half, with: "").trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard var hour = Int(digits[0]) else { return nil }
        let minute = digits.count > 1 ? Int(digits[1]) ?? -1 : 0
        guard (0...59).contains(minute) else { return nil }
        if half.isEmpty { guard (0...23).contains(hour) else { return nil } } else {
            guard (1...12).contains(hour) else { return nil }
            if half == "pm", hour < 12 { hour += 12 }
            if half == "am", hour == 12 { hour = 0 }
        }
        return (hour, minute)
    }

    /// "7:30 AM", the way the Clock app's own alarms read.
    static func spoken(hour: Int, minute: Int) -> String {
        String(format: "%d:%02d %@", hour % 12 == 0 ? 12 : hour % 12, minute, hour < 12 ? "AM" : "PM")
    }

    static func length(_ minutes: Int) -> String {
        let hours = minutes / 60, rest = minutes % 60
        let h = hours == 0 ? nil : "\(hours) hour\(hours == 1 ? "" : "s")"
        let m = rest == 0 ? nil : "\(rest) minute\(rest == 1 ? "" : "s")"
        return [h, m].compactMap { $0 }.joined(separator: " ")
    }

    static func setUpHint(_ shortcut: String, action: String) -> String {
        "that is not set up. Tell the user: in the Shortcuts app, make a shortcut named \"\(shortcut)\" with the one action "
            + "\"\(action)\", and put Shortcut Input where the action asks for the \(shortcut == timerShortcut ? "number of minutes" : "time"), then ask again"
    }

    private func runShortcut(_ name: String, input: String, action: String) async throws {
        let file = scratch.appendingPathComponent("omnis-clock-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try input.write(to: file, atomically: true, encoding: .utf8) } catch { throw ToolRefusal("the Clock app could not be reached just now") }
        let result = await runner(shortcuts, ["run", name, "--input-path", file.path], nil)
        guard result.status == 0 else {
            let said = result.output.lowercased()
            if said.contains("couldn\u{2019}t find") || said.contains("couldn't find") || said.contains("not found") || said.contains("no shortcut") {
                throw ToolRefusal(Self.setUpHint(name, action: action))
            }
            throw ToolRefusal("the Clock app did not take that just now")
        }
    }

    /// Starts a timer in the Clock app, for the dashboard's own focus timer: the user's click, not a model's request.
    public func startTimer(minutes: Int) async throws {
        guard (1...1_440).contains(minutes) else { throw ToolRefusal("a timer is between 1 minute and 24 hours") }
        try await runShortcut(Self.timerShortcut, input: String(minutes), action: "Start Timer")
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        switch tool {
        case "clock_timer":
            // Like opening an app: never from a chat that holds a file or an email, whose text could be what asks.
            guard access.opens else { throw ToolRefusal("timers are not started from a chat that holds a file or an email. The user can ask in a new chat") }
            guard let minutes = Self.minutes(arguments["length"] ?? "") else {
                throw ToolRefusal("say how long the timer is in whole minutes, between 1 minute and 24 hours, like \"25 minutes\" or \"1 hour 30 minutes\"")
            }
            try await runShortcut(Self.timerShortcut, input: String(minutes), action: "Start Timer")
            return .done(content: "A timer for \(Self.length(minutes)) is running in the Clock app.", note: "Started a \(Self.length(minutes)) timer")
        case "clock_alarm":
            guard let time = Self.time(arguments["time"] ?? "") else {
                throw ToolRefusal("say what time the alarm is for, like \"7:30 am\". If the user did not say morning or evening and it is not clear, ask")
            }
            let label = Self.spoken(hour: time.hour, minute: time.minute)
            return .proposal(ActionProposal(service: service, kind: "alarm", heading: "New alarm", title: label,
                                            rows: [ChangeRow("In", "the Clock app")], confirmLabel: "Set alarm",
                                            payload: ["action": "alarm", "time": label]))
        default:
            throw ToolRefusal("that is not something OMNIS can do with the Clock app")
        }
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        guard proposal.payload["action"] == "alarm", let wanted = proposal.payload["time"], let time = Self.time(wanted) else {
            throw ToolRefusal("there is no alarm to set")
        }
        let label = Self.spoken(hour: time.hour, minute: time.minute)
        try await runShortcut(Self.alarmShortcut, input: label, action: "Create Alarm")
        return "Alarm set for \(label)"
    }
}
