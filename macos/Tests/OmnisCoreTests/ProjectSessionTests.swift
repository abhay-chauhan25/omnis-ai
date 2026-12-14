import Foundation
import Testing
@testable import OmnisCore

@Suite struct ProjectSessionTests {
    @Test func aSessionIsTheUsersOwnClaudeCodeAndTheBriefCannotBecomeAnOption() {
        let arguments = ProjectSession.arguments(name: "VoyagerAI", brief: "  --dangerously-skip-permissions add a login page ")
        // OMNIS adds no permission rules of its own, in either direction.
        #expect(arguments == ["--name", "VoyagerAI", "--", "--dangerously-skip-permissions add a login page"])
        for option in ["--allowedTools", "--disallowedTools", "--permission-mode", "--dangerously-skip-permissions", "--tools", "--setting-sources"] {
            #expect(!ProjectSession.arguments(name: "x", resume: true).contains(option), "\(option)")
        }
        #expect(ProjectSession.arguments(name: "x", resume: true) == ["--name", "x", "--continue"])
        #expect(ProjectSession.arguments(name: "x", brief: "  \n ") == ["--name", "x"])

        let launch = ProjectSession.launch(claude: URL(fileURLWithPath: "/Users/me/.local/bin/claude"), arguments: ["--name", "a b; rm -rf ~"])
        #expect(launch.executable == "/bin/zsh")
        #expect(launch.arguments == ["-l", "-i", "-c", "exec \"$0\" \"$@\"", "/Users/me/.local/bin/claude", "--name", "a b; rm -rf ~"])
    }

    @Test func askingForAProjectInProjectModeIsUnderstoodByRule() {
        func entry(_ kind: EntryKind, _ name: String) -> RegistryEntry {
            RegistryEntry(kind: kind, name: name, url: URL(fileURLWithPath: "/x/\(name)"))
        }
        let registry = Registry(entries: [entry(.project, "VoyagerAI"), entry(.project, "Voyagers"), entry(.project, "omnis"),
                                          entry(.app, "Notes"), entry(.launcher, "Ghidra")],
                                aliases: ["voyager": "project:VoyagerAI", "gh": "launcher:Ghidra"], editor: RegistryConfig.standard.editor)
        func parse(_ text: String) -> (String, Bool)? {
            ProjectModeRequest.parse(text, registry: registry).map { ($0.project.name, $0.resume) }
        }
        #expect(parse("continue my VoyagerAI project in project mode")! == ("VoyagerAI", true))
        #expect(parse("Open voyager in project mode")! == ("VoyagerAI", false))            // by its alias
        #expect(parse("work on omnis in project mode please")! == ("omnis", false))
        #expect(parse("resume Voyagers in project mode")! == ("Voyagers", true))
        #expect(parse("pick up where I left off on omnis in project mode")?.1 == true)
        // Not without the words "project mode", not for something that is not a project, not for nothing.
        #expect(parse("continue my VoyagerAI project") == nil)
        #expect(parse("open Ghidra in project mode") == nil)
        #expect(parse("open Notes in project mode") == nil)
        #expect(parse("what is project mode") == nil)
        #expect(parse("open project mode") == nil)
        #expect(parse("open something-unknown in project mode") == nil)
    }

    @Test func aProjectsSessionFolderIsFoundTheWayClaudeCodeNamesIt() {
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(ProjectSession.transcriptFolder(for: URL(fileURLWithPath: "/Users/me/projects/omnis"), home: home).path
                == "/Users/me/.claude/projects/-Users-me-projects-omnis")
        #expect(ProjectSession.transcriptFolder(for: URL(fileURLWithPath: "/Users/me/my projects/voyager.ai_v2"), home: home).lastPathComponent
                == "-Users-me-my-projects-voyager-ai-v2")
    }

    @Test func aSessionsRecordIsReadIntoPlainSteps() {
        let lines = [
            #"{"type":"ai-title","aiTitle":"Add a login page"}"#,
            #"{"type":"last-prompt","lastPrompt":"add a login page\nwith tests"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"I'll start with the routes."},{"type":"tool_use","name":"Read","input":{"file_path":"/p/src/routes.py"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Add route","status":"completed"},{"content":"Write tests","status":"in_progress"}]}}]}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"hidden agent work"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/p/src/login.py"}},{"type":"tool_use","name":"Bash","input":{"command":"pytest -q","description":"Run the tests"}},{"type":"tool_use","name":"Agent","input":{"description":"Review the form"}},{"type":"tool_use","name":"mcp__x__y","input":{}}]}}"#,
            "not json",
            #"{"type":"user","message":{"content":"ignored"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Tests pass.\nNext: the form."}]}}"#,
        ]
        let activity = SessionTranscripts.activity(from: Data(lines.joined(separator: "\n").utf8))
        #expect(activity.title == "Add a login page")
        #expect(activity.lastPrompt == "add a login page with tests")
        #expect(activity.steps == ["Read routes.py", "Edited login.py", "Ran: Run the tests", "Started an agent: Review the form", "Used mcp__x__y"])
        #expect(activity.tasks == [.init(text: "Add route", state: "completed"), .init(text: "Write tests", state: "in_progress")])
        #expect(activity.lastText == "Tests pass. Next: the form.")
        #expect(SessionTranscripts.activity(from: Data()).isEmpty)

        let many = (0..<30).map { #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/p/f\#($0).py"}}]}}"# }
        #expect(SessionTranscripts.activity(from: Data(many.joined(separator: "\n").utf8)).steps.first == "Read f22.py")

        let brief = SessionTranscripts.brief(activity, changedFiles: ["M src/login.py", "?? tests/test_login.py"])
        #expect(brief.contains("The user last asked it: add a login page with tests"))
        #expect(brief.contains("- [in_progress] Write tests") && brief.contains("- ?? tests/test_login.py"))
        #expect(SessionTranscripts.brief(nil, changedFiles: []) == "No Claude Code session has been recorded for this project yet.")
    }

    @Test func eachSessionHasItsOwnIdSoItCanBeFollowedAndPickedUpAgain() {
        let id = UUID(uuidString: "2146B52F-D2B4-4A11-AC78-4DCAF84C652B")!
        // Claude Code names its records with the id in small letters, so it is passed that way.
        #expect(ProjectSession.arguments(name: "x", session: id) == ["--name", "x", "--session-id", "2146b52f-d2b4-4a11-ac78-4dcaf84c652b"])
        #expect(ProjectSession.arguments(name: "x", session: id, resume: true) == ["--name", "x", "--resume", "2146b52f-d2b4-4a11-ac78-4dcaf84c652b"])
        #expect(ProjectSession.arguments(name: "x", session: id, brief: "--help me") == ["--name", "x", "--session-id", "2146b52f-d2b4-4a11-ac78-4dcaf84c652b", "--", "--help me"])
        #expect(ProjectSession.arguments(name: "x") == ["--name", "x"])
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(ProjectSession.transcript(for: URL(fileURLWithPath: "/Users/me/projects/omnis"), session: id, home: home).path
                == "/Users/me/.claude/projects/-Users-me-projects-omnis/2146b52f-d2b4-4a11-ac78-4dcaf84c652b.jsonl")
    }

    @Test func theSessionInViewIsReadFromItsOwnRecordNotTheLatest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let project = URL(fileURLWithPath: "/Users/me/projects/demo")
        let folder = ProjectSession.transcriptFolder(for: project, home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = UUID(), second = UUID()
        #expect(SessionTranscripts.load(project: project, session: first, home: home) == nil)
        #expect(ProjectSession.latestSession(for: project, home: home) == nil)
        try #"{"type":"last-prompt","lastPrompt":"first"}"#.write(to: ProjectSession.transcript(for: project, session: first, home: home), atomically: true, encoding: .utf8)
        let newer = ProjectSession.transcript(for: project, session: second, home: home)
        try #"{"type":"last-prompt","lastPrompt":"second"}"#.write(to: newer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: newer.path)
        #expect(SessionTranscripts.load(project: project, session: first, home: home)?.lastPrompt == "first")
        #expect(SessionTranscripts.load(project: project, home: home)?.lastPrompt == "second")
        #expect(ProjectSession.latestSession(for: project, home: home) == second)
    }

    @Test func openTabsAreKeptAndOnlyThoseThatCanStillBePickedUpComeBack() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let voyager = RegistryEntry(kind: .project, name: "Voyager", url: URL(fileURLWithPath: "/Users/me/projects/voyager"))
        let omnis = RegistryEntry(kind: .project, name: "OMNIS", url: URL(fileURLWithPath: "/Users/me/projects/omnis"))
        let kept = UUID(), unsaid = UUID(), gone = UUID()
        let saved = [SavedProjectSession(project: voyager.id, session: kept, title: "Fix auth"),
                     SavedProjectSession(project: voyager.id, session: kept, title: "Twice"),
                     SavedProjectSession(project: omnis.id, session: unsaid, title: "Nothing said yet"),
                     SavedProjectSession(project: "project:Deleted", session: gone, title: "Old")]
        let file = home.appendingPathComponent("support/project-sessions.json")
        SavedProjectSessions.save(saved, to: file)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let loaded = SavedProjectSessions.load(from: file)
        // The same conversation is kept once.
        #expect(loaded.map(\.session) == [kept, unsaid, gone] && loaded.first?.title == "Fix auth")
        #expect(SavedProjectSessions.load(from: home.appendingPathComponent("missing.json")).isEmpty)

        // Only a session Claude Code has a record of, in a project that still exists, comes back.
        let transcript = ProjectSession.transcript(for: voyager.url, session: kept, home: home)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: transcript, atomically: true, encoding: .utf8)
        let back = SavedProjectSessions.restorable(loaded, projects: [voyager, omnis], home: home)
        #expect(back.count == 1 && back.first?.0.session == kept && back.first?.1 == voyager)
    }

    @Test func theLatestSessionOfAProjectIsLoadedFromItsFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-home-\(UUID().uuidString)")
        let project = URL(fileURLWithPath: "/Users/me/projects/demo")
        let folder = ProjectSession.transcriptFolder(for: project, home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(SessionTranscripts.load(project: project, home: home) == nil)
        try #"{"type":"last-prompt","lastPrompt":"old"}"#.write(to: folder.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
        let newer = folder.appendingPathComponent("b.jsonl")
        try #"{"type":"last-prompt","lastPrompt":"new"}"#.write(to: newer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: newer.path)
        try "notes".write(to: folder.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        let loaded = SessionTranscripts.load(project: project, home: home)
        #expect(loaded?.lastPrompt == "new" && loaded?.updated != nil)
    }

    @Test func theAdvisorMayReadOnlyInsideTheProjectAndNotSecrets() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-proj-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("escape"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        for path in [nil, "", "src/app.py", folder.path, folder.path + "/src/app.py", "README.md"] as [String?] {
            #expect(ProjectFiles.mayRead(path, in: folder), "\(path ?? "nil")")
        }
        for path in ["/etc/hosts", "../other/file", folder.path + "/../x", folder.path + "-other/x", "escape/hosts", ".env", "src/.env.local",
                     "keys/server.pem", "id_rsa", ".git/config", "~/.ssh/id_rsa", "/Users/me/.claude/projects/x",
                     ".ENV", "ID_RSA", ".GIT/config", ".envrc", ".aws/credentials", "infra/prod.tfvars", "terraform.tfstate.backup",
                     ".pypirc", ".git-credentials", "service-account-prod.json", "certs/app.pfx", ".docker/config.json", "kubeconfig"] {
            #expect(!ProjectFiles.mayRead(path, in: folder), "\(path)")
        }
        for pattern in ["/etc/*", "~/.ssh/*", "../*", "src/../../x"] { #expect(!ProjectFiles.patternStaysInside(pattern), "\(pattern)") }
        for pattern in [nil, "", "**/*.swift", "src/*.py", "TODO"] as [String?] { #expect(ProjectFiles.patternStaysInside(pattern)) }
    }

    @Test func textPlacedInATerminalCannotEndThePasteOrPressAKey() {
        let hostile = "harmless\u{1B}[201~\r\nrm -rf ~\u{07}\u{03}\u{9B}201~ end"
        let safe = ProjectSession.pasteable(hostile)
        #expect(safe == "harmless[201~\nrm -rf ~201~ end")
        #expect(!safe.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x0D || $0.value == 0x03 || $0.value == 0x9B })
        #expect(ProjectSession.pasteable("  line one\n\tline two  \n") == "line one\n\tline two")
        #expect(ProjectSession.pasteable("\u{1B}\u{07}") == "")
    }

    @Test func changedFilesComeFromGit() async {
        let files = await ProjectFiles.changed(in: URL(fileURLWithPath: "/p"), git: URL(fileURLWithPath: "/git")) { _, arguments, _ in
            #expect(arguments == ["--no-optional-locks", "status", "--porcelain"])
            return CommandResult(status: 0, output: " M src/login.py\n?? tests/new.py\nA  docs/a b.md\n")
        }
        #expect(files == ["M src/login.py", "?? tests/new.py", "A docs/a b.md"])
        let none = await ProjectFiles.changed(in: URL(fileURLWithPath: "/p"), git: URL(fileURLWithPath: "/git")) { _, _, _ in
            CommandResult(status: 128, output: "fatal: not a git repository")
        }
        #expect(none.isEmpty)
    }

    @Test func theAdvisorSessionIsReadOnlyByConstruction() {
        var config = ClaudeConfig(executable: URL(fileURLWithPath: "/c"), python: URL(fileURLWithPath: "/p"),
                                  backendDirectory: URL(fileURLWithPath: "/b"), workingDirectory: URL(fileURLWithPath: "/proj"))
        config.profile = .advisor(folder: URL(fileURLWithPath: "/proj"), project: "demo")
        let arguments = config.arguments(model: .sonnet, effort: "medium", systemPrompt: ClaudePrompt.advisor(project: "demo"))
        func value(after flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        #expect(value(after: "--tools") == "Read,Glob,Grep")
        let refused = value(after: "--disallowedTools")?.split(separator: ",").map(String.init) ?? []
        for tool in ["Bash", "Edit", "Write", "WebFetch", "WebSearch", "Task"] { #expect(refused.contains(tool)) }
        #expect(!refused.contains("Read"))
        for file in ["Read(./.env)", "Read(./**/.env.*)", "Read(./**/*.pem)", "Read(./.git/**)"] { #expect(refused.contains(file), "\(file)") }
        #expect(value(after: "--permission-prompt-tool") == "stdio" && value(after: "--setting-sources") == "")
        #expect(arguments.contains("--no-session-persistence") && !arguments.contains("omnis_backend.claude_tools"))
        #expect(config.expects(tool: "Read") && !config.expects(tool: "Bash") && !config.expects(tool: "WebSearch")
                && !config.expects(tool: "mcp__omnis__calendar_events"))
        #expect(ClaudePrompt.advisor(project: "demo").contains("You cannot change files"))
    }
}
