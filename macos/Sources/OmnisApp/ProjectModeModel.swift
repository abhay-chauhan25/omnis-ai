import AppKit
import OmnisCore
import SwiftTerm
import SwiftUI

/// Project mode: real Claude Code terminals for any of the user's projects,
/// with OMNIS beside them as a read-only advisor for the project in view.
@MainActor
final class ProjectModeModel: ObservableObject {
    /// One Claude Code session: a terminal running it, or, once brought back
    /// after OMNIS restarts, a paused tab that starts it again when clicked.
    struct Tab: Identifiable {
        let id = UUID()
        var title: String
        let project: RegistryEntry
        /// The conversation's id in Claude Code. Nil only for a "resume the last one" in a folder with no record.
        var session: UUID?
        var view: LocalProcessTerminalView?
        var watcher: TerminalWatcher?
        var ended = false
        /// What its hooks last said: working, finished or waiting for the user. Nil before anything is heard.
        var status: ProjectSessionInfo.State?
        var changed: Date?
        /// What Claude said last, or what it is asking.
        var said: String?
        /// The prompt that started the work now finishing, for the project's note.
        var prompt: String?
        /// A finish not yet written into the project's note. Looking at the tab does not clear it.
        var noteDue = false
        /// Where its hooks write. One file per tab, so sessions never write into each other's.
        let eventsFile: URL

        init(title: String, project: RegistryEntry, session: UUID?, view: LocalProcessTerminalView? = nil, watcher: TerminalWatcher? = nil) {
            self.title = title
            self.project = project
            self.session = session
            self.view = view
            self.watcher = watcher
            eventsFile = ProjectHooks.eventsFile(for: session ?? UUID())
        }

        /// Brought back from the last run and not started yet.
        var paused: Bool { view == nil }
        var running: Bool { view != nil && !ended }
    }

    struct AdvisorMessage: Identifiable, Equatable {
        let id = UUID()
        let fromUser: Bool
        var text: String
        var failed = false
    }

    @Published var isActive = false {
        didSet { if isActive != oldValue { activeChanged() } }
    }
    @Published private(set) var projects: [RegistryEntry] = []
    @Published private(set) var selected: RegistryEntry?
    @Published private(set) var tabs: [Tab] = []
    @Published var activeTab: UUID?
    @Published private(set) var activity: SessionActivity?
    @Published private(set) var changedFiles: [String] = []
    /// Each project's advisor conversation, kept while OMNIS runs so moving between projects loses nothing.
    @Published private var advisors: [String: [AdvisorMessage]] = [:]
    @Published private var advisorsBusy: Set<String> = []
    @Published var question = ""
    @Published var brief = ""
    @Published var showBrief = false
    @Published private(set) var notice: String?
    /// Whether the plain shell under the Claude terminal is showing. Remembered between runs.
    @Published var showShell = UserDefaults.standard.bool(forKey: "OMNISProjectShell") {
        didSet { UserDefaults.standard.set(showShell, forKey: "OMNISProjectShell") }
    }
    /// One ordinary shell per project, for the user's own commands. Kept
    /// while OMNIS runs, so its history survives hiding and showing it.
    private var shells: [String: (view: LocalProcessTerminalView, watcher: TerminalWatcher)] = [:]
    @Published private var shellGeneration = 0

    private let chat: ChatModel
    private let claudeConfig: ClaudeConfig?
    private let git: URL?
    private let audit: AuditLog
    /// One advisor per project, since each has read only its own project's files.
    private var advisorServices: [String: ClaudeService] = [:]
    private var advisorTasks: [String: Task<Void, Never>] = [:]
    private var refreshTimer: Timer?
    private var onScreen = false
    private static let projectKey = "OMNISProjectModeProject"
    private let sessionsFile: URL
    /// False until the tabs saved last time have been brought back. Until then nothing is saved,
    /// so a run in which project mode is never opened does not forget them.
    private var restored = false
    /// Set while quitting: the tabs are saved as open, and their ending is not recorded.
    private var quitting = false
    private var saveTask: Task<Void, Never>?

    init(chat: ChatModel, claudeConfig: ClaudeConfig?, audit: AuditLog, sessionsFile: URL = OmnisPaths.projectSessionsFile) {
        self.chat = chat
        self.claudeConfig = claudeConfig
        self.audit = audit
        self.sessionsFile = sessionsFile
        self.git = Commands.find("git")
    }

    var available: Bool { claudeConfig != nil }
    var visibleTabs: [Tab] { tabs.filter { $0.project == selected } }
    /// The tab in view: the chosen one, as long as it belongs to the project in view.
    var currentTab: Tab? { visibleTabs.first { $0.id == activeTab } ?? visibleTabs.first }
    /// Only sessions with a program running; paused tabs use nothing.
    var runningCount: Int { tabs.filter(\.running).count }
    var advisor: [AdvisorMessage] { selected.flatMap { advisors[$0.id] } ?? [] }
    var advisorBusy: Bool { selected.map { advisorsBusy.contains($0.id) } ?? false }

    // MARK: Lifecycle

    func setOnScreen(_ value: Bool) {
        onScreen = value
        activeChanged()
    }

    private func activeChanged() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard isActive, onScreen else { return }
        reloadProjects()
        refresh()
        // What the session is doing is read every few seconds, and only while this view can be seen.
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 1
        refreshTimer = timer
    }

    private func reloadProjects() {
        chat.reloadRegistry()
        projects = chat.registryEntries.filter { $0.kind == .project }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if selected == nil || !projects.contains(where: { $0 == selected }) {
            let remembered = UserDefaults.standard.string(forKey: Self.projectKey)
            select(projects.first { $0.name == remembered } ?? projects.first)
        }
        restoreSessions()
    }

    /// Switches to project mode for one project. With `resume`, and if no
    /// session is running for it, a paused tab of it is started, or else its last session is picked up.
    func open(_ project: RegistryEntry, resume: Bool) {
        isActive = true
        reloadProjects()
        guard let match = projects.first(where: { $0.id == project.id }) else { return }
        select(match)
        guard resume, !visibleTabs.contains(where: \.running) else { return }
        if let paused = visibleTabs.first(where: \.paused) { activate(paused.id) } else { openTerminal(resume: true) }
    }

    /// Shows a project. Its own tab comes into view, if it has one; the advisor shown is that project's own.
    func select(_ project: RegistryEntry?) {
        guard project != selected else { return }
        selected = project
        if let project { UserDefaults.standard.set(project.name, forKey: Self.projectKey) }
        if !visibleTabs.contains(where: { $0.id == activeTab }) { activeTab = visibleTabs.first?.id }
        activity = nil
        changedFiles = []
        refresh()
    }

    /// Brings a tab into view, with its project. A paused tab is started again: clicking it is the user asking for it.
    func activate(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        select(tab.project)
        activeTab = id
        // Looked at now: a finished prompt no longer needs pointing out.
        if tab.status == .finished, let index = tabs.firstIndex(where: { $0.id == id }) { tabs[index].status = .idle }
        refresh()
        if tab.paused { resume(id) }
    }

    func refresh() {
        guard let project = selected else { return }
        let folder = project.url
        let session = currentTab?.session
        let git = self.git
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> (SessionActivity?, [String]) in
                // The session in view, by its own record; the folder's latest only when it has no id.
                let activity = session.map { SessionTranscripts.load(project: folder, session: $0) } ?? SessionTranscripts.load(project: folder)
                let files = git == nil ? [] : await ProjectFiles.changed(in: folder, git: git!)
                return (activity, files)
            }.value
            guard let self, self.selected == project, self.currentTab?.session == session else { return }
            self.activity = loaded.0
            self.changedFiles = loaded.1
        }
    }

    // MARK: Terminals

    /// Opens a terminal running the user's own Claude Code in the selected project's folder.
    /// A new session gets an id of its own, so its tab can follow it and pick it up again after a restart.
    /// "Resume the last one" picks up the folder's most recent conversation, or shows it if it is already open.
    func openTerminal(resume: Bool = false, brief: String? = nil) {
        guard let project = selected, claudeConfig != nil else { return }
        if resume {
            let last = ProjectSession.latestSession(for: project.url)
            if let last, let open = tabs.first(where: { $0.session == last && !$0.ended }) {
                // The same conversation is never run in two terminals at once.
                activate(open.id)
                return
            }
            let tab = Tab(title: "Resumed", project: project, session: last)
            tabs.append(tab)
            activeTab = tab.id
            start(tab.id, resume: true, brief: nil)
        } else {
            let number = tabs.filter { $0.project == project }.count + 1
            let tab = Tab(title: "Session \(number)", project: project, session: UUID())
            tabs.append(tab)
            activeTab = tab.id
            start(tab.id, resume: false, brief: brief)
        }
        refresh()
    }

    /// Starts a new session in any of the user's projects, and shows it.
    func openTerminal(in project: RegistryEntry) {
        select(project)
        openTerminal()
    }

    /// Starts a paused tab's conversation again, exactly where it stopped.
    func resume(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }), tab.paused else { return }
        if let session = tab.session, let open = tabs.first(where: { $0.id != id && $0.session == session && $0.running }) {
            // Already running in another tab: show that one instead, and drop this copy.
            tabs.removeAll { $0.id == id }
            activate(open.id)
            return
        }
        start(id, resume: true, brief: nil)
    }

    /// Gives a tab its terminal and starts Claude Code in it.
    private func start(_ id: UUID, resume: Bool, brief: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), let claudeConfig else { return }
        let project = tabs[index].project
        let session = tabs[index].session
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        view.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.nativeBackgroundColor = NSColor(red: 0.035, green: 0.043, blue: 0.058, alpha: 1)
        view.nativeForegroundColor = NSColor(red: 0.91, green: 0.93, blue: 0.95, alpha: 1)
        view.caretColor = NSColor(red: 0.949, green: 0.757, blue: 0.306, alpha: 1)
        let watcher = TerminalWatcher()
        view.processDelegate = watcher
        // Only the id is kept by these, so a closed tab's terminal is freed.
        watcher.ended = { [weak self] in
            guard let self, !self.quitting, let index = self.tabs.firstIndex(where: { $0.id == id }) else { return }
            self.tabs[index].ended = true
            self.scheduleSave()
        }
        watcher.titled = { [weak self] title in
            guard let self, let index = self.tabs.firstIndex(where: { $0.id == id }) else { return }
            let shown = Self.tabTitle(title)
            guard !shown.isEmpty, shown != self.tabs[index].title else { return }
            self.tabs[index].title = shown
            self.scheduleSave()
        }
        tabs[index].view = view
        tabs[index].watcher = watcher
        tabs[index].ended = false

        let launch = ProjectSession.launch(
            claude: claudeConfig.executable,
            arguments: ProjectSession.arguments(name: project.name, session: session, resume: resume,
                                                settings: ProjectHooks.settings(), brief: brief)
        )
        // The hooks write what the session reports into this tab's own file, in OMNIS's folder.
        let events = tabs[index].eventsFile
        try? FileManager.default.createDirectory(at: events.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        view.startProcess(executable: launch.executable, args: launch.arguments,
                          environment: Self.environment() + ["\(ProjectHooks.variable)=\(events.path)"],
                          currentDirectory: project.url.path)
        watchEvents()
        scheduleSave()
        // The project's name is the user's own, recorded like any launch.
        audit.record(action: "project_session", target: project.name, outcome: "ok", detail: resume ? "resumed" : (brief == nil ? "new" : "from a brief"))
    }

    /// A terminal's title as a tab shows it: the words, without the mark Claude Code animates in front of them.
    static func tabTitle(_ title: String) -> String {
        let words = title.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        return String(words.prefix(28))
    }

    func startFromBrief() {
        let text = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        showBrief = false
        brief = ""
        openTerminal(brief: text)
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs[index].running { tabs[index].view?.terminate() }
        let events = tabs[index].eventsFile
        eventReader.forget(events)
        try? FileManager.default.removeItem(at: events)
        tabs.remove(at: index)
        if activeTab == id { activeTab = visibleTabs.last?.id }
        scheduleSave()
        refresh()
    }

    // MARK: What sessions report

    private let eventReader = ProjectEventReader()
    private var eventTimer: Timer?
    private var noteTasks: [UUID: Task<Void, Never>] = [:]
    /// Shows a Mac notification: title, body, and the tab it is about. Set by the app.
    var notify: ((String, String, UUID) -> Void)?
    /// True when the user is looking at this tab now, so no notification is needed.
    var isWatching: ((UUID) -> Bool)?
    /// Writes the project note's entry with Claude, when it may be used. Set by the app.
    var writeEntry: ((String) async -> String?)?

    /// Reads the sessions' reports every two seconds, while any session is running.
    private func watchEvents() {
        guard eventTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readEvents() }
        }
        timer.tolerance = 1
        eventTimer = timer
    }

    private func readEvents() {
        // Ended tabs too, so a report written just before a session closed is not missed.
        for tab in tabs where !tab.paused {
            for event in eventReader.read(tab.eventsFile) { apply(event, to: tab.id) }
        }
        if !tabs.contains(where: \.running) {
            eventTimer?.invalidate()
            eventTimer = nil
        }
    }

    private func apply(_ event: ProjectEvent, to id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        // Everything in a tab's file is about the conversation now in it: one started with "resume the last
        // one", or changed inside Claude Code with /clear or /resume, is followed by its new id.
        if tabs[index].session != event.session { tabs[index].session = event.session; scheduleSave() }
        let tab = tabs[index]
        switch event.kind {
        case .prompted(let prompt):
            tabs[index].status = .working
            tabs[index].changed = Date()
            tabs[index].said = nil
            if !prompt.isEmpty { tabs[index].prompt = prompt }
        case .finished(let said):
            tabs[index].status = .finished
            tabs[index].changed = Date()
            tabs[index].said = said
            tabs[index].noteDue = true
            if isWatching?(id) != true {
                notify?("Claude finished \u{00B7} \(tab.project.name)", SessionTranscripts.short(said, 180), id)
            }
            noteFinished(id)
        case .needsYou(let message):
            tabs[index].status = .needsYou
            tabs[index].changed = Date()
            tabs[index].said = message
            if isWatching?(id) != true { notify?("Claude needs you \u{00B7} \(tab.project.name)", message, id) }
        }
        if selected == tab.project { refresh() }
    }

    /// A short dated entry in the project's note, a minute after the session finishes, so a burst of
    /// quick prompts makes one entry. Written by Claude when it may be used, or from the record itself.
    private func noteFinished(_ id: UUID) {
        noteTasks[id]?.cancel()
        noteTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            // Due, and not working on a newer prompt: that one's finish makes the entry instead.
            guard !Task.isCancelled, let self, let tab = self.tabs.first(where: { $0.id == id }),
                  tab.noteDue, tab.status != .working, let root = Vault.configured() else { return }
            if let index = self.tabs.firstIndex(where: { $0.id == id }) { self.tabs[index].noteDue = false }
            let folder = tab.project.url
            let session = tab.session
            let git = self.git
            // The record is read away from the main thread: a long session's record is large.
            let (activity, files) = await Task.detached(priority: .utility) { () -> (SessionActivity?, [String]) in
                let activity = session.flatMap { SessionTranscripts.load(project: folder, session: $0) }
                return (activity, git == nil ? [] : await ProjectFiles.changed(in: folder, git: git!))
            }.value
            let record = SessionTranscripts.brief(activity, changedFiles: []) + "\n\nThe last thing it said:\n" + (tab.said ?? "")
            let written = await self.writeEntry?(record)
            let entry = written ?? ProjectNotes.plainEntry(prompt: activity?.lastPrompt ?? tab.prompt, said: tab.said ?? "", files: files)
            guard !entry.isEmpty else { return }
            do {
                let path = try ProjectNotes.add(entry, project: tab.project.name, title: tab.title, files: files, root: root)
                self.audit.record(action: "project_note", target: tab.project.name, outcome: "ok", detail: path)
            } catch {
                self.audit.record(action: "project_note", target: tab.project.name, outcome: "failed")
            }
            self.noteTasks[id] = nil
        }
    }

    /// The open sessions, for OMNIS's assistant.
    func sessionInfos() -> [ProjectSessionInfo] {
        tabs.map { tab in
            let state: ProjectSessionInfo.State = tab.paused ? .paused : tab.ended ? .ended : (tab.status ?? .idle)
            return ProjectSessionInfo(id: tab.id, project: tab.project.name, title: tab.title, folder: tab.project.url,
                                      session: tab.session, state: state, changed: tab.changed, said: tab.said)
        }
    }

    /// Types a confirmed prompt into a session and presses Return, as the user would.
    func send(_ id: UUID, prompt: String) throws {
        guard let tab = tabs.first(where: { $0.id == id }), tab.running, let view = tab.view else {
            throw ToolRefusal("that session is not running any more")
        }
        // Checked again at the moment of sending: Claude may have stopped to ask since the preview was made.
        if tab.status == .needsYou, ProjectTools.asksPermission(tab.said) {
            throw ToolRefusal("Claude is asking for permission in that session. Answer it in the terminal, then send again")
        }
        let safe = ProjectSession.pasteable(prompt)
        guard !safe.isEmpty else { throw ToolRefusal("nothing to send") }
        view.pasteText(safe)
        // Return a moment later, once Claude Code has taken the paste in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { view.send(txt: "\r") }
        audit.record(action: "project_send", target: tab.project.name, outcome: "ok")
    }

    // MARK: Keeping tabs between runs

    /// Brings back, paused, the tabs that were open when OMNIS last quit. Once, when the projects are first known.
    private func restoreSessions() {
        guard !restored else { return }
        restored = true
        // Reports left by a run that did not quit cleanly are of no more use.
        try? FileManager.default.removeItem(at: OmnisPaths.supportDirectory.appendingPathComponent("project-events", isDirectory: true))
        let saved = SavedProjectSessions.restorable(SavedProjectSessions.load(from: sessionsFile), projects: projects)
        for (item, project) in saved where !tabs.contains(where: { $0.session == item.session }) {
            tabs.append(Tab(title: item.title, project: project, session: item.session))
        }
        if !visibleTabs.contains(where: { $0.id == activeTab }) { activeTab = visibleTabs.first?.id }
        refresh()
    }

    /// The tabs worth bringing back: those with a conversation that has not ended.
    private var savable: [SavedProjectSession] {
        tabs.filter { !$0.ended }.compactMap { tab in
            tab.session.map { SavedProjectSession(project: tab.project.id, session: $0, title: tab.title) }
        }
    }

    /// Saves the open tabs a moment from now, once for a burst of changes.
    private func scheduleSave() {
        guard restored, !quitting else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self, !self.quitting else { return }
            SavedProjectSessions.save(self.savable, to: self.sessionsFile)
        }
    }

    /// The user's own shell for the current project: an ordinary terminal
    /// in the project's folder. It is theirs alone; no model reads or types in it.
    func shell() -> LocalProcessTerminalView? {
        guard let project = selected else { return nil }
        if let existing = shells[project.id] { return existing.view }
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 180))
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.nativeBackgroundColor = NSColor(red: 0.027, green: 0.033, blue: 0.045, alpha: 1)
        view.nativeForegroundColor = NSColor(red: 0.91, green: 0.93, blue: 0.95, alpha: 1)
        view.caretColor = NSColor(red: 0.949, green: 0.757, blue: 0.306, alpha: 1)
        let watcher = TerminalWatcher()
        view.processDelegate = watcher
        let id = project.id
        // Typing "exit" closes the shell; the next time it is shown, a fresh one starts.
        watcher.ended = { [weak self] in
            self?.shells[id] = nil
            self?.shellGeneration += 1
        }
        shells[id] = (view, watcher)
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        view.startProcess(executable: shell, args: ["-l", "-i"], environment: Self.environment(), currentDirectory: project.url.path)
        return view
    }

    /// Changes whenever a shell ends, so the view asks for a new one.
    var shellKey: String { "\(selected?.id ?? "")-\(shellGeneration)" }

    /// Ends every session. Called when OMNIS quits. The open tabs are saved first, so they come back next time.
    func closeAll() {
        saveTask?.cancel()
        if restored { SavedProjectSessions.save(savable, to: sessionsFile) }
        quitting = true
        for shell in shells.values { shell.view.terminate() }
        shells = [:]
        for tab in tabs where tab.running { tab.view?.terminate() }
        // What the sessions reported is not kept once they end: it holds their prompts and replies.
        try? FileManager.default.removeItem(at: OmnisPaths.supportDirectory.appendingPathComponent("project-events", isDirectory: true))
        tabs = []
        for task in advisorTasks.values { task.cancel() }
        for service in advisorServices.values { service.shutdown() }
        advisorServices = [:]
    }

    /// Puts text into the current terminal's input, as a paste. It is not
    /// sent: the user reads it and presses Return themselves.
    func placeInTerminal(_ text: String) {
        guard let tab = currentTab, tab.running, let view = tab.view else {
            show(currentTab?.paused == true ? "Resume this session first." : "Open a terminal session first.")
            return
        }
        // Pasted through the terminal's own paste, with control characters
        // removed first: nothing in the text can end the paste or press a key.
        let safe = ProjectSession.pasteable(text)
        guard !safe.isEmpty else { return }
        view.pasteText(safe)
        view.window?.makeFirstResponder(view)
    }

    /// What a session's terminal starts with: the basics, plus what lets
    /// pushes over SSH and temporary files work as in the user's own terminal.
    static func environment() -> [String] {
        var values = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        let current = ProcessInfo.processInfo.environment
        for key in ["SSH_AUTH_SOCK", "TMPDIR", "SHELL"] {
            if let value = current[key] { values.append("\(key)=\(value)") }
        }
        return values
    }

    /// The prompt in an advisor answer: its first code block if it has one, otherwise all of it.
    static func prompt(in answer: String) -> String {
        let parts = answer.components(separatedBy: "```")
        guard parts.count >= 3 else { return answer.trimmingCharacters(in: .whitespacesAndNewlines) }
        var block = parts[1]
        // Drop a language name on the opening line, as in ```text
        if let newline = block.firstIndex(of: "\n"), !block[..<newline].contains(" "), block[..<newline].count < 16 {
            block = String(block[block.index(after: newline)...])
        }
        return block.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func show(_ text: String) {
        notice = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.notice == text { self?.notice = nil }
        }
    }

    // MARK: Advisor

    func askAdvisor() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !advisorBusy, let project = selected, let claudeConfig else { return }
        question = ""
        let key = project.id
        if advisorServices[key] == nil {
            var config = claudeConfig
            config.profile = .advisor(folder: project.url, project: project.name)
            config.workingDirectory = project.url
            let service = ClaudeService(config: config, tools: CalendarTools(reader: nil))
            let audit = self.audit
            service.onGate { action, tool, outcome, detail in
                audit.record(action: action, kind: "advisor", target: tool, outcome: outcome, detail: detail)
            }
            advisorServices[key] = service
        }
        guard let service = advisorServices[key] else { return }
        let history = advisor.filter { !$0.failed && !$0.text.isEmpty }.suffix(12).map {
            ChatTurn(role: $0.fromUser ? .user : .assistant, content: $0.text)
        }
        let answer = AdvisorMessage(fromUser: false, text: "")
        advisors[key, default: []] += [AdvisorMessage(fromUser: true, text: text), answer]
        advisorsBusy.insert(key)
        // The advisor is told what the session in view has been doing, so it can answer questions about it.
        let context = SessionTranscripts.brief(activity, changedFiles: changedFiles)
        let message = "[From OMNIS: what the terminal session has been doing]\n\(context)\n\n[The user's question]\n\(text)"
        let request = ClaudeRequest(text: message, history: Array(history), model: .sonnet, effort: "medium", web: false)
        let answerID = answer.id
        advisorTasks[key] = Task { [weak self] in
            do {
                for try await event in service.ask(request) {
                    guard !Task.isCancelled else { return }
                    if case .chunk(let piece) = event { self?.updateAdvisor(key, answerID) { $0.text += piece } }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.updateAdvisor(key, answerID) { $0.text = error.localizedDescription; $0.failed = true }
            }
            self?.advisorsBusy.remove(key)
            self?.advisorTasks[key] = nil
        }
    }

    private func updateAdvisor(_ project: String, _ id: UUID, _ change: (inout AdvisorMessage) -> Void) {
        guard let index = advisors[project]?.firstIndex(where: { $0.id == id }) else { return }
        change(&advisors[project]![index])
    }
}

/// Tells the model when a terminal's program ends or names itself.
@MainActor
final class TerminalWatcher: NSObject, LocalProcessTerminalViewDelegate {
    var ended: (() -> Void)?
    var titled: ((String) -> Void)?

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { titled?(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { ended?() }
}

/// Shows a terminal that already exists. The terminal itself is kept by the
/// model, so switching tabs or leaving project mode does not end its session.
struct TerminalHost: NSViewRepresentable {
    let view: LocalProcessTerminalView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if view.superview !== container { attach(to: container) }
    }

    private func attach(to container: NSView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
