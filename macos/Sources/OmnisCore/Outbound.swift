import Foundation

/// Everything OMNIS can send off this Mac, for the dashboard's "What leaves this Mac".
///
/// This is a list kept by hand beside the code that does the sending. Anything new that
/// reaches outside the Mac gets a row here in the same change.
public enum Outbound {
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        /// What is sent, in plain words.
        public let sends: String
        /// "on", "off", "not connected" and so on.
        public let state: String
        /// False when nothing can go this way right now.
        public let active: Bool
        /// How many times in the last week, where the log can tell. Nil where it cannot.
        public let uses: Int?
    }

    public struct Settings: Equatable, Sendable {
        public var claudeSetUp = true
        public var answeringOnThisMac = false
        public var offline = false
        public var webSearch = false
        public var spotifyConnected = false
        public var gitHub = false
        public var weather = true
        /// True while chats are answered by ChatGPT, and whether the Codex tool it goes through is installed.
        public var chatGPT = false
        public var codexInstalled = false
        /// The names of the tool servers the user has added.
        public var toolServers: [String] = []
        public init() {}
    }

    public static let days = 7

    public static func rows(_ settings: Settings, records: [AuditLog.Record], now: Date = Date()) -> [Row] {
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        let recent = records.filter { record in
            guard record.outcome == "ok", let time = DashboardData.date(record) else { return false }
            return time >= since && time <= now
        }
        func count(_ fits: (AuditLog.Record) -> Bool) -> Int { recent.filter(fits).count }
        let none = settings.offline ? "offline" : nil

        let claudeState = !settings.claudeSetUp ? "not set up" : none ?? (settings.answeringOnThisMac ? "off, answering on this Mac" : "on")
        var rows = [
            Row(id: "claude", name: "Claude",
                sends: "Your question, the chat so far, what you asked OMNIS to remember, files and pictures you attach or ask it to look at, and anything read for the answer: calendar, reminders, email, the weather, GitHub, contacts, notes, files in your folder, web pages in your browser, and where you are, plus the remembered lines and vault notes that match the question. Unread email also goes to it for the dashboard's Mail panel. A few minutes after a chat ends, your own words in it go to Claude to pick out things worth remembering; a chat kept on this Mac is read by the model on this Mac instead. \u{201C}Organise into notes\u{201D} sends the remembered list.",
                state: claudeState, active: claudeState == "on",
                uses: count { $0.action == "ask" && ($0.detail ?? "").contains("route claude") }),
            Row(id: "chatgpt", name: "ChatGPT",
                sends: "Only in chats you switch to ChatGPT: your question, the chat's earlier turns and files you attach, to OpenAI through its Codex tool on your ChatGPT plan. Nothing OMNIS remembers or reads for you. Not used in a chat that holds something personal.",
                state: !settings.codexInstalled ? "not installed" : none ?? (settings.chatGPT ? "on" : "off"),
                active: settings.codexInstalled && settings.chatGPT && !settings.offline,
                uses: count { $0.action == "ask" && ($0.detail ?? "").contains("route chatgpt") }),
            Row(id: "web", name: "Web search",
                sends: "The search words, to search engines, and the addresses of the pages that are read. Asked first in a chat that holds something personal.",
                state: none ?? (settings.webSearch ? "on" : "off"), active: settings.webSearch && !settings.offline,
                uses: count { $0.action == "web_search" }),
            Row(id: "spotify", name: "Spotify",
                sends: "The name of what you ask to play, to find it. The picture for the song that is playing is fetched from Spotify, connected or not.",
                state: settings.spotifyConnected ? (none ?? "connected") : "not connected", active: settings.spotifyConnected && !settings.offline,
                uses: nil),
            Row(id: "github", name: "GitHub",
                sends: "A request for your open pull requests and issues. A new project's name, only after you confirm it.",
                state: settings.gitHub ? (none ?? "on") : "not installed", active: settings.gitHub && !settings.offline,
                uses: nil),
            Row(id: "weather", name: "Weather",
                sends: "OMNIS sends nothing to get it: the Shortcuts app asks Apple for the weather where you are. Its words then go to Claude with the answer.",
                state: none ?? "when asked", active: settings.weather && !settings.offline,
                uses: count { $0.action == "service" && $0.detail == "Checked the weather" }),
            Row(id: "location", name: "Location",
                sends: "Where your Mac is, to Apple to get the place's name; then the name and a position rounded to about a kilometre to Claude, and the name into a web search. Only when you ask about somewhere nearby.",
                state: none ?? "when asked", active: !settings.offline,
                uses: count { $0.action == "service" && $0.detail == "Checked where you are" }),
            Row(id: "messages", name: "Messages",
                sends: "A text you wrote and confirmed, handed to Apple's Messages app, which sends it.",
                state: "only when you confirm", active: true,
                uses: count { $0.action == "messages_change" }),
            Row(id: "project", name: "Project mode",
                sends: "Claude Code runs in the project's folder on your plan: it sends Claude whatever it reads there while you work. When a session finishes, its record goes to Claude to write the project's note in your vault, unless answers stay on this Mac.",
                state: settings.claudeSetUp ? (none ?? "when you open a project") : "not set up", active: settings.claudeSetUp && !settings.offline,
                uses: count { $0.action == "project_mode" }),
            Row(id: "apple", name: "Calendar, Reminders, Mail",
                sends: "Nothing from OMNIS. Apple's own apps keep these in step with your accounts, as they do without OMNIS.",
                state: "Apple's apps", active: true, uses: nil),
        ]
        if !settings.toolServers.isEmpty {
            rows.insert(Row(id: "servers", name: "Tool servers",
                            sends: "What Claude hands a tool you allowed, to the server's own program on this Mac: \(settings.toolServers.joined(separator: ", ")). What that program does with it is up to the program.",
                            state: "when used", active: true, uses: count { $0.action == "server_change" || ($0.action == "service" && ($0.detail ?? "").hasPrefix("Used the server")) }),
                        at: rows.count - 1)
        }
        if !settings.claudeSetUp { rows[0] = Row(id: "claude", name: "Claude", sends: rows[0].sends, state: "not set up", active: false, uses: 0) }
        return rows
    }

    /// What stays on this Mac whatever is switched on.
    public static let staysHere = [
        "The microphone's sound, and turning speech into words",
        "OMNIS's own voice",
        "Answers written by the model on this Mac",
        "Saved chats, your to-do list, and the list of what OMNIS remembers",
        "Finding remembered things by meaning, done by a model on this Mac",
        "The record of what OMNIS did, and its energy figures",
    ]

    public static let footnote = "OMNIS has no analytics and reports nothing about how you use it."
}
