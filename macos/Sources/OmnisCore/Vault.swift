import Foundation

/// The user's Obsidian vault: a folder of Markdown notes on this Mac.
///
/// OMNIS works on the files themselves, so Obsidian does not need to be open. It only ever adds:
/// a brain dump goes on the end of the Inbox note, a new note is made only where none is, and nothing
/// the user wrote is rewritten or deleted. The one exception is OMNIS's own folder, where its memory
/// note lives; the user can still edit that note by hand whenever they like.
public enum Vault {
    public static let folderKey = "OMNISVaultFolder"
    /// OMNIS's own folder inside the vault. Models cannot write in it; only OMNIS's code does.
    public static let ownFolder = "OMNIS"
    public static let inboxNote = "Inbox.md"
    public static let memoryNote = "OMNIS/Memory.md"
    public static let dailyFolder = "Daily"
    /// The folders a vault is given when OMNIS first uses it. Existing ones are left alone.
    public static let folders = ["Daily", "Projects", "People", "Topics", "OMNIS"]

    public static let chosen: @Sendable () -> URL? = {
        guard let path = UserDefaults.standard.string(forKey: folderKey), path.hasPrefix("/") else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return FolderTools.tooWide(url) ? nil : url
    }

    /// The vault the user chose, even if its folder is not there just now. Memory uses this, so a moved
    /// vault does not quietly bring back an older list from before the vault was chosen.
    public static let configured: @Sendable () -> URL? = {
        guard let path = UserDefaults.standard.string(forKey: folderKey), path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return FolderTools.tooWide(url) ? nil : url
    }

    /// True for a place inside the chosen vault's own OMNIS folder, which only OMNIS's code writes in.
    /// A link that opens one note of the vault in Obsidian.
    public static func obsidianLink(for note: URL, root: URL) -> URL? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = note.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { return nil }
        var parts = URLComponents()
        parts.scheme = "obsidian"
        parts.host = "open"
        parts.queryItems = [URLQueryItem(name: "vault", value: root.lastPathComponent),
                            URLQueryItem(name: "file", value: String(path.dropFirst(base.count + 1)))]
        return parts.url
    }

    public static func isOwnPlace(_ url: URL, vault: URL? = chosen()) -> Bool {
        guard let vault else { return false }
        let own = vault.appendingPathComponent(ownFolder).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let real = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        return real == own || real.hasPrefix(own + "/")
    }

    /// The real place of a note OMNIS adds to on its own (Inbox, today's note), after following any link.
    /// Nil if that lands outside the vault or in OMNIS's own folder.
    static func safePlace(_ relative: String, root: URL) -> URL? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let wanted = base.appendingPathComponent(relative)
        let folder = wanted.deletingLastPathComponent().resolvingSymlinksInPath()
        let real = FileManager.default.fileExists(atPath: wanted.path) ? wanted.resolvingSymlinksInPath() : folder.appendingPathComponent(wanted.lastPathComponent)
        guard real.path.hasPrefix(base.path + "/"), !isOwnPlace(real, vault: base) else { return nil }
        return real
    }

    /// Where the memory note is, in a vault.
    public static func memoryFile(in root: URL) -> URL { root.appendingPathComponent(memoryNote) }

    /// The vaults Obsidian has opened on this Mac, most recent first. Read from Obsidian's own list; nothing is changed.
    public static func known(config: URL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")) -> [URL] {
        guard let data = try? Data(contentsOf: config),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = object["vaults"] as? [String: [String: Any]] else { return [] }
        return vaults.values
            .compactMap { entry -> (URL, Double)? in
                guard let path = entry["path"] as? String, path.hasPrefix("/") else { return nil }
                return (URL(fileURLWithPath: path, isDirectory: true), (entry["ts"] as? Double) ?? 0)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// True for a folder Obsidian has opened as a vault: it has Obsidian's settings folder in it.
    public static func isVault(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.appendingPathComponent(".obsidian").path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// Makes the folders and the Inbox note a vault is given, and the memory note with `memory` in it.
    /// Anything already there is left exactly as it is.
    public static func prepare(_ root: URL, memory: [MemoryFact] = [], now: Date = Date(), calendar: Calendar = .current) throws {
        let files = FileManager.default
        for folder in folders {
            try files.createDirectory(at: root.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        let inbox = root.appendingPathComponent(inboxNote)
        if !files.fileExists(atPath: inbox.path) {
            try Data(inboxStart.utf8).write(to: inbox, options: .withoutOverwriting)
        }
        let memoryURL = memoryFile(in: root)
        if !files.fileExists(atPath: memoryURL.path) {
            // What was remembered before is what the user said about themselves: it goes under About you.
            var lines = MarkdownMemory.start.components(separatedBy: "\n")
            for fact in memory {
                MarkdownMemory.insert(MemoryFact(id: MarkdownMemory.id(for: fact.text), text: fact.text, added: fact.added, place: .about),
                                      into: &lines, calendar: calendar)
            }
            try Data(lines.joined(separator: "\n").utf8).write(to: memoryURL, options: .withoutOverwriting)
        }
    }

    static let inboxStart = """
        # Inbox

        Quick thoughts land here, from you or from OMNIS. Sort them into other notes when you have a moment.


        """

    /// "Daily/2026-12-05.md"
    public static func dailyNote(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%@/%04d-%02d-%02d.md", dailyFolder, parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// One Inbox entry: "- 2026-12-05 19:42 · the thought". Kept on one line, so it reads as one item.
    public static func inboxLine(_ text: String, at date: Date, calendar: Calendar = .current) -> String {
        let oneLine = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " / ")
        return "- \(day(date, calendar: calendar)) \(clock(date, calendar: calendar)) \u{00B7} \(oneLine)"
    }

    /// Puts a thought on the end of the Inbox note, making the note if it is not there.
    public static func addToInbox(_ text: String, root: URL, now: Date = Date(), calendar: Calendar = .current) throws {
        let tidy = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tidy.isEmpty else { throw ToolRefusal("there was nothing to add") }
        guard let inbox = safePlace(inboxNote, root: root) else { throw ToolRefusal("the Inbox note leads somewhere outside the vault, so nothing was added") }
        try append(inboxLine(tidy, at: now, calendar: calendar), to: inbox, startingWith: inboxStart)
    }

    /// Adds text on the end of a note, on a line of its own. Nothing already in the note is changed.
    /// A missing note is made, starting with `start`.
    public static func append(_ text: String, to note: URL, startingWith start: String = "") throws {
        let files = FileManager.default
        if !files.fileExists(atPath: note.path) {
            try files.createDirectory(at: note.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try Data((start + text + "\n").utf8).write(to: note, options: .withoutOverwriting); return } catch {
                // Made in the moment between looking and writing: add to it like any other.
                guard files.fileExists(atPath: note.path) else { throw ToolRefusal("the note could not be made") }
            }
        }
        guard let handle = try? FileHandle(forUpdating: note) else { throw ToolRefusal("the note could not be opened to add to") }
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var addition = text + "\n"
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            // A note whose last line has no line ending gets one first, so the addition starts on its own line.
            if handle.readData(ofLength: 1) != Data("\n".utf8) { addition = "\n" + addition }
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(addition.utf8))
    }
}

/// Hearing "add ... to my inbox", "brain dump ..." or "note to self ...". Done at once on this Mac: no model is asked.
public enum VaultPhrases {
    private static let inbox = #"(?:my |the )?(?:inbox|brain ?dump)(?: note)?"#
    private static let patterns: [NSRegularExpression] = [
        #"^(?:please |can you |could you )?(?:add|put|write|save|jot down|note down) (.+?) (?:to|in|into|on) "# + inbox + #"(?: please)?$"#,
        #"^(?:please |can you |could you )?(?:add|put|write|save) (?:to|in|into|on) "# + inbox + #"[,:]? (.+?)$"#,
        #"^(?:brain ?dump|note to self)[,:.]? (.+?)$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// The thought to put in the Inbox note, or nil if this is not a request to.
    public static func inboxNote(_ said: String) -> String? {
        let line = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.count <= 2_000, !line.contains("\n") else { return nil }
        for pattern in patterns {
            guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: line) else { continue }
            var thought = line[range].trimmingCharacters(in: CharacterSet(charactersIn: " ,:\"\u{201C}\u{201D}"))
            if thought.hasSuffix(".") { thought.removeLast() }
            // "Add this to my inbox" names nothing to add: that goes to the model, which can see what "this" is.
            guard thought.count >= 2, !["this", "that", "it", "something", "these", "those", "them", "him", "her"].contains(thought.lowercased()) else { return nil }
            return thought.prefix(1).uppercased() + thought.dropFirst()
        }
        return nil
    }
}

/// Lets a model use the vault: find, list and read notes, put a thought in the Inbox or today's note,
/// and prepare adding to another note or making a new one, which the user confirms.
public final class VaultTools: AssistantTools, @unchecked Sendable {
    public let service = "vault"
    public let toolNames: Set<String> = ["vault_list", "vault_search", "vault_read", "vault_add", "vault_create"]
    /// A note may hold anything pasted into it, such as an email or a web page.
    public let deliversOthersWords = true
    /// The words of notes: reading one, and the lines a search shows. A list of names is not.
    public func deliversOthersWords(for tool: String) -> Bool { tool == "vault_read" || tool == "vault_search" }
    private let root: @Sendable () -> URL?
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    /// The checked way of turning a path a model gave into a place inside the vault.
    private let paths = FolderTools(root: { nil })
    private let files = FileManager.default

    static let mostListed = 200
    static let mostFound = 25
    static let mostCharacters = 20_000
    static let mostAdded = 5_000
    static let mostNew = 50_000
    static let mostLooked = 5_000

    public init(root: @escaping @Sendable () -> URL? = Vault.chosen, now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current) {
        self.root = root
        self.now = now
        self.calendar = calendar
    }

    private func vault() throws -> URL {
        guard let root = root() else {
            throw ToolRefusal("no Obsidian vault has been chosen for OMNIS. Tell the user to choose it with \"Choose vault\" in the dashboard's System panel")
        }
        return root
    }

    private func shown(_ url: URL, in root: URL) -> String { CalendarFormatter.clean(paths.shown(url, in: root)) }

    /// Every note in the vault, outside hidden folders, up to a limit.
    private func notes(in root: URL) -> [URL] {
        var found: [URL] = []
        guard let walker = files.enumerator(at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey],
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        while let url = walker.nextObject() as? URL, found.count < Self.mostLooked {
            guard url.pathExtension.lowercased() == "md" else { continue }
            // Put back in the form paths are checked in (/var, not /private/var), and a note linked from outside the vault is passed over.
            let real = url.resolvingSymlinksInPath()
            if real.path.hasPrefix(base + "/") { found.append(real) }
        }
        return found
    }

    /// The note a model means: a path inside the vault, with or without ".md", or a note's name alone when only one note has it.
    func note(_ given: String, in root: URL) -> URL? {
        let tidy = given.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !tidy.isEmpty else { return nil }
        let withEnding = tidy.lowercased().hasSuffix(".md") ? tidy : tidy + ".md"
        if let place = paths.place(withEnding, in: root), (try? place.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            return place
        }
        guard !tidy.contains("/") else { return nil }
        let name = (withEnding as NSString).deletingPathExtension.lowercased()
        let matches = notes(in: root).filter { $0.deletingPathExtension().lastPathComponent.lowercased() == name }
        return matches.count == 1 ? matches[0] : nil
    }

    /// True for a place inside OMNIS's own folder, which only OMNIS's code writes in.
    private func isOwn(_ url: URL, in root: URL) -> Bool {
        let relative = paths.shown(url, in: root)
        return relative.lowercased() == Vault.ownFolder.lowercased() || relative.lowercased().hasPrefix(Vault.ownFolder.lowercased() + "/")
    }

    /// The Inbox note and today's daily note: places where a thought is added at once, as the user would jot it.
    private func isQuickPlace(_ relative: String) -> Bool {
        let lowered = relative.lowercased()
        return lowered == Vault.inboxNote.lowercased() || lowered == Vault.dailyNote(for: now(), calendar: calendar).lowercased()
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        let root = try vault()
        switch tool {
        case "vault_list":
            guard let place = paths.place(arguments["folder"] ?? "", in: root) else { throw ToolRefusal("there is no such folder in the vault") }
            guard let names = try? files.contentsOfDirectory(at: place, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                                                             options: [.skipsHiddenFiles]) else { throw ToolRefusal("that is not a folder that can be listed") }
            let lines = names.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .prefix(Self.mostListed).map { url -> String in
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                    if values?.isDirectory == true { return "\(shown(url, in: root))/ | folder" }
                    let changed = values?.contentModificationDate.map { Vault.day($0, calendar: calendar) } ?? ""
                    return "\(shown(url, in: root)) | changed \(changed)"
                }
            let more = names.count > Self.mostListed ? "\n(\(names.count - Self.mostListed) more not shown.)" : ""
            return .read(content: ToolArguments.fenced("What is in \(shown(place, in: root)) in the user's Obsidian vault. Names only.",
                                                       (lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")) + more), note: "Listed your vault")
        case "vault_search":
            let wanted = CalendarFormatter.clean(arguments["words"] ?? arguments["query"] ?? "").lowercased()
            let words = wanted.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 }
            guard !words.isEmpty else { throw ToolRefusal("say a word or two to look for in the notes") }
            var found: [(String, Int)] = []
            for url in notes(in: root) {
                guard !FolderTools.looksSecret(url) else { continue }
                let name = paths.shown(url, in: root).lowercased()
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let text = size <= FolderTools.mostBytes ? (FolderTools.text(of: url) ?? "") : ""
                let lowered = text.lowercased()
                // Every word must be in the note's name or its text.
                guard words.allSatisfy({ name.contains($0) || lowered.contains($0) }) else { continue }
                let line = text.split(whereSeparator: \.isNewline).first { line in words.contains { line.lowercased().contains($0) } }
                let snippet = line.map { " | " + CalendarFormatter.clean(String($0.prefix(160))) } ?? ""
                let score = words.filter { name.contains($0) }.count * 10 + words.reduce(0) { $0 + lowered.components(separatedBy: $1).count - 1 }
                found.append((shown(url, in: root) + snippet, score))
            }
            let best = found.sorted { $0.1 > $1.1 }.prefix(Self.mostFound).map(\.0)
            return .read(content: ToolArguments.fenced("Notes in the user's vault with \"\(words.joined(separator: " "))\", best first, with one line of each.",
                                                       best.isEmpty ? "(none found)" : best.joined(separator: "\n")), note: "Searched your notes")
        case "vault_read":
            guard let place = note(arguments["note"] ?? "", in: root) else {
                throw ToolRefusal("there is no such note in the vault, or more than one has that name. Use vault_search or vault_list first")
            }
            guard !FolderTools.looksSecret(place) else { throw ToolRefusal("that note's name says it holds passwords or keys, and OMNIS does not read those") }
            let size = (try? place.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= FolderTools.mostBytes, let text = FolderTools.text(of: place) else { throw ToolRefusal("that note cannot be read here") }
            let cut = String(text.prefix(Self.mostCharacters))
            let more = text.count > cut.count ? "\n(Only the first part is shown: the note is longer.)" : ""
            return .read(content: ToolArguments.fenced("The note \(shown(place, in: root)) from the user's vault.", cut) + more, note: "Read 1 note")
        case "vault_add":
            let text = (arguments["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= Self.mostAdded else { throw ToolRefusal("say what to add, in no more than \(Self.mostAdded) characters") }
            guard !MemoryStore.looksSecret(text) else { throw ToolRefusal("that looks like a password, a code or a key, and OMNIS does not write those into notes") }
            let given = (arguments["note"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let today = Vault.dailyNote(for: now(), calendar: calendar)
            let wanted = given.isEmpty || given.lowercased() == "inbox" ? Vault.inboxNote : given.lowercased() == "today" ? today : given
            let target: URL
            if let quick = [Vault.inboxNote, today].first(where: { $0.lowercased() == wanted.lowercased() || $0.lowercased() == (wanted + ".md").lowercased() }) {
                // The Inbox and today's note are made if they are missing.
                target = root.appendingPathComponent(quick)
            } else {
                guard let found = note(wanted, in: root) else {
                    throw ToolRefusal("there is no such note in the vault. Use vault_search to find it, or vault_create to make a new one")
                }
                target = found
            }
            let relative = paths.shown(target, in: root)
            guard !isOwn(target, in: root) else { throw ToolRefusal("OMNIS's own folder in the vault is changed only by OMNIS. To remember something, use memory_remember") }
            guard !FolderTools.looksSecret(target) else { throw ToolRefusal("that note cannot be added to") }
            // A thought for the Inbox or today goes in at once, unless the chat holds words from someone else, which could be what asks.
            if isQuickPlace(relative), access.remembers {
                try write(add: text, to: relative, in: root)
                return .done(content: "Added to \(relative) in the user's vault.", note: "Added to \(relative)")
            }
            return .proposal(ActionProposal(service: service, kind: "vault_add", heading: "Add to note", title: CalendarFormatter.clean(relative),
                                            rows: [ChangeRow("Adds", NotesTools.preview(text)), ChangeRow("At", "the end of the note")],
                                            confirmLabel: "Add", payload: ["action": "add", "note": relative, "text": text]))
        case "vault_create":
            let text = arguments["text"] ?? ""
            var given = (arguments["note"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !given.lowercased().hasSuffix(".md") { given += ".md" }
            guard let place = paths.place(given, in: root, mustExist: false), !place.lastPathComponent.hasPrefix("."), place.lastPathComponent.count > 3 else {
                throw ToolRefusal("say where in the vault the new note goes, with its name, like \"Projects/Voyager\"")
            }
            guard !isOwn(place, in: root) else { throw ToolRefusal("OMNIS's own folder in the vault is changed only by OMNIS") }
            guard !files.fileExists(atPath: place.path) else { throw ToolRefusal("a note with that name is already there, and OMNIS does not write over notes. Use vault_add to add to it") }
            guard files.fileExists(atPath: place.deletingLastPathComponent().path) else { throw ToolRefusal("that folder is not in the vault. Use vault_list to see the folders") }
            guard !FolderTools.looksSecret(place), !text.isEmpty, text.count <= Self.mostNew else { throw ToolRefusal("that note cannot be made: it needs some text, not too long, and an ordinary name") }
            guard !MemoryStore.looksSecret(text) else { throw ToolRefusal("that looks like it holds a password, a code or a key, and OMNIS does not write those into notes") }
            let name = paths.shown(place, in: root)
            return .proposal(ActionProposal(service: service, kind: "vault_create", heading: "New note", title: CalendarFormatter.clean(name),
                                            rows: [ChangeRow("Size", "\(text.count) characters"), ChangeRow("Says", NotesTools.preview(text))],
                                            confirmLabel: "Create note", payload: ["action": "create", "note": name, "text": text]))
        default:
            throw ToolRefusal("that is not something OMNIS can do with the vault")
        }
    }

    /// Adds to a note: the Inbox gets a dated line, today's note a timed one, any other note the text as it is.
    private func write(add text: String, to relative: String, in root: URL) throws {
        let url = root.appendingPathComponent(relative)
        let date = now()
        if relative.lowercased() == Vault.inboxNote.lowercased() {
            try Vault.addToInbox(text, root: root, now: date, calendar: calendar)
        } else if relative.lowercased() == Vault.dailyNote(for: date, calendar: calendar).lowercased() {
            guard let url = Vault.safePlace(relative, root: root) else { throw ToolRefusal("today's note leads somewhere outside the vault, so nothing was added") }
            let oneLine = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " / ")
            try Vault.append("- \(Vault.clock(date, calendar: calendar)) \(oneLine)", to: url, startingWith: "# \(Vault.day(date, calendar: calendar))\n\n")
        } else {
            try Vault.append("\n" + text, to: url)
        }
    }

    /// Everything is checked again: the vault may have changed since the preview was shown.
    public func perform(_ proposal: ActionProposal) async throws -> String {
        let root = try vault()
        let text = proposal.payload["text"] ?? ""
        switch proposal.payload["action"] {
        case "add":
            let relative = proposal.payload["note"] ?? ""
            let isQuick = isQuickPlace(relative)
            guard !text.isEmpty, isQuick || note(relative, in: root) != nil else { throw ToolRefusal("that note is no longer there") }
            if !isQuick, let place = note(relative, in: root), isOwn(place, in: root) || FolderTools.looksSecret(place) { throw ToolRefusal("that note cannot be added to") }
            try write(add: text, to: relative, in: root)
            return "Added to \(relative)"
        case "create":
            guard let place = paths.place(proposal.payload["note"] ?? "", in: root, mustExist: false), !text.isEmpty, !isOwn(place, in: root),
                  !files.fileExists(atPath: place.path), !FolderTools.looksSecret(place) else { throw ToolRefusal("that note can no longer be made there") }
            do { try Data(text.utf8).write(to: place, options: .withoutOverwriting) } catch { throw ToolRefusal("the note could not be made: something is already there") }
            return "Created \(paths.shown(place, in: root))"
        default:
            throw ToolRefusal("there is nothing to do")
        }
    }
}
