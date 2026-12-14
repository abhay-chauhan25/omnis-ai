import Foundation

/// A note in the vault's Projects, People or Topics folder: something the user keeps about one thing,
/// found by its name or by any other name listed in its `aliases`.
public struct NamedNote: Equatable, Sendable {
    /// Its path inside the vault, such as "Topics/ART1010.md".
    public var path: String
    public var title: String
    public var aliases: [String]
    /// The note without its properties block.
    public var body: String
    /// `private: true` in its properties: used like a Private memory line.
    public var isPrivate: Bool
    public var modified: Date

    public var names: [String] { [title] + aliases }
}

public enum NamedNotes {
    /// The folders whose notes are found by name. Inbox and daily notes are not: they hold whatever was jotted down.
    public static let folders = ["Projects", "People", "Topics"]
    static let mostNotesPerFolder = 400
    static let mostNoteBytes = 64_000
    /// The most of one note passed with a message.
    public static let mostShown = 2_000
    public static let mostPerMessage = 2

    /// Reads a note's properties: its other names and whether it is private.
    public static func read(_ raw: String, path: String, modified: Date = Date()) -> NamedNote {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var aliases: [String] = []
        var isPrivate = false
        var body = text
        let lines = text.components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            if let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
                var inAliases = false
                for line in lines[1..<end] {
                    // A comment after a value is not part of it.
                    let trimmed = line.components(separatedBy: " #")[0].trimmingCharacters(in: .whitespaces)
                    if inAliases, trimmed.hasPrefix("- ") {
                        aliases.append(unquote(String(trimmed.dropFirst(2))))
                        continue
                    }
                    inAliases = false
                    let parts = trimmed.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard let key = parts.first?.lowercased() else { continue }
                    let value = parts.count > 1 ? parts[1] : ""
                    if key == "aliases" || key == "alias" {
                        if value.isEmpty {
                            inAliases = true
                        } else {
                            let inner = value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
                            aliases += inner.split(separator: ",").map { unquote(String($0)) }
                        }
                    } else if key == "private" {
                        // Anything but a plain no counts as private: a note the user marked is never treated as public by mistake.
                        isPrivate = !["false", "no", "off", "0", ""].contains(unquote(value).lowercased())
                    }
                }
                body = lines[(end + 1)...].joined(separator: "\n")
            } else if text.lowercased().contains("private") {
                // Properties that never close cannot be read; one that mentions being private is taken at its word.
                isPrivate = true
            }
        }
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return NamedNote(path: path, title: title, aliases: aliases.filter { !$0.isEmpty }.prefix(20).map { $0 },
                         body: body.trimmingCharacters(in: .whitespacesAndNewlines), isPrivate: isPrivate, modified: modified)
    }

    private static func unquote(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    /// Every named note in the vault. Notes linked from outside the vault are passed over.
    /// A note unchanged since it was last read is not read again.
    public static func all(in root: URL) -> [NamedNote] {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        var found: [NamedNote] = []
        var seen = Set<String>()
        for folder in folders {
            var inFolder = 0
            let start = root.appendingPathComponent(folder, isDirectory: true)
            guard let walker = FileManager.default.enumerator(at: start, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                                                              options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let url = walker.nextObject() as? URL, inFolder < mostNotesPerFolder {
                guard url.pathExtension.lowercased() == "md" else { continue }
                let real = url.resolvingSymlinksInPath()
                guard real.path.hasPrefix(base + "/"), seen.insert(real.path).inserted else { continue }
                let values = try? real.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                guard (values?.fileSize ?? 0) <= mostNoteBytes else { continue }
                let modified = values?.contentModificationDate ?? .distantPast
                if let kept = cache.withLock({ $0[real.path] }), kept.modified == modified {
                    found.append(kept)
                } else if let text = try? String(contentsOf: real, encoding: .utf8) {
                    let note = read(text, path: String(real.path.dropFirst(base.count + 1)), modified: modified)
                    cache.withLock { $0[real.path] = note }
                    found.append(note)
                }
                inFolder += 1
            }
        }
        cache.withLock { kept in if kept.count > mostNotesPerFolder * folders.count * 2 { kept = kept.filter { seen.contains($0.key) } } }
        return found
    }

    private static let cache = Locked<[String: NamedNote]>([:])

    /// The words of a name or a message, lowercased, without punctuation.
    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// True when the message names this: its words in order, or run together ("ART 1010" and "art1010" are the same).
    public static func mentions(_ message: String, name: String) -> Bool {
        let wanted = words(name)
        let joined = wanted.joined()
        guard joined.count >= 3 else { return false }
        let said = words(message)
        guard !said.isEmpty else { return false }
        for start in said.indices {
            var run = ""
            for end in start..<min(start + 4, said.count) {
                run += said[end]
                if run == joined { return true }
                if run.count >= joined.count { break }
            }
            if wanted.count > 1, start + wanted.count <= said.count, Array(said[start..<start + wanted.count]) == wanted { return true }
        }
        return false
    }

    /// The notes a message names, longest name first, so "OMNIS memory" wins over "OMNIS".
    public static func named(in message: String, among notes: [NamedNote]) -> [NamedNote] {
        notes.compactMap { note -> (NamedNote, Int)? in
            let best = note.names.filter { mentions(message, name: $0) }.map(\.count).max()
            return best.map { (note, $0) }
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    /// A note cut into passages of about a paragraph, for finding the part of it a question is about.
    public static func passages(of note: NamedNote, size: Int = 700) -> [String] {
        var passages: [String] = []
        var current = ""
        for paragraph in note.body.components(separatedBy: "\n\n") {
            let tidy = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tidy.isEmpty else { continue }
            if !current.isEmpty, current.count + tidy.count > size {
                passages.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n\n") + String(tidy.prefix(size * 2))
        }
        if !current.isEmpty { passages.append(current) }
        // Each passage says which note it is from, so it means something on its own.
        return passages.map { "\(note.title): \($0)" }
    }
}

/// What memory adds to one message.
public struct Recalled: Equatable, Sendable {
    public struct Note: Equatable, Sendable {
        public var title: String
        public var path: String
        public var text: String
    }

    public var lines: [String] = []
    public var notes: [Note] = []
    /// True when a Private line or a private note is among them: the chat then counts as personal.
    public var personal = false
    /// True when a note is among them. A note may hold text from elsewhere, so a web search from this
    /// message asks first, as for anything sensitive.
    public var sensitive: Bool { !notes.isEmpty || personal }

    public var isEmpty: Bool { lines.isEmpty && notes.isEmpty }
    public init(lines: [String] = [], notes: [Note] = [], personal: Bool = false) {
        self.lines = lines
        self.notes = notes
        self.personal = personal
    }
}

/// Finds what OMNIS remembers that matters for a message: remembered lines by their words and by their
/// meaning, and the notes the message names.
public final class MemoryRecall: @unchecked Sendable {
    private let store: MemoryStore
    private let index: MemoryIndex?
    private let vault: @Sendable () -> URL?
    /// How long a message waits for meanings before going with matching words alone.
    private let wait: TimeInterval

    public init(store: MemoryStore, index: MemoryIndex?, vault: @escaping @Sendable () -> URL?, wait: TimeInterval = 2.5) {
        self.store = store
        self.index = index
        self.vault = vault
        self.wait = wait
    }

    /// What to pass with one message. `skipping` is what the model was already given at the start.
    public func recall(for question: String, skipping already: Set<String> = []) async -> Recalled {
        var result = Recalled()
        let words = store.recall(for: question, skipping: already)
        let facts = store.facts().filter { $0.place.isUsed && !already.contains($0.promptLine) }

        let notes = vault().map(NamedNotes.all(in:)) ?? []
        let named = NamedNotes.named(in: question, among: notes).prefix(NamedNotes.mostPerMessage)
        // Passages of the other notes, found by meaning when no note is named that covers them.
        let passages = notes.filter { note in !note.isPrivate && !named.contains(where: { $0.path == note.path }) }
            .flatMap { NamedNotes.passages(of: $0) }

        var chosen: [MemoryFact] = []
        var passage: String?
        let texts = facts.map(\.text)
        // Nothing indexed yet (on battery, or before the first pass): no need to wake the model for the question.
        if let index, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, index.known(texts + passages) > 0 {
            let ranked = try? await withDeadline(wait) { try await index.rank(question, among: [texts, passages]) }
            for (text, score) in ranked?[0] ?? [] {
                guard let fact = facts.first(where: { $0.text == text }) else { continue }
                let needed = fact.place == .personal ? MemoryIndex.likeEnoughForPrivate : MemoryIndex.likeEnough
                if score >= needed { chosen.append(fact) }
                if chosen.count >= MemoryStore.mostRecalled { break }
            }
            if let best = ranked?[1].first, best.score >= MemoryIndex.likeEnoughForPassage { passage = best.text }
        }
        // Lines found by meaning first, then those that share words, within the usual limits.
        var characters = 0
        for line in chosen.map(\.promptLine) + words.lines where !result.lines.contains(line) {
            guard result.lines.count < MemoryStore.mostRecalled else { break }
            characters += line.count
            if characters > MemoryStore.maxRecallCharacters { break }
            result.lines.append(line)
        }
        result.personal = facts.contains { $0.place == .personal && result.lines.contains($0.promptLine) }

        for note in named {
            let text = note.body.count > NamedNotes.mostShown ? String(note.body.prefix(NamedNotes.mostShown)) + "\n[\u{2026} the rest of the note is not shown]" : note.body
            guard !text.isEmpty else { continue }
            result.notes.append(.init(title: note.title, path: note.path, text: text))
            if note.isPrivate { result.personal = true }
        }
        if let passage, let note = notes.first(where: { !$0.isPrivate && passage.hasPrefix($0.title + ": ") }) {
            result.notes.append(.init(title: note.title, path: note.path, text: String(passage.dropFirst(note.title.count + 2)) + "\n[a part of the note]"))
        }
        return result
    }

    /// A search of memory a model asked for: remembered lines and passages of named notes, by meaning and by words.
    /// Private lines and private notes are never in it; they come only with a message that is about them.
    public func search(_ query: String) async -> String {
        let facts = store.facts().filter { $0.place.isUsed && $0.place != .personal }
        var lines: [String] = []
        var passages: [String] = []
        let notes = vault().map(NamedNotes.all(in:))?.filter { !$0.isPrivate } ?? []
        let texts = facts.map(\.text)
        let chunks = notes.flatMap { NamedNotes.passages(of: $0) }
        if let index, index.known(texts + chunks) > 0 {
            if let ranked = try? await withDeadline(wait * 2, { try await index.rank(query, among: texts) }) {
                lines = ranked.filter { $0.score >= MemoryIndex.likeEnough - 0.05 }.prefix(12).compactMap { item in facts.first { $0.text == item.text }?.promptLine }
            }
            if let ranked = try? await withDeadline(wait * 2, { try await index.rank(query, among: chunks) }) {
                passages = ranked.filter { $0.score >= MemoryIndex.likeEnough }.prefix(4).map(\.text)
            }
        }
        for line in store.recall(for: query, skipping: Set(lines)).lines where lines.count < 16 {
            if facts.contains(where: { $0.promptLine == line }) { lines.append(line) }
        }
        for note in NamedNotes.named(in: query, among: notes).prefix(2) {
            let first = NamedNotes.passages(of: note).first ?? ""
            if !first.isEmpty, !passages.contains(first) { passages.append(first) }
        }
        guard !lines.isEmpty || !passages.isEmpty else { return "Nothing remembered matches that." }
        var parts: [String] = []
        if !lines.isEmpty { parts.append("Remembered:\n" + lines.map { "- " + $0 }.joined(separator: "\n")) }
        if !passages.isEmpty { parts.append("From the user's notes:\n" + passages.map { "--- \($0)" }.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// Makes the numbers for every remembered line and named-note passage that has none, and forgets those
    /// of what is gone. Skipped on battery. Returns how many were made.
    @discardableResult
    public func refresh(force: Bool = false) async -> Int {
        guard let index, force || !PowerSource.onBattery else { return 0 }
        let facts = store.facts().filter { $0.place.isUsed }.map(\.text)
        let chunks = vault().map { NamedNotes.all(in: $0).filter { !$0.isPrivate }.flatMap { NamedNotes.passages(of: $0) } } ?? []
        let all = facts + chunks
        let made = (try? await index.add(all)) ?? 0
        index.prune(keeping: all)
        return made
    }
}

/// A value shared between threads, reached only while holding its lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
