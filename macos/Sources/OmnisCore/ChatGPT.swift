import Foundation

/// Answers from ChatGPT, through OpenAI's Codex command-line tool signed in with the user's ChatGPT account.
///
/// Answers only: Codex is started in an empty folder of OMNIS's own, read-only, with its shell, apps,
/// plugins, browser, computer use, hooks and web search switched off and the user's own Codex settings
/// not loaded. It is given the question, the chat's earlier turns, and only the files the user attached:
/// no OMNIS tools and nothing OMNIS remembers. An OpenAI key in the environment is not passed on, so it
/// always answers on the user's ChatGPT plan.
public enum ChatGPT {
    public static let model = "ChatGPT"
    static let seconds: Double = 240
    static let mostHistory = 12_000

    /// The Codex program, if it is installed: the user's own copy first, then Homebrew's.
    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let places = [home.appendingPathComponent(".local/bin/codex").path, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return places.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// One ChatGPT model Codex offers.
    public struct Model: Equatable, Sendable, Identifiable {
        public var slug: String
        public var title: String
        public var id: String { slug }
    }

    /// The models Codex lists for the user's account, newest first, read from the list Codex keeps of them.
    /// Empty if it has none yet; then Codex's own default is used.
    public static func models(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Model] {
        let file = home.appendingPathComponent(".codex/models_cache.json")
        guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let list = (object as? [String: Any])?["models"] as? [[String: Any]] ?? (object as? [[String: Any]]) ?? []
        return list.compactMap { item in
            guard let slug = item["slug"] as? String, (item["visibility"] as? String) != "hide",
                  slug.range(of: #"^[a-z0-9][a-z0-9.\-]{1,40}$"#, options: .regularExpression) != nil else { return nil }
            return Model(slug: slug, title: (item["display_name"] as? String).map { String($0.prefix(40)) } ?? slug)
        }
    }

    /// Where Codex runs: an empty folder that holds nothing of the user's.
    public static var workingDirectory: URL { OmnisPaths.supportDirectory.appendingPathComponent("chatgpt", isDirectory: true) }

    static let switchedOff = ["shell_tool", "unified_exec", "unified_exec_tty", "view_image", "image_generation", "apps", "plugins",
                              "hooks", "browser_use", "browser_use_external", "computer_use", "in_app_browser", "code_mode_host", "memories"]

    /// The only parts of the environment Codex is given: enough to find its sign-in and run, nothing else of the user's.
    static let keptEnvironment = ["PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "CODEX_HOME", "SHELL"]

    public static func arguments(folder: URL, output: URL, images: [URL], model: String? = nil, effort: String? = nil) -> [String] {
        var arguments = ["exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config",
                         "--ignore-rules", "-C", folder.path, "--color", "never", "-o", output.path, "-c", "web_search=\"disabled\""]
        if let model, !model.isEmpty { arguments += ["-m", model] }
        if let effort, ["low", "medium", "high"].contains(effort) { arguments += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        for feature in switchedOff { arguments += ["--disable", feature] }
        for image in images { arguments += ["-i", image.path] }
        // The prompt is read from standard input, never placed among the options.
        arguments.append("-")
        return arguments
    }

    /// What ChatGPT is given: earlier turns for context, attached text files fenced as material, the question.
    public static func prompt(_ question: String, history: [ChatTurn], attachments: [Attachment], spokenStyle: String? = nil) -> String {
        var parts: [String] = []
        let earlier = history.map { "\($0.role == .user ? "User" : "Assistant"): \($0.content)" }.joined(separator: "\n\n")
        if !earlier.isEmpty {
            parts.append("Earlier in this conversation, for context only:\n\n" + String(earlier.suffix(mostHistory)))
        }
        for attachment in attachments where attachment.kind == .text {
            parts.append(ToolArguments.fenced("Attached file \u{201C}\(attachment.name)\u{201D}.", attachment.text ?? ""))
        }
        parts.append("Answer the user's message directly. You have no tools here; answer from what you know and what is given.")
        if let spokenStyle, !spokenStyle.isEmpty { parts.append(spokenStyle) }
        parts.append(question)
        return parts.joined(separator: "\n\n")
    }

    /// Asks once. The answer arrives whole, as one piece, when Codex finishes.
    public static func ask(codex: URL, question: String, history: [ChatTurn], attachments: [Attachment],
                           spokenStyle: String? = nil, model chosen: String? = nil, effort: String? = nil) -> AsyncThrowingStream<AnswerEvent, Error> {
        AsyncThrowingStream { continuation in
            let started = Date()
            let folder = workingDirectory
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-chatgpt-\(UUID().uuidString)", isDirectory: true)
            let process = Process()
            let cleanUp = {
                try? FileManager.default.removeItem(at: scratch)
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var images: [URL] = []
                for (index, attachment) in attachments.enumerated() where attachment.kind == .image {
                    guard let data = attachment.imageData else { continue }
                    let file = scratch.appendingPathComponent("image-\(index).jpg")
                    try data.write(to: file)
                    images.append(file)
                }
                let output = scratch.appendingPathComponent("answer.txt")
                process.executableURL = codex
                process.arguments = arguments(folder: folder, output: output, images: images, model: chosen, effort: effort)
                process.currentDirectoryURL = folder
                process.environment = ProcessInfo.processInfo.environment.filter { keptEnvironment.contains($0.key) }
                let input = Pipe()
                let errors = Pipe()
                process.standardInput = input
                process.standardOutput = FileHandle.nullDevice
                process.standardError = errors
                var errorText = Data()
                let errorLock = NSLock()
                errors.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    errorLock.withLock { if errorText.count < 20_000 { errorText.append(data) } }
                }
                process.terminationHandler = { finished in
                    errors.fileHandleForReading.readabilityHandler = nil
                    let answer = (try? String(contentsOf: output, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    cleanUp()
                    if finished.terminationReason == .exit, finished.terminationStatus == 0, !answer.isEmpty {
                        continuation.yield(.chunk(answer))
                        let total = Int(Date().timeIntervalSince(started) * 1000)
                        continuation.yield(.finished(model: chosen ?? model, details: AnswerDetails(route: "chatgpt", reason: "You chose ChatGPT",
                                                                                          totalMilliseconds: total)))
                        continuation.finish()
                    } else {
                        let said = errorLock.withLock { String(decoding: errorText, as: UTF8.self) }
                        continuation.finish(throwing: ChatGPTError.failed(reason(from: said)))
                    }
                }
                try process.run()
                let text = Data(prompt(question, history: history, attachments: attachments, spokenStyle: spokenStyle).utf8)
                // Written away from the caller's thread, so a long chat never holds up the window.
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try input.fileHandleForWriting.write(contentsOf: text)
                        try input.fileHandleForWriting.close()
                    } catch {
                        stop(process)
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { stop(process) }
            } catch {
                cleanUp()
                continuation.finish(throwing: ChatGPTError.failed("Codex could not be started."))
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason { stop(process) }
            }
        }
    }

    /// Ends Codex: asked first, then made to, if it has not gone in three seconds.
    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let id = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { kill(id, SIGKILL) }
        }
    }

    /// A plain reason from what Codex wrote when it failed, without its log details.
    static func reason(from text: String) -> String {
        let lowered = text.lowercased()
        if lowered.contains("not logged in") || lowered.contains("login") && lowered.contains("required") || lowered.contains("401 unauthorized") {
            return "Codex is not signed in. Run \u{201C}codex login\u{201D} in Terminal and sign in with your ChatGPT account."
        }
        if lowered.contains("usage limit") || lowered.contains("rate limit") || lowered.contains("429") {
            return "Your ChatGPT plan has reached its limit for now."
        }
        if lowered.contains("network") || lowered.contains("could not connect") || lowered.contains("connection refused") || lowered.contains("dns") {
            return "ChatGPT could not be reached. Check the internet connection."
        }
        return "ChatGPT did not answer."
    }
}

public enum ChatGPTError: Error, Equatable, LocalizedError {
    case failed(String)
    case notInstalled

    public var errorDescription: String? {
        switch self {
        case .failed(let why): return why
        case .notInstalled: return "Codex is not installed. Install it with \u{201C}brew install codex\u{201D}, then sign in with \u{201C}codex login\u{201D}."
        }
    }
}
