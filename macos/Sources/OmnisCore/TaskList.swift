import Foundation

/// How much a task matters. Each has its own colour on the dashboard.
public enum TaskPriority: String, Codable, CaseIterable, Sendable {
    case critical, high, medium, low, optional

    public var title: String {
        switch self {
        case .critical: return "Critical"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .optional: return "Optional"
        }
    }

    /// Critical is 0: the smaller the number, the sooner it is shown.
    public var rank: Int { Self.allCases.firstIndex(of: self) ?? 2 }

    /// A priority written at the start or end of a task, and the task without it:
    /// "high: finish report", "[critical] call", "!low tidy desk", "buy lights (optional)", "... as high priority".
    public static func split(_ text: String) -> (priority: TaskPriority?, text: String) {
        let names = "critical|urgent|high|medium|normal|low|optional|nice to have"
        let patterns = [#"^\s*[\[(!]?("# + names + #")[\])]?\s*[:\-]\s+(.+)$"#, #"^\s*[\[(!]("# + names + #")[\])]?\s+(.+)$"#,
                        #"^(.+?)\s*[\[(]("# + names + #")[\])]\s*$"#, #"^(.+?),?\s+(?:as|with|at)?\s*(?:a |an )?("# + names + #") priority\s*$"#]
        for (index, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let first = Range(match.range(at: 1), in: text), let second = Range(match.range(at: 2), in: text) else { continue }
            let (word, rest) = index < 2 ? (text[first], text[second]) : (text[second], text[first])
            let named: TaskPriority
            switch word.lowercased() {
            case "urgent": named = .critical
            case "normal": named = .medium
            case "nice to have": named = .optional
            default: named = TaskPriority(rawValue: word.lowercased()) ?? .medium
            }
            let tidy = rest.trimmingCharacters(in: .whitespaces)
            if !tidy.isEmpty { return (named, tidy) }
        }
        return (nil, text)
    }
}

/// How the list is put in order.
public enum TaskSort: String, CaseIterable, Sendable {
    case priority, newest, oldest, name

    public var title: String {
        switch self {
        case .priority: return "Priority"
        case .newest: return "Newest first"
        case .oldest: return "Oldest first"
        case .name: return "A to Z"
        }
    }
}

/// One thing to do on the dashboard's list.
public struct TaskItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var text: String
    public var done: Bool
    /// Marked by the user as the one that matters: shown first and in gold.
    public var highlighted: Bool
    public var added: Date
    public var finished: Date?
    /// Nil in a list saved before priorities: read as medium.
    public var priority: TaskPriority?
    public var level: TaskPriority { priority ?? .medium }

    public init(id: UUID = UUID(), text: String, done: Bool = false, highlighted: Bool = false, added: Date, finished: Date? = nil,
                priority: TaskPriority? = nil) {
        self.priority = priority
        self.id = id
        self.text = text
        self.done = done
        self.highlighted = highlighted
        self.added = added
        self.finished = finished
    }
}

/// The dashboard's to-do list: a short list kept in one file on this Mac. It goes nowhere else.
public final class TaskStore: @unchecked Sendable {
    public static let maxTasks = 100
    public static let maxCharacters = 200
    /// A finished task stays on show, struck through, for this long, then is cleared away.
    public static let keepDone: TimeInterval = 86_400

    private let file: URL
    private let lock = NSLock()
    private var loaded: [TaskItem]?
    private let now: @Sendable () -> Date

    public init(file: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.now = now
    }

    private func read() -> [TaskItem] {
        if let loaded { return loaded }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let data = try? Data(contentsOf: file)
        let decoded = data.flatMap { try? decoder.decode([TaskItem].self, from: $0) }
        // A file that cannot be read is put to one side, never written over: the list in it may be mended by hand.
        if decoded == nil, let data, !data.isEmpty {
            let aside = file.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
        }
        let tasks = decoded ?? []
        loaded = tasks
        return tasks
    }

    private func write(_ tasks: [TaskItem]) {
        loaded = tasks
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(tasks) else { return }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// The order on show: highlighted first, then the rest, each oldest first; finished ones last.
    public static func ordered(_ tasks: [TaskItem]) -> [TaskItem] { arranged(tasks) }

    /// The list as asked for: only some priorities, with or without finished tasks, in a chosen order.
    /// Whatever the order, finished tasks come last and a highlighted task comes before the others like it.
    public static func arranged(_ tasks: [TaskItem], sort: TaskSort = .priority, only: Set<TaskPriority> = [], hideDone: Bool = false) -> [TaskItem] {
        let kept = tasks.filter { (only.isEmpty || only.contains($0.level)) && !(hideDone && $0.done) }
        func before(_ a: TaskItem, _ b: TaskItem) -> Bool {
            if a.done != b.done { return !a.done }
            switch sort {
            case .priority:
                if a.highlighted != b.highlighted { return a.highlighted }
                if a.level.rank != b.level.rank { return a.level.rank < b.level.rank }
                return a.added < b.added
            case .newest: return a.added > b.added
            case .oldest: return a.added < b.added
            case .name:
                let order = a.text.localizedCaseInsensitiveCompare(b.text)
                return order == .orderedSame ? a.added < b.added : order == .orderedAscending
            }
        }
        return kept.sorted(by: before)
    }

    public func setPriority(_ id: UUID, _ priority: TaskPriority) {
        change(id) { $0.priority = priority }
    }

    /// The list as shown. Tasks finished more than a day ago are cleared away as it is read.
    public func tasks() -> [TaskItem] {
        lock.withLock {
            let all = read()
            let limit = now().addingTimeInterval(-Self.keepDone)
            let kept = all.filter { !($0.done && ($0.finished ?? $0.added) < limit) }
            if kept.count != all.count { write(kept) }
            return Self.ordered(kept)
        }
    }

    /// Adds a task. Returns false if there was nothing to add or the list is full.
    @discardableResult
    public func add(_ text: String) -> Bool {
        let whole = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        // "high: finish the report" sets the priority as it is added.
        let split = TaskPriority.split(whole)
        let tidy = String(split.text.prefix(Self.maxCharacters))
        guard !tidy.isEmpty else { return false }
        return lock.withLock {
            var all = read()
            guard all.count < Self.maxTasks else { return false }
            all.append(TaskItem(text: tidy, added: now(), priority: split.priority))
            write(all)
            return true
        }
    }

    /// The tasks in a pasted list: one a line, or separated by commas when it is all on one line.
    /// Markers people write lists with are dropped: "- [ ]", "- [x]", "-", "*", a bullet, "1." and "2)".
    /// A line ticked with "[x]" comes back as done.
    public static func parse(_ pasted: String) -> [(text: String, done: Bool, priority: TaskPriority?)] {
        var lines = pasted.split(whereSeparator: \.isNewline).map(String.init)
        // All on one line with at least two commas: a comma list. One comma alone is more likely part of a sentence.
        if lines.count == 1, lines[0].filter({ $0 == "," }).count >= 2 {
            lines = lines[0].split(separator: ",").map(String.init)
        }
        return lines.compactMap { line -> (String, Bool, TaskPriority?)? in
            var text = line.trimmingCharacters(in: .whitespaces)
            var done = false
            if let marker = text.range(of: #"^([-*+\u2022\u2013\u2014]|\d{1,3}[.)])\s+"#, options: .regularExpression) { text.removeSubrange(marker) }
            if let box = text.range(of: #"^\[( |x|X)?\]\s*"#, options: .regularExpression) {
                done = text[box].lowercased().contains("x")
                text.removeSubrange(box)
            }
            let split = TaskPriority.split(text.trimmingCharacters(in: .whitespaces))
            text = String(split.text.prefix(maxCharacters))
            return text.isEmpty ? nil : (text, done, split.priority)
        }
    }

    /// Adds everything in a pasted list. One already on the list and not finished is not added twice.
    /// Returns how many were added and how many did not fit. The priority and the star are for every task added.
    @discardableResult
    public func addAll(_ pasted: String, priority: TaskPriority? = nil, highlighted: Bool = false) -> (added: Int, leftOut: Int) {
        let wanted = Self.parse(pasted)
        guard !wanted.isEmpty else { return (0, 0) }
        return lock.withLock {
            var all = read()
            var added = 0, leftOut = 0
            // After everything already there, so a pasted list always lands below it in the order pasted.
            var stamp = max(now(), (all.map(\.added).max() ?? .distantPast).addingTimeInterval(0.001))
            for item in wanted {
                if all.contains(where: { !$0.done && $0.text.caseInsensitiveCompare(item.text) == .orderedSame }) { continue }
                guard all.count < Self.maxTasks else { leftOut += 1; continue }
                // A priority written with the task itself wins over the one chosen for the whole lot. A finished task is never starred.
                all.append(TaskItem(text: item.text, done: item.done, highlighted: highlighted && !item.done, added: stamp,
                                    finished: item.done ? stamp : nil, priority: item.priority ?? priority))
                // A moment apart, so the list keeps the order it was pasted in.
                stamp = stamp.addingTimeInterval(0.001)
                added += 1
            }
            if added > 0 { write(all) }
            return (added, leftOut)
        }
    }

    private func change(_ id: UUID, _ edit: (inout TaskItem) -> Void) {
        lock.withLock {
            var all = read()
            guard let index = all.firstIndex(where: { $0.id == id }) else { return }
            edit(&all[index])
            write(all)
        }
    }

    public func toggleDone(_ id: UUID) {
        let stamp = now()
        change(id) { task in
            task.done.toggle()
            task.finished = task.done ? stamp : nil
        }
    }

    /// Changes a task's words. Empty words leave it as it was. Returns false if nothing was changed.
    @discardableResult
    public func rename(_ id: UUID, to text: String) -> Bool {
        let tidy = String(text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(Self.maxCharacters))
        guard !tidy.isEmpty else { return false }
        var changed = false
        change(id) { task in
            changed = task.text != tidy
            task.text = tidy
        }
        return changed
    }

    public func toggleHighlight(_ id: UUID) {
        change(id) { $0.highlighted.toggle() }
    }

    public func remove(_ id: UUID) {
        lock.withLock { write(read().filter { $0.id != id }) }
    }
}

/// Hearing "add ... to my to-do list". Done at once on this Mac: no model is asked.
public enum TaskPhrases {
    private static let list = #"(?:my |the |our )?(?:to[- ]?do(?:s)?(?: list)?|task list|tasks|list of tasks)"#
    private static let patterns: [NSRegularExpression] = [
        #"^(?:please |can you |could you )?(?:add|put) (.+?) (?:to|on|onto|in|into) "# + list + #"(?: please)?$"#,
        #"^(?:please |can you |could you )?(?:add|put) (?:to|on|onto|in|into) "# + list + #"[,:]? (.+?)$"#,
        #"^(?:please |can you |could you )?(?:add a|add a new|new|create a|make a) (?:task|to[- ]?do)(?: (?:to|on) "# + list + #")?(?: to| that says| saying|[,:])? (.+?)$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// The task to add, or nil if this is not a request to add one.
    public static func taskToAdd(_ said: String) -> String? {
        var line = said.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        guard line.count <= 260, !line.contains("\n") else { return nil }
        // "... to my to-do list as high priority": the priority is set aside and put back on the task.
        var priority = ""
        if let tail = line.range(of: #",?\s+(?:as|with|at)\s+(?:a |an )?(critical|urgent|high|medium|normal|low|optional)\s+priority$"#,
                                 options: [.regularExpression, .caseInsensitive]) {
            priority = line[tail].lowercased().split(separator: " ").dropLast().last.map(String.init) ?? ""
            line.removeSubrange(tail)
        }
        for pattern in patterns {
            guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: line) else { continue }
            var task = line[range].trimmingCharacters(in: CharacterSet(charactersIn: " ,:\"\u{201C}\u{201D}"))
            guard task.count >= 2 else { return nil }
            task = task.prefix(1).uppercased() + task.dropFirst()
            return priority.isEmpty ? task : "\(task) (\(priority))"
        }
        return nil
    }
}

public extension OmnisPaths {
    static var tasksFile: URL { supportDirectory.appendingPathComponent("tasks.json") }
}
