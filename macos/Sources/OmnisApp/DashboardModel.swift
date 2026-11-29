import AppKit
import OmnisCore
import SwiftUI

/// Everything the dashboard shows. It reads what OMNIS already knows (the
/// calendar, the registry, its own activity record) and refreshes only while
/// the window is open, so a closed dashboard costs nothing.
@MainActor
final class DashboardModel: ObservableObject {
    @Published private(set) var now = Date()
    @Published private(set) var agenda: [DashboardData.AgendaRow] = []
    @Published private(set) var tomorrowLine: String?
    @Published private(set) var calendarAllowed = EventKitCalendar.isAllowed
    @Published private(set) var tiles: [RegistryEntry] = []
    @Published private(set) var projects: [RegistryEntry] = []
    @Published private(set) var sessions: [SessionScanner.Session] = []
    @Published private(set) var activity: [DashboardData.ActivityLine] = []
    /// Activity mode: the whole record, as lines. Filled only while that mode is showing.
    /// True while the dashboard is showing the conversation, full size.
    @Published var showChat = false {
        // Chat and Activity each take the place of the Connections page, wherever they are switched on from.
        didSet { if showChat { showConnections = false } }
    }
    @Published var showActivity = false {
        didSet {
            if showActivity { showConnections = false }
            if showActivity != oldValue { activityRows = []; if showActivity { refresh() } }
        }
    }
    @Published private(set) var activityRows: [ActivityLog.Row] = []
    @Published private(set) var activityRecords = 0
    @Published private(set) var history = DashboardData.history(from: [])
    @Published private(set) var notesToday = 0
    @Published private(set) var claudeSessionOpen = false
    @Published private(set) var memory: MemoryUsage?
    /// The programs using the most energy just now.
    @Published private(set) var energy: [EnergyUse.Item] = []
    /// Everything that can leave this Mac, with how often it did in the last week.
    @Published private(set) var outbound: [Outbound.Row] = []
    /// What answers written on this Mac have used today.
    @Published private(set) var energyToday = EnergyLedger.Day()
    @Published private(set) var isVisible = false
    @Published private(set) var focus = FocusTimer()
    @Published private(set) var focusDone = false
    @Published private(set) var captureNotice: String?
    /// The user's Claude Code usage, from the summary Claude Code keeps. Nil if there is none.
    @Published private(set) var claudeStats: ClaudeStats?
    /// The span of time the usage statistics show. Remembered between runs.
    @Published var statsRange: StatsRange = StatsRange(rawValue: UserDefaults.standard.string(forKey: "OMNISStatsRange") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(statsRange.rawValue, forKey: "OMNISStatsRange") }
    }
    @Published var ask = ""
    @Published var capture = ""

    let chat: ChatModel
    private let calendar: EventKitCalendar
    private let claude: ClaudeService?
    private let audit: AuditLog
    private let notes = NotesStore()
    private let openChat: () -> Void
    private var refreshTimer: Timer?
    private var tickTimer: Timer?
    private var logNextAgendaRead = false

    init(chat: ChatModel, calendar: EventKitCalendar, claude: ClaudeService?, audit: AuditLog, openChat: @escaping () -> Void) {
        self.chat = chat
        self.calendar = calendar
        self.claude = claude
        self.audit = audit
        self.openChat = openChat
    }

    // MARK: Lifecycle

    /// Called whenever the window comes onto, or leaves, the screen: opened,
    /// closed, minimised, covered by other windows, or moved to another
    /// desktop. Nothing is refreshed or drawn while it cannot be seen.
    func setOnScreen(_ onScreen: Bool) {
        guard onScreen != isVisible else { return }
        isVisible = onScreen
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard onScreen else { return }
        // The calendar read is noted once each time the window appears, not on every refresh.
        logNextAgendaRead = true
        chat.reloadRegistry()
        refresh()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 5
        refreshTimer = timer
    }

    /// Made-up contents for drawing a picture of the notch panel (development aid).
    func fillForPicture() {
        now = Date()
        calendarAllowed = true
        let start = now.addingTimeInterval(83 * 60)
        agenda = [DashboardData.AgendaRow(id: "sample", time: "19:30", title: "Design review with Priya", calendar: "Work", start: start, isNext: true)]
        let today = Calendar.current.startOfDay(for: now)
        busyDays = Set([-2, 0, 1, 3].compactMap { Calendar.current.date(byAdding: .day, value: $0, to: today) })
        tiles = ["Safari", "Notes", "Music", "Calendar", "Reminders"].map {
            RegistryEntry(kind: .app, name: $0, url: URL(fileURLWithPath: "/System/Applications/\($0).app"))
        }
    }

    /// The clock and today's events only: enough for a glance from the notch.
    func refreshGlance() {
        now = Date()
        refreshAgenda()
        loadBusyDays()
    }

    /// Which of the days around today have something on, for the dots under the notch's week strip.
    /// Only whether a day has an event is kept: no titles, no times.
    @Published private(set) var busyDays: Set<Date> = []

    private func loadBusyDays() {
        guard EventKitCalendar.isAllowed else { return }
        let reader = calendar
        Task { [weak self] in
            let current = Calendar.current
            let today = current.startOfDay(for: Date())
            guard let start = current.date(byAdding: .day, value: -3, to: today), let end = current.date(byAdding: .day, value: 4, to: today),
                  let events = try? await reader.events(from: start, to: end) else { return }
            self?.busyDays = Set(events.map { current.startOfDay(for: $0.start) })
        }
    }

    func refresh() {
        now = Date()
        claudeSessionOpen = claude?.isSessionOpen ?? false
        notesToday = notes.countToday()
        memory = MemoryUsage.current()
        refreshAgenda()
        reloadTasks()
        refreshMail()

        let entries = chat.registryEntries
        let audit = self.audit
        let wantsRows = showActivity
        let outboundSettings = chat.outboundSettings
        energyToday = chat.energyLedger?.day() ?? EnergyLedger.Day()
        let ownSession = OmnisPaths.supportDirectory.appendingPathComponent("claude-session", isDirectory: true)
        // Reading the activity record and looking for running sessions both
        // happen off the main thread, so the window never stutters.
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> Loaded in
                audit.flush()
                let records = AuditLog.recent(at: OmnisPaths.auditLog)
                let projectEntries = entries.filter { $0.kind == .project }
                return Loaded(
                    activity: DashboardData.activity(from: records),
                    rows: wantsRows ? ActivityLog.rows(from: records) : [],
                    records: records.count,
                    history: DashboardData.history(from: records),
                    tiles: DashboardData.tiles(from: records, entries: entries),
                    recentProjects: DashboardData.tiles(from: records, entries: projectEntries, limit: 5),
                    projectEntries: projectEntries,
                    sessions: SessionScanner.scan(excluding: [ownSession]),
                    stats: ClaudeStats.load(),
                    energy: EnergyUse.current(),
                    outbound: Outbound.rows(outboundSettings, records: records)
                )
            }.value
            guard let self else { return }
            self.activity = loaded.activity
            if self.showActivity, wantsRows { self.activityRows = loaded.rows }
            self.activityRecords = loaded.records
            self.history = loaded.history
            self.tiles = loaded.tiles
            self.sessions = loaded.sessions
            self.claudeStats = loaded.stats
            self.energy = loaded.energy
            self.outbound = loaded.outbound
            // Projects with a session running come first, then the ones opened most.
            var shown = loaded.projectEntries.filter { entry in
                loaded.sessions.contains { $0.folder == entry.url.resolvingSymlinksInPath().path }
            }
            for entry in loaded.recentProjects where !shown.contains(entry) { shown.append(entry) }
            self.projects = Array(shown.prefix(6))
        }
    }

    private struct Loaded: Sendable {
        let activity: [DashboardData.ActivityLine]
        let rows: [ActivityLog.Row]
        let records: Int
        let history: DashboardData.History
        let tiles: [RegistryEntry]
        let recentProjects: [RegistryEntry]
        let projectEntries: [RegistryEntry]
        let sessions: [SessionScanner.Session]
        let stats: ClaudeStats?
        let energy: [EnergyUse.Item]
        let outbound: [Outbound.Row]
    }

    // MARK: Connections

    @Published var showConnections = false
    @Published private(set) var connections: [ShortcutConnection] = []
    @Published private(set) var shortcutNames: [String] = []
    @Published var draftConnection = ShortcutConnection(shortcut: "", purpose: "")
    @Published private(set) var connectionProblem: String?
    var connectionStore: ConnectionStore?

    func loadConnections() {
        connections = connectionStore?.all() ?? []
        Task { [weak self] in
            let names = await ConnectionStore.shortcutNames()
            self?.shortcutNames = names
        }
    }

    /// The tools Claude is told about are read when its session starts, so the session is ended and the next question starts a new one.
    private func connectionsChanged() {
        connections = connectionStore?.all() ?? []
        chat.toolsChanged()
    }

    func addConnection() {
        guard let connectionStore else { return }
        var wanted = draftConnection
        wanted.id = UUID()
        // What a shortcut gives back is only passed on when it runs at once; a confirmed run shows it to the user instead.
        if wanted.confirms { wanted.readsResult = false }
        connectionProblem = connectionStore.add(wanted)
        guard connectionProblem == nil else { return }
        audit.record(action: "connection", outcome: "added", detail: wanted.confirms ? "asks first" : "runs at once")
        draftConnection = ShortcutConnection(shortcut: "", purpose: "")
        connectionsChanged()
    }

    func removeConnection(_ id: UUID) {
        connectionStore?.remove(id)
        audit.record(action: "connection", outcome: "removed")
        connectionsChanged()
    }

    // MARK: Tool servers

    @Published private(set) var servers: [ToolServer] = []
    @Published var draftServerName = ""
    @Published var draftServerCommand = ""
    @Published var draftServerSecrets = ""
    @Published private(set) var serverProblem: String?
    /// Which servers are being started and asked for their tools.
    @Published private(set) var connectingServers: Set<UUID> = []
    @Published private(set) var serverNotes: [UUID: String] = [:]
    var serverStore: ToolServerStore?
    var serverRunner: ToolServerRunner?

    func loadServers() { servers = serverStore?.all() ?? [] }

    private func serversChanged() {
        loadServers()
        chat.toolsChanged()
    }

    func hasSecret(_ name: String, for server: ToolServer) -> Bool { serverStore?.hasSecret(name, for: server) ?? false }

    /// Adds a server from what was typed. Only this, on the user's click, ever adds one.
    func addServer() {
        guard let serverStore else { return }
        switch serverStore.checked(name: draftServerName, commandLine: draftServerCommand, secrets: draftServerSecrets) {
        case .failure(let why):
            serverProblem = why.reason
        case .success(let server):
            serverProblem = nil
            serverStore.add(server)
            audit.record(action: "tool_server", outcome: "added")
            draftServerName = ""; draftServerCommand = ""; draftServerSecrets = ""
            serversChanged()
            // With nothing secret to wait for, it is started straight away to see what it offers.
            if server.secrets.isEmpty { connectServer(server.id, firstTime: true) }
        }
    }

    func saveSecret(_ value: String, named name: String, for server: ToolServer) {
        guard !value.isEmpty else { return }
        serverStore?.setSecret(value, named: name, for: server)
        objectWillChange.send()
    }

    /// Starts the server and asks what tools it has.
    func connectServer(_ id: UUID, firstTime: Bool? = nil) {
        guard let serverStore, let serverRunner, let server = serverStore.all().first(where: { $0.id == id }), !connectingServers.contains(id) else { return }
        connectingServers.insert(id)
        serverNotes[id] = nil
        let first = firstTime ?? server.tools.isEmpty
        Task { [weak self] in
            // A fresh start, so new secrets are picked up.
            await serverRunner.stop(id)
            do {
                let tools = try await serverRunner.tools(of: server)
                serverStore.setTools(tools, for: id, firstTime: first)
                self?.serverNotes[id] = tools.isEmpty ? "It started, but offers no tools." : nil
            } catch {
                self?.serverNotes[id] = error.localizedDescription
            }
            self?.connectingServers.remove(id)
            self?.serversChanged()
        }
    }

    func setServerTool(_ tool: String, runsAtOnce: Bool, server id: UUID) {
        serverStore?.setRunsAtOnce(runsAtOnce, tool: tool, server: id)
        audit.record(action: "tool_server", outcome: runsAtOnce ? "tool runs at once" : "tool asks first")
        serversChanged()
    }

    func removeServer(_ id: UUID) {
        serverStore?.remove(id)
        if let serverRunner { Task { await serverRunner.stop(id) } }
        audit.record(action: "tool_server", outcome: "removed")
        serversChanged()
    }

    // MARK: Files folder

    /// The one folder OMNIS may work in, as its path, or nil if none is picked.
    @Published private(set) var filesFolder: String? = UserDefaults.standard.string(forKey: FolderTools.folderKey)

    /// Lets the user pick the folder. Only this, the user's own choice in a panel, ever sets it.
    func chooseFilesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use this folder"
        panel.message = "OMNIS will be able to read files in this folder, and make or move files in it after you confirm. Nowhere else."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !FolderTools.tooWide(url) else {
            let alert = NSAlert()
            alert.messageText = "That folder holds too much"
            alert.informativeText = "Pick a folder for your own work, such as one inside Documents. OMNIS does not take the whole disk, your home folder, your Library or a system folder."
            alert.runModal()
            return
        }
        UserDefaults.standard.set(url.path, forKey: FolderTools.folderKey)
        filesFolder = url.path
        audit.record(action: "files_folder", outcome: "chosen")
    }

    func forgetFilesFolder() {
        UserDefaults.standard.removeObject(forKey: FolderTools.folderKey)
        filesFolder = nil
        audit.record(action: "files_folder", outcome: "forgotten")
    }

    // MARK: To do

    @Published private(set) var tasks: [TaskItem] = []
    @Published var newTask = ""
    /// How the list is ordered and which of it is shown. Remembered between launches.
    @Published var taskSort = TaskSort(rawValue: UserDefaults.standard.string(forKey: "OMNISTaskSort") ?? "") ?? .priority {
        didSet { UserDefaults.standard.set(taskSort.rawValue, forKey: "OMNISTaskSort") }
    }
    @Published var taskFilter: Set<TaskPriority> = []
    @Published var hideDoneTasks = UserDefaults.standard.bool(forKey: "OMNISTaskHideDone") {
        didSet { UserDefaults.standard.set(hideDoneTasks, forKey: "OMNISTaskHideDone") }
    }
    /// Minimised: only the starred tasks are shown, until the list is opened out again. Remembered between launches.
    @Published var tasksMinimised = UserDefaults.standard.bool(forKey: "OMNISTasksMinimised") {
        didSet { UserDefaults.standard.set(tasksMinimised, forKey: "OMNISTasksMinimised") }
    }
    var starredTasks: [TaskItem] { TaskStore.arranged(tasks.filter { $0.highlighted && !$0.done }, sort: taskSort) }

    var shownTasks: [TaskItem] { TaskStore.arranged(tasks, sort: taskSort, only: taskFilter, hideDone: hideDoneTasks) }

    func toggleFilter(_ priority: TaskPriority) {
        if taskFilter.contains(priority) { taskFilter.remove(priority) } else { taskFilter.insert(priority) }
    }

    func setTaskPriority(_ id: UUID, _ priority: TaskPriority) { taskStore?.setPriority(id, priority); reloadTasks() }
    /// Nil when drawing pictures for review, so the user's own list is never touched.
    var taskStore: TaskStore?

    func reloadTasks() {
        let fresh = taskStore?.tasks() ?? []
        if fresh != tasks { tasks = fresh }
    }

    /// Something to say under the field after adding, such as a list that did not all fit.
    @Published private(set) var taskNote: String?

    /// Adds what is in the field: one task, or a whole pasted list.
    func addTask() {
        guard let taskStore, !newTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let result = taskStore.addAll(newTask)
        newTask = ""
        taskNote = result.leftOut > 0 ? "\(result.leftOut) did not fit: the list holds \(TaskStore.maxTasks)."
            : result.added == 0 ? "Already on the list." : result.added > 1 ? "Added \(result.added)." : nil
        reloadTasks()
    }

    func toggleTask(_ id: UUID) { taskStore?.toggleDone(id); reloadTasks() }
    func highlightTask(_ id: UUID) { taskStore?.toggleHighlight(id); reloadTasks() }
    func renameTask(_ id: UUID, to text: String) { taskStore?.rename(id, to: text); reloadTasks() }
    func removeTask(_ id: UUID) { taskStore?.remove(id); reloadTasks() }

    // MARK: Mail

    /// Unread email, summarised. Held in memory only.
    @Published private(set) var mail = MailDigest()
    @Published private(set) var mailBusy = false
    var mailDigester: MailDigester?
    /// True when the Mail app is open. OMNIS never opens it just to look.
    var mailIsOpen: () -> Bool = { false }
    private var mailChecked = Date.distantPast
    static let mailEvery: TimeInterval = 300

    /// Looks at the inbox at most every few minutes, and only while the dashboard is showing.
    func refreshMail(force: Bool = false) {
        guard let mailDigester, !mailBusy, isVisible else { return }
        guard MailTools.hasAccount() else {
            mail = MailDigest()
            mail.problem = "Ask about your email once in a chat, so OMNIS knows which account to read."
            return
        }
        guard mailIsOpen() else {
            // Nothing old is left on show once Mail is closed.
            mail = MailDigest()
            mail.problem = "Open the Mail app to see new email here."
            mailChecked = .distantPast
            return
        }
        guard force || Date().timeIntervalSince(mailChecked) >= Self.mailEvery else { return }
        mailChecked = Date()
        mailBusy = true
        let audit = self.audit
        Task { [weak self] in
            let digest = await mailDigester.digest()
            let sent = await mailDigester.lastSent
            // Numbers only: nothing of any email is written down.
            if sent > 0 { audit.record(action: "mail_digest", outcome: digest.problem == nil ? "ok" : "error", detail: "\(sent) sent to Claude") }
            guard let self else { return }
            self.mail = digest
            self.mailBusy = false
        }
    }

    /// The morning brief, from the button. Spoken when voice is on; otherwise written in the chat.
    var askBrief: () -> Void = {}

    var statsSummary: ClaudeStats.Summary? { claudeStats?.summary(statsRange, now: now) }

    /// Reads today and tomorrow from the calendar, but only once the user has
    /// allowed calendar access: opening the dashboard never shows a prompt.
    private func refreshAgenda() {
        calendarAllowed = EventKitCalendar.isAllowed
        guard calendarAllowed else { return }
        loadAgenda()
    }

    /// The "Allow" button on the Today panel. This is what makes macOS ask.
    func allowCalendar() {
        logNextAgendaRead = true
        loadAgenda()
    }

    private func loadAgenda() {
        let reader = calendar
        Task { [weak self] in
            let current = Calendar.current
            let start = current.startOfDay(for: Date())
            guard let end = current.date(byAdding: .day, value: 2, to: start),
                  let events = try? await reader.events(from: start, to: end) else {
                self?.calendarAllowed = EventKitCalendar.isAllowed
                return
            }
            guard let self else { return }
            self.calendarAllowed = true
            let moment = Date()
            self.agenda = DashboardData.agenda(from: events, now: moment)
            let tomorrow = current.date(byAdding: .day, value: 1, to: start) ?? start
            let first = events.filter { current.isDate($0.start, inSameDayAs: tomorrow) && !$0.allDay }.min { $0.start < $1.start }
            if let first, let row = DashboardData.agenda(from: [first], now: tomorrow).first {
                self.tomorrowLine = "Tomorrow starts with \(row.title) at \(row.time)."
            } else {
                self.tomorrowLine = "Nothing timed on tomorrow yet."
            }
            if self.logNextAgendaRead {
                self.logNextAgendaRead = false
                // Counts only, as for any calendar read.
                self.audit.record(action: "calendar_read", outcome: "ok", detail: "\(events.count) events, for the dashboard")
            }
        }
    }

    // MARK: Text shown

    var greeting: String { DashboardData.greeting(now: now) }

    var summary: String {
        if !calendarAllowed { return "Allow calendar access to see your day here." }
        if let next = agenda.first(where: \.isNext) { return "\(next.title) starts at \(next.time)." }
        return agenda.isEmpty ? "Nothing on your calendar for the rest of today." : "Nothing more starts today."
    }

    var nextBadge: String? { DashboardData.untilNext(agenda, now: now).map { "NEXT \($0.uppercased())" } }

    var clock: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: now)
    }

    var dateLine: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "EEE d MMM yyyy"
        return formatter.string(from: now)
    }

    func session(for entry: RegistryEntry) -> SessionScanner.Session? {
        sessions.first { $0.folder == entry.url.resolvingSymlinksInPath().path }
    }

    /// Sessions running in folders that are not registered projects.
    var otherSessions: [SessionScanner.Session] {
        sessions.filter { session in !projects.contains { $0.url.resolvingSymlinksInPath().path == session.folder } }
    }

    // MARK: Actions

    /// Sends the question to the chat window, where the conversation happens.
    func submit() {
        let text = ask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !chat.isAnswering else { return }
        ask = ""
        // A clear request to open something is launched at once, with no chat window needed.
        if ProjectModeRequest.parse(text, registry: chat.currentRegistry) != nil
            || LaunchSuggestion.suggest(for: text, registry: chat.currentRegistry).preselect
            || SlashCommand.parse(text) != nil {
            chat.askFromDashboard(text)
            refreshSoon()
            return
        }
        // The answer is shown here, in the dashboard, where the question was asked.
        showActivity = false
        showChat = true
        chat.askFromDashboard(text)
    }

    /// Carries the conversation on in the small window instead.
    func moveChatToSmallWindow() {
        showChat = false
        openChat()
    }

    func launch(_ entry: RegistryEntry) {
        chat.launch(entry, clearInput: false)
        refreshSoon()
    }

    /// Gives a record a moment to be written, then shows it.
    private func refreshSoon() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.refresh()
        }
    }

    func saveCapture() {
        let text = capture
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if notes.add(text) {
            capture = ""
            notesToday = notes.countToday()
            // That a note was kept, never what it says.
            audit.record(action: "note", outcome: "ok")
            captureNotice = nil
        } else {
            captureNotice = "That could not be saved."
        }
    }

    func openNotes() {
        if FileManager.default.fileExists(atPath: OmnisPaths.notesFile.path) { NSWorkspace.shared.open(OmnisPaths.notesFile) }
    }

    func toggleFocus() {
        focusDone = false
        if focus.isRunning {
            focus.stop()
            tickTimer?.invalidate()
            tickTimer = nil
        } else {
            focus.start()
            let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            timer.tolerance = 0.3
            tickTimer = timer
        }
    }

    private func tick() {
        now = Date()
        guard focus.isFinished(now: now) else { return }
        focus.stop()
        tickTimer?.invalidate()
        tickTimer = nil
        focusDone = true
        NSSound.beep()
        AccessibilityNotification.Announcement("Focus time finished").post()
    }

    var focusLabel: String { focus.label(now: now) }
}
