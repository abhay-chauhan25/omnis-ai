import Foundation

/// The optional parts of OMNIS, each of which the person setting it up can leave out.
///
/// The core is always there: chat, opening apps and projects, the calendar, reminders, the to-do list
/// and memory. Everything else is an add-on chosen at setup and kept in one small file. With no file,
/// every add-on is on, so an installation from before this choice existed keeps working as it did.
public struct Features: Equatable, Sendable {
    public struct AddOn: Equatable, Sendable {
        public let id: String
        public let name: String
        /// What it does and what it will ask for, in one line for the setup prompt.
        public let about: String
        /// The services whose tools it switches on. Empty for an add-on that is set up outside the app.
        public let services: [String]
    }

    public static let addOns: [AddOn] = [
        AddOn(id: "voice", name: "Voice", about: "Talk to OMNIS and hear it answer. Downloads speech models (about 0.8 GB) and asks for the microphone.", services: []),
        AddOn(id: "local", name: "Model on this Mac", about: "Answer without the internet. Needs Ollama and a 7.7 GB model.", services: []),
        AddOn(id: "mail", name: "Mail", about: "Read your inbox through the Mail app, and summarise unread email on the dashboard.", services: ["mail"]),
        AddOn(id: "messages", name: "Messages", about: "Send a text you confirm, through the Messages app. Asks for Contacts.", services: ["messages"]),
        AddOn(id: "contacts", name: "Contacts", about: "Look a person up in your contacts.", services: ["contacts"]),
        AddOn(id: "photos", name: "Photos", about: "Find and show your photos. Asks for Photos.", services: ["photos"]),
        AddOn(id: "notes", name: "Notes", about: "Read your notes, and make or add to one after you confirm.", services: ["notes"]),
        AddOn(id: "vault", name: "Obsidian vault", about: "Search and read your notes, take brain dumps into Inbox, and keep what OMNIS remembers as a note.", services: ["vault"]),
        AddOn(id: "files", name: "Files", about: "Read files in one folder you pick, and make or move a file after you confirm.", services: ["files"]),
        AddOn(id: "browsers", name: "Safari and Chrome", about: "List, open and close tabs, and read the page you are on.", services: ["browser"]),
        AddOn(id: "spotify", name: "Spotify", about: "Play and control music in the Spotify app.", services: ["spotify"]),
        AddOn(id: "github", name: "GitHub", about: "See what is waiting for you, and set up new projects. Needs the gh tool.", services: ["github"]),
        AddOn(id: "clock", name: "Timers and alarms", about: "Start timers and set alarms in the Clock app. Needs two shortcuts you make.", services: ["clock"]),
        AddOn(id: "weather", name: "Weather", about: "The weather where you are, for the morning brief. Needs one shortcut you make.", services: ["weather"]),
        AddOn(id: "location", name: "Location", about: "Answer \u{201C}near me\u{201D} questions. Asks for Location.", services: ["location", "focus"]),
        AddOn(id: "system", name: "Mac controls", about: "Volume, brightness, dark mode, Wi-Fi, Bluetooth, lock, and restart after you confirm.", services: ["system"]),
        AddOn(id: "connections", name: "Connections", about: "Add your own shortcuts and tool servers as tools.", services: ["shortcut", "server"]),
    ]

    /// The ids of the add-ons that are on.
    public var enabled: Set<String>

    public init(enabled: Set<String>) {
        self.enabled = enabled
    }

    public static let all = Features(enabled: Set(addOns.map(\.id)))

    public func has(_ id: String) -> Bool { enabled.contains(id) }

    /// True if a service's tools are offered. A service that belongs to no add-on is part of the core.
    public func allows(service: String) -> Bool {
        guard let addOn = Self.addOns.first(where: { $0.services.contains(service) }) else { return true }
        return enabled.contains(addOn.id)
    }

    /// The services that are switched off, for telling Claude's tool program what to leave out.
    public var servicesOff: [String] {
        Self.addOns.filter { !enabled.contains($0.id) }.flatMap(\.services).sorted()
    }

    /// Reads the choice made at setup. A missing or unreadable file means everything is on.
    public static func load(from file: URL = OmnisPaths.featuresFile) -> Features {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ids = saved["enabled"] as? [String] else { return .all }
        return Features(enabled: Set(ids).intersection(addOns.map(\.id)))
    }

    public func save(to file: URL = OmnisPaths.featuresFile) throws {
        let data = try JSONSerialization.data(withJSONObject: ["enabled": enabled.sorted()], options: [.sortedKeys, .prettyPrinted])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
    }
}

/// A look over what OMNIS needs, saying in plain words what is there and what is missing.
public enum Checkup {
    public struct Line: Equatable, Sendable {
        public enum State: String, Sendable { case ready, missing, off }
        public let name: String
        public let state: State
        /// What to do about it, when something is missing.
        public let advice: String
    }

    /// What can be found out by looking, with nothing started and nothing asked for.
    public struct Facts: Sendable {
        public var claude = false
        public var python = false
        public var ollama = false
        public var model = false
        public var speech = false
        public var docker = false
        public var gh = false
        public var shortcuts: Set<String> = []
        public var filesFolder = false
        public var mailAccount = false
        public init() {}
    }

    public static func lines(_ facts: Facts, features: Features) -> [Line] {
        func line(_ name: String, _ ok: Bool, _ advice: String, addOn: String? = nil) -> Line {
            if let addOn, !features.has(addOn) { return Line(name: name, state: .off, advice: "Left out at setup. Run setup.sh again to add it.") }
            return Line(name: name, state: ok ? .ready : .missing, advice: ok ? "" : advice)
        }
        func shortcut(_ name: String, _ action: String, addOn: String) -> Line {
            line("Shortcut \u{201C}\(name)\u{201D}", facts.shortcuts.contains(name),
                 "In the Shortcuts app, make a shortcut named \(name) with the action \(action). The setup guide has the steps.", addOn: addOn)
        }
        return [
            line("Claude Code", facts.claude, "Install Claude Code and sign in with your Claude plan, then start OMNIS again. Without it, only the model on this Mac can answer."),
            line("Python", facts.python, "Install Python 3.11 or newer, then run setup.sh again."),
            line("Ollama", facts.ollama, "Install Ollama from ollama.com.", addOn: "local"),
            line("Local model", facts.model, "Run: ollama pull gemma4:12b", addOn: "local"),
            line("Docker, for web search on this Mac", facts.docker, "Install Docker Desktop. Only the model on this Mac needs it to search; Claude searches by itself.", addOn: "local"),
            line("Voice models", facts.speech, "Run backend/scripts/setup-speech.sh", addOn: "voice"),
            line("Mail account chosen", facts.mailAccount, "Ask OMNIS about your email once, and it will pick the account that is switched on in Mail.", addOn: "mail"),
            line("Files folder chosen", facts.filesFolder, "On the dashboard, System panel, click Choose folder.", addOn: "files"),
            line("GitHub tool", facts.gh, "Install it with: brew install gh, then: gh auth login", addOn: "github"),
            shortcut(WeatherTools.shortcutName, "Get Current Weather", addOn: "weather"),
            shortcut(ClockTools.timerShortcut, "Start Timer", addOn: "clock"),
            shortcut(ClockTools.alarmShortcut, "Create Alarm", addOn: "clock"),
        ]
    }

    public static func report(_ lines: [Line]) -> String {
        lines.map { line in
            let mark = line.state == .ready ? "ok     " : line.state == .off ? "off    " : "MISSING"
            return "\(mark)  \(line.name)" + (line.advice.isEmpty ? "" : "\n         \(line.advice)")
        }.joined(separator: "\n")
    }
}

public extension OmnisPaths {
    static var featuresFile: URL { supportDirectory.appendingPathComponent("features.json") }
}
