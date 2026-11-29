import Foundation
import OmnisCore

/// Works out how to start the Python backend.
///
/// During development the app bundle records where the repo's `backend`
/// folder and the Python interpreter are (written into Info.plist by
/// `scripts/bundle.sh`). Environment variables override that for debugging.
enum AppEnvironment {
    static func backendConfig() -> BackendConfig? {
        let environment = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let directory = environment["OMNIS_BACKEND_DIR"] ?? info["OMNISBackendDirectory"] as? String
        let python = environment["OMNIS_PYTHON"] ?? info["OMNISPythonPath"] as? String
        guard let directory, let python, directory.hasPrefix("/"), python.hasPrefix("/") else { return nil }
        let fileManager = FileManager.default
        guard fileManager.isExecutableFile(atPath: python),
              fileManager.fileExists(atPath: directory + "/omnis_backend/__main__.py") else { return nil }
        // Without Ollama the backend still runs, with mock replies.
        let ollamaPath = environment["OMNIS_OLLAMA"] ?? info["OMNISOllamaPath"] as? String
        let ollama = ollamaPath.flatMap { path in
            path.hasPrefix("/") && fileManager.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        return BackendConfig.python(
            URL(fileURLWithPath: python),
            backendDirectory: URL(fileURLWithPath: directory, isDirectory: true),
            ollama: ollama
        )
    }

    /// OMNIS's own voice and its second listener for the wake phrase. They are set up once by
    /// `backend/scripts/setup-speech.sh`. Returns nil if that has not been done; the Mac's own
    /// voice is used then, and the wake phrase is heard by Apple's recogniser alone.
    static func speechConfig() -> SpeechHelperConfig? {
        let environment = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        guard let directory = environment["OMNIS_BACKEND_DIR"] ?? info["OMNISBackendDirectory"] as? String,
              directory.hasPrefix("/") else { return nil }
        let home = environment["OMNIS_SPEECH_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? OmnisPaths.speechFolder
        let python = home.appendingPathComponent("venv/bin/python")
        let models = home.appendingPathComponent("models", isDirectory: true)
        let fileManager = FileManager.default
        let needed = ["kokoro-v1.0.onnx", "voices-v1.0.bin", "whisper-base.en/model.bin"]
        guard fileManager.isExecutableFile(atPath: python.path),
              fileManager.fileExists(atPath: directory + "/omnis_speech/__main__.py"),
              needed.allSatisfy({ fileManager.fileExists(atPath: models.appendingPathComponent($0).path) }) else { return nil }
        return SpeechHelperConfig(python: python, backendDirectory: URL(fileURLWithPath: directory, isDirectory: true), models: models)
    }

    /// Development aid: `--check-speech` runs OMNIS's own voices through the real helper and player with
    /// the sound turned off, and prints how long each step took. Followed by sound files, it also prints
    /// whether the second listener hears the wake phrase in each. Nothing is recorded and nothing is heard.
    static var checkSpeech: [URL]? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--check-speech") else { return nil }
        return arguments[(index + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
    }

    /// Development aid: `OMNIS_FORCE_OFFLINE=1` makes OMNIS behave as if there were no internet connection.
    static var forceOffline: Bool { ProcessInfo.processInfo.environment["OMNIS_FORCE_OFFLINE"] == "1" }

    /// Claude is used through Claude Code, signed in with the user's own Claude
    /// plan. Returns nil if Claude Code or the tool list cannot be found; the
    /// app then answers on this Mac only.
    static func claudeConfig() -> ClaudeConfig? {
        let environment = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [environment["OMNIS_CLAUDE"], info["OMNISClaudePath"] as? String,
                          home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        guard let claude = candidates.compactMap({ $0 }).first(where: {
            $0.hasPrefix("/") && fileManager.isExecutableFile(atPath: $0)
        }) else { return nil }
        let directory = environment["OMNIS_BACKEND_DIR"] ?? info["OMNISBackendDirectory"] as? String
        let python = environment["OMNIS_PYTHON"] ?? info["OMNISPythonPath"] as? String
        guard let directory, let python, directory.hasPrefix("/"), fileManager.isExecutableFile(atPath: python),
              fileManager.fileExists(atPath: directory + "/omnis_backend/claude_tools.py") else { return nil }
        return ClaudeConfig(
            executable: URL(fileURLWithPath: claude),
            python: URL(fileURLWithPath: python),
            backendDirectory: URL(fileURLWithPath: directory, isDirectory: true),
            workingDirectory: OmnisPaths.supportDirectory.appendingPathComponent("claude-session", isDirectory: true)
        )
    }

    /// Web search runs SearXNG in Docker. Returns nil if Docker cannot be found;
    /// the popup then says web search is not set up.
    static func webSearch() -> (search: SearXNGSearch, container: SearXNGContainer)? {
        let environment = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let candidates = [environment["OMNIS_DOCKER"], info["OMNISDockerPath"] as? String,
                          "/usr/local/bin/docker", "/opt/homebrew/bin/docker"]
        let fileManager = FileManager.default
        guard let path = candidates.compactMap({ $0 }).first(where: {
            $0.hasPrefix("/") && fileManager.isExecutableFile(atPath: $0)
        }) else { return nil }
        let container = SearXNGContainer(
            docker: URL(fileURLWithPath: path),
            settingsDirectory: OmnisPaths.supportDirectory.appendingPathComponent("searxng", isDirectory: true)
        )
        return (SearXNGSearch(container: container), container)
    }

    /// Development aid: `--check-web-search` runs one search from inside the
    /// app bundle, prints the outcome, stops the container and exits. It
    /// proves the packaged app is allowed to reach the search service.
    static var checkWebSearch: Bool { CommandLine.arguments.contains("--check-web-search") }

    /// The Messages reader, if this build has one. It is built only when OMNIS
    /// has a signature that stays the same, because each must recognise the other by it.
    static func messagesReader() -> MessagesReaderClient? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let path = info["OMNISMessagesReaderPath"] as? String, path.hasPrefix("/"),
              let requirement = info["OMNISMessagesReaderRequirement"] as? String, requirement.contains("certificate leaf") else { return nil }
        return MessagesReaderClient(helper: URL(fileURLWithPath: path), socketPath: MessagesReaderClient.standardSocket,
                                    helperRequirement: requirement)
    }

    /// Development aid: `--check-messages-reader` starts the reader, checks it
    /// is the real one, and prints how many conversations it can see. It
    /// prints no names, numbers or messages.
    static var checkMessagesReader: Bool { CommandLine.arguments.contains("--check-messages-reader") }

    /// Development aid: `--rehearse-voice "line one|line two"` runs a spoken conversation
    /// with no microphone, no sound and no windows, printing each side. The answers are real.
    static var voiceRehearsal: [String]? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--rehearse-voice"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1].split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `--checkup` prints what OMNIS needs and what is missing, and exits. Nothing is started or asked for.
    static var checkup: Bool { CommandLine.arguments.contains("--checkup") }

    static func checkupFacts() async -> Checkup.Facts {
        var facts = Checkup.Facts()
        let files = FileManager.default
        facts.claude = claudeConfig() != nil
        facts.python = (Bundle.main.infoDictionary?["OMNISPythonPath"] as? String).map { files.isExecutableFile(atPath: $0) } ?? (Commands.find("python3") != nil)
        if let ollama = Commands.find("ollama") {
            facts.ollama = true
            facts.model = await Commands.system(ollama, ["list"], nil).output.contains("gemma4:12b")
        }
        facts.speech = speechConfig() != nil
        facts.docker = Commands.find("docker") != nil
        facts.gh = Commands.find("gh") != nil
        facts.shortcuts = Set(await ConnectionStore.shortcutNames())
        facts.filesFolder = FolderTools.chosenFolder() != nil
        facts.mailAccount = MailTools.hasAccount()
        return facts
    }

    /// Development aid: `--check-energy` reads the chip's energy counters for a few seconds and prints
    /// the Mac's power, by part. Nothing is asked of any model.
    static var checkEnergy: Bool { CommandLine.arguments.contains("--check-energy") }

    /// Development aid: `--check-mail <file>` times each kind of request to the Mail app and
    /// writes the times and counts to that file. Nothing of any email is written.
    static var checkMail: URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--check-mail"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    /// Development aid: `--voice-trace <file>` writes what voice hears, says and does to that
    /// file, with timings, for finding faults. It holds spoken words, so it is only ever
    /// written when OMNIS is started with this, and the file should be deleted afterwards.
    static var voiceTrace: URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--voice-trace"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    /// Development aid: `--render-chat <folder>` draws the dashboard's Chat view to pictures in
    /// that folder and exits. It uses made-up chats kept in that folder, never the user's own.
    static var renderChat: URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--render-chat"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    /// Development aid: `--render-notch <folder>` draws the notch panel to pictures in
    /// that folder and exits, with no window shown. It is how the look is checked.
    static var renderNotch: URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--render-notch"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    /// Development aid: `--show-on-launch` opens the popup immediately, and
    /// `--query <text>` pre-fills it. Used for screenshots and manual checks.
    static var showOnLaunch: Bool { CommandLine.arguments.contains("--show-on-launch") }

    static var initialQuery: String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--query"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}
