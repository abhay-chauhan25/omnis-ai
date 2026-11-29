import Foundation
import Testing
@testable import OmnisCore

@Suite struct MailDigestTests {
    @Test func theListIsReadBack() {
        let content = """
        From the inbox, newest first.
        m1 | unread | Sat 28 Nov, 09:10 | from Ada Lovelace <ada@example.edu> | subject: Lab | notes
        m2 | unread | Fri 27 Nov, 17:02 | from Registrar | subject: Registration window
        not a row | at all
        (12 unread in the inbox in all.)
        """
        let listed = MailDigest.listed(in: content)
        #expect(listed.map(\.tag) == ["m1", "m2"])
        #expect(listed[0].sender == "Ada Lovelace <ada@example.edu>")
        #expect(listed[0].subject == "Lab | notes")
        #expect(listed[1].when == "Fri 27 Nov, 17:02")
        #expect(MailDigest.unreadInAll(content) == 12)
        #expect(MailDigester.name(listed[0].sender) == "Ada Lovelace")
        #expect(MailDigester.name("registrar@example.edu") == "registrar@example.edu")
    }

    @Test func onlyTheAskedForListIsTakenFromTheModel() {
        let reply = "Here you go:\n[{\"id\":\"M1\",\"summary\":\"  Lab moved\\nto Tuesday. \",\"reply_soon\":true},{\"id\":\"m2\",\"summary\":\"\"},{\"summary\":\"no id\"},{\"id\":\"m3\",\"summary\":\"Notice.\",\"reply_soon\":\"yes\"}]"
        let answers = MailDigest.answers(in: reply)
        #expect(answers.count == 2)
        #expect(answers["m1"]?.replySoon == true)
        #expect(answers["m1"]?.summary.contains("\n") == false)
        #expect(answers["m3"]?.replySoon == false)
        #expect(MailDigest.answers(in: "I cannot help with that.").isEmpty)
        #expect(MailDigest.answers(in: "{\"id\":\"m1\"}").isEmpty)
        let long = "[{\"id\":\"m1\",\"summary\":\"" + String(repeating: "word ", count: 200) + "\"}]"
        #expect((MailDigest.answers(in: long)["m1"]?.summary.count ?? 999) <= MailDigest.summaryCharacters)
    }

    @Test func noToolsAreGivenAndNoEmailIsOnTheCommandLine() {
        let arguments = ClaudeOneShot.arguments(model: .haiku, instructions: "x")
        let tools = arguments.firstIndex(of: "--tools").map { arguments[$0 + 1] }
        #expect(tools == "")
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.contains("{\"mcpServers\":{}}"))
        #expect(!arguments.contains { $0.contains("EMAIL") })
    }

    @Test func eachEmailSitsBetweenItsOwnMarkers() {
        let prompt = MailDigest.prompt(for: [("m1", "one"), ("m2", "two")])
        #expect(prompt.contains("=== EMAIL m1 ===\none\n=== END m1 ==="))
        #expect(prompt.contains("=== EMAIL m2 ==="))
    }
}
