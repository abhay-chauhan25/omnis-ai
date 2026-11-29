import Foundation

/// The weather where the user is, from Apple's Weather.
///
/// The Weather app cannot be asked directly, and Apple's weather service for apps needs a paid
/// developer account. The Shortcuts app can read the same weather, so OMNIS runs one shortcut of
/// the user's, named below, and reads what it gives back. OMNIS itself never learns the location:
/// Shortcuts works that out, and only the words of the weather come back.
public final class WeatherTools: AssistantTools, Sendable {
    public static let shortcutName = "OMNIS Weather"
    public let service = "weather"
    public let toolNames: Set<String> = ["weather_now"]
    /// The weather outside is not the user's own information.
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

    /// What the shortcut gave back, tidied: a few lines at most, and not long.
    static func tidy(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { CalendarFormatter.clean(String($0)) }.filter { !$0.isEmpty }
        return String(lines.prefix(12).joined(separator: "\n").prefix(800))
    }

    public static let setUpHint = "the weather is not set up. Tell the user: in the Shortcuts app, make a shortcut named "
        + "\"\(shortcutName)\" with the one action \"Get Current Weather\", then ask again"

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard tool == "weather_now" else { throw ToolRefusal("that is not something OMNIS can do with the weather") }
        let file = scratch.appendingPathComponent("omnis-weather-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let result = await runner(shortcuts, ["run", Self.shortcutName, "--output-path", file.path, "--output-type", "public.plain-text"], nil)
        guard result.status == 0 else {
            let said = result.output.lowercased()
            if said.contains("couldn\u{2019}t find") || said.contains("couldn't find") || said.contains("not found") || said.contains("no shortcut") {
                throw ToolRefusal(Self.setUpHint)
            }
            throw ToolRefusal("the weather could not be read just now")
        }
        let text = Self.tidy((try? String(contentsOf: file, encoding: .utf8)) ?? result.output)
        guard !text.isEmpty else { throw ToolRefusal("the weather shortcut gave nothing back. It needs the action \"Get Current Weather\" as its last step") }
        return .read(content: ToolArguments.fenced("The weather where the user is now, from Apple's Weather.", text), note: "Checked the weather")
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        throw ToolRefusal("OMNIS only reads the weather")
    }
}

/// The morning brief: one spoken summary of the day, asked for like any other question so that
/// every rule about calendars, email and previews applies to it unchanged.
public enum MorningBrief {
    /// What is asked on the user's behalf. It is shown in the chat as their question.
    public static let request = "Give me my morning brief: what is on my calendar today, which reminders are due or overdue, "
        + "what has come into my inbox since yesterday morning (one sentence each, five at most, and say who each is from), "
        + "and the weather where I am. Start with the weather and the day's first event. Keep it under a minute when read aloud, "
        + "and leave out anything that has nothing in it except to say so in a few words."

    /// True for the things people say to ask for it: "good morning", "morning brief", "brief me".
    public static func isAsked(_ said: String) -> Bool {
        let words = said.lowercased().split { !$0.isLetter }.map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return false }
        let line = words.joined(separator: " ")
        let polite = ["omnis", "please", "hey", "hi", "hello", "there", "my", "the", "me", "a", "give", "for", "today", "todays", "s"]
        let core = words.filter { !polite.contains($0) }.joined(separator: " ")
        if ["good morning", "morning", "morning brief", "morning briefing", "brief", "briefing", "daily brief", "daily briefing"].contains(core) {
            return true
        }
        return line == "brief me" || line == "brief me please"
    }
}
