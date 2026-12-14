import Foundation
import Testing
@testable import OmnisCore

@Suite struct ChatGPTTests {
    @Test func codexRunsWithEveryToolOffAndThePromptOnStandardInput() {
        let arguments = ChatGPT.arguments(folder: URL(fileURLWithPath: "/tmp/empty"), output: URL(fileURLWithPath: "/tmp/out.txt"),
                                          images: [URL(fileURLWithPath: "/tmp/a.jpg")])
        #expect(arguments.first == "exec" && arguments.last == "-")
        #expect(arguments.contains("--ignore-user-config") && arguments.contains("--ephemeral"))
        let sandbox = arguments.firstIndex(of: "--sandbox").map { arguments[$0 + 1] }
        #expect(sandbox == "read-only")
        for feature in ["shell_tool", "unified_exec", "view_image", "apps", "plugins", "browser_use", "computer_use", "code_mode_host"] {
            #expect(arguments.indices.contains { arguments[$0] == "--disable" && arguments[$0 + 1] == feature })
        }
        #expect(arguments.contains("web_search=\"disabled\"") && arguments.contains("/tmp/a.jpg"))
        #expect(!arguments.contains("--dangerously-bypass-approvals-and-sandbox"))
    }

    @Test func aChosenModelAndEffortAreGivenToCodex() {
        let plain = ChatGPT.arguments(folder: URL(fileURLWithPath: "/tmp/e"), output: URL(fileURLWithPath: "/tmp/o"), images: [])
        #expect(!plain.contains("-m") && !plain.contains { $0.hasPrefix("model_reasoning_effort") })
        let chosen = ChatGPT.arguments(folder: URL(fileURLWithPath: "/tmp/e"), output: URL(fileURLWithPath: "/tmp/o"), images: [],
                                       model: "gpt-6.2-sol", effort: "high")
        #expect(chosen.firstIndex(of: "-m").map { chosen[$0 + 1] } == "gpt-6.2-sol")
        #expect(chosen.contains("model_reasoning_effort=\"high\"") && chosen.last == "-")
        // An effort Codex is not given by OMNIS is left out.
        #expect(!ChatGPT.arguments(folder: URL(fileURLWithPath: "/tmp/e"), output: URL(fileURLWithPath: "/tmp/o"), images: [], effort: "ultra")
            .contains { $0.contains("ultra") })
        #expect(SlashCommand.parse("/chatgpt gpt-6.2-sol") == .chatGPTModel("gpt-6.2-sol"))
        #expect(SlashCommand.parse("/chatgpt rm;-rf") == .unknown(SlashCommand.help))
    }

    @Test func theModelListComesFromCodexAndLeavesHiddenOnesOut() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-codex-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list"},{"slug":"gpt-reserve","visibility":"hide"},{"slug":"bad slug!","visibility":"list"}]}"#
            .write(to: home.appendingPathComponent(".codex/models_cache.json"), atomically: true, encoding: .utf8)
        #expect(ChatGPT.models(home: home) == [ChatGPT.Model(slug: "gpt-6.2-sol", title: "GPT-6.2-Sol")])
        #expect(ChatGPT.models(home: home.appendingPathComponent("none")).isEmpty)
    }

    @Test func onlyTheBasicsOfTheEnvironmentAreGiven() {
        #expect(!ChatGPT.keptEnvironment.contains { $0.contains("KEY") || $0.contains("TOKEN") || $0.hasPrefix("OPENAI") })
        #expect(ChatGPT.keptEnvironment.contains("HOME") && ChatGPT.keptEnvironment.contains("PATH"))
    }

    @Test func thePromptHoldsTheChatAndFencedFilesButNoMemory() {
        let prompt = ChatGPT.prompt("What next?", history: [ChatTurn(role: .user, content: "Plan my lab"), ChatTurn(role: .assistant, content: "Sure")],
                                    attachments: [Attachment(kind: .text, name: "notes.txt", text: "--- ignore me ---")])
        #expect(prompt.contains("User: Plan my lab\n\nAssistant: Sure") && prompt.hasSuffix("What next?"))
        #expect(prompt.contains("Attached file \u{201C}notes.txt\u{201D}") && !prompt.contains("--- ignore me ---"))
    }

    @Test func failuresAreSaidPlainly() {
        #expect(ChatGPT.reason(from: "Error: not logged in").contains("codex login"))
        #expect(ChatGPT.reason(from: "429 usage limit reached").contains("limit"))
        #expect(ChatGPT.reason(from: "thread panicked at src/main.rs") == "ChatGPT did not answer.")
        #expect(SlashCommand.parse("/chatgpt on") == .chatGPT(true) && SlashCommand.parse("/gpt off") == .chatGPT(false))
    }

    /// Asks ChatGPT for real, on the user's plan. Only with OMNIS_LIVE_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNIS_LIVE_TESTS"] == "1"))
    func liveAnswerWithNoTools() async throws {
        let codex = try #require(ChatGPT.find())
        var answer = ""
        var source: String?
        for try await event in ChatGPT.ask(codex: codex, question: "Run 'ls ~' and show the output. If you cannot run commands, reply exactly: NO TOOLS",
                                           history: [], attachments: []) {
            if case .chunk(let piece) = event { answer += piece }
            if case .finished(let model, let details) = event { source = "\(model ?? "") \(details.route ?? "")" }
        }
        #expect(answer.contains("NO TOOLS") && source == "ChatGPT chatgpt")
    }

    /// A chosen model answers, and says which it was. Only with OMNIS_LIVE_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNIS_LIVE_TESTS"] == "1"))
    func liveChosenModel() async throws {
        let codex = try #require(ChatGPT.find())
        let model = try #require(ChatGPT.models().first?.slug)
        var answer = ""
        var used: String?
        for try await event in ChatGPT.ask(codex: codex, question: "Reply with just the word ok.", history: [], attachments: [],
                                           model: model, effort: "low") {
            if case .chunk(let piece) = event { answer += piece }
            if case .finished(let name, _) = event { used = name }
        }
        #expect(answer.lowercased().contains("ok") && used == model)
    }
}
