import Foundation

/// Where a remembered thing sits, which decides how it is used.
public enum MemoryPlace: String, Codable, CaseIterable, Sendable {
    /// Who the user is: always passed to a model.
    case about
    /// Learned from chats: passed when it fits, and always while the list is short.
    case learned
    /// Personal things the user has approved: passed only when a question is about them, and then the
    /// chat counts as holding something personal.
    case personal
    /// Learned but not yet approved: never passed to a model.
    case waiting
    /// Out of date: kept for the record, never passed to a model.
    case history
    /// A line the user wrote under a heading of their own: treated like `learned`.
    case other

    /// The heading for this place in the memory note.
    public var heading: String {
        switch self {
        case .about: return "About you"
        case .learned: return "Learned"
        case .personal: return "Private"
        case .waiting: return "Waiting for you"
        case .history: return "History"
        case .other: return ""
        }
    }

    /// Whether a model may be told it.
    public var isUsed: Bool { self != .waiting && self != .history }

    /// The place a heading in the note stands for.
    /// Only OMNIS's own headings name a place, so a heading of the user's such as "Notes about work" is not mistaken for one.
    static func from(heading: String) -> MemoryPlace {
        let lowered = heading.lowercased().trimmingCharacters(in: .whitespaces)
        if lowered.hasPrefix("about you") || lowered.hasPrefix("about me") { return .about }
        if lowered.hasPrefix("waiting") { return .waiting }
        if lowered.hasPrefix("history") || lowered.hasPrefix("out of date") { return .history }
        if lowered.hasPrefix("private") { return .personal }
        if lowered.hasPrefix("learned") || lowered.hasPrefix("learnt") { return .learned }
        return .other
    }
}

/// One thing OMNIS remembers about the user.
public struct MemoryFact: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var text: String
    public var added: Date
    /// How it came to be remembered: "added" (by the user), "stated" (the user said it in a chat),
    /// "guess" (inferred from a chat, not confirmed) or "imported".
    public var origin: String
    /// Where it came from, such as a chat's name.
    public var source: String?
    public var place: MemoryPlace

    public var isGuess: Bool { origin == "guess" }

    public init(id: UUID = UUID(), text: String, added: Date, origin: String = "added", source: String? = nil, place: MemoryPlace = .about) {
        self.id = id
        self.text = text
        self.added = added
        self.origin = origin
        self.source = source
        self.place = place
    }

    // A list saved before these were kept reads as things the user added, always used.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        text = try values.decode(String.self, forKey: .text)
        added = try values.decode(Date.self, forKey: .added)
        origin = try values.decodeIfPresent(String.self, forKey: .origin) ?? "added"
        source = try values.decodeIfPresent(String.self, forKey: .source)
        place = try values.decodeIfPresent(MemoryPlace.self, forKey: .place) ?? .about
    }

    /// As a model is shown it: a guess says so.
    public var promptLine: String { isGuess ? "\(text) (a guess, not confirmed)" : text }
}

public enum MemoryError: Error, Equatable, LocalizedError {
    case empty
    case full
    case looksSecret
    case unavailable
    case needsVault

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "The memory note in your vault could not be read or saved just now, so it was left exactly as it is."
        case .needsVault: return "That needs your Obsidian vault. Choose it in the dashboard's System panel."
        case .empty: return "There was nothing to remember."
        case .full: return "OMNIS's memory is full. Remove some lines, or move old ones under History, in Memory."
        case .looksSecret: return "That looks like a password, a code or a key, and OMNIS does not remember those."
        }
    }
}

/// What OMNIS remembers about the user between chats.
///
/// The list is kept in one file on this Mac: a note in the user's Obsidian vault when one is chosen,
/// which the user can edit there, and otherwise a file of OMNIS's own. Who the user is goes to a model
/// at the start of every chat; the rest is passed when a question touches it.
public final class MemoryStore: @unchecked Sendable {
    /// The most kept without a vault, where the whole list is one small file.
    public static let maxFacts = 300
    /// The most kept in a vault's note, not counting History. Only what fits a question is passed to a model,
    /// so the note can be long; this only stops it growing without end.
    public static let maxNoteFacts = 2_000
    public static let maxFactCharacters = 240
    /// The most passed at the start of a chat.
    public static let maxPromptCharacters = 3_000
    /// The most added to one question.
    public static let maxRecallCharacters = 1_500
    public static let mostRecalled = 8

    private let where_: @Sendable () -> URL
    private let lock = NSLock()
    /// What was read last, and from which file as it was then, so a note edited by the user is read again.
    private var loaded: (facts: [MemoryFact], file: URL, changed: Date?)?
    private let now: @Sendable () -> Date
    private let calendar: Calendar

    public convenience init(file: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(place: { file }, now: now)
    }

    /// `place` is asked each time, so choosing or forgetting a vault takes effect at once.
    public init(place: @escaping @Sendable () -> URL, now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current) {
        self.where_ = place
        self.now = now
        self.calendar = calendar
    }

    /// The file the list is in now.
    public var file: URL { where_() }
    private func isNote(_ url: URL) -> Bool { url.pathExtension.lowercased() == "md" }
    /// True when the list is a note in the vault, which is where learning from chats keeps what it finds.
    public var isInVault: Bool { isNote(file) }

    private static func changed(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Call with the lock held.
    private func read() -> [MemoryFact] {
        let url = file
        let changed = Self.changed(url)
        // A note is read afresh every time: the user may have just edited it, and it is small.
        if !isNote(url), let loaded, loaded.file == url, loaded.changed == changed { return loaded.facts }
        let facts: [MemoryFact]
        if isNote(url) {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            var seen = Set<String>()
            // A line the user wrote that looks like a password is never passed on.
            facts = MarkdownMemory.facts(in: text, calendar: calendar, undated: changed ?? now())
                .filter { !Self.looksSecret($0.text) && seen.insert($0.text.lowercased()).inserted }
        } else {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            facts = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([MemoryFact].self, from: $0) } ?? []
        }
        loaded = (facts, url, changed)
        return facts
    }

    /// Changes the note in place: the user's own lines, headings and order are kept. Call with the lock held.
    private func edit(note url: URL, _ change: (inout [String]) -> Void) throws {
        let files = FileManager.default
        // The vault must still be where it was: a moved or missing vault is never made again by OMNIS.
        guard files.fileExists(atPath: url.deletingLastPathComponent().deletingLastPathComponent().path) else { throw MemoryError.unavailable }
        // A note that is there but cannot be read is left alone, never replaced: it holds the user's own lines.
        let current: String
        if files.fileExists(atPath: url.path) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw MemoryError.unavailable }
            current = text
        } else {
            current = MarkdownMemory.start
        }
        var lines = current.components(separatedBy: "\n")
        change(&lines)
        loaded = nil
        do {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(lines.joined(separator: "\n").utf8).write(to: url, options: .atomic)
        } catch {
            throw MemoryError.unavailable
        }
    }

    /// Call with the lock held.
    private func write(_ facts: [MemoryFact]) {
        let file = self.file
        loaded = (facts, file, nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(facts) else { return }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        // The folder may be older than this rule: it is closed to other users each time.
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.deletingLastPathComponent().path)
        try? data.write(to: file, options: .atomic)
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Everything remembered, in the order it is written, including what waits for approval and what is out of date.
    public func facts() -> [MemoryFact] {
        lock.withLock { read() }
    }

    /// One sentence, on one line, within the length limit.
    public static func tidy(_ text: String) -> String {
        let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return String(oneLine.prefix(maxFactCharacters))
    }

    /// True for text that reads like a password, a sign-in code or a key.
    /// Such things belong in the Keychain, never in a list a model is shown.
    public static func looksSecret(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let named = #"\b(password|passcode|passphrase|pin|pin code|verification code|security code|api key|secret key|token|ssn|social security number)\b"#
        if lowered.range(of: named, options: .regularExpression) != nil {
            // "…is hunter2", "password: x", or anything with a digit in it beside the word.
            if lowered.range(of: #"\b(is|are)\b|[:=]|\S*\d\S*"#, options: .regularExpression) != nil { return true }
            // "my password hunter": the word and then the thing itself. "Password manager" is talk about passwords, not one.
            if lowered.range(of: named.dropLast(2) + #"\s+(?!managers?\b)\S+\s*$"#, options: .regularExpression) != nil { return true }
        }
        // A card number, or a bank account number in the international form.
        if text.range(of: #"\b(?:\d[ -]?){13,19}\b"#, options: .regularExpression) != nil { return true }
        if text.range(of: #"\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]){11,30}\b"#, options: .regularExpression) != nil { return true }
        // A long unbroken run of letters and digits mixed together, the shape of a key.
        return text.range(of: #"\b(?=[A-Za-z0-9_\-]*\d)(?=[A-Za-z0-9_\-]*[A-Za-z])[A-Za-z0-9_\-]{24,}\b"#, options: .regularExpression) != nil
    }

    /// Adds one thing the user asked to remember, as a fact about who they are. The same sentence twice is kept once.
    @discardableResult
    public func add(_ text: String) throws -> MemoryFact {
        let tidy = isNote(file) ? (MarkdownMemory.parse("- " + Self.tidy(text))?.text ?? Self.tidy(text)) : Self.tidy(text)
        guard !tidy.isEmpty else { throw MemoryError.empty }
        guard !Self.looksSecret(tidy) else { throw MemoryError.looksSecret }
        return try lock.withLock {
            var facts = read()
            if let same = facts.first(where: { $0.text.caseInsensitiveCompare(tidy) == .orderedSame }) {
                // Said again by the user: whatever it was before, it is now theirs and in use.
                if isNote(file), !same.place.isUsed || same.isGuess {
                    let kept = MemoryFact(id: same.id, text: same.text, added: same.added, origin: "added", source: same.source, place: .about)
                    try edit(note: file) { lines in MarkdownMemory.remove(same.id, from: &lines); MarkdownMemory.insert(kept, into: &lines, calendar: calendar) }
                    return kept
                }
                return same
            }
            guard !full(facts) else { throw MemoryError.full }
            let fact = MemoryFact(text: tidy, added: now())
            if isNote(file) {
                let placed = MemoryFact(id: MarkdownMemory.id(for: tidy), text: tidy, added: fact.added)
                try edit(note: file) { MarkdownMemory.insert(placed, into: &$0, calendar: calendar) }
                return placed
            }
            facts.append(fact)
            write(facts)
            return fact
        }
    }

    /// True when no more can be added. In a vault's note, what is in History does not count.
    public func isFull() -> Bool {
        lock.withLock { full(read()) }
    }

    private func full(_ facts: [MemoryFact]) -> Bool {
        guard isNote(file) else { return facts.count >= Self.maxFacts }
        return facts.filter { $0.place != .history }.count >= Self.maxNoteFacts
    }

    /// Keeps something learned from a chat. False if it is already remembered, in any place.
    /// Only in the vault's note, where it can be seen, changed and taken out.
    @discardableResult
    public func learn(_ text: String, origin: String, source: String?, place: MemoryPlace) throws -> Bool {
        // In the form the note reads it back, so the line can be found again by its words.
        let tidy = MarkdownMemory.parse("- " + Self.tidy(text))?.text ?? Self.tidy(text)
        guard !tidy.isEmpty else { throw MemoryError.empty }
        guard !Self.looksSecret(tidy) else { throw MemoryError.looksSecret }
        return try lock.withLock {
            guard isNote(file) else { throw MemoryError.needsVault }
            let facts = read()
            guard !facts.contains(where: { $0.text.caseInsensitiveCompare(tidy) == .orderedSame }) else { return false }
            guard !full(facts) else { throw MemoryError.full }
            let fact = MemoryFact(id: MarkdownMemory.id(for: tidy), text: tidy, added: now(), origin: origin,
                                  source: source.map(MarkdownMemory.cleanSource), place: place)
            try edit(note: file) { MarkdownMemory.insert(fact, into: &$0, calendar: calendar) }
            return true
        }
    }

    /// Moves a remembered thing to another place, such as from Waiting to Private once approved, or into
    /// History when it is out of date. A new `origin` replaces the old one, as when a guess is confirmed.
    /// False when there is no such thing to move.
    @discardableResult
    public func move(_ id: UUID, to place: MemoryPlace, origin: String? = nil) throws -> Bool {
        try lock.withLock {
            guard isNote(file), let fact = read().first(where: { $0.id == id }) else { return false }
            var moved = fact
            moved.place = place
            if let origin { moved.origin = origin }
            try edit(note: file) { lines in
                MarkdownMemory.remove(id, from: &lines)
                MarkdownMemory.insert(moved, into: &lines, calendar: calendar)
            }
            return true
        }
    }

    public func update(_ id: UUID, to text: String) throws {
        let tidy = Self.tidy(text)
        guard !tidy.isEmpty else { throw MemoryError.empty }
        guard !Self.looksSecret(tidy) else { throw MemoryError.looksSecret }
        try lock.withLock {
            var facts = read()
            guard let index = facts.firstIndex(where: { $0.id == id }) else { return }
            if isNote(file) {
                // Changed by the user's hand: it is now theirs, and no longer a guess.
                var changed = facts[index]
                changed.text = tidy
                if changed.isGuess { changed.origin = "stated" }
                try edit(note: file) { lines in MarkdownMemory.replace(id, with: changed, in: &lines, calendar: calendar) }
                return
            }
            facts[index].text = tidy
            write(facts)
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            let facts = read()
            guard facts.contains(where: { $0.id == id }) else { return }
            // A note that cannot be changed just now is left as it is; the fact stays listed, so nothing seems forgotten that is not.
            if isNote(file) { try? edit(note: file) { MarkdownMemory.remove(id, from: &$0) }; return }
            write(facts.filter { $0.id != id })
        }
    }

    public func removeAll() {
        lock.withLock {
            if isNote(file) { try? edit(note: file) { lines in lines.removeAll { MarkdownMemory.parse($0, calendar: calendar) != nil } } } else { write([]) }
        }
    }

    /// What is passed at the start of a chat: who the user is, then what was learned, newest first, within the limit.
    /// Private things are not in it; they are passed only when a question is about them.
    public func promptLines() -> [String] {
        let used = facts().filter { $0.place.isUsed && $0.place != .personal }
        let first = used.filter { $0.place == .about }
        let rest = used.filter { $0.place != .about }.sorted { $0.added > $1.added }
        var lines: [String] = []
        var characters = 0
        for fact in first + rest {
            characters += fact.promptLine.count
            if characters > Self.maxPromptCharacters { break }
            lines.append(fact.promptLine)
        }
        return lines
    }

    /// What else may matter for one question: remembered things that share words with it and were not
    /// passed already. `personal` is true when a private one is among them.
    public func recall(for question: String, skipping already: Set<String> = []) -> (lines: [String], personal: Bool) {
        let wanted = Set(Self.keywords(question))
        guard !wanted.isEmpty else { return ([], false) }
        let scored = facts().filter { $0.place.isUsed && !already.contains($0.promptLine) }
            .map { ($0, wanted.intersection(Self.keywords($0.text)).count) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.added > $1.0.added }
        var lines: [String] = []
        var personal = false
        var characters = 0
        for (fact, _) in scored.prefix(Self.mostRecalled) {
            characters += fact.promptLine.count
            if characters > Self.maxRecallCharacters { break }
            lines.append(fact.promptLine)
            if fact.place == .personal { personal = true }
        }
        return (lines, personal)
    }

    /// The remembered thing that best matches a few words, for "forget that…".
    /// Nil unless one fact stands clear of the rest.
    public func match(_ words: String) -> MemoryFact? {
        let wanted = Set(Self.keywords(words))
        guard !wanted.isEmpty else { return nil }
        let scored = facts().filter { $0.place.isUsed }.map { fact in (fact, wanted.intersection(Self.keywords(fact.text)).count) }
            .filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        guard let best = scored.first else { return nil }
        if scored.count > 1, scored[1].1 == best.1 { return nil }
        return best.0
    }

    private static let small: Set<String> = ["the", "a", "an", "my", "i", "is", "are", "that", "to", "of", "and", "in", "on", "for",
                                             "user", "users", "their", "they", "about", "it", "me", "you", "your", "what", "forget",
                                             "do", "does", "did", "how", "can", "with", "this", "be", "was", "at", "or", "so", "if", "when",
                                             "should", "would", "could", "will", "have", "has", "not", "any", "some", "there", "from",
                                             "who", "why", "where", "which", "tell", "know", "please", "omnis", "now", "today", "just"]

    /// The words that carry meaning, with a plural's final s taken off so "projects" finds "project",
    /// and a course code always run together.
    static func keywords(_ text: String) -> [String] {
        let lowered = text.lowercased()
        var words = lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // A code written with a space, like "ART 1010", also counts as the one word "art1010", and the other way round.
        let codes = #"\b([a-z]{2,4})[ -]?(\d{4})\b"#
        if let pattern = try? NSRegularExpression(pattern: codes) {
            let whole = lowered as NSString
            for match in pattern.matches(in: lowered, range: NSRange(location: 0, length: whole.length)) {
                let joined = whole.substring(with: match.range(at: 1)) + whole.substring(with: match.range(at: 2))
                if !words.contains(joined) { words.append(joined) }
                words += [whole.substring(with: match.range(at: 1)), whole.substring(with: match.range(at: 2))].filter { !words.contains($0) }
            }
        }
        return words.filter { $0.count > 1 && !small.contains($0) }
            .map { $0.count > 3 && $0.hasSuffix("s") && !$0.hasSuffix("ss") ? String($0.dropLast()) : $0 }
    }

}

/// OMNIS's memory as a note in the vault: one remembered thing a line, as a list, under headings that
/// say how each is used.
///
/// The user can edit the note in Obsidian. Their own headings, order and other lines are kept: OMNIS adds
/// a line at the end of a section, and changes or removes only the lines it is asked to.
enum MarkdownMemory {
    static let start = """
        # What OMNIS remembers

        Every list line in this note is something OMNIS remembers. Edit, move or delete lines whenever you like; \
        OMNIS reads this note fresh each time. Never put passwords or codes here: lines that look like one are skipped.

        **About you** goes to Claude, or the model on this Mac, at the start of every chat.
        **Learned** is what OMNIS picked up from your chats. It is used when it fits a question. A line marked *guess* was inferred, not said.
        **Private** is used only when a question is about it, and then web searches in that chat ask first.
        **Waiting for you** is never used. Move a line to Private to keep it, or delete it.
        **History** is what is out of date. It is never used.

        ## About you

        ## Learned

        ## Private

        ## Waiting for you

        ## History

        """

    /// The note on the end of a line: "(added 2026-12-05)", "(stated 2026-12-05 · chat “Voyager auth”)".
    private static let stamp = try? NSRegularExpression(pattern: #"\s*\((added|stated|guess|imported)\s+(\d{4})-(\d{2})-(\d{2})(?:\s*\x{00B7}\s*([^)]*))?\)\s*$"#,
                                                        options: [.caseInsensitive])
    private static let heading = try? NSRegularExpression(pattern: #"^(#{1,6})\s+(.*?)\s*#*\s*$"#)

    static func cleanSource(_ source: String) -> String {
        String(MemoryStore.tidy(source).replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").prefix(80))
    }

    static func line(for fact: MemoryFact, calendar: Calendar = .current) -> String {
        let source = fact.source.map { " \u{00B7} \(cleanSource($0))" } ?? ""
        return "- \(fact.text)  (\(fact.origin) \(Vault.day(fact.added, calendar: calendar))\(source))"
    }

    /// Kept for the first stage's callers: a line the user added.
    static func line(for text: String, added: Date, calendar: Calendar = .current) -> String {
        line(for: MemoryFact(text: text, added: added), calendar: calendar)
    }

    struct Parsed {
        var text: String
        var added: Date?
        var origin: String
        var source: String?
    }

    /// The text of a list line and what is noted after it, or nil if the line is not a list item.
    static func parse(_ line: String, calendar: Calendar = .current) -> Parsed? {
        guard line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") else { return nil }
        var text = String(line.dropFirst(2))
        // A task box is part of a list too; the box itself is not part of the fact.
        if let box = text.range(of: #"^\[[ xX]\]\s*"#, options: .regularExpression) { text.removeSubrange(box) }
        var added: Date?
        var origin = "added"
        var source: String?
        let whole = text as NSString
        if let stamp, let match = stamp.firstMatch(in: text, range: NSRange(location: 0, length: whole.length)) {
            origin = whole.substring(with: match.range(at: 1)).lowercased()
            var parts = DateComponents()
            parts.year = Int(whole.substring(with: match.range(at: 2)))
            parts.month = Int(whole.substring(with: match.range(at: 3)))
            parts.day = Int(whole.substring(with: match.range(at: 4)))
            parts.hour = 12
            added = calendar.date(from: parts)
            if match.range(at: 5).location != NSNotFound {
                let said = whole.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces)
                source = said.isEmpty ? nil : said
            }
            text = whole.substring(to: match.range.location)
        }
        let tidy = MemoryStore.tidy(text)
        return tidy.isEmpty ? nil : Parsed(text: tidy, added: added, origin: origin, source: source)
    }

    /// The heading a line is, as its level and words, or nil.
    static func headingOf(_ line: String) -> (level: Int, title: String)? {
        let whole = line as NSString
        guard let heading, let match = heading.firstMatch(in: line, range: NSRange(location: 0, length: whole.length)) else { return nil }
        return (match.range(at: 1).length, whole.substring(with: match.range(at: 2)))
    }

    /// The headings that start a section, read exactly as `facts(in:)` reads them.
    static func sectionStarts(_ lines: [String]) -> [(index: Int, place: MemoryPlace)] {
        var level = 1
        var starts: [(Int, MemoryPlace)] = []
        for (index, line) in lines.enumerated() {
            guard let heading = headingOf(line) else { continue }
            if heading.level == 1 { level = 1; continue }
            if level > 1, heading.level > level { continue }
            level = heading.level
            starts.append((index, MemoryPlace.from(heading: heading.title)))
        }
        return starts
    }

    /// Every remembered thing in a note, each with the place its heading gives it.
    static func facts(in text: String, calendar: Calendar, undated: Date) -> [MemoryFact] {
        var place = MemoryPlace.other
        var level = 1
        var found: [MemoryFact] = []
        for line in text.components(separatedBy: "\n") {
            if let heading = headingOf(line) {
                if heading.level == 1 {
                    // The note's own title, at the top, is not a section.
                    place = .other
                    level = 1
                } else if level > 1, heading.level > level {
                    // A heading of the user's inside a section is part of it: under Waiting, it still waits.
                } else {
                    place = MemoryPlace.from(heading: heading.title)
                    level = heading.level
                }
                continue
            }
            guard let parsed = parse(line, calendar: calendar) else { continue }
            found.append(MemoryFact(id: id(for: parsed.text), text: parsed.text, added: parsed.added ?? undated,
                                    origin: parsed.origin, source: parsed.source, place: place))
        }
        return found
    }

    private static func matches(_ line: String, _ id: UUID, calendar: Calendar = .current) -> Bool {
        parse(line, calendar: calendar).map { Self.id(for: $0.text) == id } ?? false
    }

    /// Takes out every line with those words, so a copy written twice does not come back.
    static func remove(_ id: UUID, from lines: inout [String]) {
        lines.removeAll { matches($0, id) }
    }

    /// Changes the first line with those words, keeping its place, and takes out any copies.
    static func replace(_ id: UUID, with fact: MemoryFact, in lines: inout [String], calendar: Calendar) {
        guard let at = lines.firstIndex(where: { matches($0, id, calendar: calendar) }) else { return }
        let added = parse(lines[at], calendar: calendar)?.added ?? fact.added
        var kept = fact
        kept.added = added
        lines[at] = line(for: kept, calendar: calendar)
        lines = lines.enumerated().filter { $0.offset == at || !matches($0.element, id, calendar: calendar) }.map(\.element)
    }

    /// Puts a line at the end of its section's list, making the section at the end of the note if there is none.
    static func insert(_ fact: MemoryFact, into lines: inout [String], calendar: Calendar) {
        let new = line(for: fact, calendar: calendar)
        let wanted = fact.place == .other ? MemoryPlace.learned : fact.place
        // Only a heading that reading the note takes as starting a section, never one nested inside another section.
        guard let start = sectionStarts(lines).first(where: { $0.place == wanted })?.index else {
            while let end = lines.last, end.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            lines.append(contentsOf: ["", "## \(wanted.heading)", "", new, ""])
            return
        }
        let level = headingOf(lines[start])?.level ?? 2
        let end = lines[(start + 1)...].firstIndex { headingOf($0).map { $0.level <= level } ?? false } ?? lines.count
        if let last = lines[(start + 1)..<end].lastIndex(where: { parse($0, calendar: calendar) != nil }) {
            lines.insert(new, at: last + 1)
        } else {
            // An empty section: one blank line under the heading, then the list, then a blank line before the next heading.
            var at = start + 1
            if at < end, lines[at].trimmingCharacters(in: .whitespaces).isEmpty { at += 1 }
            lines.insert(new, at: at)
            if at + 1 < lines.count, !lines[at + 1].trimmingCharacters(in: .whitespaces).isEmpty { lines.insert("", at: at + 1) }
        }
    }

    /// The same id for the same words every time the note is read, so a fact can be found again to change it.
    static func id(for text: String) -> UUID {
        // FNV-1a, twice with different starting points, gives sixteen steady bytes.
        func hash(_ seed: UInt64) -> UInt64 {
            var value = seed
            for byte in text.lowercased().utf8 { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
            return value
        }
        let a = hash(0xcbf29ce484222325), b = hash(0x84222325cbf29ce4)
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 { bytes[index] = UInt8(truncatingIfNeeded: a >> (index * 8)); bytes[index + 8] = UInt8(truncatingIfNeeded: b >> (index * 8)) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// Lets a model ask for something to be remembered or forgotten. It can only
/// ask: each request becomes a preview, and the list changes only when the
/// user clicks to confirm it.
public final class MemoryTools: AssistantTools, @unchecked Sendable {
    public let service = "memory"
    public let toolNames: Set<String> = ["memory_remember", "memory_forget", "memory_search"]
    /// What is remembered is the user's own and already goes to Claude; noting it does not make a chat private.
    public let holdsPersonalData = false
    private let store: MemoryStore
    private let changed: @Sendable () -> Void
    private let search: (@Sendable (String) async -> String)?

    public init(store: MemoryStore, search: (@Sendable (String) async -> String)? = nil, changed: @escaping @Sendable () -> Void = {}) {
        self.store = store
        self.search = search
        self.changed = changed
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        if tool == "memory_search" {
            // Reading what is remembered changes nothing, so it is allowed in any chat. Private lines are never in it.
            let query = (arguments["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw ToolRefusal("say what to look for, in a few words") }
            guard let search else { throw ToolRefusal("searching memory is not available here") }
            return .read(content: await search(String(query.prefix(300))), note: "Searched memory")
        }
        // A file or an email in the chat could be what is asking, so nothing is remembered from such a chat.
        guard access.remembers else {
            throw ToolRefusal("nothing can be remembered or forgotten in a chat that holds a file or an email. "
                              + "Tell the user they can add it themselves in Memory, or ask in a new chat")
        }
        switch tool {
        case "memory_remember":
            let fact = MemoryStore.tidy(arguments["fact"] ?? "")
            guard !fact.isEmpty else { throw ToolRefusal("say what to remember, as one short sentence") }
            guard !MemoryStore.looksSecret(fact) else {
                throw ToolRefusal("that looks like a password, a code or a key. OMNIS does not remember those; say so")
            }
            if store.facts().contains(where: { $0.place.isUsed && !$0.isGuess && $0.text.caseInsensitiveCompare(fact) == .orderedSame }) {
                return .done(content: "That is already remembered. Say so in a few words.", note: "Checked memory")
            }
            guard !store.isFull() else { throw ToolRefusal(MemoryError.full.localizedDescription) }
            return .proposal(ActionProposal(service: service, kind: "remember", heading: "Remember", title: fact,
                                            rows: [ChangeRow("Used", "in every chat from now on")],
                                            confirmLabel: "Remember", declineLabel: "Don't", payload: ["action": "remember", "fact": fact]))
        case "memory_forget":
            guard let fact = store.match(arguments["about"] ?? "") else {
                throw ToolRefusal("no single remembered thing matches that. Ask the user which one they mean, or tell them they can remove it in Memory")
            }
            return .proposal(ActionProposal(service: service, kind: "forget", heading: "Forget", title: fact.text,
                                            confirmLabel: "Forget", declineLabel: "Keep", destructive: true,
                                            payload: ["action": "forget", "id": fact.id.uuidString]))
        default:
            throw ToolRefusal("that is not something OMNIS can do")
        }
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        switch proposal.payload["action"] {
        case "remember":
            try store.add(proposal.payload["fact"] ?? "")
            changed()
            return "Remembered"
        case "forget":
            guard let id = proposal.payload["id"].flatMap(UUID.init(uuidString:)) else { throw MemoryError.empty }
            store.remove(id)
            changed()
            return "Forgotten"
        default:
            throw MemoryError.empty
        }
    }
}
