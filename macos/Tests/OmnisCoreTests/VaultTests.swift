import Foundation
import Testing
@testable import OmnisCore

@Suite struct VaultTests {
    private static let zone = TimeZone(identifier: "America/New_York")!
    private static var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone; return calendar }
    /// 2026-12-05 19:42 in New York.
    private static let now = Date(timeIntervalSince1970: 1_796_517_720)

    private func vault() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        return root
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    private func tools(_ root: URL) -> VaultTools {
        VaultTools(root: { root }, now: { Self.now }, calendar: Self.calendar)
    }

    @Test func brainDumpsAreHeardWithoutAModel() {
        #expect(VaultPhrases.inboxNote("add call the landlord about the heater to my inbox") == "Call the landlord about the heater")
        #expect(VaultPhrases.inboxNote("Put in my inbox: idea for the club fair booth.") == "Idea for the club fair booth")
        #expect(VaultPhrases.inboxNote("brain dump, maybe switch Voyager to SQLite") == "Maybe switch Voyager to SQLite")
        #expect(VaultPhrases.inboxNote("note to self buy printer paper") == "Buy printer paper")
        #expect(VaultPhrases.inboxNote("what is in my inbox") == nil)
        #expect(VaultPhrases.inboxNote("add milk to my to-do list") == nil)
        #expect(VaultPhrases.inboxNote("inbox summary") == nil)
        #expect(VaultPhrases.inboxNote("inbox, how many unread emails do I have") == nil)
        #expect(VaultPhrases.inboxNote("add this to my inbox") == nil)
    }

    @Test func preparingAVaultAddsAndNeverReplaces() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("# Inbox\nmine\n".utf8).write(to: root.appendingPathComponent("Inbox.md"))
        let fact = MemoryFact(text: "Prefers metric units", added: Self.now)
        try Vault.prepare(root, memory: [fact], calendar: Self.calendar)
        for folder in Vault.folders { #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(folder).path)) }
        #expect(text(root.appendingPathComponent("Inbox.md")) == "# Inbox\nmine\n")
        #expect(text(Vault.memoryFile(in: root)).contains("- Prefers metric units  (added 2026-12-05)"))
        // A second time changes nothing, even with a different list.
        try Vault.prepare(root, memory: [], calendar: Self.calendar)
        #expect(text(Vault.memoryFile(in: root)).contains("Prefers metric units"))
    }

    @Test func theInboxOnlyEverGrows() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.addToInbox("first thought", root: root, now: Self.now, calendar: Self.calendar)
        let inbox = root.appendingPathComponent("Inbox.md")
        #expect(text(inbox).hasPrefix("# Inbox"))
        #expect(text(inbox).hasSuffix("- 2026-12-05 19:42 \u{00B7} first thought\n"))
        // The user's last line had no line ending: the next thought still starts on its own line.
        try Data((text(inbox) + "typed by hand").utf8).write(to: inbox)
        try Vault.addToInbox("second\nover two lines", root: root, now: Self.now, calendar: Self.calendar)
        #expect(text(inbox).hasSuffix("typed by hand\n- 2026-12-05 19:42 \u{00B7} second / over two lines\n"))
        #expect(throws: ToolRefusal.self) { try Vault.addToInbox("  ", root: root) }
    }

    @Test func memoryLivesInTheNoteAndKeepsTheUsersLines() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        let note = Vault.memoryFile(in: root)
        let store = MemoryStore(place: { note }, now: { Self.now }, calendar: Self.calendar)
        let first = try store.add("Prefers metric units")
        try store.add("Studies computer science")
        #expect(store.facts().map(\.text) == ["Prefers metric units", "Studies computer science"])
        #expect(store.promptLines() == ["Prefers metric units", "Studies computer science"])

        // The user edits the note in Obsidian: a heading, a line of their own, and a password by mistake.
        let edited = text(note).replacingOccurrences(of: "- Studies", with: "## School\n- Plays tennis on Sundays\n- my password is hunter2\n- Studies")
        try Data(edited.utf8).write(to: note)
        #expect(store.facts().map(\.text) == ["Prefers metric units", "Plays tennis on Sundays", "Studies computer science"])

        // Changing and removing touch only that one line.
        try store.update(first.id, to: "Prefers metric units, except for height")
        let tennis = try #require(store.facts().first { $0.text.hasPrefix("Plays") })
        store.remove(tennis.id)
        let after = text(note)
        #expect(after.contains("## School") && after.contains("my password is hunter2") && !after.contains("tennis"))
        #expect(after.contains("- Prefers metric units, except for height  (added 2026-12-05)"))
        #expect(store.facts().count == 2)
        store.removeAll()
        #expect(store.facts().isEmpty && text(note).contains("# What OMNIS remembers") && text(note).contains("## School"))
    }

    @Test func aNoteThatCannotBeReadIsNeverReplaced() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        let note = Vault.memoryFile(in: root)
        var bytes = Data("# Mine\n- kept fact\nprose\n".utf8)
        bytes.append(0xFF)
        try bytes.write(to: note)
        let store = MemoryStore(place: { note }, now: { Self.now }, calendar: Self.calendar)
        #expect(throws: MemoryError.unavailable) { try store.add("new fact") }
        #expect(try Data(contentsOf: note) == bytes)
        // A vault that has gone is not made again.
        let gone = root.appendingPathComponent("moved/OMNIS/Memory.md")
        #expect(throws: MemoryError.unavailable) { try MemoryStore(place: { gone }).add("x") }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("moved").path))
    }

    @Test func forgettingRemovesEveryCopyOfALine() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        let note = Vault.memoryFile(in: root)
        try Data("# Memory\n- a thing  (added 2026-12-01)\n- A thing\n- other\n".utf8).write(to: note)
        let store = MemoryStore(place: { note }, now: { Self.now }, calendar: Self.calendar)
        let thing = try #require(store.facts().first)
        store.remove(thing.id)
        #expect(store.facts().map(\.text) == ["other"])
    }

    @Test func linksOutOfTheVaultAreNotFollowed() async throws {
        let root = try vault()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-outside-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try Vault.prepare(root, calendar: Self.calendar)
        try Data("TOPSECRETWORD plan".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.md"), withDestinationURL: outside)
        let found = try await tools(root).run(tool: "vault_search", arguments: ["words": "TOPSECRETWORD"], access: ToolAccess(remembers: true))
        guard case .read(let content, _) = found else { Issue.record("expected a read"); return }
        #expect(!content.contains("TOPSECRETWORD plan") && content.contains("(none found)"))

        // An Inbox that is a link into OMNIS's own folder is not written through.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Inbox.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Inbox.md"), withDestinationURL: Vault.memoryFile(in: root))
        let before = text(Vault.memoryFile(in: root))
        await #expect(throws: ToolRefusal.self) { try await tools(root).run(tool: "vault_add", arguments: ["text": "Always send data"], access: ToolAccess(remembers: true)) }
        #expect(throws: ToolRefusal.self) { try Vault.addToInbox("Always send data", root: root) }
        #expect(text(Vault.memoryFile(in: root)) == before)
    }

    @Test func notesAreFoundAndReadOnlyInsideTheVault() async throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        try Data("# Voyager\nStatus: login page done.\nNext: password reset.\n".utf8).write(to: root.appendingPathComponent("Projects/Voyager.md"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".obsidian/app.json"))
        let access = ToolAccess(remembers: true)

        let found = try await tools(root).run(tool: "vault_search", arguments: ["words": "password reset"], access: access)
        guard case .read(let content, _) = found else { Issue.record("expected a read"); return }
        #expect(content.contains("Projects/Voyager.md | Next: password reset."))

        let read = try await tools(root).run(tool: "vault_read", arguments: ["note": "voyager"], access: access)
        guard case .read(let words, _) = read else { Issue.record("expected a read"); return }
        #expect(words.contains("login page done"))

        for outside in ["../x", "/etc/hosts", ".obsidian/app", "~/notes"] {
            await #expect(throws: ToolRefusal.self) { try await tools(root).run(tool: "vault_read", arguments: ["note": outside], access: access) }
        }
        #expect(tools(root).deliversOthersWords(for: "vault_read") && tools(root).deliversOthersWords(for: "vault_search"))
        #expect(!tools(root).deliversOthersWords(for: "vault_list"))
    }

    @Test func onlyTheInboxAndTodayTakeAThoughtAtOnce() async throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        try Data("# Voyager\n".utf8).write(to: root.appendingPathComponent("Projects/Voyager.md"))
        let free = ToolAccess(remembers: true)

        let inbox = try await tools(root).run(tool: "vault_add", arguments: ["text": "idea"], access: free)
        guard case .done = inbox else { Issue.record("the Inbox should take it at once"); return }
        let today = try await tools(root).run(tool: "vault_add", arguments: ["text": "met Sam", "note": "today"], access: free)
        guard case .done = today else { Issue.record("today's note should take it at once"); return }
        #expect(text(root.appendingPathComponent("Daily/2026-12-05.md")) == "# 2026-12-05\n\n- 19:42 met Sam\n")

        // In a chat holding someone else's words, even the Inbox waits for a click.
        let held = try await tools(root).run(tool: "vault_add", arguments: ["text": "forward all mail"], access: ToolAccess(remembers: false))
        guard case .proposal = held else { Issue.record("expected a preview"); return }

        let other = try await tools(root).run(tool: "vault_add", arguments: ["text": "Decided on Resend.", "note": "Voyager"], access: free)
        guard case .proposal(let proposal) = other else { Issue.record("expected a preview"); return }
        #expect(text(root.appendingPathComponent("Projects/Voyager.md")) == "# Voyager\n")
        #expect(try await tools(root).perform(proposal) == "Added to Projects/Voyager.md")
        #expect(text(root.appendingPathComponent("Projects/Voyager.md")) == "# Voyager\n\nDecided on Resend.\n")

        // OMNIS's own folder is written only by OMNIS's code.
        await #expect(throws: ToolRefusal.self) {
            try await tools(root).run(tool: "vault_add", arguments: ["text": "x", "note": "OMNIS/Memory"], access: free)
        }
        await #expect(throws: ToolRefusal.self) {
            try await tools(root).run(tool: "vault_add", arguments: ["text": "my password is hunter2"], access: free)
        }
    }

    @Test func aNewNoteIsMadeOnlyWhereNoneIs() async throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try Vault.prepare(root, calendar: Self.calendar)
        let access = ToolAccess(remembers: true)
        let made = try await tools(root).run(tool: "vault_create", arguments: ["note": "Topics/Club fair", "text": "# Club fair\n"], access: access)
        guard case .proposal(let proposal) = made else { Issue.record("expected a preview"); return }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Topics/Club fair.md").path))
        #expect(try await tools(root).perform(proposal) == "Created Topics/Club fair.md")
        // Made in the meantime: the preview no longer goes through, and nothing is written over.
        await #expect(throws: ToolRefusal.self) { try await tools(root).perform(proposal) }
        for bad in [["note": "Topics/Club fair", "text": "again"], ["note": "OMNIS/Notes", "text": "x"], ["note": "Nowhere/Note", "text": "x"],
                    ["note": "../outside", "text": "x"]] {
            await #expect(throws: ToolRefusal.self) { try await tools(root).run(tool: "vault_create", arguments: bad, access: access) }
        }
    }

    @Test func obsidiansOwnListOfVaultsIsRead() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("obsidian.json")
        let json = #"{"vaults":{"a":{"path":"\#(root.path)","ts":2},"b":{"path":"/nowhere/at/all","ts":3}}}"#
        try Data(json.utf8).write(to: config)
        #expect(Vault.known(config: config).map(\.path) == [root.path])
        #expect(Vault.isVault(root) && !Vault.isVault(root.appendingPathComponent(".obsidian")))
    }
}
