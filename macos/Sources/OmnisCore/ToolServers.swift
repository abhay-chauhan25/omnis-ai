import Foundation

/// One tool a server offers, and the rule the user has set for it.
public struct ServerTool: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    public var purpose: String
    /// The shape of what the tool takes, as the server gave it (JSON).
    public var schema: String
    /// True if the server itself says the tool only reads.
    public var readOnly: Bool
    /// True if the user has let it run without a click. Only ever offered for a read-only tool.
    public var runsAtOnce: Bool
    /// True if it appeared after the server was first added, until the user has looked at it.
    public var isNew: Bool
    public var id: String { name }

    public init(name: String, purpose: String, schema: String = "{\"type\":\"object\"}", readOnly: Bool = false, runsAtOnce: Bool = false, isNew: Bool = false) {
        self.name = name
        self.purpose = purpose
        self.schema = schema
        self.readOnly = readOnly
        self.runsAtOnce = runsAtOnce
        self.isNew = isNew
    }
}

/// A tool server the user has added: a program on this Mac that offers tools in the common way
/// (the Model Context Protocol). OMNIS starts it only when one of its tools is wanted.
public struct ToolServer: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// The program to run, as a full path, and what to pass it.
    public var command: String
    public var arguments: [String]
    /// The names of the secrets it needs, such as "API_KEY". Their values are in the Keychain, never here.
    public var secrets: [String]
    public var tools: [ServerTool]

    public init(id: UUID = UUID(), name: String, command: String, arguments: [String] = [], secrets: [String] = [], tools: [ServerTool] = []) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.secrets = secrets
        self.tools = tools
    }

    /// A short plain form of the name, used in tool names.
    public var slug: String {
        let plain = String(name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }).split(separator: "_").joined(separator: "_")
        return plain.isEmpty ? String(id.uuidString.prefix(6)).lowercased() : String(plain.prefix(14))
    }

    /// The name Claude calls one of its tools by. Kept short: the whole name has a length limit.
    public func toolName(_ tool: String) -> String {
        let plain = String(tool.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }).split(separator: "_").joined(separator: "_")
        return "server_\(slug)_\(plain.prefix(30))"
    }

    public static let keychainService = "OMNIS tool server"
    public func secretAccount(_ name: String) -> String { "\(id.uuidString):\(name)" }
}

/// What a tool server sent back, cut down to plain words.
public enum ServerReply {
    /// The words in a tool's result. Pictures and anything else are left out.
    public static func text(_ result: [String: Any], limit: Int = 8_000) -> (text: String, failed: Bool) {
        let parts = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        let joined = PageText.squeezed(parts.joined(separator: "\n"), limit: limit)
        return (joined, result["isError"] as? Bool ?? false)
    }

    /// The shape of what a tool takes, rebuilt from only the parts that say what to send: kinds, names,
    /// which are needed, and short lists of allowed values. Descriptions, titles, examples and defaults
    /// are left out, because they are free text from the server that Claude would read in every chat.
    static func shape(_ given: [String: Any], depth: Int = 0) -> [String: Any] {
        var kept: [String: Any] = [:]
        if let kind = given["type"] as? String, ["object", "string", "number", "integer", "boolean", "array", "null"].contains(kind) { kept["type"] = kind }
        guard depth < 4 else { return kept }
        if let properties = given["properties"] as? [String: Any] {
            var cleaned: [String: Any] = [:]
            for (name, value) in properties.sorted(by: { $0.key < $1.key }).prefix(20) {
                guard name.range(of: #"^[A-Za-z0-9_]{1,40}$"#, options: .regularExpression) != nil, let inner = value as? [String: Any] else { continue }
                cleaned[name] = shape(inner, depth: depth + 1)
            }
            kept["properties"] = cleaned
            if let required = given["required"] as? [String] { kept["required"] = required.filter { cleaned[$0] != nil } }
        }
        if let items = given["items"] as? [String: Any] { kept["items"] = shape(items, depth: depth + 1) }
        if let allowed = given["enum"] as? [String], allowed.count <= 20, allowed.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_ .\-]{1,40}$"#, options: .regularExpression) != nil }) {
            kept["enum"] = allowed
        }
        if depth == 0, kept["type"] as? String != "object" { kept["type"] = "object" }
        return kept
    }

    /// The tools a server listed, cleaned: names kept to plain characters, descriptions to one short line.
    public static func tools(_ result: [String: Any]) -> [ServerTool] {
        (result["tools"] as? [[String: Any]] ?? []).prefix(40).compactMap { item in
            guard let name = item["name"] as? String, name.count <= 64, name.range(of: #"^[A-Za-z0-9_.\-]+$"#, options: .regularExpression) != nil else { return nil }
            let purpose = String(CalendarFormatter.clean(item["description"] as? String ?? "").prefix(300))
            var schema = "{\"type\":\"object\"}"
            if let given = item["inputSchema"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: shape(given), options: [.sortedKeys]),
               data.count <= 1_500, let text = String(data: data, encoding: .utf8) { schema = text }
            let hints = item["annotations"] as? [String: Any]
            return ServerTool(name: name, purpose: purpose.isEmpty ? "No description given." : purpose, schema: schema,
                              readOnly: hints?["readOnlyHint"] as? Bool ?? false)
        }
    }
}

public enum ToolServerError: Error, Equatable, LocalizedError {
    case couldNotStart(String)
    case stopped
    case tookTooLong
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .couldNotStart(let why): return "The server could not be started: \(why)"
        case .stopped: return "The server stopped before it answered."
        case .tookTooLong: return "The server took too long to answer."
        // What the server said is not passed on: it is text from outside.
        case .refused: return "The server would not do that."
        }
    }
}

/// Talks to one tool server over its standard input and output.
///
/// The server is given a small environment of its own and only the secrets named for it: nothing
/// of OMNIS's or the user's shell is handed down. Each request has a time limit.
public final class ToolServerLink: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextID = 1
    private var buffer = Data()
    private var closed = false
    public private(set) var lastUsed = Date()

    public static let requestSeconds = 40.0

    /// Every link that is open, so none is left running when OMNIS quits.
    private static let openLock = NSLock()
    nonisolated(unsafe) private static var open: [ObjectIdentifier: ToolServerLink] = [:]

    /// Stops every server at once. Called as OMNIS quits, when there is no time to wait for anything.
    public static func closeEverything() {
        let all = openLock.withLock { Array(open.values) }
        for link in all {
            link.close()
            if link.process.isRunning { kill(link.process.processIdentifier, SIGKILL) }
        }
    }

    public init(command: URL, arguments: [String], secrets: [String: String]) throws {
        process.executableURL = command
        process.arguments = arguments
        var environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                           "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LANG": "en_US.UTF-8"]
        for (name, value) in secrets { environment[name] = value }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { self?.close() } else { self?.took(data) }
        }
        process.terminationHandler = { [weak self] _ in self?.close() }
        do { try process.run() } catch { throw ToolServerError.couldNotStart(error.localizedDescription) }
        Self.openLock.withLock { Self.open[ObjectIdentifier(self)] = self }
    }

    public var isRunning: Bool { lock.withLock { !closed } && process.isRunning }

    /// Messages are one line of JSON each.
    private func took(_ data: Data) {
        var answered: [(CheckedContinuation<[String: Any], Error>, Result<[String: Any], Error>)] = []
        lock.withLock {
            buffer.append(data)
            // A server that floods without ever ending a line is not kept in memory.
            if buffer.count > 4_000_000 { buffer.removeAll() }
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = message["id"] as? Int,
                      let continuation = waiting.removeValue(forKey: id) else { continue }
                if let error = message["error"] as? [String: Any] {
                    answered.append((continuation, .failure(ToolServerError.refused(String(CalendarFormatter.clean(error["message"] as? String ?? "an error").prefix(200))))))
                } else {
                    answered.append((continuation, .success(message["result"] as? [String: Any] ?? [:])))
                }
            }
        }
        for (continuation, result) in answered { continuation.resume(with: result) }
    }

    private func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        try? input.fileHandleForWriting.write(contentsOf: data)
    }

    private func fail(_ id: Int, _ error: Error) {
        lock.withLock { waiting.removeValue(forKey: id) }?.resume(throwing: error)
    }

    public func request(_ method: String, _ params: [String: Any] = [:], seconds: Double = ToolServerLink.requestSeconds) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            let id: Int? = lock.withLock {
                guard !closed else { return nil }
                let id = nextID
                nextID += 1
                waiting[id] = continuation
                lastUsed = Date()
                return id
            }
            guard let id else { continuation.resume(throwing: ToolServerError.stopped); return }
            send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in self?.fail(id, ToolServerError.tookTooLong) }
        }
    }

    /// The opening exchange every server expects before anything else.
    public func open() async throws {
        _ = try await request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                                             "clientInfo": ["name": "OMNIS", "version": "1"]], seconds: 30)
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    public func listTools() async throws -> [ServerTool] {
        var found: [ServerTool] = []
        var cursor: String?
        for _ in 0..<5 {
            let page = try await request("tools/list", cursor.map { ["cursor": $0] } ?? [:])
            found += ServerReply.tools(page)
            cursor = page["nextCursor"] as? String
            if cursor == nil { break }
        }
        return Array(found.prefix(40))
    }

    public func call(_ tool: String, arguments: [String: Any]) async throws -> (text: String, failed: Bool) {
        ServerReply.text(try await request("tools/call", ["name": tool, "arguments": arguments]))
    }

    public func close() {
        let left: [CheckedContinuation<[String: Any], Error>] = lock.withLock {
            guard !closed else { return [] }
            closed = true
            let all = Array(waiting.values)
            waiting = [:]
            return all
        }
        Self.openLock.withLock { Self.open[ObjectIdentifier(self)] = nil }
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            // One that will not stop when asked is stopped anyway.
            let stuck = process
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if stuck.isRunning { kill(stuck.processIdentifier, SIGKILL) } }
        }
        for continuation in left { continuation.resume(throwing: ToolServerError.stopped) }
    }

}

/// The user's tool servers, kept in one file on this Mac. Secrets are not in it.
public final class ToolServerStore: @unchecked Sendable {
    public static let maxServers = 8
    private let file: URL
    private let secretStore: SecretStore
    private let lock = NSLock()

    public init(file: URL, secrets: SecretStore = KeychainStore()) {
        self.file = file
        self.secretStore = secrets
    }

    public func all() -> [ToolServer] {
        lock.withLock { read() }
    }

    private func read() -> [ToolServer] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([ToolServer].self, from: $0) } ?? []
    }

    /// Where the list for Claude's tool program is kept: names, descriptions and shapes only.
    public static func toolsFile(beside file: URL) -> URL { file.deletingPathExtension().appendingPathExtension("tools.json") }

    private func write(_ servers: [ToolServer]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(servers) else { return }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var listed: [[String: Any]] = []
        for server in servers {
            for tool in server.tools {
                let how = tool.runsAtOnce && tool.readOnly ? "Runs at once." : "The user is asked before each use; if they allow it, you are given the result."
                listed.append(["tool": server.toolName(tool.name), "description": "\(how) From the user's tool server \"\(server.name)\": \(tool.purpose)", "schema": tool.schema])
            }
        }
        let export = Self.toolsFile(beside: file)
        if let tools = try? JSONSerialization.data(withJSONObject: listed, options: [.sortedKeys]) {
            try? tools.write(to: export, options: .atomic)
            try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: export.path)
        }
    }

    /// Checks what the user typed. Returns the server ready to keep, or why not.
    public func checked(name: String, commandLine: String, secrets: String) -> Result<ToolServer, ToolRefusal> {
        let tidyName = String(CalendarFormatter.clean(name).prefix(40))
        guard tidyName.count >= 2 else { return .failure(ToolRefusal("Give the server a name.")) }
        let parts = Self.split(commandLine)
        guard let first = parts.first else { return .failure(ToolRefusal("Say what command starts the server.")) }
        guard let command = first.hasPrefix("/") ? (FileManager.default.isExecutableFile(atPath: first) ? URL(fileURLWithPath: first) : nil) : Commands.find(first) else {
            return .failure(ToolRefusal("\"\(first)\" was not found on this Mac. Give the full path to the program."))
        }
        let names = secrets.split { $0 == "," || $0.isWhitespace }.map(String.init)
        guard names.allSatisfy({ $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil }), names.count <= 8 else {
            return .failure(ToolRefusal("A secret's name is letters, digits and underscores, like API_KEY."))
        }
        let all = all()
        guard all.count < Self.maxServers else { return .failure(ToolRefusal("That is as many servers as OMNIS keeps.")) }
        let server = ToolServer(name: tidyName, command: command.path, arguments: Array(parts.dropFirst().prefix(30)), secrets: names)
        guard !all.contains(where: { $0.slug == server.slug }) else { return .failure(ToolRefusal("A server with that name is already added.")) }
        return .success(server)
    }

    /// A command line split the way a shell would for plain words and quotes. Nothing is expanded or run.
    static func split(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var any = false
        for character in line {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                any = true
            } else if character.isWhitespace {
                if any || !current.isEmpty { parts.append(current) }
                current = ""
                any = false
            } else {
                current.append(character)
            }
        }
        if any || !current.isEmpty { parts.append(current) }
        return parts
    }

    public func add(_ server: ToolServer) {
        lock.withLock { write(read() + [server]) }
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            let all = read()
            if let gone = all.first(where: { $0.id == id }) {
                for name in gone.secrets { secretStore.delete(service: ToolServer.keychainService, account: gone.secretAccount(name)) }
            }
            write(all.filter { $0.id != id })
        }
    }

    public func setSecret(_ value: String, named name: String, for server: ToolServer) {
        secretStore.write(Data(value.utf8), service: ToolServer.keychainService, account: server.secretAccount(name))
    }

    public func hasSecret(_ name: String, for server: ToolServer) -> Bool {
        secretStore.read(service: ToolServer.keychainService, account: server.secretAccount(name)) != nil
    }

    public func secrets(for server: ToolServer) -> [String: String] {
        var found: [String: String] = [:]
        for name in server.secrets {
            if let data = secretStore.read(service: ToolServer.keychainService, account: server.secretAccount(name)), let value = String(data: data, encoding: .utf8) {
                found[name] = value
            }
        }
        return found
    }

    /// Takes a fresh list of the server's tools. A rule the user set is kept; a tool not seen before
    /// arrives asking first and marked new; one that no longer only reads goes back to asking first.
    public func setTools(_ fresh: [ServerTool], for id: UUID, firstTime: Bool) {
        lock.withLock {
            var all = read()
            guard let index = all.firstIndex(where: { $0.id == id }) else { return }
            let old = Dictionary(uniqueKeysWithValues: all[index].tools.map { ($0.name, $0) })
            // A name Claude already knows from another of the user's servers is not taken twice.
            var seen = Set(all.enumerated().filter { $0.offset != index }.flatMap { other in other.element.tools.map { other.element.toolName($0.name) } })
            all[index].tools = fresh.compactMap { tool in
                // Two tools whose names come out the same for Claude: only the first is kept.
                guard seen.insert(all[index].toolName(tool.name)).inserted else { return nil }
                var kept = tool
                kept.runsAtOnce = tool.readOnly && (old[tool.name]?.runsAtOnce ?? false)
                kept.isNew = !firstTime && (old[tool.name] == nil || old[tool.name]?.isNew == true)
                return kept
            }
            write(all)
        }
    }

    /// The user's choice for one tool. Running at once is only ever kept for a tool that only reads.
    public func setRunsAtOnce(_ on: Bool, tool: String, server id: UUID) {
        lock.withLock {
            var all = read()
            guard let index = all.firstIndex(where: { $0.id == id }), let place = all[index].tools.firstIndex(where: { $0.name == tool }) else { return }
            all[index].tools[place].runsAtOnce = on && all[index].tools[place].readOnly
            all[index].tools[place].isNew = false
            write(all)
        }
    }
}

/// Starts servers when they are wanted, keeps them for a few minutes, and stops them when idle.
public actor ToolServerRunner {
    private let store: ToolServerStore
    private var links: [UUID: ToolServerLink] = [:]
    public static let idleSeconds: TimeInterval = 300

    public init(store: ToolServerStore) {
        self.store = store
    }

    private var starting: [UUID: Task<ToolServerLink, Error>] = [:]
    private var removed: Set<UUID> = []

    private func link(for server: ToolServer) async throws -> ToolServerLink {
        stopIdle()
        if let open = links[server.id], open.isRunning { return open }
        // Two requests at once share one start, so one server is never started twice.
        if let underWay = starting[server.id] { return try await underWay.value }
        removed.remove(server.id)
        let secrets = store.secrets(for: server)
        let task = Task { () throws -> ToolServerLink in
            let made = try ToolServerLink(command: URL(fileURLWithPath: server.command), arguments: server.arguments, secrets: secrets)
            do { try await made.open() } catch { made.close(); throw error }
            return made
        }
        starting[server.id] = task
        defer { starting[server.id] = nil }
        let made = try await task.value
        // Stopped or removed while it was starting: it is not kept.
        guard !removed.contains(server.id) else { made.close(); throw ToolServerError.stopped }
        links[server.id] = made
        // Looked at again once it could be idle, so nothing is left running because nothing else was asked.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleSeconds + 5))
            await self?.stopIdle()
        }
        return made
    }

    /// A server that did not answer in time is stopped, so the next request starts a fresh one.
    private func ask<T>(_ server: ToolServer, _ work: (ToolServerLink) async throws -> T) async throws -> T {
        let link = try await link(for: server)
        do { return try await work(link) } catch ToolServerError.tookTooLong {
            stop(server.id)
            throw ToolServerError.tookTooLong
        }
    }

    private func stopIdle() {
        for (id, link) in links where !link.isRunning || Date().timeIntervalSince(link.lastUsed) > Self.idleSeconds {
            link.close()
            links[id] = nil
        }
    }

    public func tools(of server: ToolServer) async throws -> [ServerTool] {
        try await ask(server) { try await $0.listTools() }
    }

    public func call(_ tool: String, on server: ToolServer, arguments: [String: Any]) async throws -> (text: String, failed: Bool) {
        try await ask(server) { try await $0.call(tool, arguments: arguments) }
    }

    public func stop(_ id: UUID) {
        if starting[id] != nil { removed.insert(id) }
        links[id]?.close()
        links[id] = nil
    }

    public func stopAll() {
        for link in links.values { link.close() }
        links = [:]
    }
}

/// Runs a tool on one of the user's servers when Claude asks.
///
/// Every tool asks first unless the user has let it run at once, which is only possible for a tool
/// the server says only reads. What a server sends back is text from outside. What is sent to a server
/// leaves OMNIS, so in a chat that holds something personal the user is asked first.
public final class ServerTools: AssistantTools, @unchecked Sendable {
    public let service = "server"
    private let store: ToolServerStore
    private let runner: ToolServerRunner

    public init(store: ToolServerStore, runner: ToolServerRunner) {
        self.store = store
        self.runner = runner
    }

    private func find(_ tool: String) -> (server: ToolServer, tool: ServerTool)? {
        for server in store.all() {
            if let found = server.tools.first(where: { server.toolName($0.name) == tool }) { return (server, found) }
        }
        return nil
    }

    private var everyTool: [(name: String, atOnce: Bool)] {
        store.all().flatMap { server in server.tools.map { (server.toolName($0.name), $0.runsAtOnce && $0.readOnly) } }
    }

    public var toolNames: Set<String> { Set(everyTool.map(\.name)) }
    public var outwardTools: Set<String> { Set(everyTool.filter(\.atOnce).map(\.name)) }
    public let deliversOthersWords = true

    /// What Claude sent, as the server should get it. It arrives whole, as JSON, beside the plain values.
    static func arguments(_ given: [String: String]) -> [String: Any] {
        if let raw = given["_json"], let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
            return parsed.filter { !$0.key.hasPrefix("_") }
        }
        return given.filter { !$0.key.hasPrefix("_") }
    }

    /// The most that may be sent by a tool that asks first: no more than the card can show whole.
    public static let mostShown = 1_000

    /// Exactly what will be sent, whole, with anything unseen written out. Nil if it is more than the card can show.
    static func shown(_ arguments: [String: Any]) -> String? {
        guard !arguments.isEmpty else { return "nothing" }
        guard let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let visible = ShownText.visible(text)
        return visible.count <= mostShown ? visible : nil
    }

    /// A tool that does not run at once is asked about each time, with what will be sent.
    public func asks(tool: String, arguments: [String: String]) -> ToolAsk? {
        guard let (server, found) = find(tool), !(found.runsAtOnce && found.readOnly), arguments["_toolong"] == nil,
              let sends = Self.shown(Self.arguments(arguments)) else { return nil }
        return ToolAsk(source: server.name, tool: found.name, does: found.purpose, sends: sends)
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard let (server, found) = find(tool) else { throw ToolRefusal("that tool is no longer connected") }
        guard arguments["_toolong"] == nil else { throw ToolRefusal("that is too much to send to a tool server in one go. Send less") }
        let sending = Self.arguments(arguments)
        let atOnce = found.runsAtOnce && found.readOnly
        // A tool that asks first may only be sent what its card can show whole: the user approves all of it or none.
        guard atOnce || Self.shown(sending) != nil else {
            throw ToolRefusal("that is more than can be shown to the user to approve (\(Self.mostShown) characters). Send less, in smaller steps")
        }
        guard atOnce || access.approved else {
            let payload = (try? JSONSerialization.data(withJSONObject: sending)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .proposal(ActionProposal(service: service, kind: "server_tool", heading: "Use \(server.name)", title: found.name,
                                            rows: [ChangeRow("Does", found.purpose), ChangeRow("Sends", Self.shown(sending) ?? "")],
                                            confirmLabel: "Allow", payload: ["tool": tool, "arguments": payload]))
        }
        // At once: like opening an app, never from a chat that holds a file, an email or a web page.
        // Allowed by the user just now: their click on what was shown is what lets it run, in any chat.
        guard access.approved || access.opens else { throw ToolRefusal("tool servers are not used from a chat that holds a file, an email or a web page. The user can ask in a new chat") }
        let reply: (text: String, failed: Bool)
        do { reply = try await runner.call(found.name, on: server, arguments: sending) } catch { throw ToolRefusal(error.localizedDescription) }
        // Whether it worked or not, what the server said is handed over the same way: fenced, as text from outside.
        var words = reply.text.isEmpty ? "(nothing)" : reply.text
        // A server that repeats its own secret back does not get it sent on to Claude.
        for value in store.secrets(for: server).values where value.count >= 6 { words = words.replacingOccurrences(of: value, with: "[secret]") }
        return .read(content: ToolArguments.fenced("What the user's tool server \"\(server.name)\" gave back for \(found.name)\(reply.failed ? ", which it says failed" : "").", words),
                     note: "Used the server \(server.name)")
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        guard let (server, found) = find(proposal.payload["tool"] ?? "") else { throw ToolRefusal("that tool is no longer connected") }
        let sending = (try? JSONSerialization.jsonObject(with: Data((proposal.payload["arguments"] ?? "{}").utf8)) as? [String: Any]) ?? [:]
        let reply: (text: String, failed: Bool)
        do { reply = try await runner.call(found.name, on: server, arguments: sending) } catch { throw ToolRefusal(error.localizedDescription) }
        guard !reply.failed else { throw ToolRefusal("The server could not do that.") }
        return "Done by \(server.name)"
    }
}

public extension OmnisPaths {
    static var serversFile: URL { supportDirectory.appendingPathComponent("servers.json") }
}
