import Foundation

// MARK: - Notes

/// The user's notes in Apple's Notes app. Searching and reading are done at once. Making a note and
/// adding to one are previews the user confirms. Nothing is deleted, and a note's own words are never replaced.
public final class NotesTools: AssistantTools, @unchecked Sendable {
    public let service = "notes"
    public let toolNames: Set<String> = ["notes_search", "notes_read", "notes_create", "notes_append"]
    /// A note can hold something pasted from anywhere. A list of titles is not treated the same way.
    public let deliversOthersWords = true
    public func deliversOthersWords(for tool: String) -> Bool { tool == "notes_read" }
    private let script: AppScript
    private let lock = NSLock()
    /// Notes' own ids for the notes last listed, in order. "n2" is the second.
    private var listed: [String] = []

    static let mostListed = 15
    static let mostCharacters = 12_000
    static let mostNewCharacters = 8_000

    public init(run: @escaping CommandRunner = Commands.system) {
        script = AppScript(app: "the Notes app", runner: run)
    }

    static let searchScript = """
    on run arguments
        set wanted to item 1 of arguments
        set most to (item 2 of arguments) as integer
        set fieldGap to (ASCII character 31)
        set rowGap to (ASCII character 30)
        set found to ""
        tell application "Notes"
            if wanted is "" then
                set theNotes to notes
            else
                set theNotes to (notes whose name contains wanted)
                if (count of theNotes) < most then
                    try
                        set theNotes to theNotes & (notes whose plaintext contains wanted)
                    end try
                end if
            end if
            set shown to 0
            set seen to {}
            repeat with thisNote in theNotes
                set noteID to (id of thisNote) as string
                if seen does not contain noteID then
                    set end of seen to noteID
                    set found to found & noteID & fieldGap & (name of thisNote) & fieldGap & ((modification date of thisNote) as string) & rowGap
                    set shown to shown + 1
                    if shown is greater than or equal to most then exit repeat
                end if
            end repeat
        end tell
        return found
    end run
    """

    static let readScript = """
    on run arguments
        tell application "Notes"
            set theNote to note id (item 1 of arguments)
            return (name of theNote) & (ASCII character 31) & (plaintext of theNote)
        end tell
    end run
    """

    static let createScript = """
    on run arguments
        tell application "Notes"
            make new note with properties {body:(item 1 of arguments)}
        end tell
        return "ok"
    end run
    """

    static let appendScript = """
    on run arguments
        tell application "Notes"
            set theNote to note id (item 1 of arguments)
            set body of theNote to (body of theNote) & (item 2 of arguments)
        end tell
        return "ok"
    end run
    """

    /// Plain words as the Notes app keeps them: nothing in them can become formatting or a link.
    static func html(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let safe = line.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            return "<div>\(safe.isEmpty ? "<br>" : safe)</div>"
        }.joined()
    }

    /// What a preview shows of new words: all of them when short, and how much more there is when not.
    static func preview(_ text: String) -> String {
        // Nothing is cut without saying so, and nothing unseen can hide in it.
        let clean = ShownText.visible(text.replacingOccurrences(of: "\n", with: " / "))
        return clean.count > 600 ? String(clean.prefix(600)) + " \u{2026} (\(text.count) characters in all)" : clean
    }

    private func noteID(_ tag: String) -> String? {
        let wanted = tag.lowercased()
        return lock.withLock {
            guard wanted.hasPrefix("n"), let number = Int(wanted.dropFirst()), number >= 1, number <= listed.count else { return nil }
            return listed[number - 1]
        }
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        switch tool {
        case "notes_search":
            let words = String(CalendarFormatter.clean(arguments["about"] ?? "").prefix(80))
            let reply = try await script.run(Self.searchScript, [words, String(Self.mostListed)])
            let rows = reply.components(separatedBy: "\u{1E}").map { $0.components(separatedBy: "\u{1F}") }.filter { $0.count >= 3 }
            lock.withLock { listed = rows.map { $0[0] } }
            guard !rows.isEmpty else { return .read(content: "No notes match that.", note: "Searched your notes") }
            let lines = rows.enumerated().map { index, row in "n\(index + 1) | \(CalendarFormatter.clean(row[1])) | changed \(CalendarFormatter.clean(row[2]))" }
            return .read(content: ToolArguments.fenced("The user's notes\(words.isEmpty ? ", newest first" : " that mention \"\(words)\""). Titles only; use notes_read for what one says.",
                                                       lines.joined(separator: "\n")), note: "Searched your notes")
        case "notes_read":
            guard let id = noteID(arguments["note"] ?? "") else { throw ToolRefusal("there is no such note in the last list. Use notes_search first") }
            let parts = try await script.run(Self.readScript, [id]).components(separatedBy: "\u{1F}")
            guard parts.count >= 2 else { throw ToolRefusal("the Notes app did not hand over that note") }
            let whole = parts[1...].joined(separator: " ")
            // A note that looks like it holds a sign-in code or password is not passed on.
            let body = SensitiveText.hidingCodes(inEmail: whole, subject: parts[0]) == SensitiveText.hidden ? SensitiveText.hidden : String(whole.prefix(Self.mostCharacters))
            return .read(content: ToolArguments.fenced("The user's note \"\(CalendarFormatter.clean(parts[0]))\".", body), note: "Read 1 note")
        case "notes_create":
            let title = String(CalendarFormatter.clean(arguments["title"] ?? "").prefix(120)), text = arguments["text"] ?? ""
            guard !title.isEmpty, text.count <= Self.mostNewCharacters else { throw ToolRefusal("a new note needs a title, and its text must not be too long") }
            return .proposal(ActionProposal(service: service, kind: "create_note", heading: "New note", title: title,
                                            rows: text.isEmpty ? [] : [ChangeRow("Says", Self.preview(text))],
                                            confirmLabel: "Create note", payload: ["action": "create", "title": title, "text": text]))
        case "notes_append":
            guard let id = noteID(arguments["note"] ?? "") else { throw ToolRefusal("there is no such note in the last list. Use notes_search first") }
            let text = arguments["text"] ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= Self.mostNewCharacters else { throw ToolRefusal("say what to add to the note") }
            let title = (try? await script.run(Self.readScript, [id]).components(separatedBy: "\u{1F}").first) ?? "a note"
            return .proposal(ActionProposal(service: service, kind: "append_note", heading: "Add to note", title: CalendarFormatter.clean(title),
                                            rows: [ChangeRow("Adds", Self.preview(text))],
                                            confirmLabel: "Add to note", payload: ["action": "append", "id": id, "text": text]))
        default:
            throw ToolRefusal("that is not something OMNIS can do with notes")
        }
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        switch proposal.payload["action"] {
        case "create":
            guard let title = proposal.payload["title"], !title.isEmpty else { throw ToolRefusal("there is no note to make") }
            // The Notes app takes a note's title from its first line.
            _ = try await script.run(Self.createScript, [Self.html(title + "\n" + (proposal.payload["text"] ?? ""))])
            return "Note created"
        case "append":
            guard let id = proposal.payload["id"], let text = proposal.payload["text"], !text.isEmpty else { throw ToolRefusal("there is nothing to add") }
            _ = try await script.run(Self.appendScript, [id, Self.html(text)])
            return "Added to the note"
        default:
            throw ToolRefusal("there is nothing to do")
        }
    }
}

// MARK: - Safari and Chrome

/// The tabs open in Safari and Google Chrome. OMNIS can list them, open an address, switch to or close
/// a tab, and read the words on a page. It never clicks, types or fills anything in on a page.
/// A page is other people's words, so a chat that has read one is held to the rules of a chat that holds a file.
public final class BrowserTools: AssistantTools, @unchecked Sendable {
    public let service = "browser"
    public let toolNames: Set<String> = ["browser_tabs", "browser_open", "browser_switch", "browser_close", "browser_read"]
    public let deliversOthersWords = true
    /// Only a page's own words. A list of tab titles is short names, and switching or closing a tab has to follow one.
    public func deliversOthersWords(for tool: String) -> Bool { tool == "browser_read" }
    /// Opening an address sends it outside, so in a chat that holds something personal the user is asked first, like a web search.
    public let outwardTools: Set<String> = ["browser_open"]
    private let script: AppScript
    private let running: @Sendable (String) -> Bool
    private let lock = NSLock()
    /// The tabs last listed: which browser, which window and which tab. "t3" is the third.
    private var listed: [(browser: String, window: Int, tab: Int, address: String)] = []

    static let browsers = ["Safari", "Google Chrome"]
    static let mostTabs = 40
    static let mostCharacters = 15_000

    /// `running` says whether a browser is open: OMNIS never opens one just to look at its tabs.
    public init(run: @escaping CommandRunner = Commands.system, running: @escaping @Sendable (String) -> Bool) {
        script = AppScript(app: "the browser", runner: run)
        self.running = running
    }

    static func tabsScript(_ browser: String) -> String {
        let active = browser == "Safari" ? "current tab of theWindow" : "active tab of theWindow"
        let title = browser == "Safari" ? "name of theTab" : "title of theTab"
        return """
        on run arguments
            set fieldGap to (ASCII character 31)
            set rowGap to (ASCII character 30)
            set found to ""
            tell application "\(browser)"
                set windowNumber to 0
                repeat with theWindow in windows
                    set windowNumber to windowNumber + 1
                    set tabNumber to 0
                    try
                        set shownTab to \(active)
                        repeat with theTab in tabs of theWindow
                            set tabNumber to tabNumber + 1
                            set isShown to "0"
                            if (URL of theTab) is (URL of shownTab) and windowNumber is 1 then set isShown to "1"
                            set found to found & windowNumber & fieldGap & tabNumber & fieldGap & (\(title)) & fieldGap & (URL of theTab) & fieldGap & isShown & rowGap
                        end repeat
                    end try
                end repeat
            end tell
            return found
        end run
        """
    }

    static func openScript(_ browser: String) -> String {
        browser == "Safari" ? """
        on run arguments
            tell application "Safari"
                activate
                if (count of windows) is 0 then
                    make new document with properties {URL:(item 1 of arguments)}
                else
                    tell window 1 to set current tab to (make new tab with properties {URL:(item 1 of arguments)})
                end if
            end tell
            return "ok"
        end run
        """ : """
        on run arguments
            tell application "Google Chrome"
                activate
                if (count of windows) is 0 then make new window
                tell window 1 to make new tab with properties {URL:(item 1 of arguments)}
            end tell
            return "ok"
        end run
        """
    }

    static func tabScript(_ browser: String, _ verb: String) -> String {
        let act: String
        switch (browser, verb) {
        case ("Safari", "switch"): act = "set current tab of window windowNumber to tab tabNumber of window windowNumber\n        set index of window windowNumber to 1\n        activate"
        case ("Safari", "close"): act = "close tab tabNumber of window windowNumber"
        case ("Safari", _): act = "return text of tab tabNumber of window windowNumber"
        case (_, "switch"): act = "set active tab index of window windowNumber to tabNumber\n        set index of window windowNumber to 1\n        activate"
        case (_, "close"): act = "close tab tabNumber of window windowNumber"
        default: act = "return (execute tab tabNumber of window windowNumber javascript \"document.body.innerText\")"
        }
        return """
        on run arguments
            set windowNumber to (item 1 of arguments) as integer
            set tabNumber to (item 2 of arguments) as integer
            tell application "\(browser)"
                if (URL of tab tabNumber of window windowNumber) is not (item 3 of arguments) then return "moved"
                \(act)
            end tell
            return "ok"
        end run
        """
    }

    /// A web address a model may ask to open: http or https only, with a host.
    static func address(_ given: String) -> String? {
        var text = given.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 2_000, !text.contains(" "), !text.contains("\n") else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, host.contains("."), parts.user == nil, parts.password == nil else { return nil }
        return parts.string
    }

    private func open() -> [String] { Self.browsers.filter(running) }

    private func tab(_ tag: String) -> (browser: String, window: Int, tab: Int, address: String)? {
        let wanted = tag.lowercased()
        return lock.withLock {
            guard wanted.hasPrefix("t"), let number = Int(wanted.dropFirst()), number >= 1, number <= listed.count else { return nil }
            return listed[number - 1]
        }
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        switch tool {
        case "browser_tabs":
            let browsers = open()
            guard !browsers.isEmpty else { return .read(content: "Neither Safari nor Google Chrome is open.", note: "Looked at your browser tabs") }
            var all: [(browser: String, window: Int, tab: Int, address: String)] = []
            var lines: [String] = []
            for browser in browsers {
                let reply = try await script.run(Self.tabsScript(browser))
                for row in reply.components(separatedBy: "\u{1E}").map({ $0.components(separatedBy: "\u{1F}") }) where row.count >= 5 {
                    guard all.count < Self.mostTabs, let window = Int(row[0]), let tab = Int(row[1]) else { continue }
                    all.append((browser, window, tab, row[3]))
                    lines.append("t\(all.count) | \(browser)\(row[4] == "1" ? " | in front" : "") | \(CalendarFormatter.clean(row[2])) | \(CalendarFormatter.clean(String(row[3].prefix(200))))")
                }
            }
            lock.withLock { listed = all }
            return .read(content: ToolArguments.fenced("The tabs open in the user's browsers. Titles and addresses only; use browser_read for what a page says.",
                                                       lines.isEmpty ? "(no tabs open)" : lines.joined(separator: "\n")), note: "Looked at your browser tabs")
        case "browser_open":
            // Like opening an app: never from a chat that holds a file, an email or a page, whose text could be what asks.
            guard access.opens else { throw ToolRefusal("pages are not opened from a chat that holds a file, an email or a web page. The user can ask in a new chat") }
            guard let address = Self.address(arguments["address"] ?? "") else { throw ToolRefusal("that is not a web address OMNIS can open. It needs to be an http or https address") }
            let wanted = (arguments["browser"] ?? "").lowercased()
            let browser = wanted.contains("chrome") ? "Google Chrome" : wanted.contains("safari") ? "Safari" : (open().first ?? "Safari")
            _ = try await script.run(Self.openScript(browser), [address])
            return .done(content: "Opened \(address) in \(browser).", note: "Opened a page in \(browser)")
        case "browser_switch", "browser_close", "browser_read":
            guard let tab = tab(arguments["tab"] ?? "") else { throw ToolRefusal("there is no such tab in the last list. Use browser_tabs first") }
            if tool != "browser_read" {
                guard access.opens else { throw ToolRefusal("tabs are not switched or closed from a chat that holds a file, an email or a web page") }
            }
            let verb = String(tool.dropFirst("browser_".count))
            let reply = try await script.run(Self.tabScript(tab.browser, verb), [String(tab.window), String(tab.tab), tab.address])
            guard reply != "moved" else { throw ToolRefusal("the tabs have changed since they were listed. Use browser_tabs again") }
            if verb == "switch" { return .done(content: "That tab is now in front.", note: "Switched tab") }
            if verb == "close" {
                lock.withLock { listed = [] }
                return .done(content: "Closed that tab. The list of tabs is out of date now.", note: "Closed a tab")
            }
            guard reply != "ok", reply != "missing value", !reply.isEmpty else {
                throw ToolRefusal(tab.browser == "Google Chrome"
                    ? "Chrome would not hand over the page. Tell the user: in Chrome's menu bar choose View, Developer, Allow JavaScript from Apple Events, then ask again"
                    : "Safari would not hand over the page's words")
            }
            let words = PageText.squeezed(reply, limit: Self.mostCharacters)
            return .read(content: ToolArguments.fenced("The words on the page at \(CalendarFormatter.clean(String(tab.address.prefix(200)))).", words), note: "Read 1 web page")
        default:
            throw ToolRefusal("that is not something OMNIS can do with the browser")
        }
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        throw ToolRefusal("there is nothing to confirm for the browser")
    }
}

enum PageText {
    /// Long text with its blank space squeezed and its length kept within reason.
    static func squeezed(_ text: String, limit: Int) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return String(lines.joined(separator: "\n").prefix(limit))
    }
}
