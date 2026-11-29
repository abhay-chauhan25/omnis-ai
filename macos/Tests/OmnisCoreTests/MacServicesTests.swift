import Foundation
import Testing
@testable import OmnisCore

private actor Calls {
    var all: [[String]] = []
    func add(_ arguments: [String]) { all.append(arguments) }
}

@Suite struct FolderToolsTests {
    private func setUp() throws -> (FolderTools, URL, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-folder-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("picked", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "hello notes".write(to: root.appendingPathComponent("sub/notes.md"), atomically: true, encoding: .utf8)
        try "SECRET=1".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "KEY".write(to: root.appendingPathComponent("server.pem"), atomically: true, encoding: .utf8)
        try "outside".write(to: base.appendingPathComponent("outside.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: base.appendingPathComponent("outside.txt"))
        return (FolderTools(root: { root }), root, base)
    }

    @Test func readingStaysInsideTheFolder() async throws {
        let (tools, _, base) = try setUp()
        defer { try? FileManager.default.removeItem(at: base) }
        guard case .read(let content, _) = try await tools.run(tool: "files_read", arguments: ["file": "sub/notes.md"], access: ToolAccess()) else {
            Issue.record("not read"); return
        }
        #expect(content.contains("hello notes"))
        for escape in ["../outside.txt", "sub/../../outside.txt", "/etc/passwd", "~/.ssh/id_rsa", "link.txt", base.appendingPathComponent("outside.txt").path] {
            await #expect(throws: ToolRefusal.self, "\(escape)") { _ = try await tools.run(tool: "files_read", arguments: ["file": escape], access: ToolAccess()) }
        }
    }

    @Test func filesThatHoldSecretsAreNotRead() async throws {
        let (tools, _, base) = try setUp()
        defer { try? FileManager.default.removeItem(at: base) }
        for secret in [".env", "server.pem"] {
            await #expect(throws: ToolRefusal.self) { _ = try await tools.run(tool: "files_read", arguments: ["file": secret], access: ToolAccess()) }
        }
        #expect(FolderTools.looksSecret(URL(fileURLWithPath: "/x/.ssh/config")))
        #expect(FolderTools.looksSecret(URL(fileURLWithPath: "/x/credentials.json")))
        #expect(!FolderTools.looksSecret(URL(fileURLWithPath: "/x/keynote.md")))
    }

    @Test func listingAndFindingGiveNamesInsideOnly() async throws {
        let (tools, _, base) = try setUp()
        defer { try? FileManager.default.removeItem(at: base) }
        guard case .read(let listed, _) = try await tools.run(tool: "files_list", arguments: [:], access: ToolAccess()),
              case .read(let found, _) = try await tools.run(tool: "files_find", arguments: ["name": "note"], access: ToolAccess()) else { Issue.record("not read"); return }
        #expect(listed.contains("sub | folder"))
        #expect(!listed.contains(".env"))
        #expect(found.contains("sub/notes.md"))
        await #expect(throws: ToolRefusal.self) { _ = try await tools.run(tool: "files_list", arguments: ["folder": ".."], access: ToolAccess()) }
    }

    @Test func makingAndMovingWaitForAClickAndNeverWriteOver() async throws {
        let (tools, root, base) = try setUp()
        defer { try? FileManager.default.removeItem(at: base) }
        guard case .proposal(let create) = try await tools.run(tool: "files_create", arguments: ["file": "sub/plan.md", "text": "the plan"], access: ToolAccess()) else {
            Issue.record("not a proposal"); return
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("sub/plan.md").path))
        #expect(try await tools.perform(create) == "Created sub/plan.md")
        #expect(try String(contentsOf: root.appendingPathComponent("sub/plan.md"), encoding: .utf8) == "the plan")
        // A second click, or a file that appeared meanwhile, replaces nothing.
        await #expect(throws: ToolRefusal.self) { _ = try await tools.perform(create) }
        for bad in [["file": "sub/notes.md", "text": "x"], ["file": "../evil.txt", "text": "x"], ["file": "nowhere/a.txt", "text": "x"],
                    ["file": ".env.local", "text": "x"], ["file": "a.txt", "text": ""]] {
            await #expect(throws: ToolRefusal.self, "\(bad)") { _ = try await tools.run(tool: "files_create", arguments: bad, access: ToolAccess()) }
        }
        guard case .proposal(let move) = try await tools.run(tool: "files_move", arguments: ["from": "sub/plan.md", "to": "plan-final.md"], access: ToolAccess()) else {
            Issue.record("not a proposal"); return
        }
        #expect(try await tools.perform(move) == "Moved to plan-final.md")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("plan-final.md").path))
        for bad in [["from": "plan-final.md", "to": "sub/notes.md"], ["from": "plan-final.md", "to": "../out.md"], ["from": "../outside.txt", "to": "in.txt"]] {
            await #expect(throws: ToolRefusal.self, "\(bad)") { _ = try await tools.run(tool: "files_move", arguments: bad, access: ToolAccess()) }
        }
    }

    @Test func hiddenThingsSecretsAndWholeFoldersAreNotMoved() async throws {
        let (tools, root, base) = try setUp()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
        for bad in [["from": ".env", "to": "env.txt"], ["from": "server.pem", "to": "server.txt"], ["from": "run.sh", "to": ".git/hooks/pre-commit"],
                    ["from": "run.sh", "to": "id_rsa"], ["from": "sub", "to": "sub2"], ["from": "run.sh", "to": ".zshrc"]] {
            await #expect(throws: ToolRefusal.self, "\(bad)") { _ = try await tools.run(tool: "files_move", arguments: bad, access: ToolAccess()) }
        }
        await #expect(throws: ToolRefusal.self) { _ = try await tools.run(tool: "files_read", arguments: ["file": ".git/hooks"], access: ToolAccess()) }
        await #expect(throws: ToolRefusal.self) { _ = try await tools.run(tool: "files_create", arguments: ["file": ".config/x.txt", "text": "x"], access: ToolAccess()) }
    }

    @Test func aFolderThatHoldsTooMuchIsNotTaken() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for wide in [URL(fileURLWithPath: "/"), home, home.deletingLastPathComponent(), home.appendingPathComponent("Library/Mail"),
                     URL(fileURLWithPath: "/System/Library"), URL(fileURLWithPath: "/etc")] {
            #expect(FolderTools.tooWide(wide), "\(wide.path)")
        }
        #expect(!FolderTools.tooWide(home.appendingPathComponent("Documents/School")))
        #expect(!FolderTools.tooWide(home.appendingPathComponent("projects")))
    }

    @Test func onlyReadingAFilePageOrNoteCountsAsOthersWords() {
        let folder = FolderTools(root: { nil }), notes = NotesTools(), browser = BrowserTools(running: { _ in false })
        #expect(folder.deliversOthersWords(for: "files_read") && !folder.deliversOthersWords(for: "files_list"))
        #expect(notes.deliversOthersWords(for: "notes_read") && !notes.deliversOthersWords(for: "notes_search"))
        #expect(browser.deliversOthersWords(for: "browser_read") && !browser.deliversOthersWords(for: "browser_tabs"))
        // Opening an address asks first in a chat that holds something personal, like a web search.
        #expect(browser.outwardTools == ["browser_open"])
        #expect(MailTools().deliversOthersWords(for: "mail_list"))
    }

    @Test func withNoFolderPickedNothingIsRead() async {
        let tools = FolderTools(root: { nil })
        await #expect(throws: ToolRefusal.self) { _ = try await tools.run(tool: "files_list", arguments: [:], access: ToolAccess()) }
    }
}

@Suite struct BrowserToolsTests {
    @Test func onlyWebAddressesAreOpened() {
        #expect(BrowserTools.address("example.com/page") == "https://example.com/page")
        #expect(BrowserTools.address("http://example.com") == "http://example.com")
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "x-apple.systempreferences:com.apple.x", "https://user:pw@example.com", "localhost",
                    "", "two words.com", "ftp://example.com"] {
            #expect(BrowserTools.address(bad) == nil, "\(bad)")
        }
    }

    private func tools(_ calls: Calls, reply: String) -> BrowserTools {
        BrowserTools(run: { _, arguments, _ in
            await calls.add(arguments)
            return CommandResult(status: 0, output: reply)
        }, running: { $0 == "Safari" })
    }

    @Test func tabsAreListedReadAndTheAddressIsCheckedAgain() async throws {
        let calls = Calls()
        let row = "1\u{1F}1\u{1F}News\u{1F}https://news.example.com/\u{1F}1\u{1E}"
        let browser = tools(calls, reply: row)
        guard case .read(let listed, _) = try await browser.run(tool: "browser_tabs", arguments: [:], access: ToolAccess()) else { Issue.record("not read"); return }
        #expect(listed.contains("t1 | Safari | in front | News | https://news.example.com/"))
        _ = try await browser.run(tool: "browser_read", arguments: ["tab": "t1"], access: ToolAccess())
        let last = await calls.all.last ?? []
        // The window, the tab and the address it had: values beside the script, never in it.
        #expect(Array(last.suffix(3)) == ["1", "1", "https://news.example.com/"])
        #expect(last[1].contains("is not (item 3 of arguments) then return \"moved\""))
        await #expect(throws: ToolRefusal.self) { _ = try await browser.run(tool: "browser_read", arguments: ["tab": "t9"], access: ToolAccess()) }
    }

    @Test func nothingIsOpenedSwitchedOrClosedFromAChatThatHoldsOthersWords() async {
        let calls = Calls()
        let browser = tools(calls, reply: "ok")
        for (tool, arguments) in [("browser_open", ["address": "example.com"]), ("browser_switch", ["tab": "t1"]), ("browser_close", ["tab": "t1"])] {
            await #expect(throws: ToolRefusal.self) { _ = try await browser.run(tool: tool, arguments: arguments, access: ToolAccess()) }
        }
        #expect(await calls.all.isEmpty)
    }

    @Test func aBrowserThatIsNotOpenIsNotStarted() async throws {
        let calls = Calls()
        let browser = BrowserTools(run: { _, arguments, _ in await calls.add(arguments); return CommandResult(status: 0, output: "") }, running: { _ in false })
        guard case .read(let content, _) = try await browser.run(tool: "browser_tabs", arguments: [:], access: ToolAccess()) else { Issue.record("not read"); return }
        #expect(content.contains("Neither"))
        #expect(await calls.all.isEmpty)
    }
}

@Suite struct NotesToolsTests {
    @Test func aNotesWordsCannotBecomeFormatting() {
        #expect(NotesTools.html("a <b>bold</b> & \"x\"\n\nline") == "<div>a &lt;b&gt;bold&lt;/b&gt; &amp; \"x\"</div><div><br></div><div>line</div>")
    }

    @Test func changesWaitForAClickAndWordsTravelBesideTheScript() async throws {
        let calls = Calls()
        let notes = NotesTools(run: { _, arguments, _ in
            await calls.add(arguments)
            return CommandResult(status: 0, output: arguments[1].contains("plaintext of theNote") ? "Title\u{1F}body" : "x-coredata://1\u{1F}Groceries\u{1F}today\u{1E}")
        })
        _ = try await notes.run(tool: "notes_search", arguments: ["about": "gro\" & (do shell script \"x\") & \""], access: ToolAccess())
        var last = await calls.all.last ?? []
        #expect(last[1] == NotesTools.searchScript)
        #expect(last[3].contains("do shell script"))
        guard case .proposal(let add) = try await notes.run(tool: "notes_append", arguments: ["note": "n1", "text": "milk"], access: ToolAccess()) else {
            Issue.record("not a proposal"); return
        }
        let before = await calls.all.count
        #expect(try await notes.perform(add) == "Added to the note")
        last = await calls.all.last ?? []
        #expect(await calls.all.count == before + 1)
        #expect(last[1] == NotesTools.appendScript)
        #expect(Array(last.suffix(2)) == ["x-coredata://1", "<div>milk</div>"])
        await #expect(throws: ToolRefusal.self) { _ = try await notes.run(tool: "notes_read", arguments: ["note": "n7"], access: ToolAccess()) }
        await #expect(throws: ToolRefusal.self) { _ = try await notes.run(tool: "notes_create", arguments: ["title": " "], access: ToolAccess()) }
    }
}

@Suite struct SystemToolsTests {
    private func tools(_ calls: Calls, native: SystemTools.Native? = nil) -> SystemTools {
        SystemTools(run: { program, arguments, _ in
            await calls.add([program.lastPathComponent] + arguments)
            return CommandResult(status: 0, output: "Hardware Port: Wi-Fi\nDevice: en0\n")
        }, native: native ?? SystemTools.Native(brightness: { _ in true }, lock: { true }, bluetooth: { _ in true }))
    }

    @Test func nothingIsDoneFromAChatThatHoldsOthersWords() async {
        let calls = Calls()
        let system = tools(calls)
        for (tool, arguments) in [("system_set", ["control": "volume", "value": "10"]), ("system_set", ["control": "lock"]), ("system_power", ["action": "restart"])] {
            await #expect(throws: ToolRefusal.self) { _ = try await system.run(tool: tool, arguments: arguments, access: ToolAccess()) }
        }
        #expect(await calls.all.isEmpty)
    }

    @Test func smallControlsAreDoneAtOnceWithCheckedValues() async throws {
        let calls = Calls()
        let system = tools(calls)
        let open = ToolAccess(opens: true)
        guard case .done = try await system.run(tool: "system_set", arguments: ["control": "volume", "value": "40%"], access: open) else { Issue.record("not done"); return }
        #expect(await calls.all.last?.suffix(2) == ["--", "40"])
        for bad in [["control": "volume", "value": "140"], ["control": "volume", "value": "10; say hi"], ["control": "mute", "value": "maybe"],
                    ["control": "launch_missiles"], ["control": "brightness", "value": ""]] {
            await #expect(throws: ToolRefusal.self, "\(bad)") { _ = try await system.run(tool: "system_set", arguments: bad, access: open) }
        }
        #expect(SystemTools.level("40 percent") == 40)
        #expect(SystemTools.onOrOff("dark") == true)
    }

    @Test func wifiOffAndPowerWaitForAClick() async throws {
        let calls = Calls()
        let system = tools(calls)
        let open = ToolAccess(opens: true)
        guard case .proposal(let off) = try await system.run(tool: "system_set", arguments: ["control": "wifi", "value": "off"], access: open),
              case .proposal(let restart) = try await system.run(tool: "system_power", arguments: ["action": "restart"], access: open) else {
            Issue.record("not proposals"); return
        }
        #expect(await calls.all.isEmpty)
        #expect(restart.destructive)
        #expect(try await system.perform(off) == "Wi-Fi switched off")
        #expect(await calls.all.last == ["networksetup", "-setairportpower", "en0", "off"])
        await #expect(throws: ToolRefusal.self) { _ = try await system.run(tool: "system_power", arguments: ["action": "format_disk"], access: open) }
        await #expect(throws: ToolRefusal.self) { _ = try await system.perform(ActionProposal(service: "system", kind: "x", heading: "x", title: "x", confirmLabel: "x", payload: ["action": "rm"])) }
    }

    @Test func aControlMacOSWillNotGiveIsSaidPlainly() async {
        let calls = Calls()
        let system = tools(calls, native: SystemTools.Native(brightness: { _ in false }, lock: { false }, bluetooth: { _ in false }))
        for arguments in [["control": "brightness", "value": "50"], ["control": "lock"], ["control": "bluetooth", "value": "off"]] {
            await #expect(throws: ToolRefusal.self) { _ = try await system.run(tool: "system_set", arguments: arguments, access: ToolAccess(opens: true)) }
        }
    }
}

@Suite struct ContactsLocationFocusTests {
    private struct Directory: ContactsDirectory {
        func find(_ name: String) async throws -> [ContactMatch] {
            name.lowercased().contains("sam") ? [ContactMatch(name: "Sam Lee", handles: [ContactHandle(label: "mobile", value: "+1 555 0100")])] : []
        }
    }
    private struct Here: Locating {
        func whereabouts() async throws -> Whereabouts { Whereabouts(place: "Atlanta, GA, United States", latitude: 33.77612, longitude: -84.39876) }
    }

    @Test func aPersonIsLookedUp() async throws {
        let contacts = ContactsTools(directory: Directory())
        guard case .read(let found, _) = try await contacts.run(tool: "contacts_find", arguments: ["name": "sam"], access: ToolAccess()),
              case .read(let none, _) = try await contacts.run(tool: "contacts_find", arguments: ["name": "zed"], access: ToolAccess()) else { Issue.record("not read"); return }
        #expect(found.contains("Sam Lee | mobile: +1 555 0100"))
        #expect(none.contains("Nobody"))
        await #expect(throws: ToolRefusal.self) { _ = try await contacts.run(tool: "contacts_find", arguments: ["name": "s"], access: ToolAccess()) }
    }

    @Test func thePlaceIsRoundedToAboutAKilometre() async throws {
        guard case .read(let content, _) = try await LocationTools(locator: Here()).run(tool: "location_now", arguments: [:], access: ToolAccess()) else {
            Issue.record("not read"); return
        }
        #expect(content.contains("Atlanta, GA"))
        #expect(content.contains("33.78, -84.40"))
        #expect(!content.contains("33.776"))
    }

    @Test func focusIsReportedOrSaidToBeUnavailable() async throws {
        guard case .read(let on, _) = try await FocusTools(status: { true }).run(tool: "focus_status", arguments: [:], access: ToolAccess()) else { Issue.record("not read"); return }
        #expect(on.contains("A Focus is switched on"))
        await #expect(throws: ToolRefusal.self) { _ = try await FocusTools(status: { nil }).run(tool: "focus_status", arguments: [:], access: ToolAccess()) }
    }
}

@Suite struct ConsentAndKeyboardTests {
    @Test func leaveToSearchIsAskedAgainAfterOthersWordsArrive() {
        var chat = Conversation()
        _ = chat.begin(question: "what is in my notes")
        chat.settleSearch(allowed: true)
        #expect(chat.searchConsent == .allowed)
        chat.markHoldsOthersWords()
        #expect(chat.searchConsent == .notAsked)
        // A no stays a no.
        chat.settleSearch(allowed: false)
        chat.markHoldsOthersWords()
        #expect(chat.searchConsent == .refused)
    }

    @Test func allowingOneUseOfAToolDecidesNothingForTheChat() {
        var chat = Conversation()
        let answer = chat.begin(question: "what time is it in Tokyo")
        let ask = ToolAsk(source: "Time", tool: "get_current_time", does: "Tells the time", sends: "{\"timezone\":\"Asia/Tokyo\"}")
        chat.update(answer) { $0.searchAsk = SearchAsk(query: ask.sends, tool: ask) }
        // Read and clicked, never confirmed with Return.
        #expect(chat.cardToConfirm == nil)
        chat.settleToolAsk(allowed: true)
        #expect(chat.messages.last?.searchAsk?.state == .allowed)
        #expect(chat.searchConsent == .notAsked)
        // An ordinary search question is not settled by it.
        chat.update(answer) { $0.searchAsk = SearchAsk(query: "weather") }
        chat.settleToolAsk(allowed: true)
        #expect(chat.messages.last?.searchAsk?.state == .waiting)
    }

    @Test func whatIsShownForApprovalHidesNothing() {
        #expect(ShownText.visible("a\u{202E}b\u{200B}c\nd\te") == "a\\u{202e}b\\u{200b}c d e")
        let long = String(repeating: "word ", count: 100)
        #expect(NotesTools.preview(long).contains("(500 characters in all)") == false)
        #expect(NotesTools.preview(long).count >= 499)
        #expect(NotesTools.preview(String(repeating: "word ", count: 200)).hasSuffix("(1000 characters in all)"))
    }

    @Test func onlyAHarmlessWaitingCardIsOfferedToTheKeyboard() {
        var chat = Conversation()
        #expect(chat.cardToConfirm == nil)
        let answer = chat.begin(question: "set an alarm")
        let alarm = ActionProposal(service: "clock", kind: "alarm", heading: "New alarm", title: "7:30 AM", confirmLabel: "Set alarm", payload: [:])
        chat.add(alarm, to: answer)
        #expect(chat.cardToConfirm == Conversation.WaitingCard(kind: .action, id: alarm.id, heading: "New alarm"))
        _ = chat.declineAction(alarm.id)
        #expect(chat.cardToConfirm == nil)
        // Restarting, deleting and the like are left to a click.
        let restart = ActionProposal(service: "system", kind: "restart", heading: "Restart the Mac", title: "This Mac", confirmLabel: "Restart",
                                     destructive: true, payload: [:])
        chat.add(restart, to: answer)
        #expect(chat.cardToConfirm == nil)
    }
}
