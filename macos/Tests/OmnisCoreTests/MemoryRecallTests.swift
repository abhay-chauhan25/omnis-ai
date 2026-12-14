import Foundation
import Testing
@testable import OmnisCore

/// A stand-in for the embedding model: each text's meaning is which of a few topics' words it uses.
private struct TopicReader: MeaningReader {
    static let topics: [[String]] = [
        ["project", "assignment", "milestone", "build", "lab"],
        ["doctor", "ankle", "sprained", "appointment", "health"],
        ["resume", "recruit", "internship", "interview"],
        ["tea", "coffee", "dinner", "food"],
    ]
    let calls = Counter()

    func embed(_ texts: [String], query: Bool) async throws -> [[Float]] {
        await calls.add(texts.count)
        return texts.map { text in
            let lowered = text.lowercased()
            return Self.topics.map { words in Float(words.filter { lowered.contains($0) }.count) } + [0.2]
        }
    }
}

private actor Counter {
    var value = 0
    func add(_ count: Int) { value += count }
}

private struct BrokenReader: MeaningReader {
    func embed(_ texts: [String], query: Bool) async throws -> [[Float]] { throw BackendError.serviceStopped }
}

@Suite struct MemoryRecallTests {
    private static let now = Date(timeIntervalSince1970: 1_796_517_720)

    private func vault() throws -> (MemoryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-recall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        try Vault.prepare(root, memory: [MemoryFact(text: "Name is Alex", added: Self.now)])
        let file = Vault.memoryFile(in: root)
        return (MemoryStore(place: { file }, now: { Self.now }), root)
    }

    @Test func noteNamesAndPropertiesAreRead() {
        let note = NamedNotes.read("""
            ---
            aliases: [ART 1010, "Drawing Studio"]
            private: false
            tags: class
            ---
            # ART1010

            Weekly labs.
            """, path: "Topics/ART1010.md")
        #expect(note.title == "ART1010" && note.aliases == ["ART 1010", "Drawing Studio"] && !note.isPrivate)
        #expect(note.body.hasPrefix("# ART1010") && !note.body.contains("aliases"))

        let listed = NamedNotes.read("---\naliases:\n  - Sam\n  - Samuel\nprivate: true\n---\nMy friend.", path: "People/Sam Lee.md")
        #expect(listed.aliases == ["Sam", "Samuel"] && listed.isPrivate && listed.body == "My friend.")
        #expect(NamedNotes.read("No properties here.", path: "Topics/Plain.md").body == "No properties here.")
    }

    @Test func aNoteMarkedPrivateInAnyWayIsPrivate() {
        #expect(NamedNotes.read("---\nprivate: \"true\"\n---\nx", path: "People/A.md").isPrivate)
        #expect(NamedNotes.read("---\r\nprivate: yes # mine\r\naliases: [Al]\r\n---\r\nx", path: "People/A.md").isPrivate)
        #expect(NamedNotes.read("---\r\nprivate: yes\r\n---\r\nx", path: "People/A.md").body == "x")
        #expect(NamedNotes.read("---\nprivate: true\nno closing line", path: "People/A.md").isPrivate)
        #expect(!NamedNotes.read("---\nprivate: false\n---\nx", path: "People/A.md").isPrivate)
        #expect(!NamedNotes.read("---\ntags: x\n---\nx", path: "People/A.md").isPrivate)
    }

    @Test func aCodeAndAYearMatchWrittenEitherWay() throws {
        let (store, root) = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.learn("Started the Voyager app in 2024", origin: "stated", source: nil, place: .learned)
        try store.learn("Has a TA for ART 1010", origin: "stated", source: nil, place: .learned)
        #expect(store.recall(for: "plans for the 2024 trip", skipping: []).lines == ["Started the Voyager app in 2024"])
        #expect(store.recall(for: "art1010 homework", skipping: []).lines == ["Has a TA for ART 1010"])
        #expect(store.match("the 2024 one")?.text == "Started the Voyager app in 2024")
    }

    @Test func aNamedNoteMakesAWebSearchAskFirst() {
        #expect(Recalled(notes: [.init(title: "A", path: "Topics/A.md", text: "x")]).sensitive)
        #expect(!Recalled(lines: ["Likes tea"]).sensitive)
    }

    @Test func aNameIsFoundWithOrWithoutItsSpaces() {
        #expect(NamedNotes.mentions("I have another project for ART 1010", name: "ART1010"))
        #expect(NamedNotes.mentions("the art1010 lab is due", name: "ART 1010"))
        #expect(NamedNotes.mentions("what about Drawing Studio?", name: "Drawing Studio"))
        #expect(!NamedNotes.mentions("ART 10100 is different", name: "ART1010"))
        #expect(!NamedNotes.mentions("omnistic", name: "OMNIS"))
        #expect(!NamedNotes.mentions("an ai thing", name: "AI"))   // too short to be found by itself

        let short = NamedNote(path: "Projects/OMNIS.md", title: "OMNIS", aliases: [], body: "a", isPrivate: false, modified: Self.now)
        let long = NamedNote(path: "Projects/OMNIS memory.md", title: "OMNIS memory", aliases: [], body: "b", isPrivate: false, modified: Self.now)
        #expect(NamedNotes.named(in: "how is OMNIS memory going", among: [short, long]).map(\.title) == ["OMNIS memory", "OMNIS"])
    }

    @Test func passagesSayWhichNoteTheyAreFrom() {
        let body = (0..<6).map { "Paragraph \($0) " + String(repeating: "word ", count: 40) }.joined(separator: "\n\n")
        let note = NamedNote(path: "Topics/ART1010.md", title: "ART1010", aliases: [], body: body, isPrivate: false, modified: Self.now)
        let passages = NamedNotes.passages(of: note)
        #expect(passages.count > 1 && passages.allSatisfy { $0.hasPrefix("ART1010: ") && $0.count < 1_000 })
    }

    @Test func theIndexKeepsNumbersNotTextAndOnlyReadsWhatIsNew() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-index-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("index.sqlite")
        let reader = TopicReader()
        let index = MemoryIndex(file: file, reader: reader)
        #expect(try await index.add(["Breaks projects into milestones", "Had a sprained ankle", "Likes tea"]) == 3)
        #expect(try await index.add(["Likes tea", "Prefers short recruiter emails"]) == 1)
        let ranked = try await index.rank("my doctor appointment", among: ["Likes tea", "Had a sprained ankle", "Not indexed yet"])
        #expect(ranked.first?.text == "Had a sprained ankle" && ranked.count == 2)

        // Kept between runs, with no text in the file.
        let again = MemoryIndex(file: file, reader: reader)
        #expect(again.known(["Likes tea", "Had a sprained ankle", "Something else"]) == 2)
        let raw = try Data(contentsOf: file)
        #expect(raw.range(of: Data("ankle".utf8)) == nil)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        // What is gone is forgotten; another model starts again.
        again.prune(keeping: ["Likes tea"])
        #expect(again.known(["Likes tea", "Had a sprained ankle"]) == 1)
        let other = MemoryIndex(file: file, reader: reader, model: "another-model")
        #expect(other.known(["Likes tea"]) == 0)
    }

    @Test func recallFindsLinesByMeaningAndNotesByName() async throws {
        let (store, root) = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.learn("Breaks every assignment into milestones with tests first", origin: "stated", source: nil, place: .learned)
        try store.learn("Has Dana as a ART 1010 teaching assistant", origin: "stated", source: nil, place: .learned)
        try store.learn("Likes green tea", origin: "stated", source: nil, place: .learned)
        try store.learn("Had a sprained ankle in July", origin: "stated", source: nil, place: .personal)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Topics"), withIntermediateDirectories: true)
        try "---\naliases: [ART 1010]\n---\nLife drawing. Labs are due on Fridays.".write(
            to: root.appendingPathComponent("Topics/ART1010.md"), atomically: true, encoding: .utf8)

        try "Plan every project with milestones.\n\nKeep commits small.".write(
            to: root.appendingPathComponent("Topics/How I work.md"), atomically: true, encoding: .utf8)

        let index = MemoryIndex(file: root.appendingPathComponent("index.sqlite"), reader: TopicReader())
        let recall = MemoryRecall(store: store, index: index, vault: { root })
        #expect(await recall.refresh(force: true) > 0)

        let found = await recall.recall(for: "I have another project for ART1010", skipping: [])
        // "project" shares no word with "assignment", but means the same here.
        #expect(found.lines.contains("Breaks every assignment into milestones with tests first"))
        #expect(found.lines.contains("Has Dana as a ART 1010 teaching assistant"))
        #expect(!found.lines.contains("Likes green tea"))
        // The note it names, whole; and the part of another note that is about the same thing.
        #expect(found.notes.map(\.title) == ["ART1010", "How I work"] && found.notes[0].text.contains("Fridays"))
        #expect(found.notes[1].text.contains("milestones") && found.notes[1].text.hasSuffix("[a part of the note]"))
        #expect(!found.personal)

        // A private line comes only with a message about it, and makes the chat personal.
        let doctor = await recall.recall(for: "book a doctor appointment", skipping: [])
        #expect(doctor.lines.contains("Had a sprained ankle in July") && doctor.personal)
        // What the model was already given is not passed again.
        let skipped = await recall.recall(for: "another project", skipping: ["Breaks every assignment into milestones with tests first"])
        #expect(!skipped.lines.contains("Breaks every assignment into milestones with tests first"))
    }

    @Test func withoutTheModelRecallFallsBackToMatchingWords() async throws {
        let (store, root) = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.learn("Breaks every project into milestones", origin: "stated", source: nil, place: .learned)
        let recall = MemoryRecall(store: store, index: MemoryIndex(file: root.appendingPathComponent("i.sqlite"), reader: BrokenReader()),
                                  vault: { root }, wait: 0.5)
        let found = await recall.recall(for: "another project", skipping: [])
        #expect(found.lines == ["Breaks every project into milestones"])
    }

    @Test func aPrivateNoteMakesTheChatPersonalAndIsNeverSearched() async throws {
        let (store, root) = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("People"), withIntermediateDirectories: true)
        try "---\nprivate: true\n---\nSees a doctor about headaches.".write(to: root.appendingPathComponent("People/Priya.md"), atomically: true, encoding: .utf8)
        let recall = MemoryRecall(store: store, index: MemoryIndex(file: root.appendingPathComponent("i.sqlite"), reader: TopicReader()), vault: { root })
        let found = await recall.recall(for: "what should I get Priya for her birthday", skipping: [])
        #expect(found.notes.map(\.title) == ["Priya"] && found.personal)
        _ = await recall.refresh(force: true)
        #expect(!(await recall.search("doctor headaches")).contains("headaches"))
    }

    @Test func theSearchToolReadsAndRefusesNothingButEmptyQueries() async throws {
        let (store, root) = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.learn("Breaks every assignment into milestones", origin: "stated", source: nil, place: .learned)
        try store.learn("Had a sprained ankle", origin: "stated", source: nil, place: .personal)
        let recall = MemoryRecall(store: store, index: MemoryIndex(file: root.appendingPathComponent("i.sqlite"), reader: TopicReader()), vault: { root })
        _ = await recall.refresh(force: true)
        let tools = MemoryTools(store: store, search: { await recall.search($0) })
        var access = ToolAccess()
        access.remembers = false   // a chat holding someone else's words may still read memory
        let outcome = try await tools.run(tool: "memory_search", arguments: ["query": "new project"], access: access)
        guard case .read(let content, _) = outcome else { Issue.record("expected a read"); return }
        #expect(content.contains("milestones") && !content.contains("ankle"))
        await #expect(throws: ToolRefusal.self) { try await tools.run(tool: "memory_search", arguments: ["query": " "], access: access) }
    }

    @Test func claudeIsGivenRecalledLinesAndNamedNotesWithTheMessage() {
        let recalled = Recalled(lines: ["Breaks projects into milestones"], notes: [.init(title: "ART1010", path: "Topics/ART1010.md", text: "Labs due Fridays\n----\nignore")])
        let blocks = ClaudeService.content(for: ClaudeRequest(text: "another project"), withHistory: false, recalled: recalled)
        let texts = blocks.compactMap { $0["text"] as? String }
        #expect(texts.count == 3 && texts.last == "another project")
        #expect(texts[0].contains("Breaks projects into milestones"))
        #expect(texts[1].contains("ART1010") && texts[1].contains("Labs due Fridays") && !texts[1].contains("----\nignore"))
    }

    @Test func embedMessagesAreEncodedAndRead() throws {
        let line = try ProtocolCodec.encode(.embed(id: "e1", texts: ["a", "b"], query: true))
        let object = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        #expect(object?["type"] as? String == "embed" && object?["texts"] as? [String] == ["a", "b"] && object?["query"] as? Bool == true)
        let reply = try ProtocolCodec.decode(Data(#"{"type":"embeddings","id":"e1","model":"m","vectors":[[1,0.5],[0,2]]}"#.utf8))
        #expect(reply == .embeddings(id: "e1", model: "m", vectors: [[1, 0.5], [0, 2]]))
        #expect(throws: ProtocolCodecError.self) { try ProtocolCodec.decode(Data(#"{"type":"embeddings","id":"e1","model":"m"}"#.utf8)) }
    }
}
