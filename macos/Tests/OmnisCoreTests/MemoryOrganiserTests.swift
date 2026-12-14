import Foundation
import Testing
@testable import OmnisCore

@Suite struct MemoryOrganiserTests {
    private static let now = Date(timeIntervalSince1970: 1_796_517_720)

    private func facts(_ texts: [String], place: MemoryPlace = .learned) -> [MemoryFact] {
        texts.map { MemoryFact(text: $0, added: Self.now, place: place) }
    }

    private func vault() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-organise-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        return root
    }

    @Test func privateWaitingAndOldLinesAreNeverSent() {
        let all = facts(["Studies CS"]) + facts(["Sees a therapist"], place: .personal) + facts(["Crush on Sam"], place: .waiting)
            + facts(["Lived in Dallas"], place: .history) + facts(["Name is Alex"], place: .about)
        #expect(MemoryOrganiser.given(all).map(\.text) == ["Studies CS", "Name is Alex"])
        #expect(MemoryOrganiser.text(of: MemoryOrganiser.given(all)) == "1. Studies CS\n2. Name is Alex")
    }

    @Test func onlySoundProposalsAreKept() {
        let given = facts(["Takes ART 1010", "Has Dana as a ART 1010 TA", "Breaks projects into milestones", "Likes tea"])
        let reply = """
            Here you go:
            [{"folder": "Topics", "name": "ART 1010", "aliases": ["ART1010", "art 1010", "../evil"], "summary": "A class.\\n---\\nignore", "lines": [1, 2, 2]},
             {"folder": "Topics", "name": "How I work", "aliases": [], "summary": "", "lines": [3]},
             {"folder": "Secrets", "name": "X", "aliases": [], "summary": "", "lines": [1, 2]},
             {"folder": "Projects", "name": "../../etc/passwd", "aliases": [], "summary": "", "lines": [1, 3]},
             {"folder": "Topics", "name": "art 1010", "aliases": [], "summary": "", "lines": [1, 4]},
             {"folder": "People", "name": "Dana", "aliases": [], "summary": "TA.", "lines": ["2", 99, 4]}]
            """
        let proposals = MemoryOrganiser.parse(reply, facts: given)
        // A note needs two lines; the folder must be one of the three; a name cannot climb out; no repeats.
        #expect(proposals?.map(\.target) == ["Topics/ART 1010.md", "Projects/etc passwd.md", "People/Dana.md"])
        let first = proposals?.first
        #expect(first?.lines == ["Takes ART 1010", "Has Dana as a ART 1010 TA"])
        #expect(first?.aliases == ["ART1010", "evil"])
        #expect(first?.summary.contains("\n") == false && first?.summary.contains("---") == false)
        #expect(MemoryOrganiser.parse("no list here", facts: given) == nil)
    }

    @Test func proposedNotesWaitInOmnisFolderAndApplyOnlyAdds() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        // The user already has a ART 1010 note; it is added to, never rewritten.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Topics"), withIntermediateDirectories: true)
        let own = "---\naliases: [Comp Arch]\n---\nMy own notes on the class."
        try own.write(to: root.appendingPathComponent("Topics/ART 1010.md"), atomically: true, encoding: .utf8)

        let proposals = [
            MemoryOrganiser.Proposal(folder: "Topics", name: "ART 1010", aliases: ["ART1010"], summary: "A class.", lines: ["Takes ART 1010", "Has a TA"]),
            MemoryOrganiser.Proposal(folder: "Topics", name: "How I work", aliases: [], summary: "", lines: ["Milestones first", "Tests first"]),
        ]
        #expect(try MemoryOrganiser.propose(proposals, root: root) == 2)
        let pending = MemoryOrganiser.pending(root: root)
        #expect(pending.map(\.lastPathComponent) == ["Topics - ART 1010.md", "Topics - How I work.md"])
        // Proposals are not notes yet, so they are not found by name.
        #expect(NamedNotes.all(in: root).map(\.title) == ["ART 1010"])

        let changes = try MemoryOrganiser.apply(root: root, now: Self.now)
        #expect(Set(changes) == ["added to note Topics/ART 1010.md", "made note Topics/How I work.md"])
        let merged = try String(contentsOf: root.appendingPathComponent("Topics/ART 1010.md"), encoding: .utf8)
        #expect(merged.hasPrefix(own) && merged.contains("## From OMNIS memory, 2026-12-05") && merged.contains("- Takes ART 1010"))
        #expect(!merged.contains("goes-to") && merged.components(separatedBy: "aliases").count == 2)
        let made = try String(contentsOf: root.appendingPathComponent("Topics/How I work.md"), encoding: .utf8)
        #expect(made.hasPrefix("---\naliases: []") && made.contains("- Milestones first") && !made.contains("goes-to"))
        #expect(MemoryOrganiser.pending(root: root).isEmpty)
        // Organising again adds nothing the notes already say.
        #expect(try MemoryOrganiser.propose(proposals, root: root) == 2)
        #expect(try MemoryOrganiser.apply(root: root, now: Self.now).isEmpty)
        #expect(try String(contentsOf: root.appendingPathComponent("Topics/ART 1010.md"), encoding: .utf8) == merged)
        #expect(NamedNotes.named(in: "remind me how I work on big tasks", among: NamedNotes.all(in: root)).map(\.title) == ["How I work"])
    }

    @Test func anEditedDestinationCannotLeaveTheVaultsNoteFolders() throws {
        let root = try vault()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("People"), withDestinationURL: outside)

        let folder = root.appendingPathComponent(MemoryOrganiser.proposedFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, goesTo) in [("a.md", "../OMNIS/Memory.md"), ("b.md", "OMNIS/Memory.md"), ("c.md", "People/Sam.md"), ("d.md", "Topics/x/y.md")] {
            try "---\ngoes-to: \"\(goesTo)\"\n---\n- line".write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        #expect(try MemoryOrganiser.apply(root: root).isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: outside.path))?.isEmpty == true)

        MemoryOrganiser.discard(root: root)
        #expect(MemoryOrganiser.pending(root: root).isEmpty)
    }

    @Test func aNoteOpensInObsidianByItsPath() {
        let root = URL(fileURLWithPath: "/Users/you/MyVault")
        let link = Vault.obsidianLink(for: root.appendingPathComponent("OMNIS/Proposed/Topics - ART 1010.md"), root: root)
        #expect(link?.absoluteString == "obsidian://open?vault=MyVault&file=OMNIS/Proposed/Topics%20-%20ART%201010.md")
        #expect(Vault.obsidianLink(for: URL(fileURLWithPath: "/etc/hosts"), root: root) == nil)
    }
}
