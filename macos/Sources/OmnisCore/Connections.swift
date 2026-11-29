import Foundation

/// A connection the user has added themselves: one of their own shortcuts, offered to Claude as a tool.
///
/// Nothing here adds code to OMNIS. A connection only names a shortcut that already exists in the
/// Shortcuts app, says what it is for, and says how careful to be with it.
public struct ShortcutConnection: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The shortcut's name, exactly as it is in the Shortcuts app.
    public var shortcut: String
    /// What it does, in the user's words. Claude reads this to know when to use it.
    public var purpose: String
    /// What to hand the shortcut, such as "a city name". Empty if it takes nothing.
    public var input: String
    /// True if the user must click before it runs. On unless the user turns it off.
    public var confirms: Bool
    /// True if what the shortcut gives back is passed to Claude. It is then treated as text from outside.
    public var readsResult: Bool

    public init(id: UUID = UUID(), shortcut: String, purpose: String, input: String = "", confirms: Bool = true, readsResult: Bool = false) {
        self.id = id
        self.shortcut = shortcut
        self.purpose = purpose
        self.input = input
        self.confirms = confirms
        self.readsResult = readsResult
    }

    /// The name Claude calls it by: "shortcut_" and the shortcut's name in plain letters.
    public var toolName: String {
        let plain = shortcut.lowercased().map { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII ? $0 : "_" }
        let slug = String(plain).split(separator: "_").joined(separator: "_")
        return "shortcut_" + (slug.isEmpty ? id.uuidString.prefix(8).lowercased() : String(slug.prefix(40)))
    }
}

/// The user's added connections, kept in one file on this Mac.
public final class ConnectionStore: @unchecked Sendable {
    public static let maxConnections = 30
    private let file: URL
    private let lock = NSLock()

    public init(file: URL) {
        self.file = file
    }

    public var path: String { file.path }

    public func all() -> [ShortcutConnection] {
        lock.withLock { read() }
    }

    private func read() -> [ShortcutConnection] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([ShortcutConnection].self, from: $0) } ?? []
    }

    private func write(_ connections: [ShortcutConnection]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(connections) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // The same list as the small program that tells Claude which tools exist reads it: names and descriptions only.
        let listed = connections.map { ["tool": $0.toolName, "shortcut": $0.shortcut, "purpose": $0.purpose, "input": $0.input, "confirms": $0.confirms] as [String: Any] }
        if let tools = try? JSONSerialization.data(withJSONObject: listed, options: [.sortedKeys]) {
            try? tools.write(to: Self.toolsFile(beside: file), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.toolsFile(beside: file).path)
        }
    }

    /// Where the list for Claude's tool program is kept, next to the connections themselves.
    public static func toolsFile(beside file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("tools.json")
    }

    /// Adds a connection. Returns why not, or nil if it was added.
    public func add(_ connection: ShortcutConnection) -> String? {
        var tidy = connection
        tidy.shortcut = String(CalendarFormatter.clean(connection.shortcut).prefix(100))
        tidy.purpose = String(CalendarFormatter.clean(connection.purpose).prefix(300))
        tidy.input = String(CalendarFormatter.clean(connection.input).prefix(120))
        guard !tidy.shortcut.isEmpty else { return "Choose a shortcut." }
        guard tidy.purpose.count >= 8 else { return "Say what the shortcut does, so OMNIS knows when to use it." }
        // OMNIS's own shortcuts already have their own tools and rules.
        guard ![WeatherTools.shortcutName, ClockTools.timerShortcut, ClockTools.alarmShortcut].contains(tidy.shortcut) else { return "OMNIS already uses that shortcut." }
        return lock.withLock {
            var all = read()
            guard all.count < Self.maxConnections else { return "That is as many connections as OMNIS keeps." }
            guard !all.contains(where: { $0.toolName == tidy.toolName }) else { return "That shortcut is already connected." }
            all.append(tidy)
            write(all)
            return nil
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock { write(read().filter { $0.id != id }) }
    }

    public func update(_ id: UUID, _ change: (inout ShortcutConnection) -> Void) {
        lock.withLock {
            var all = read()
            guard let index = all.firstIndex(where: { $0.id == id }) else { return }
            change(&all[index])
            write(all)
        }
    }

    /// The names of the shortcuts in the Shortcuts app, for the user to choose from.
    public static func shortcutNames(run: CommandRunner = Commands.system) async -> [String] {
        let result = await run(URL(fileURLWithPath: "/usr/bin/shortcuts"), ["list"], nil)
        guard result.status == 0 else { return [] }
        return result.output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }
}

/// Runs the user's connected shortcuts when Claude asks.
///
/// The same rules as everything else: one that needs a click is only a preview until the user confirms;
/// one that runs at once is never run from a chat that holds a file, an email or a web page, and in a chat
/// that holds something personal the user is asked first, because a shortcut could send its input anywhere.
/// What a shortcut gives back is treated as text from outside.
public final class ShortcutConnectionTools: AssistantTools, @unchecked Sendable {
    public let service = "shortcut"
    private let store: ConnectionStore
    private let shortcuts: URL
    private let runner: CommandRunner
    private let scratch: URL

    static let mostInput = 2_000
    static let mostResult = 6_000

    public init(store: ConnectionStore, shortcuts: URL = URL(fileURLWithPath: "/usr/bin/shortcuts"),
                scratch: URL = FileManager.default.temporaryDirectory, run: @escaping CommandRunner = Commands.system) {
        self.store = store
        self.shortcuts = shortcuts
        self.scratch = scratch
        self.runner = run
    }

    public var toolNames: Set<String> { Set(store.all().map(\.toolName)) }
    public var outwardTools: Set<String> { Set(store.all().filter { !$0.confirms }.map(\.toolName)) }
    public var deliversOthersWords: Bool { store.all().contains(where: \.readsResult) }
    public func deliversOthersWords(for tool: String) -> Bool { store.all().first { $0.toolName == tool }?.readsResult ?? false }

    private func connection(_ tool: String) throws -> ShortcutConnection {
        guard let found = store.all().first(where: { $0.toolName == tool }) else { throw ToolRefusal("that connection has been removed") }
        return found
    }

    /// Runs the shortcut. Its name comes from the user's own list and its input travels in a file.
    private func runShortcut(_ connection: ShortcutConnection, input: String) async throws -> String {
        let folder = scratch.appendingPathComponent("omnis-shortcut-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var arguments = ["run", connection.shortcut]
        if !connection.input.isEmpty {
            let file = folder.appendingPathComponent("input.txt")
            do { try input.write(to: file, atomically: true, encoding: .utf8) } catch { throw ToolRefusal("the shortcut could not be handed its input") }
            arguments += ["--input-path", file.path]
        }
        let output = folder.appendingPathComponent("output.txt")
        // What comes back is only ever read for a connection that runs at once; one that asks first shows nothing of it.
        let reads = connection.readsResult && !connection.confirms
        if reads { arguments += ["--output-path", output.path, "--output-type", "public.plain-text"] }
        let result = await runner(shortcuts, arguments, nil)
        guard result.status == 0 else {
            let said = result.output.lowercased()
            throw ToolRefusal(said.contains("find") || said.contains("not found") ? "the shortcut \"\(connection.shortcut)\" is no longer in the Shortcuts app"
                              : "the shortcut did not finish")
        }
        guard reads else { return "" }
        // Only the start of a very large result is read at all.
        let handle = try? FileHandle(forReadingFrom: output)
        defer { try? handle?.close() }
        let text = String(decoding: (try? handle?.read(upToCount: 200_000)) ?? Data(), as: UTF8.self)
        return String(PageText.squeezed(text, limit: Self.mostResult))
    }

    private func outcome(_ connection: ShortcutConnection, result: String) -> ToolOutcome {
        let note = "Ran the shortcut \(connection.shortcut)"
        guard connection.readsResult else { return .done(content: "The shortcut \"\(connection.shortcut)\" ran.", note: note) }
        return .read(content: ToolArguments.fenced("What the user's shortcut \"\(connection.shortcut)\" gave back.", result.isEmpty ? "(nothing)" : result), note: note)
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        let connection = try connection(tool)
        let input = connection.input.isEmpty ? "" : String((arguments["input"] ?? "").prefix(Self.mostInput))
        if !connection.input.isEmpty, input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ToolRefusal("this shortcut needs an input: \(connection.input)")
        }
        if connection.confirms {
            var rows = [ChangeRow("Does", connection.purpose)]
            if !input.isEmpty { rows.append(ChangeRow("Given", NotesTools.preview(input))) }
            return .proposal(ActionProposal(service: service, kind: "run_shortcut", heading: "Run shortcut", title: connection.shortcut, rows: rows,
                                            confirmLabel: "Run", payload: ["tool": tool, "input": input]))
        }
        // Like opening an app: never from a chat that holds a file, an email or a web page.
        guard access.opens else { throw ToolRefusal("shortcuts are not run from a chat that holds a file, an email or a web page. The user can ask in a new chat") }
        return outcome(connection, result: try await runShortcut(connection, input: input))
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        let connection = try connection(proposal.payload["tool"] ?? "")
        let result = try await runShortcut(connection, input: proposal.payload["input"] ?? "")
        // The result of a confirmed run is shown to the user, never handed to the model afterwards.
        return result.isEmpty ? "Ran \(connection.shortcut)" : "Ran \(connection.shortcut): \(String(CalendarFormatter.clean(result).prefix(200)))"
    }
}

public extension OmnisPaths {
    static var connectionsFile: URL { supportDirectory.appendingPathComponent("connections.json") }
}
