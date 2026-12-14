import AppKit
import OmnisCore
import OmnisHelperLink
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var chat: ChatWindowController!
    private var learnTimer: Timer?
    private var projectNotifier: ProjectNotifier?
    private var chatModel: ChatModel?
    private var hotKey: HotKey?
    private var listenKey: HotKey?
    private var serverRunner: ToolServerRunner?
    private var statusItem: NSStatusItem!
    private var backend: BackendService?
    private var claude: ClaudeService?
    private var dashboard: DashboardWindowController!
    private var projectMode: ProjectModeModel!
    private var voice: VoiceModel!
    private var connection: ConnectionWatch?
    private var notchModel: NotchModel!
    private var notch: NotchWindowController?
    private var searchContainer: SearXNGContainer?
    private let audit = AuditLog(url: OmnisPaths.auditLog)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A backend that has just exited must give a write error, not end the app.
        signal(SIGPIPE, SIG_IGN)

        let web = AppEnvironment.webSearch()
        searchContainer = web?.container
        if AppEnvironment.checkWebSearch {
            runWebSearchCheck(web?.search)
            return
        }
        if let files = AppEnvironment.checkSpeech {
            Task { @MainActor in
                await SpeechCheck.run(files: files)
                exit(0)
            }
            return
        }
        if AppEnvironment.checkEnergy {
            Task {
                guard let meter = ChipEnergyMeter(), let used = await meter.watch(seconds: 5) else {
                    print("This Mac does not offer the chip's energy counters.")
                    exit(1)
                }
                print("Whole Mac over \(String(format: "%.1f", used.seconds)) s: \(ChipEnergy.label(watts: used.watts))"
                      + " (processor \(ChipEnergy.label(watts: used.processor / used.seconds)),"
                      + " graphics \(ChipEnergy.label(watts: used.graphics / used.seconds)),"
                      + " neural engine \(ChipEnergy.label(watts: used.neural / used.seconds)),"
                      + " memory \(ChipEnergy.label(watts: used.memory / used.seconds)))")
                exit(0)
            }
            return
        }
        if CommandLine.arguments.contains("--list-add-ons") {
            // For setup.sh, so the choices it offers are always the ones this build has.
            for addOn in Features.addOns { print("\(addOn.id)\t\(addOn.name)\t\(addOn.about)") }
            exit(0)
        }
        if AppEnvironment.checkup {
            Task {
                print(Checkup.report(Checkup.lines(await AppEnvironment.checkupFacts(), features: Features.load())))
                exit(0)
            }
            return
        }
        if let file = AppEnvironment.checkMail {
            Task {
                var lines: [String] = []
                for line in await MailTools.timings() {
                    lines.append(line)
                    try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
                }
                try? (lines.joined(separator: "\n") + "\ndone\n").write(to: file, atomically: true, encoding: .utf8)
                exit(0)
            }
            return
        }
        if AppEnvironment.checkMessagesReader {
            guard let reader = AppEnvironment.messagesReader() else {
                print("messages reader check: this build has no reader (it needs the stable signing identity)")
                exit(2)
            }
            do {
                let reply = try reader.ask(ReaderRequest(op: "chats", limit: 40))
                print("messages reader check: ok, it is the real reader and it can see \(reply.chats?.count ?? 0) recent conversations")
                exit(0)
            } catch {
                print("messages reader check: \(error.localizedDescription)")
                exit(1)
            }
        }
        // The calendar is read by the app through EventKit. macOS asks for
        // permission the first time a question needs it.
        let calendar = EventKitCalendar()
        // One set of calendar tools serves both the model on this Mac and
        // Claude, so both go through the same checks.
        let tools = CalendarTools(reader: calendar)
        backend = AppEnvironment.backendConfig().map {
            BackendService(config: $0, webSearch: web?.search, tools: tools)
        }
        // Claude answers by default, through Claude Code on the user's own plan.
        // Setting up a project needs git and the GitHub tool. Without them it is simply not offered.
        let projectSetup: ProjectSetup? = {
            guard let git = Commands.find("git"), let gh = Commands.find("gh") else { return nil }
            return ProjectSetup(git: git, gh: gh)
        }()
        let planner: ClaudeService.ProjectPlanner? = projectSetup.map { setup in
            { arguments in
                // New projects go in the first projects folder named in the registry.
                let config = try ConfigStore.loadOrCreate(at: OmnisPaths.registryFile)
                guard let first = config.projectRoots.first else { throw ProjectError.noProjectsFolder("(none set)") }
                let root = URL(fileURLWithPath: NSString(string: first).expandingTildeInPath, isDirectory: true)
                return try ProjectPlan.make(arguments: arguments, root: root, owner: await setup.owner())
            }
        }
        // Other services Claude can use through OMNIS. Each is offered only if it can work on this Mac.
        let reminderStore = EventKitReminders()
        var services: [any AssistantTools] = [RemindersTools(store: reminderStore)]
        // Photos are read through Apple's own interface; macOS asks the first time one is wanted.
        services.append(PhotosTools(library: PhotoKitLibrary()))
        // A message is only ever prepared; the user's click on the preview sends it.
        services.append(MessagesTools(contacts: SystemContacts(), sender: MessagesAppSender()))
        // Email is read through the Mail app, and only read; macOS asks the first time.
        services.append(MailTools())
        services.append(WeatherTools())
        services.append(ClockTools())
        services.append(ContactsTools())
        services.append(LocationTools())
        services.append(FocusTools())
        services.append(FolderTools())
        services.append(NotesTools())
        services.append(VaultTools())
        services.append(BrowserTools(running: { name in
            let id = name == "Safari" ? "com.apple.Safari" : "com.google.Chrome"
            return !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        }))
        services.append(SystemTools())
        // Project mode's Claude Code sessions: what they did, and sending the next prompt after the user confirms it.
        let projectBridge = ProjectBridge()
        let gitForProjects = Commands.find("git")
        services.append(ProjectTools(provider: projectBridge, changedFiles: { folder in
            guard let git = gitForProjects else { return [] }
            return await ProjectFiles.changed(in: folder, git: git)
        }))
        // The user's own added connections. Not while pictures are being drawn or a rehearsal is run.
        let connectionStore = AppEnvironment.renderChat == nil && AppEnvironment.voiceRehearsal == nil ? ConnectionStore(file: OmnisPaths.connectionsFile) : nil
        if let connectionStore { services.append(ShortcutConnectionTools(store: connectionStore)) }
        // Tool servers the user has added. Each is started only when one of its tools is wanted.
        let serverStore = connectionStore == nil ? nil : ToolServerStore(file: OmnisPaths.serversFile)
        let serverRunner = serverStore.map { ToolServerRunner(store: $0) }
        if let serverStore, let serverRunner { services.append(ServerTools(store: serverStore, runner: serverRunner)) }
        self.serverRunner = serverRunner
        if let gh = Commands.find("gh") { services.append(GitHubTools(gh: gh)) }
        // Spotify plays here; finding a song by name uses its catalogue, once the user has connected it.
        let spotify = FileManager.default.fileExists(atPath: "/Applications/Spotify.app") ? SpotifyAccount() : nil
        if let spotify { services.append(SpotifyTools(catalogue: spotify)) }
        // Opening a saved app or project when asked in looser words than the instant launcher takes.
        services.append(AppsTools(registry: {
            (try? ConfigStore.loadOrCreate(at: OmnisPaths.registryFile)).flatMap { try? Registry.load(config: $0) }
        }, performer: SystemLaunchPerformer()))
        // Chats and what OMNIS remembers are kept in files on this Mac. A rehearsal keeps nothing,
        // and a picture of the Chat view is drawn from made-up chats in its own folder.
        let sampleFolder = AppEnvironment.renderChat?.appendingPathComponent("sample", isDirectory: true)
        let chatStore: ChatStore? = AppEnvironment.voiceRehearsal != nil ? nil
            : ChatStore(folder: sampleFolder?.appendingPathComponent("chats", isDirectory: true) ?? OmnisPaths.chatsFolder)
        // With an Obsidian vault chosen, the list is a note in it that the user can edit; otherwise a file of OMNIS's own.
        let sampleMemory = sampleFolder?.appendingPathComponent("memory.json")
        let memoryStore = MemoryStore(place: { sampleMemory ?? Vault.configured().map(Vault.memoryFile(in:)) ?? OmnisPaths.memoryFile })
        // Remembered things found by meaning, through the small embedding model on this Mac. Not while drawing pictures or rehearsing.
        let everyday = AppEnvironment.renderChat == nil && AppEnvironment.voiceRehearsal == nil
        let memoryIndex = everyday ? backend.map { MemoryIndex(file: MemoryIndex.defaultFile, reader: $0) } : nil
        let memoryRecall = MemoryRecall(store: memoryStore, index: memoryIndex, vault: { everyday ? Vault.configured() : nil })
        // A model can only ask for something to be remembered: the user's click on the preview is what keeps it.
        services.append(MemoryTools(store: memoryStore, search: { query in await memoryRecall.search(query) }))
        // Only the add-ons chosen at setup are offered. The core is always there.
        let features = Features.load()
        services = services.filter { features.allows(service: $0.service) }
        claude = AppEnvironment.claudeConfig().map { ClaudeService(config: $0, tools: tools, projects: planner, services: services) }
        claude?.memory = { memoryStore.promptLines() }
        claude?.recall = { question, already in await memoryRecall.recall(for: question, skipping: already) }
        // Changing the calendar goes through the chat model, on the user's click.
        let energyLedger = EnergyLedger(file: OmnisPaths.energyFile)
        let model = ChatModel(backend: backend, audit: audit, calendarWriter: calendar, claude: claude,
                              projectSetup: projectSetup, services: services, spotify: spotify,
                              store: chatStore, memory: memoryStore)
        // A rehearsal is not real use, so it adds nothing to the day's energy.
        if AppEnvironment.voiceRehearsal == nil { model.energyLedger = energyLedger }
        if everyday { model.memoryRecall = memoryRecall }
        chatModel = model
        chat = ChatWindowController(model: model)
        // The dashboard is the main window. A question typed there is answered in the chat window.
        let dashboardModel = DashboardModel(chat: model, calendar: calendar, claude: claude, audit: audit,
                                            openChat: { [weak self] in self?.chat.show() })
        projectMode = ProjectModeModel(chat: model, claudeConfig: AppEnvironment.claudeConfig(), audit: audit)
        projectBridge.model = projectMode
        if everyday {
            let notifier = ProjectNotifier()
            projectNotifier = notifier
            notifier.open = { [weak self] tab in
                guard let self else { return }
                self.dashboard.show()
                self.projectMode.isActive = true
                self.projectMode.activate(tab)
            }
            projectMode.notify = { title, body, tab in notifier.post(title: title, body: body, tab: tab) }
            projectMode.isWatching = { [weak self] tab in
                guard let self else { return false }
                return NSApp.isActive && (self.dashboard?.isVisible ?? false) && self.projectMode.isActive && self.projectMode.currentTab?.id == tab
            }
            // A project note's entry is written by Claude Haiku, unless answers stay on this Mac, it is offline,
            // or the plan is past the share kept for the user's own work; then the record itself is used.
            if let config = AppEnvironment.claudeConfig() {
                projectMode.writeEntry = { record in
                    let allowed = await MainActor.run { !model.usesLocal && !model.isOffline && model.limits.hit(by: model.usage) == nil }
                    guard allowed else { return nil }
                    return try? await ClaudeOneShot.ask(config, instructions: ProjectNotes.instructions, text: record)
                }
            }
        }
        // The small window can hand its conversation to the dashboard, where there is room for it.
        chat.onExpand = { [weak self] in
            guard let self else { return }
            self.chat.hide()
            dashboardModel.showActivity = false
            dashboardModel.showChat = true
            self.dashboard.show()
        }
        if let lines = AppEnvironment.voiceRehearsal {
            // No windows, no hotkey, no microphone: only the conversation itself.
            if AppEnvironment.forceOffline { model.connectionChanged(offline: true) }
            voice = VoiceModel(chat: model, audit: audit, autoStart: false)
            let started = Date()
            voice.rehearse(lines, report: { line in
                print(String(format: "[%5.1fs] %@", Date().timeIntervalSince(started), line))
                fflush(stdout)
            }, finished: { exit(0) })
            return
        }
        // Something that needs the user's eyes during a spoken conversation is shown in
        // the notch panel when there is one, and in the chat window otherwise.
        connection = ConnectionWatch { [weak model] offline in model?.connectionChanged(offline: offline) }
        voice = VoiceModel(chat: model, audit: audit, speech: AppEnvironment.speechConfig().map(SpeechHelper.init(config:)),
                           autoStart: AppEnvironment.renderChat == nil,
                           trace: AppEnvironment.voiceTrace, showChat: { [weak self] in
            guard let self else { return }
            // Already in front of the user in the dashboard: nothing more to show.
            if self.dashboard.isVisible, dashboardModel.showChat { return }
            if let notch = self.notch, notch.isAvailable, !self.dashboard.isVisible { self.notchModel.reveal() } else { self.chat.show() }
        })
        dashboard = DashboardWindowController(model: dashboardModel, chat: model, project: projectMode, voice: voice)
        if let folder = AppEnvironment.renderChat, let chatStore {
            renderChat(to: folder, store: chatStore, memory: memoryStore, dashboard: dashboardModel, chat: model)
            return
        }
        // The panel at the notch: voice away from the dashboard, and a few everyday things on hover.
        notchModel = NotchModel(dashboard: dashboardModel, chat: model, voice: voice,
                                music: services.first { $0.service == "spotify" }, reminders: reminderStore, audit: audit)
        if let folder = AppEnvironment.renderNotch {
            renderNotch(to: folder)
            return
        }
        notch = NotchWindowController(model: notchModel)
        // "Continue VoyagerAI in project mode", from either window, lands here.
        model.openProjectMode = { [weak self] entry, resume in
            self?.dashboard.show()
            self?.projectMode.open(entry, resume: resume)
        }

        buildMainMenu()
        buildStatusItem()

        hotKey = HotKey.controlSpace { [weak self] in self?.chat.toggle() }
        if hotKey == nil { reportHotKeyUnavailable() }
        // The dashboard's mail panel: its own reader, and Claude with no tools. Not while answers are kept on
        // this Mac, offline, or past the share of the plan kept for the user's own work.
        if let config = AppEnvironment.claudeConfig(), AppEnvironment.renderChat == nil, AppEnvironment.voiceRehearsal == nil {
            dashboardModel.mailIsOpen = { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty }
            dashboardModel.mailDigester = MailDigester(mail: MailTools(), allowed: {
                await MainActor.run { !model.usesLocal && !model.isOffline && model.limits.hit(by: model.usage) == nil }
            }, summarise: { instructions, emails in
                try await ClaudeOneShot.ask(config, instructions: instructions, text: emails)
            })
        }
        dashboardModel.connectionStore = connectionStore
        dashboardModel.serverStore = serverStore
        dashboardModel.serverRunner = serverRunner
        model.toolServerNames = { serverStore?.all().map(\.name) ?? [] }
        if AppEnvironment.renderChat == nil, AppEnvironment.voiceRehearsal == nil {
            dashboardModel.taskStore = TaskStore(file: OmnisPaths.tasksFile)
            // The focus timer also starts a timer in the Clock app, when timers and alarms are switched on.
            if features.allows(service: "clock") { dashboardModel.clockApp = ClockTools() }
        }
        // "Add ... to my inbox" by voice: a line on the end of the vault's Inbox note.
        voice.addToInbox = { [weak self] thought in
            guard let root = Vault.chosen() else { return "There is no Obsidian vault chosen yet. Choose one in the dashboard's System panel." }
            do {
                try Vault.addToInbox(thought, root: root)
                self?.audit.record(action: "inbox_add", outcome: "ok", detail: "by voice")
                return "Added to your inbox."
            } catch {
                self?.audit.record(action: "inbox_add", outcome: "failed", detail: "by voice")
                return "I could not add that to your inbox."
            }
        }
        // Learning from finished chats: not while drawing pictures or rehearsing. A pass soon after opening, then every 15 minutes.
        if AppEnvironment.renderChat == nil, AppEnvironment.voiceRehearsal == nil {
            model.learnedChats = LearnedChats(file: OmnisPaths.learnedChatsFile)
            model.learnWithClaude = AppEnvironment.claudeConfig()
            // What is remembered is indexed by meaning on the same rhythm; only what changed is read again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak model] in
                model?.learnFromChats()
                Task { await memoryRecall.refresh() }
            }
            learnTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak model] _ in
                Task { @MainActor in model?.learnFromChats() }
                Task { await memoryRecall.refresh() }
            }
            learnTimer?.tolerance = 120
        }
        voice.addTask = { [weak dashboardModel] task in
            guard let dashboardModel, dashboardModel.taskStore?.add(task) == true else { return false }
            dashboardModel.reloadTasks()
            return true
        }
        dashboardModel.askBrief = { [weak self] in
            guard let self, self.voice?.brief() != true else { return }
            self.chat.show()
            _ = model.askFromDashboard(MorningBrief.request)
        }
        MacMicrophone.recover()
        listenKey = HotKey.listen { [weak self] in self?.voice?.listenNow() }
        if listenKey == nil { print("The listen shortcut (\(HotKey.listenLabel)) is taken by another app.") }

        if AppEnvironment.showOnLaunch {
            chat.show()
            if let query = AppEnvironment.initialQuery { model.input = query }
            print("window \(chat.windowNumber)")
            fflush(stdout)
        } else {
            // Opening OMNIS shows its main window.
            dashboard.show()
        }
    }

    /// Clicking the Dock icon opens the chat window.
    /// Clicking the Dock icon opens the dashboard. Control+Space is still the quick chat.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        dashboard.show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting ends any Claude Code sessions in project mode, so it asks first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let projectMode, projectMode.runningCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        let count = projectMode.runningCount
        alert.messageText = count == 1 ? "A Claude Code session is still running" : "\(count) Claude Code sessions are still running"
        alert.informativeText = "Quitting OMNIS ends them. Their work so far is kept, and their tabs come back the next time you open project mode: click one to pick it up where it stopped."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        projectMode?.closeAll()
        // The microphone is let go of before anything else.
        if voice?.isOn == true { voice.stopForQuit() }
        // No server of the user's is left running behind OMNIS.
        ToolServerLink.closeEverything()
        // The chat as it stands is written before anything is shut down.
        chatModel?.saveNow()
        backend?.stop()
        // Waits until Claude Code has gone, so nothing is left running.
        claude?.shutdown()
        // Leave nothing running: stop the search container if it is up.
        searchContainer?.stopNow()
        audit.flush()
    }

    private func runWebSearchCheck(_ search: SearXNGSearch?) {
        Task {
            guard let search else {
                print("web search check: Docker was not found")
                exit(2)
            }
            do {
                let results = try await search.search("OMNIS web search check")
                print("web search check: ok, \(results.count) results, first from \(results.first?.host ?? "none")")
                await search.shutdown()
                exit(0)
            } catch {
                print("web search check: failed, \(error.localizedDescription)")
                await search.shutdown()
                exit(1)
            }
        }
    }

    /// Draws the notch panel's two views to pictures, over a plain backdrop, and exits.
    private func renderNotch(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { @MainActor in
            for (name, voiceView, height) in [("everyday", false, 32.0 + 10 + 136 + 12 + 36 + 16), ("voice", true, 32.0 + 142)] {
                notchModel.showForPicture(voice: voiceView)
                // Time for the calendar, the music and the tiles to arrive.
                try? await Task.sleep(nanoseconds: 400_000_000)
                let picture = ZStack(alignment: .top) {
                    LinearGradient(colors: [Color(red: 0.36, green: 0.47, blue: 0.62), Color(red: 0.62, green: 0.56, blue: 0.48)],
                                   startPoint: .top, endPoint: .bottom)
                    NotchView(model: notchModel, notchHeight: 32, notchWidth: 185).frame(width: voiceView ? 540 : 720, height: height)
                    // Where the real notch would be.
                    UnevenRoundedRectangle(bottomLeadingRadius: 9, bottomTrailingRadius: 9).fill(.black).frame(width: 185, height: 32)
                }
                .frame(width: 900, height: height + 70)
                let renderer = ImageRenderer(content: picture)
                renderer.scale = 2
                if let image = renderer.nsImage, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                   let png = bitmap.representation(using: .png, properties: [:]) {
                    try? png.write(to: folder.appendingPathComponent("\(name).png"))
                    print("drew \(name)")
                }
            }
            exit(0)
        }
    }

    /// Draws the dashboard's Chat view, with made-up chats, to pictures. Nothing of the user's is read or shown.
    private func renderChat(to folder: URL, store: ChatStore, memory: MemoryStore, dashboard: DashboardModel, chat: ChatModel) {
        let now = Date()
        func chat_(_ title: String, hoursAgo: Double, pinned: Bool = false, _ turns: [(String, String)], notes: [String] = []) -> SavedChat {
            var messages: [SavedMessage] = []
            for (index, turn) in turns.enumerated() {
                messages.append(SavedMessage(role: "user", text: turn.0))
                messages.append(SavedMessage(role: "assistant", text: turn.1, sourceLine: "Claude Haiku 5.5 \u{00B7} low effort \u{00B7} 1.2 s",
                                             notes: index == turns.count - 1 ? notes : []))
            }
            let when = now.addingTimeInterval(-hoursAgo * 3600)
            return SavedChat(title: title, created: when, updated: when, pinned: pinned, messages: messages)
        }
        store.deleteAll()
        memory.removeAll()
        let long = chat_("Explain binary search trees", hoursAgo: 0.4, [
            ("Explain binary search trees, briefly", """
            A binary search tree keeps its values in order so that looking one up takes few steps.

            ## The rule
            - Everything in a node's left branch is smaller than the node.
            - Everything in its right branch is larger.

            ## Why it is fast
            Each comparison throws away half of what is left, so a balanced tree of a million values needs about 20 steps.

            ```
            func contains(_ value: Int, in node: Node?) -> Bool {
                guard let node else { return false }
                if value == node.value { return true }
                return contains(value, in: value < node.value ? node.left : node.right)
            }
            ```

            The catch is balance: values added in sorted order make a tree that is really a list.
            """),
            ("Add a reminder to revise this on Friday", "The reminder is ready for you to check and confirm."),
        ], notes: ["New reminder: Revise binary search trees. Added to Reminders."])
        let samples = [
            long,
            chat_("Trip to Lisbon in March", hoursAgo: 30, pinned: true, [("Help me plan four days in Lisbon", "Here is a loose plan, with one neighbourhood a day.")]),
            chat_("What is on my calendar today?", hoursAgo: 3, [("What is on my calendar today?", "You have two things today: a seminar at 14:00 and dinner at 19:30.")]),
            chat_("Play something calm", hoursAgo: 27, [("Play something calm", "Playing Weightless by Marconi Union.")]),
            chat_("Difference between a mutex and a semaphore", hoursAgo: 70, [("Difference between a mutex and a semaphore?", "A mutex lets one thread in; a semaphore lets a set number in.")]),
            chat_("Draft a note to my landlord", hoursAgo: 200, [("Draft a note to my landlord about the heating", "Here is a short, polite draft.")]),
        ]
        for sample in samples { try? store.save(sample) }
        for fact in ["Prefers metric units", "Studies computer science", "Likes answers short, with an example"] { _ = try? memory.add(fact) }
        chat.refreshChats()
        chat.reloadMemory()
        dashboard.showChat = true

        let size = NSSize(width: 1360, height: 880)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.024, green: 0.031, blue: 0.043, alpha: 1)
        let host = NSHostingView(rootView: DashboardView(model: dashboard, chat: chat, project: projectMode, voice: voice))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { @MainActor in
            chat.hideUsageForPicture()
            for name in ["welcome", "conversation"] {
                if name == "conversation" { chat.openChat(long.id) }
                try? await Task.sleep(nanoseconds: 700_000_000)
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try? png.write(to: folder.appendingPathComponent("\(name).png"))
                    print("drew \(name)")
                }
            }
            // The dashboard itself and the Connections page, from made-up data.
            chat.hideUsageForPicture()
            dashboard.loadSample()
            // The whole to-do list is shown in the picture. The user's own choice is put back before leaving.
            let minimised = dashboard.tasksMinimised
            dashboard.tasksMinimised = false
            defer { dashboard.tasksMinimised = minimised }
            // Taller, so the left column's panels are all in view.
            let tall = NSSize(width: 1360, height: 1180)
            window.setContentSize(tall)
            host.frame = NSRect(origin: .zero, size: tall)
            for name in ["dashboard", "connections"] {
                dashboard.showChat = false
                dashboard.showConnections = name == "connections"
                try? await Task.sleep(nanoseconds: 900_000_000)
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try? png.write(to: folder.appendingPathComponent("\(name).png"))
                    print("drew \(name)")
                }
            }
            dashboard.tasksMinimised = minimised
            store.deleteAll()
            memory.removeAll()
            exit(0)
        }
    }

    @objc private func openPopup() {
        chat.show()
    }

    @objc private func openDashboard() {
        dashboard.show()
    }

    // MARK: Menus

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            // The Halo mark, drawn in black so macOS tints it for light and dark menu bars.
            if let mark = Bundle.main.image(forResource: "MenuIcon") {
                mark.isTemplate = true
                mark.size = NSSize(width: 18, height: 18)
                mark.accessibilityDescription = "OMNIS"
                button.image = mark
            } else {
                button.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "OMNIS")
            }
            button.toolTip = "OMNIS"
        }
        let menu = NSMenu()
        let board = NSMenuItem(title: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "")
        board.target = self
        menu.addItem(board)
        let open = NSMenuItem(title: "Open Chat", action: #selector(openPopup), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit OMNIS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let open = NSMenuItem(title: "Open OMNIS", action: #selector(openPopup), keyEquivalent: "")
        open.target = self
        appMenu.addItem(open)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit OMNIS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Without an Edit menu, Cut/Copy/Paste shortcuts do nothing in the text field.
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    private func reportHotKeyUnavailable() {
        audit.record(action: "hotkey", outcome: "error", detail: "Control+Space could not be registered")
        let alert = NSAlert()
        alert.messageText = "Control+Space is not available"
        alert.informativeText = "Another app or a macOS shortcut is already using Control+Space. OMNIS is still running: open it from the menu-bar icon or the Dock."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
