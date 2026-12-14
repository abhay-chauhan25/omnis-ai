import AppKit
import OmnisCore
import SwiftUI

/// Everything the chat window shows, and what happens when you send or launch.
@MainActor
final class ChatModel: ObservableObject {
    @Published var input = "" {
        didSet { if input != oldValue { refreshSuggestions() } }
    }
    @Published private(set) var conversation = Conversation() {
        didSet {
            guard conversation != oldValue else { return }
            scheduleSave()
            // A change to what is remembered, made while an answer was being written, takes effect now.
            if sessionStale, !conversation.isAnswering {
                sessionStale = false
                claude?.endSession()
            }
        }
    }
    /// Saved chats, newest first, narrowed by what is typed in the search box.
    @Published private(set) var chats: [ChatSummary] = []
    /// Which saved chat this is. A new chat gets a new one.
    @Published private(set) var chatID = UUID()
    /// The chat's name once it has one: from its first question, or the user's own.
    @Published private(set) var chatTitle: String?
    /// True for a chat the user has asked not to be saved. Anything already saved of it is removed.
    @Published var isPrivate = false {
        didSet { if isPrivate != oldValue, !settingUp { privacyChanged() } }
    }
    @Published var chatSearch = "" {
        didSet { if chatSearch != oldValue { refreshChats() } }
    }
    /// What OMNIS has been asked to remember.
    @Published private(set) var memoryFacts: [MemoryFact] = []
    /// Notes Claude proposed from what is remembered, waiting in the vault's OMNIS/Proposed folder.
    @Published private(set) var proposedNotes = 0
    @Published private(set) var organising = false
    /// True when what is remembered is the note in the user's vault.
    var memoryInVault: Bool { memory?.isInVault ?? false }
    /// How many days a chat is kept after it was last used. Zero keeps chats until they are deleted.
    @Published var retentionDays: Int = ChatModel.savedRetention() {
        didSet {
            guard retentionDays != oldValue else { return }
            UserDefaults.standard.set(retentionDays, forKey: Self.retentionKey)
            prune()
        }
    }
    /// How many saved chats choosing this many days would remove straight away.
    func chatsRemoved(byKeeping days: Int) -> Int {
        store?.countPast(days: days, keeping: chatID) ?? 0
    }
    /// True when Claude's session was started with a list of remembered things that has since changed.
    private var sessionStale = false
    static let retentionKey = "OMNISChatRetentionDays"
    static let retentionChoices: [(days: Int, title: String)] = [(30, "30 days"), (90, "90 days"), (0, "Until I delete them")]
    static func savedRetention() -> Int {
        let saved = UserDefaults.standard.object(forKey: retentionKey) as? Int
        return saved.flatMap { value in retentionChoices.contains { $0.days == value } ? value : nil } ?? 30
    }
    /// Apps and projects matching what is typed, offered above the input.
    @Published private(set) var suggestions: [RegistryEntry] = []
    /// The suggestion Enter would launch, or nil if Enter sends a message.
    @Published private(set) var selectedSuggestion: Int?
    @Published var webEnabled = true
    /// Which Claude model answers. Auto lets OMNIS choose per question.
    @Published var modelChoice: ModelChoice = .auto
    /// How hard the model thinks. Auto lets OMNIS choose per question.
    @Published var effortChoice: EffortChoice = .auto
    /// "Off the grid": everything is answered by the model on this Mac.
    @Published var offGrid = false {
        // Switching back to Claude also ends a chat's own move to this Mac; going off the grid ends ChatGPT too.
        didSet {
            if !offGrid { chatLocal = false }
            if offGrid { chatGPT = false }
        }
    }
    /// Answer with ChatGPT, through the Codex command-line tool, instead of Claude. Answers only.
    @Published var chatGPT = false {
        // Codex's list of models is read again whenever ChatGPT is switched on, so new ones appear.
        didSet { if chatGPT, !oldValue { chatGPTModels = ChatGPT.models() } }
    }
    /// The Codex program, if installed.
    let codex = ChatGPT.find()
    /// Which ChatGPT model answers; nil for Codex's own default. Remembered between runs.
    @Published var chatGPTModel: String? = UserDefaults.standard.string(forKey: "OMNISChatGPTModel") {
        didSet { UserDefaults.standard.set(chatGPTModel, forKey: "OMNISChatGPTModel") }
    }
    /// The ChatGPT models Codex offers.
    @Published private(set) var chatGPTModels: [ChatGPT.Model] = ChatGPT.models()
    /// The ChatGPT model's name as shown.
    var chatGPTTitle: String {
        chatGPTModel.flatMap { slug in chatGPTModels.first { $0.slug == slug }?.title ?? slug } ?? "ChatGPT"
    }
    /// This one chat was moved to the local model, after Claude could not be used.
    @Published private(set) var chatLocal = false
    /// How much of the Claude plan has been used, as last reported.
    @Published private(set) var usage = UsageWindows()
    /// A short line under the input: a launch result or a settings warning.
    @Published private(set) var notice: String?
    /// Bumped each time the window opens, so the view can take keyboard focus.
    @Published private(set) var openCount = 0
    /// Files waiting to go with the next message.
    @Published private(set) var pendingAttachments: [Attachment] = []

    private var registry = Registry(entries: [], editor: RegistryConfig.standard.editor)
    private let backend: BackendService?
    private let audit: AuditLog
    private let performer: LaunchPerforming
    private let calendarWriter: (any CalendarWriting)?
    private let claude: ClaudeService?
    private let projectSetup: ProjectSetup?
    private let services: [any AssistantTools]
    private let spotify: SpotifyAccount?
    private let store: ChatStore?
    private let memory: MemoryStore?
    private var saveTask: Task<Void, Never>?
    private var lastSaved: [SavedMessage] = []
    private var chatCreated = Date()
    private var chatPinned = false
    private var chatNamed = false
    /// True while a chat is being swapped in or out, so switches reset for it do not act on the old one.
    private var settingUp = false
    let limits = UsageLimits()
    /// When the window was last hidden, to end a chat left alone for a long time.
    private var hiddenAt: Date?
    static let idleChatSeconds: TimeInterval = 25 * 60
    /// Opens a project in project mode. Set by the app once the dashboard exists.
    var openProjectMode: ((RegistryEntry, _ resume: Bool) -> Void)?

    /// Handles "continue VoyagerAI in project mode" and the like. True if it did.
    private func openedProjectMode(for text: String) -> String? {
        guard let openProjectMode, let request = ProjectModeRequest.parse(text, registry: registry) else { return nil }
        openProjectMode(request.project, request.resume)
        audit.record(action: "project_mode", target: request.project.name, outcome: "ok", detail: request.resume ? "resume" : "open")
        show(notice: "Opened \(request.project.name) in project mode", seconds: 3)
        return request.project.name
    }

    /// Opens the project a finished set-up created, in project mode.
    func openInProjectMode(_ proposalID: UUID) {
        guard let plan = conversation.project(proposalID)?.plan else { return }
        reloadRegistry()
        guard let entry = registry.entries.first(where: { $0.kind == .project && $0.url.standardizedFileURL == plan.folder.standardizedFileURL }) else {
            show(notice: "\(plan.name) is not in your projects folder any more.", seconds: 5)
            return
        }
        openProjectMode?(entry, false)
    }
    private static let usageKey = "OMNISClaudeUsage"
    private var askTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    /// Reads the chip's energy counters, to say what an answer written on this Mac used. Nil if the Mac has none.
    private let energyMeter = ChipEnergyMeter()
    var energyLedger: EnergyLedger?
    /// Taken when nothing is being answered, so the Mac's power just before a question is known.
    private var restMark: ChipEnergyMeter.Mark?

    init(backend: BackendService?, audit: AuditLog, calendarWriter: (any CalendarWriting)? = nil,
         claude: ClaudeService? = nil, projectSetup: ProjectSetup? = nil, services: [any AssistantTools] = [],
         spotify: SpotifyAccount? = nil, store: ChatStore? = nil, memory: MemoryStore? = nil) {
        self.restMark = energyMeter?.mark()
        self.spotify = spotify
        self.store = store
        self.memory = memory
        self.backend = backend
        self.services = services
        self.projectSetup = projectSetup
        self.claude = claude
        self.calendarWriter = calendarWriter
        self.audit = audit
        self.performer = SystemLaunchPerformer(onLateFailure: { url, status in
            audit.record(action: "launch", kind: EntryKind.launcher.rawValue, target: url.lastPathComponent,
                         outcome: "error", detail: "exited with status \(status)")
        })
        // Marked through its own path, not the answer stream: pressing Stop at
        // the wrong instant must not leave a chat with calendar text unmarked.
        backend?.onPersonalDataDelivered { [weak self] in
            Task { @MainActor in self?.conversation.markPersonal() }
        }
        claude?.onPersonalDataDelivered { [weak self] in
            Task { @MainActor in self?.conversation.markPersonal() }
        }
        claude?.onOthersWordsDelivered { [weak self] in
            Task { @MainActor in self?.conversation.markHoldsOthersWords() }
        }
        // The last figures are kept between runs, so they show at once and
        // the limits apply from the first question. A window that has since
        // reset is ignored when they are read.
        if let saved = UserDefaults.standard.data(forKey: Self.usageKey),
           let windows = try? JSONDecoder().decode(UsageWindows.self, from: saved) {
            usage = windows.current()
        }
        // Requests the gate refused or held back. Tool names and reasons only.
        claude?.onGate { action, tool, outcome, detail in
            audit.record(action: action, target: tool, outcome: outcome, detail: detail)
        }
        claude?.onUsage { [weak self] windows in
            Task { @MainActor in
                guard let self else { return }
                // A report may cover only one window; the other keeps its last value.
                var merged = self.usage.current()
                if windows.fiveHour != nil { merged.fiveHour = windows.fiveHour; merged.fiveHourResets = windows.fiveHourResets }
                if windows.sevenDay != nil { merged.sevenDay = windows.sevenDay; merged.sevenDayResets = windows.sevenDayResets }
                self.usage = merged
                if let data = try? JSONEncoder().encode(merged) { UserDefaults.standard.set(data, forKey: Self.usageKey) }
            }
        }
        memoryFacts = memory?.facts() ?? []
        proposedNotes = Vault.configured().map { MemoryOrganiser.pending(root: $0).count } ?? 0
        prune()
    }

    // MARK: Saved chats

    /// True when chats can be saved at all. False in tests and rehearsals that give no store.
    var keepsChats: Bool { store != nil }

    /// Saves shortly after the conversation last changed, so an answer arriving a word at a time is written once.
    private func scheduleSave() {
        guard store != nil, !isPrivate, !conversation.isAnswering else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes the chat to disk if it has changed. See `Conversation.saved` for what is left out.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let store, !isPrivate else { return }
        let messages = conversation.saved()
        guard !messages.isEmpty, messages != lastSaved else { return }
        // Once a chat has a name it keeps it, whatever is later trimmed from its start.
        let title = chatTitle ?? SavedChat.title(from: messages)
        let chat = SavedChat(id: chatID, title: title, named: chatNamed, created: chatCreated, updated: Date(), pinned: chatPinned,
                             messages: messages, personal: conversation.hasPersonalData,
                             othersWords: conversation.holdsOthersWords, email: conversation.holdsEmail)
        do {
            try store.save(chat)
            lastSaved = messages
            chatTitle = title
            refreshChats()
        } catch {
            // Counts and reasons only: nothing of the chat itself is logged.
            audit.record(action: "chat_save", outcome: "error", detail: error.localizedDescription)
        }
    }

    func refreshChats() {
        guard let store else { return }
        chats = chatSearch.trimmingCharacters(in: .whitespaces).isEmpty ? store.summaries() : store.search(chatSearch)
    }

    /// Removes chats that have not been used for longer than the user keeps them.
    private func prune() {
        guard let store else { return }
        let removed = store.prune(olderThanDays: retentionDays, keeping: chatID)
        if removed > 0 { audit.record(action: "chat_prune", outcome: "ok", detail: "\(removed) removed") }
        refreshChats()
    }

    private func privacyChanged() {
        if isPrivate {
            saveTask?.cancel()
            store?.delete(chatID)
            lastSaved = []
            refreshChats()
            audit.record(action: "chat_private", outcome: "on")
        } else {
            saveNow()
            audit.record(action: "chat_private", outcome: "off")
        }
    }

    /// Clears the window for a chat that is not on disk yet.
    private func resetChat() {
        settingUp = true
        defer { settingUp = false }
        chatLocal = false
        conversation.clear()
        chatID = UUID()
        chatCreated = Date()
        chatPinned = false
        chatNamed = false
        chatTitle = nil
        lastSaved = []
        isPrivate = false
    }

    /// Opens a saved chat to read and carry on. Claude is given its earlier
    /// turns with the next question, as words; nothing in it can be clicked again.
    func openChat(_ id: UUID) {
        guard id != chatID, let store else { return }
        if isAnswering { stop() }
        saveNow()
        guard let saved = store.load(id) else {
            refreshChats()
            show(notice: "That chat is no longer saved.", seconds: 4)
            return
        }
        askTask?.cancel()
        askTask = nil
        claude?.endSession()
        settingUp = true
        defer { settingUp = false }
        chatLocal = false
        conversation = Conversation(restoring: saved)
        chatID = saved.id
        chatCreated = saved.created
        chatPinned = saved.pinned
        chatNamed = saved.named
        chatTitle = saved.title
        lastSaved = conversation.saved()
        isPrivate = false
        notice = nil
        saveTask?.cancel()
        openCount += 1
        audit.record(action: "chat_open", outcome: "ok")
    }

    func deleteChat(_ id: UUID) {
        guard let store else { return }
        if id == chatID {
            askTask?.cancel()
            askTask = nil
            claude?.endSession()
            saveTask?.cancel()
            resetChat()
        }
        store.delete(id)
        refreshChats()
        audit.record(action: "chat_delete", outcome: "ok")
    }

    func deleteAllChats() {
        guard let store else { return }
        askTask?.cancel()
        askTask = nil
        claude?.endSession()
        saveTask?.cancel()
        resetChat()
        let count = store.deleteAll()
        refreshChats()
        audit.record(action: "chat_delete", outcome: "ok", detail: "all, \(count)")
    }

    func renameChat(_ id: UUID, to title: String) {
        let tidy = ChatStore.tidyTitle(title)
        guard let store, !tidy.isEmpty else { return }
        if id == chatID {
            saveNow()
            chatNamed = true
            chatTitle = tidy
        }
        store.rename(id, to: tidy)
        refreshChats()
    }

    func setPinned(_ id: UUID, _ pinned: Bool) {
        guard let store else { return }
        if id == chatID {
            saveNow()
            chatPinned = pinned
        }
        store.setPinned(id, pinned)
        refreshChats()
    }

    // MARK: Memory

    /// Adds something to remember, in the user's own words. Returns false, with a notice, if it could not be kept.
    @discardableResult
    func remember(_ text: String) -> Bool {
        guard let memory else { return false }
        do {
            try memory.add(text)
            memoryChanged(by: "added")
            return true
        } catch {
            show(notice: error.localizedDescription, seconds: 7)
            return false
        }
    }

    func updateMemory(_ id: UUID, to text: String) {
        guard let memory else { return }
        do {
            try memory.update(id, to: text)
            memoryChanged(by: "changed")
        } catch {
            show(notice: error.localizedDescription, seconds: 7)
        }
    }

    func forget(_ id: UUID) {
        memory?.remove(id)
        memoryChanged(by: "removed")
    }

    /// Reads the list again from disk.
    func reloadMemory() {
        memoryFacts = memory?.facts() ?? []
    }

    func forgetEverything() {
        memory?.removeAll()
        memoryChanged(by: "cleared")
    }

    /// The list changed by the user's own hand. Claude is told the list when a
    /// session starts, so the session is ended; the next question starts one that has the new list.
    /// The list of tools Claude is told about has changed. It is read when a session starts, so the
    /// session is ended: at once if nothing is being answered, otherwise as soon as the answer is done.
    func toolsChanged() {
        if isAnswering { sessionStale = true } else { claude?.endSession() }
    }

    // MARK: Learning from chats

    /// Which chats have been learned from. Nil while drawing pictures or rehearsing, so nothing is learned then.
    var learnedChats: LearnedChats?
    /// How Claude is reached for learning from a chat. Nil if Claude is not set up.
    var learnWithClaude: ClaudeConfig?
    /// Finds remembered things by meaning and the notes a message names. Nil while drawing pictures or rehearsing.
    var memoryRecall: MemoryRecall?

    /// Reads a few finished chats and keeps what is worth remembering from the user's own words.
    /// Only with the vault chosen, never while answering, and a chat kept on this Mac is read only by the model on this Mac.
    func learnFromChats() {
        guard learnTask == nil, let learnedChats, let store, let memory, memory.isInVault, !isAnswering else { return }
        let now = Date()
        // A chat that failed lately is left for an hour, so it does not hold up the rest or cost a call every pass.
        learnFailures = learnFailures.filter { now.timeIntervalSince($0.value.last) < 86_400 }
        let ready = learnedChats.waiting(in: store, open: conversation.isEmpty ? nil : chatID, now: now)
            .filter { id in learnFailures[id].map { now.timeIntervalSince($0.last) >= 3_600 } ?? true }
        guard !ready.isEmpty else { return }
        learnTask = Task { [weak self] in
            var total = 0
            for id in ready.prefix(3) {
                guard let self, !Task.isCancelled, !self.isAnswering, let chat = store.load(id) else { break }
                // Reopened since it was picked: it is still going, so it waits for a later pass.
                if !self.conversation.isEmpty, self.chatID == id { continue }
                guard let transcript = MemoryLearning.transcript(of: chat) else { learnedChats.mark(id, upTo: chat.updated); continue }
                let existing = memory.facts()
                let instructions = MemoryLearning.instructions(existing: existing)
                var reply: String?
                do {
                    if MemoryLearning.keptOnThisMac(chat) {
                        if let backend = self.backend {
                            reply = try await Self.collect(backend.ask(instructions + "\n\n" + transcript, route: "local", web: false, personal: true))
                        }
                    } else if let config = self.learnWithClaude, !self.usageIsHigh, !self.isOffline {
                        // Learning leaves the plan for the user's own questions, and waits for a connection.
                        reply = try await ClaudeOneShot.ask(config, instructions: instructions, text: transcript)
                    }
                } catch {
                    reply = nil
                }
                // Stopped because the user asked something: nothing is kept from a half-read chat.
                if Task.isCancelled { break }
                guard let reply else { continue }
                guard let found = MemoryLearning.parse(reply) else { self.learningFailed(id); continue }
                let changes: [String]
                do { changes = try MemoryLearning.keep(found, from: chat.title, existing: existing, in: memory) } catch { self.learningFailed(id); continue }
                learnedChats.mark(id, upTo: chat.updated)
                self.learnFailures[id] = nil
                // How many, never what: what was learned is in the vault, where the user can see it.
                self.audit.record(action: "memory_learn", outcome: "ok", detail: "\(changes.count) changes")
                if let root = Vault.chosen() { Vault.logChanges(changes, root: root) }
                total += changes.count
            }
            // Stopped by a question: `stopLearning` has already let it go, and a newer pass may be running now.
            guard let self, !Task.isCancelled else { return }
            self.learnTask = nil
            guard total > 0 else { return }
            self.memoryFacts = memory.facts()
            self.show(notice: total == 1 ? "OMNIS learned 1 thing from your chats. See Memory." : "OMNIS learned \(total) things from your chats. See Memory.", seconds: 8)
            // A session already running keeps what it was told; the next one starts with what is new.
            if self.isAnswering { self.sessionStale = true } else { self.claude?.endSession() }
        }
    }

    private var learnTask: Task<Void, Never>?
    /// Chats that could not be learned from lately, with how often. After three tries a chat is let go.
    private var learnFailures: [UUID: (count: Int, last: Date)] = [:]

    private func learningFailed(_ id: UUID) {
        audit.record(action: "memory_learn", outcome: "failed")
        let count = (learnFailures[id]?.count ?? 0) + 1
        if count >= 3, let chat = store?.load(id) {
            learnedChats?.mark(id, upTo: chat.updated)
            learnFailures[id] = nil
        } else {
            learnFailures[id] = (count, Date())
        }
    }

    /// A question from the user comes first: learning in progress stops and picks up on a later pass.
    private func stopLearning() {
        learnTask?.cancel()
        learnTask = nil
    }

    private static func collect(_ stream: AsyncThrowingStream<AnswerEvent, Error>) async throws -> String {
        var text = ""
        for try await event in stream { if case .chunk(let piece) = event { text += piece } }
        return text
    }

    /// Keeps something that waits for approval, as private. Only the user's click here does this.
    func approveMemory(_ id: UUID) {
        do { try memory?.move(id, to: .personal) } catch { show(notice: error.localizedDescription, seconds: 5) }
        memoryChanged(by: "approved")
    }

    /// Has Claude group what is remembered into notes about one thing each, written into OMNIS/Proposed for
    /// the user to read in Obsidian. Private lines are never sent. Nothing else in the vault changes until Apply.
    func organiseMemory() {
        guard !organising, let memory, memory.isInVault, let root = Vault.configured() else {
            show(notice: "Organising needs your Obsidian vault. Choose it in the dashboard\u{2019}s System panel.", seconds: 5)
            return
        }
        guard let config = learnWithClaude, !isOffline else {
            show(notice: "Organising uses Claude, which is not available just now.", seconds: 5)
            return
        }
        let given = MemoryOrganiser.given(memory.facts())
        guard given.count >= 4 else {
            show(notice: "There is not enough remembered yet to organise.", seconds: 4)
            return
        }
        organising = true
        Task { [weak self] in
            var message: String
            do {
                let reply = try await ClaudeOneShot.ask(config, model: .sonnet, instructions: MemoryOrganiser.instructions(),
                                                        text: MemoryOrganiser.text(of: given), seconds: 300)
                if let proposals = MemoryOrganiser.parse(reply, facts: given), !proposals.isEmpty {
                    let count = try MemoryOrganiser.propose(proposals, root: root)
                    message = "\(count) notes proposed. Read them in Obsidian, in OMNIS/Proposed, then Apply or Discard here."
                    self?.audit.record(action: "memory_organise", outcome: "ok", detail: "\(count) proposed")
                } else {
                    message = "Claude did not propose any notes. Try again later."
                }
            } catch {
                message = "Organising did not finish: \(error.localizedDescription)"
            }
            guard let self else { return }
            self.organising = false
            self.proposedNotes = MemoryOrganiser.pending(root: root).count
            self.show(notice: message, seconds: 8)
        }
    }

    /// Moves the proposed notes into Projects, People and Topics. A note that exists only has a section added.
    func applyProposedNotes() {
        guard let root = Vault.configured() else { return }
        do {
            let changes = try MemoryOrganiser.apply(root: root)
            Vault.logChanges(changes, root: root)
            audit.record(action: "memory_organise", outcome: "applied", detail: "\(changes.count) notes")
            show(notice: "\(changes.count) notes are in your vault now. OMNIS finds each by its name.", seconds: 6)
            Task { await self.memoryRecall?.refresh() }
        } catch {
            show(notice: "Some notes could not be added: \(error.localizedDescription)", seconds: 6)
        }
        proposedNotes = MemoryOrganiser.pending(root: root).count
    }

    func discardProposedNotes() {
        guard let root = Vault.configured() else { return }
        MemoryOrganiser.discard(root: root)
        proposedNotes = 0
    }

    /// Opens the proposed notes in Obsidian.
    func openProposedNotes() {
        guard let root = Vault.configured(), let first = MemoryOrganiser.pending(root: root).first,
              let url = Vault.obsidianLink(for: first, root: root) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Marks a guess as right.
    func confirmMemory(_ id: UUID) {
        do { try memory?.move(id, to: memoryFacts.first { $0.id == id }?.place ?? .learned, origin: "stated") } catch { show(notice: error.localizedDescription, seconds: 5) }
        memoryChanged(by: "confirmed")
    }

    private func memoryChanged(by what: String) {
        memoryFacts = memory?.facts() ?? []
        proposedNotes = Vault.configured().map { MemoryOrganiser.pending(root: $0).count } ?? 0
        // What was remembered is never logged, only that the list changed.
        audit.record(action: "memory", outcome: what, detail: "\(memoryFacts.count) kept")
        if isAnswering { sessionStale = true } else { claude?.endSession() }
    }

    /// For the model on this Mac, which has no standing instructions of its own to add to:
    /// what is remembered goes ahead of the earlier turns, within what the backend accepts.
    /// What the model on this Mac is given at the start, within what its note holds.
    private func localMemoryLines() -> [String] {
        var kept: [String] = []
        var characters = 0
        for line in memory?.promptLines() ?? [] {
            characters += line.count + 3
            if characters > 1_000 { break }
            kept.append(line)
        }
        return kept
    }

    private func withMemory(_ history: [ChatTurn], lines: [String], notes: [Recalled.Note] = []) -> [ChatTurn] {
        guard !lines.isEmpty || !notes.isEmpty else { return history }
        var note = "Things you know about me. Lines marked as a guess are not confirmed:"
        for line in lines where note.count + line.count < 2_600 { note += "\n- \(line)" }
        // A note of mine that the question names, as background.
        for named in notes where note.count + named.text.count < 5_000 {
            note += "\n\nMy note \u{201C}\(named.title)\u{201D}:\n\(named.text)"
        }
        let pair = [ChatTurn(role: .user, content: note), ChatTurn(role: .assistant, content: "Understood. I will keep those in mind.")]
        var kept = Array(history.suffix(Conversation.maxHistoryMessages - 2))
        var characters = kept.reduce(pair[0].content.count + pair[1].content.count) { $0 + $1.content.count }
        while characters > Conversation.maxHistoryCharacters, kept.count >= 2 {
            characters -= kept[0].content.count + kept[1].content.count
            kept.removeFirst(2)
        }
        return pair + kept
    }

    /// One of the starting points offered in an empty chat.
    func ask(suggestion: String) {
        guard !isAnswering else { return }
        input = suggestion
        send()
    }

    var editorName: String { registry.editor.name }
    /// True when questions are answered by the model on this Mac, not by Claude.
    /// The names of the user's tool servers, for the dashboard.
    var toolServerNames: () -> [String] = { [] }

    /// What can leave this Mac right now, for the dashboard.
    var outboundSettings: Outbound.Settings {
        var settings = Outbound.Settings()
        settings.claudeSetUp = claude != nil
        settings.answeringOnThisMac = usesLocal
        settings.offline = isOffline
        settings.webSearch = webEnabled
        settings.spotifyConnected = spotify?.isConnected ?? false
        settings.gitHub = services.contains { $0.service == "github" }
        settings.weather = services.contains { $0.service == "weather" }
        settings.toolServers = toolServerNames()
        settings.chatGPT = chatGPT
        settings.codexInstalled = codex != nil
        return settings
    }

    var usesLocal: Bool { offGrid || chatLocal || claude == nil || (isOffline && answersOffline) }
    /// True while this Mac has no internet connection. Claude cannot be reached then.
    @Published private(set) var isOffline = false
    /// True when there is a model on this Mac to answer while the internet is away.
    var answersOffline: Bool { backend != nil }
    /// True when the model on this Mac is standing in for Claude only because the internet is away.
    var standsInForClaude: Bool { isOffline && answersOffline && claude != nil && !offGrid && !chatLocal }
    /// How answering on this Mac is named where there is room for a few words.
    var localLabel: String { isOffline && !offGrid ? "Offline \u{00B7} This Mac" : "This Mac" }
    var localHelp: String {
        isOffline && !offGrid
            ? "There is no internet connection, so questions are being answered by the model on this Mac. OMNIS goes back to Claude when the connection returns."
            : "Questions are being answered by the model on this Mac. Nothing is sent to Claude."
    }

    /// Told when the internet connection goes or comes back.
    func connectionChanged(offline: Bool) {
        guard offline != isOffline else { return }
        isOffline = offline
        audit.record(action: "connection", outcome: offline ? "offline" : "online")
        guard claude != nil, !offGrid else { return }
        if offline {
            show(notice: answersOffline
                 ? "No internet connection. OMNIS is answering on this Mac until it is back. Web search, mail and Spotify need the internet."
                 : "No internet connection, and no model is set up on this Mac, so questions cannot be answered until it is back.",
                 seconds: 12)
        } else {
            show(notice: "Back online. Questions go to Claude again.", seconds: 5)
        }
    }
    /// True when this chat cannot search the web: only on this Mac, where a
    /// file or the calendar in a chat keeps its contents out of searches.
    var webBlockedByFile: Bool { usesLocal && (conversation.hasPersonalData || !pendingAttachments.isEmpty) }
    /// "5h 8% · 7d 2%", shown while Claude is in use.
    /// For pictures drawn from made-up data: the user's own usage figures are not shown.
    func hideUsageForPicture() { usage = UsageWindows() }

    var usageLabel: String? { usesLocal ? nil : usage.label() }
    /// True when usage is within ten points of where ordinary chats stop.
    var usageIsHigh: Bool {
        let live = usage.current()
        return (live.fiveHour ?? 0) >= limits.fiveHour - 0.10 || (live.sevenDay ?? 0) >= limits.sevenDay - 0.10
    }
    var isAnswering: Bool { conversation.isAnswering }
    var canSend: Bool {
        let hasText = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || !pendingAttachments.isEmpty) && !isAnswering
    }

    // MARK: Lifecycle

    /// Called each time the window is shown. The conversation is kept.
    func prepareForOpen() {
        // A chat left with the window closed for a long time is over.
        if let hiddenAt, Date().timeIntervalSince(hiddenAt) >= Self.idleChatSeconds, !isAnswering, !conversation.isEmpty {
            newChat()
        }
        hiddenAt = nil
        reloadRegistry()
        openCount += 1
    }

    /// Reads the list of apps, projects and launchers again. Called whenever
    /// a window opens, so an edit to the registry is picked up.
    func reloadRegistry() {
        do {
            let config = try ConfigStore.loadOrCreate(at: OmnisPaths.registryFile)
            registry = try Registry.load(config: config)
            if let warning = registry.warnings.first { show(notice: warning, seconds: 6) }
        } catch {
            registry = Registry(entries: [], editor: RegistryConfig.standard.editor)
            show(notice: error.localizedDescription, seconds: 6)
        }
        refreshSuggestions()
    }

    /// Everything that can be launched, for the dashboard's tiles.
    var registryEntries: [RegistryEntry] { registry.entries }
    var currentRegistry: Registry { registry }

    /// What became of something asked from outside this window.
    enum Handled: Equatable {
        /// Something was opened, with no model involved.
        case opened(String)
        /// A typed command changed a setting.
        case command
        /// It was put to a model; the answer is the last message in the chat.
        case asked
        case nothing
    }

    /// A question typed on the dashboard. It is handled like one typed here:
    /// a clear request to open something is launched without asking a model,
    /// a typed command changes a setting, and anything else is asked. What is
    /// being typed in this window, and files waiting here, are left alone.
    @discardableResult
    func askFromDashboard(_ text: String) -> Handled {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAnswering else { return .nothing }
        if let name = openedProjectMode(for: trimmed) { return .opened("\(name) in project mode") }
        // By voice the rule is stricter: see `LaunchSuggestion.spoken`.
        let suggestion = LaunchSuggestion.suggest(for: trimmed, registry: registry)
        let entry = spokenStyle != nil ? LaunchSuggestion.spoken(trimmed, registry: registry)
            : suggestion.preselect ? suggestion.entries.first : nil
        if let entry {
            launch(entry, clearInput: false)
            return .opened(entry.name)
        } else if spokenStyle == nil, let command = SlashCommand.parse(trimmed) {
            apply(command)
            return .command
        }
        ask(trimmed, attachments: [], onThisMac: false)
        return .asked
    }

    /// A message that was spoken. It is answered like a typed one, with a note
    /// to Claude on how to word a reply that will be read aloud, and by the
    /// quick model unless more thought is asked for. Opening apps and typed
    /// commands work by voice too.
    func askSpoken(_ text: String, style: String) -> Handled {
        spokenStyle = style
        defer { spokenStyle = nil }
        // The list of apps and projects is normally read when a window opens. Voice may be used before any has.
        if registry.entries.isEmpty { reloadRegistry() }
        return askFromDashboard(text)
    }
    private var spokenStyle: String?

    /// Gets Claude ready before the first spoken question, so the answer is not kept waiting on it.
    func warmForVoice() {
        guard !usesLocal, !isAnswering else { return }
        let choice = ClaudeRouter.choose(text: "", model: modelChoice, effort: effortChoice, spoken: true)
        claude?.warm(model: choice.model, effort: choice.effort)
    }

    /// Called when the window is hidden. The conversation is kept for now.
    func windowHidden() {
        hiddenAt = Date()
    }

    /// Starts a new chat for a spoken conversation, leaving alone anything
    /// the user has typed or attached but not yet sent.
    func startFreshForVoice() {
        guard !isAnswering else { return }
        saveNow()
        claude?.endSession()
        resetChat()
    }

    /// Forgets the conversation and starts again.
    func newChat() {
        askTask?.cancel()
        askTask = nil
        saveNow()
        defer { learnFromChats() }
        claude?.endSession()
        resetChat()
        input = ""
        notice = nil
        pendingAttachments = []
        prune()
    }

    // MARK: Attachments

    /// Reads the chosen files and queues them for the next message. A file
    /// that cannot be read is reported and the rest are still attached.
    /// Reading happens off the main thread, so a large PDF does not freeze the window.
    func attach(urls: [URL]) {
        guard !urls.isEmpty else { return }
        show(notice: "Reading\u{2026}", seconds: 30)
        Task { [weak self] in
            for url in urls.prefix(AttachmentLoader.maxAttachments + 1) {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try AttachmentLoader.load(url) }
                }.value
                guard let self else { return }
                if self.notice == "Reading\u{2026}" { self.notice = nil }
                switch result {
                case .success(let attachments):
                    if !self.add(attachments) { return }
                case .failure(let error):
                    self.show(notice: error.localizedDescription, seconds: 6)
                }
            }
        }
    }

    func attachImage(data: Data, name: String) {
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try AttachmentLoader.image(from: data, name: name) }
            }.value
            switch result {
            case .success(let attachment): _ = self?.add([attachment])
            case .failure(let error): self?.show(notice: error.localizedDescription, seconds: 6)
            }
        }
    }

    /// Queues what fits within the limits and says what did not. Returns
    /// false once the message is full.
    @discardableResult
    private func add(_ attachments: [Attachment]) -> Bool {
        let outcome = AttachmentLimits.fit(attachments, alongside: pendingAttachments)
        pendingAttachments.append(contentsOf: outcome.accepted)
        if let note = outcome.note { show(notice: note, seconds: 7) }
        return !outcome.full
    }

    func removeAttachment(_ id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    /// The "+" button: choose files to attach.
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .pdf, .text, .sourceCode, .json, .xml, .yaml]
        panel.message = "Choose images, PDFs or text files. They are read on this Mac and are not sent to Claude."
        panel.prompt = "Attach"
        panel.level = .modalPanel  // above the chat window, which floats
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        attach(urls: panel.urls)
    }

    /// Command-V: if the clipboard holds a picture or files, attach them.
    /// Returns false for ordinary text, so that pastes as usual.
    func attachFromPasteboard() -> Bool {
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            attach(urls: urls)
            return true
        }
        // Text on the clipboard pastes as text. The exception is a lone web
        // address, which is what a browser adds when you copy a picture.
        if let string = pasteboard.string(forType: .string) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let loneAddress = !trimmed.contains(where: \.isWhitespace)
                && (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"))
            guard loneAddress else { return false }
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type) {
                attachImage(data: data, name: "Pasted image")
                return true
            }
        }
        return false
    }

    // MARK: Typing

    private func refreshSuggestions() {
        let suggestion = LaunchSuggestion.suggest(for: input, registry: registry)
        suggestions = suggestion.entries
        selectedSuggestion = suggestion.preselect ? 0 : nil
    }

    /// Up moves into the suggestions; down past the last one goes back to "send as a message".
    func moveSelection(by delta: Int) {
        guard !suggestions.isEmpty else { return }
        switch (selectedSuggestion, delta) {
        case (nil, let step) where step < 0: selectedSuggestion = suggestions.count - 1
        case (nil, _): break
        case (let current?, let step):
            let next = current + step
            selectedSuggestion = next < 0 ? 0 : (next >= suggestions.count ? nil : next)
        }
    }

    /// Enter: launch the selected suggestion, or send the text.
    /// The card that Return has been pressed on once. A second press confirms it.
    @Published private(set) var armedCard: Conversation.WaitingCard?
    private var armedTimer: Task<Void, Never>?

    /// What to say under the box about confirming with Return, if a card is waiting and nothing is typed.
    var returnHint: String? {
        guard input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let card = conversation.cardToConfirm else { return nil }
        return armedCard == card ? "Press Return again to confirm: \(card.heading)" : "Press Return twice to confirm: \(card.heading)"
    }

    /// Return with nothing typed and a card waiting: the first press arms it, the second confirms it.
    /// Returns true if the press was used for that.
    private func confirmFromKeyboard() -> Bool {
        guard input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let card = conversation.cardToConfirm else {
            armedCard = nil
            return false
        }
        armedTimer?.cancel()
        guard armedCard == card else {
            armedCard = card
            // Two presses close together, not one now and one much later by accident.
            armedTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                self?.armedCard = nil
            }
            return true
        }
        armedCard = nil
        audit.record(action: "card_confirm", outcome: "by keyboard")
        switch card.kind {
        case .search: answerSearchAsk(true)
        case .event: if let id = card.id { confirm(id) }
        case .action: if let id = card.id { confirmAction(id) }
        case .project: if let id = card.id { confirmProject(id) }
        }
        return true
    }

    func submit() {
        if confirmFromKeyboard() { return }
        if let index = selectedSuggestion, suggestions.indices.contains(index) {
            launch(suggestions[index])
        } else {
            send()
        }
    }

    // MARK: Launching

    func launch(_ entry: RegistryEntry, clearInput: Bool = true) {
        let executor = Executor(registry: registry, performer: performer)
        let audit = self.audit
        if clearInput { input = "" }
        Task { [weak self] in
            do {
                try await executor.launch(entryID: entry.id)
                audit.record(action: "launch", kind: entry.kind.rawValue, target: entry.name, outcome: "ok")
                self?.show(notice: "Opened \(entry.name)", seconds: 2.5)
            } catch {
                audit.record(action: "launch", kind: entry.kind.rawValue, target: entry.name,
                             outcome: "error", detail: error.localizedDescription)
                self?.show(notice: "\(entry.name): \(error.localizedDescription)", seconds: 8)
            }
        }
    }

    private func show(notice text: String, seconds: Double) {
        notice = text
        announce(text)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.notice == text { self?.notice = nil }
        }
    }

    // MARK: Asking

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments
        guard !text.isEmpty || !attachments.isEmpty, !isAnswering else { return }

        // "Continue VoyagerAI in project mode" opens it there, with no model involved.
        if attachments.isEmpty, openedProjectMode(for: text) != nil {
            input = ""
            return
        }
        // A typed command such as "/effort high" changes a setting and is not sent to a model.
        if attachments.isEmpty, let command = SlashCommand.parse(text) {
            input = ""
            apply(command)
            return
        }
        input = ""
        pendingAttachments = []
        ask(text, attachments: attachments, onThisMac: false)
    }

    private func apply(_ command: SlashCommand) {
        switch command {
        case .model(let choice):
            modelChoice = choice
            show(notice: "Model: \(choice.title)", seconds: 3)
        case .effort(let choice):
            effortChoice = choice
            show(notice: "Effort: \(choice.title)", seconds: 3)
        case .local(let on):
            offGrid = on
            if !on { chatLocal = false }
            show(notice: on ? "Off the grid: questions are answered on this Mac." : "Back to Claude.", seconds: 4)
        case .chatGPT(let on):
            if on, codex == nil {
                show(notice: ChatGPTError.notInstalled.localizedDescription, seconds: 6)
            } else if on, usesLocal {
                show(notice: "Answers are kept on this Mac just now. Type /local off first, then /chatgpt on.", seconds: 6)
            } else {
                chatGPT = on
                show(notice: on ? "Answers now come from ChatGPT, with no OMNIS tools or memory. /chatgpt off goes back to Claude." : "Back to Claude.", seconds: 5)
            }
        case .chatGPTModel(let slug):
            let known = chatGPTModels
            if codex == nil {
                show(notice: ChatGPTError.notInstalled.localizedDescription, seconds: 6)
            } else if usesLocal {
                show(notice: "Answers are kept on this Mac just now. Type /local off first.", seconds: 6)
            } else if !known.isEmpty, !known.contains(where: { $0.slug == slug }) {
                show(notice: "ChatGPT models: " + known.map(\.slug).joined(separator: ", "), seconds: 8)
            } else {
                chatGPTModel = slug
                chatGPT = true
                show(notice: "Answers now come from \(chatGPTTitle). /chatgpt off goes back to Claude.", seconds: 5)
            }
        case .spotifyHelp:
            show(notice: spotify?.isConnected == true ? "Spotify is connected. /spotify reconnect signs in again; /spotify off disconnects it."
                 : "To connect Spotify: make an app at developer.spotify.com/dashboard with the redirect \(SpotifyAuth.redirect), then type /spotify and its client ID.",
                 seconds: 25)
        case .spotifyOff:
            spotify?.disconnect()
            audit.record(action: "spotify_connect", outcome: "disconnected")
            show(notice: "Spotify is disconnected from OMNIS.", seconds: 4)
        case .spotifyReconnect:
            guard let saved = spotify?.savedClientID else {
                show(notice: "Spotify has not been connected yet. Type /spotify for the steps.", seconds: 6)
                return
            }
            apply(.spotifyConnect(saved))
        case .spotifyConnect(let clientID):
            guard let spotify else {
                show(notice: "The Spotify app is not installed on this Mac.", seconds: 5)
                return
            }
            show(notice: "Finish signing in to Spotify in your browser\u{2026}", seconds: 180)
            let audit = self.audit
            Task { [weak self] in
                do {
                    try await spotify.connect(clientID: clientID) { url in
                        Task { @MainActor in NSWorkspace.shared.open(url) }
                    }
                    audit.record(action: "spotify_connect", outcome: "ok")
                    self?.show(notice: "Spotify is connected. Ask for a song or a playlist.", seconds: 6)
                } catch {
                    audit.record(action: "spotify_connect", outcome: "error", detail: error.localizedDescription)
                    self?.show(notice: "Spotify was not connected: \(error.localizedDescription).", seconds: 10)
                }
            }
        case .mailForget:
            MailTools.forgetAccount()
            audit.record(action: "mail_account", outcome: "forgotten")
            show(notice: "OMNIS has forgotten which email account to read. It will choose again next time you ask about email.", seconds: 6)
        case .remember(let text):
            if remember(text) { show(notice: "Remembered: \(MemoryStore.tidy(text))", seconds: 5) }
        case .memoryHelp:
            let count = memoryFacts.count
            show(notice: "OMNIS is remembering \(count == 1 ? "1 thing" : "\(count) things"). See and change them under Memory in the dashboard\u{2019}s Chat view, or type /remember and something to keep.", seconds: 10)
        case .mailHelp:
            show(notice: "OMNIS reads the inbox of the one account switched on in Mail when you first ask. /mail forget makes it choose again.", seconds: 10)
        case .unknown(let help):
            show(notice: help, seconds: 8)
        }
    }

    /// Answers again on this Mac, after Claude could not be used. The rest of this chat stays here.
    func answerLocally(_ answerID: UUID) {
        guard !isAnswering, let index = conversation.messages.firstIndex(where: { $0.id == answerID }), index > 0 else { return }
        let question = conversation.messages[index - 1]
        guard question.role == .user else { return }
        chatLocal = true
        conversation.update(answerID) { $0.offersLocal = false }
        ask(question.text, attachments: question.attachments, onThisMac: true)
    }

    private func ask(_ text: String, attachments: [Attachment], onThisMac: Bool) {
        stopLearning()
        // A chat being used elsewhere, in the dashboard or by voice, is not one that has been left alone.
        if hiddenAt != nil { hiddenAt = Date() }
        // The typed prefixes still work for one message.
        let options = RoutePrefix.split(text)
        let local = onThisMac || usesLocal || options.route == "local"
        if local, options.route == "claude" {
            show(notice: claude == nil ? "Claude Code was not found, so this is answered on this Mac."
                 : standsInForClaude ? "There is no internet connection, so this is answered on this Mac."
                 : "This is being answered on this Mac. Type /local off to use Claude.", seconds: 6)
        }
        if !attachments.isEmpty {
            let images = attachments.filter { $0.kind == .image }.count
            audit.record(action: "attach", outcome: "ok",
                         detail: "\(images) image, \(attachments.count - images) document")
        }
        // The model may prepare a calendar change only when your own message asks for one.
        // Deleting is held to a stricter rule; see `Conversation.offer`.
        let offer = calendarWriter == nil ? ChangeOffer()
            : conversation.offer(for: options.text, hasAttachments: !attachments.isEmpty)
        let history = conversation.history()
        let answerID = conversation.begin(question: text, attachments: attachments)

        func fail(_ reason: String, log: String, offerLocal: Bool = false) {
            conversation.update(answerID) { $0.state = .failed(reason); $0.offersLocal = offerLocal }
            self.audit.record(action: "ask", outcome: "error", detail: log)
            announce("Problem: \(reason)")
        }

        // What the Mac was using before the question, then a mark to measure the answer from.
        let rest = local ? restMark.flatMap { energyMeter?.used(since: $0) } : nil
        let energyStart = local ? energyMeter?.mark() : nil
        // Set again when an answer finishes. One that is stopped or fails leaves no resting figure,
        // so its own work is never mistaken for the Mac at rest.
        restMark = nil
        let stream: AsyncThrowingStream<AnswerEvent, Error>
        if chatGPT, !local {
            // ChatGPT gets the question, the earlier turns and the attached files: no tools and no memory.
            guard let codex else {
                fail(ChatGPTError.notInstalled.localizedDescription, log: "codex not installed")
                return
            }
            if isOffline {
                fail("There is no internet connection, so ChatGPT cannot answer.", log: "chatgpt offline")
                return
            }
            // The whole chat goes to OpenAI: not one that already holds the calendar, a file, an email or the like.
            if conversation.hasPersonalData || conversation.holdsOthersWords {
                fail("This chat holds personal information or someone else\u{2019}s words, so it is not sent to ChatGPT. Ask in a new chat.",
                     log: "chatgpt refused personal chat")
                return
            }
            stream = ChatGPT.ask(codex: codex, question: options.text, history: history, attachments: attachments, spokenStyle: spokenStyle,
                                 model: chatGPTModel, effort: effortChoice == .auto ? nil : effortChoice.rawValue)
        } else if local {
            guard let backend else {
                fail("The model on this Mac is not set up, so questions cannot be answered here yet.", log: "backend not configured")
                return
            }
            // On this Mac, a chat that holds a file or the calendar does not
            // search the web, so none of it can end up in a search.
            let given = localMemoryLines()
            let recall = memoryRecall
            let words = memory?.recall(for: options.text, skipping: Set(given)) ?? (lines: [], personal: false)
            let alreadyPersonal = conversation.hasPersonalData || PersonalIntent.mentionsCalendar(options.text)
            // With no connection there is nothing to search.
            let webAllowed = webEnabled && options.web && !conversation.hasPersonalData && !isOffline
            conversation.keepLocal()
            // A spoken question carries the same note on how to word a spoken reply as Claude is given.
            let asked = spokenStyle.map { options.text + "\n\n" + $0 } ?? options.text
            let question = options.text
            let changes = offer.changes, deletes = offer.deletes
            let earlier = history
            // What memory adds is looked up first, by meaning when it can be; then the question goes.
            stream = AsyncThrowingStream { continuation in
                let work = Task { @MainActor [weak self] in
                    let found = await recall?.recall(for: question, skipping: Set(given))
                        ?? Recalled(lines: words.lines, personal: words.personal)
                    guard let self, !Task.isCancelled else { return continuation.finish() }
                    // A private remembered thing counts as personal, like a file or the calendar.
                    let personal = alreadyPersonal || found.personal
                    let inner = backend.ask(asked, route: "local", web: webAllowed && !found.sensitive,
                                            history: self.withMemory(earlier, lines: given + found.lines, notes: found.notes),
                                            attachments: attachments, personal: personal, calendar: true,
                                            calendarWrite: changes, deletes: deletes)
                    do {
                        for try await event in inner { continuation.yield(event) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in work.cancel() }
            }
        } else {
            guard let claude else { return }
            // Ordinary chats leave part of the Claude plan for your own work.
            if let hit = limits.hit(by: usage) {
                fail(hit.message, log: "claude usage limit", offerLocal: backend != nil)
                return
            }
            let choice = ClaudeRouter.choose(text: options.text,
                                             model: modelChoice, effort: effortChoice, spoken: spokenStyle != nil)
            var request = ClaudeRequest(
                text: options.text, history: history, attachments: attachments, model: choice.model, effort: choice.effort,
                reason: choice.reason, web: webEnabled && options.web,
                access: CalendarToolAccess(calendar: true, write: offer.changes, deletes: offer.deletes)
            )
            // A new project may be prepared only when your own message asks for one.
            // Deleting through any service needs your own message to have asked for it.
            request.toolAccess = conversation.serviceAccess(for: options.text)
            // Once the chat holds something personal, a search outside is asked about first, once.
            request.sensitive = conversation.hasPersonalData
            request.spokenStyle = spokenStyle
            request.searchConsent = conversation.searchConsent
            request.allowProject = projectSetup != nil && attachments.isEmpty && conversation.offersProject(for: options.text)
            stream = claude.ask(request)
        }

        let audit = self.audit
        let backend = self.backend
        askTask = Task { [weak self] in
            do {
                for try await event in stream {
                    guard !Task.isCancelled, let self else { return }
                    switch event {
                    case .chunk(let piece):
                        self.conversation.update(answerID) { $0.text += piece }
                    case .searching(let query):
                        self.conversation.update(answerID) { $0.searching = true; $0.searchQueries.append(query) }
                        self.announce("Searching the web")
                    case .sources(let results):
                        self.conversation.update(answerID) { $0.searching = false; $0.sources = results }
                        // Counts only. The search terms are never logged.
                        audit.record(action: "web_search", outcome: "ok", detail: "\(results.count) results")
                    case .searchFailed(let why):
                        self.conversation.update(answerID) { $0.searching = false; $0.searchProblem = why }
                        audit.record(action: "web_search", outcome: "error", detail: why)
                    case .searchConsentNeeded(let query):
                        self.conversation.update(answerID) { $0.searchAsk = SearchAsk(query: query) }
                        self.announce("OMNIS is asking whether this chat may search the web")
                    case .toolConsentNeeded(let ask):
                        self.conversation.update(answerID) { $0.searchAsk = SearchAsk(query: ask.sends, tool: ask) }
                        self.announce("OMNIS is asking whether it may use \(ask.source)")
                    case .searchConsentLapsed:
                        self.conversation.lapseSearchAsk()
                    case .readingCalendar:
                        self.conversation.update(answerID) { $0.readingCalendar = true }
                        self.announce("Checking your calendar")
                    case .calendarRead(let summary, let events):
                        // From here the chat holds calendar information.
                        self.conversation.markPersonal()
                        let note = events < 0 ? summary : "\(summary): \(events == 1 ? "1 event" : "\(events) events")"
                        self.conversation.update(answerID) { $0.readingCalendar = false; $0.calendarNotes.append(note) }
                        // Counts only. No event's title, time or place is logged.
                        audit.record(action: "calendar_read", outcome: "ok", detail: events < 0 ? "details" : "\(events) events")
                    case .calendarFailed(let why):
                        self.conversation.update(answerID) { $0.readingCalendar = false; $0.calendarProblem = why }
                        audit.record(action: "calendar_read", outcome: "error", detail: why)
                    case .changeProposed(let change):
                        // Shown as a preview only. It is carried out in `confirm`,
                        // which nothing but the user's click calls.
                        let proposal = EventProposal(change: change)
                        self.conversation.add(proposal, to: answerID)
                        // The kind of change only. No title, time, place or name.
                        audit.record(action: "calendar_propose", outcome: "ok", detail: change.kind)
                        self.announce("\(change.heading) ready to check")
                        if case .create(let draft) = change, draft.calendarName == nil {
                            self.fillCalendarName(for: proposal.id)
                        }
                    case .actionProposed(let action):
                        // A preview only. It is carried out in `confirmAction`, on the user's click.
                        self.conversation.add(action, to: answerID)
                        audit.record(action: "\(action.service)_propose", outcome: "ok", detail: action.kind)
                        self.announce("\(action.heading) ready to check")
                    case .serviceNote(let note):
                        self.conversation.update(answerID) { if !$0.serviceNotes.contains(note) { $0.serviceNotes.append(note) } }
                        audit.record(action: "service", outcome: "ok", detail: note)
                    case .projectProposed(let plan):
                        // A preview only. It is set up in `confirmProject`, on the user's click.
                        self.conversation.add(ProjectProposal(plan: plan), to: answerID)
                        audit.record(action: "project_propose", outcome: "ok")
                        self.announce("New project ready to check")
                    case .eventRefused(let why):
                        self.conversation.update(answerID) { $0.proposalProblem = why }
                        // The reason can name a calendar, so it is not logged.
                        audit.record(action: "calendar_propose", outcome: "refused")
                    case .finished(let model, let details):
                        // Only for an answer written on this Mac: what a data centre used cannot be read from here.
                        var joules: Double?
                        if details.route == "local", let energyStart, let used = self.energyMeter?.used(since: energyStart) {
                            let cost = AnswerEnergy.joules(answer: used, rest: rest)
                            joules = cost
                            self.energyLedger?.add(joules: cost)
                        }
                        self.restMark = self.energyMeter?.mark()
                        self.conversation.update(answerID) {
                            $0.state = .done
                            $0.searching = false
                            $0.readingCalendar = false
                            $0.sourceLine = Self.sourceLabel(model: model, details: details, joules: joules)
                        }
                        audit.record(action: "ask", outcome: "ok", detail: Self.auditDetail(model: model, details: details))
                        self.announce("Answer ready")
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                // The local service's own error output helps explain a failed start.
                // It is written by the service, not copied from what was typed.
                let extra = local ? backend?.lastDiagnostic : nil
                audit.record(action: "ask", outcome: "error",
                             detail: [error.localizedDescription, extra].compactMap { $0 }.joined(separator: " | "))
                // If Claude cannot be used, the model on this Mac is offered.
                let offerLocal = !local && backend != nil && error is ClaudeError && (error as? ClaudeError) != .busy
                self?.conversation.lapseSearchAsk()
                self?.conversation.update(answerID) {
                    $0.state = .failed(error.localizedDescription)
                    $0.searching = false
                    $0.readingCalendar = false
                    $0.offersLocal = offerLocal
                }
                self?.announce("Problem: \(error.localizedDescription)")
            }
        }
    }

    /// The user's answer to "may this chat search the web?". It holds for the
    /// rest of the chat, and an answer that was waiting for it carries on.
    /// `byVoice` is true for a spoken yes or no. That may settle the question about searching, and nothing else.
    func answerSearchAsk(_ allowed: Bool, byVoice: Bool = false) {
        guard let waiting = conversation.messages.last(where: { $0.searchAsk?.state == .waiting })?.searchAsk else { return }
        // About one use of one tool: nothing is decided for the rest of the chat, and only a click on its card answers it.
        if let tool = waiting.tool {
            guard !byVoice else { return }
            conversation.settleToolAsk(allowed: allowed)
            claude?.answerToolAsk(allowed, id: tool.id)
            audit.record(action: "tool_consent", outcome: allowed ? "allowed" : "declined", detail: "for one use")
            return
        }
        conversation.settleSearch(allowed: allowed)
        claude?.answerSearchConsent(allowed)
        audit.record(action: "search_consent", outcome: allowed ? "allowed" : "declined", detail: "for the rest of the chat")
    }

    /// Stops the answer being written. What arrived so far is kept.
    func stop() {
        guard let last = conversation.messages.last, last.state == .streaming else { return }
        askTask?.cancel()
        askTask = nil
        conversation.lapseSearchAsk()
        conversation.update(last.id) { $0.state = .stopped; $0.searching = false; $0.readingCalendar = false }
        audit.record(action: "ask", outcome: "stopped")
    }

    // MARK: Calendar events

    /// Carries out a previewed change to the calendar. Called only by the
    /// user's click on that preview. It works once per preview, and only
    /// while the preview is waiting or after a failed try.
    func confirm(_ proposalID: UUID) {
        guard let calendarWriter, let change = conversation.beginSaving(proposalID) else { return }
        let audit = self.audit
        Task { [weak self] in
            do {
                let result = try await calendarWriter.apply(change)
                // The kind of change and the outcome only.
                audit.record(action: "calendar_change", outcome: "ok", detail: change.kind)
                self?.conversation.updateProposal(proposalID) { $0.state = .done(result) }
                self?.announce(result)
            } catch {
                // A fixed word for the reason: the full text can name a calendar.
                audit.record(action: "calendar_change", outcome: "error",
                             detail: "\(change.kind): \((error as? CalendarError)?.code ?? "error")")
                self?.conversation.updateProposal(proposalID) { $0.state = .failed(error.localizedDescription) }
                self?.announce("The calendar was not changed")
            }
        }
    }

    // MARK: Changes from other services

    /// Carries out a previewed change from a service. Called only by the
    /// user's click on that preview, once.
    func confirmAction(_ id: UUID) {
        guard let action = conversation.beginAction(id), let provider = services.first(where: { $0.service == action.service }) else { return }
        let audit = self.audit
        Task { [weak self] in
            do {
                let result = try await provider.perform(action)
                // The kind of change and the outcome only.
                audit.record(action: "\(action.service)_change", outcome: "ok", detail: action.kind)
                self?.conversation.updateAction(id) { $0.state = .done(result) }
                // Remembered or forgotten on the user's click: Claude's next session is given the new list.
                if action.service == "memory" { self?.memoryChanged(by: action.kind) }
                self?.announce(result)
            } catch {
                audit.record(action: "\(action.service)_change", outcome: "error", detail: action.kind)
                self?.conversation.updateAction(id) { $0.state = .failed(error.localizedDescription) }
                self?.announce("Nothing was changed")
            }
        }
    }

    func declineAction(_ id: UUID) {
        guard let action = conversation.action(id), conversation.declineAction(id) else { return }
        audit.record(action: "\(action.service)_change", outcome: "declined", detail: action.kind)
    }

    // MARK: New projects

    /// Sets up a previewed project: folder, git, GitHub repository, editor.
    /// Called only by the user's click on that preview, and only once.
    func confirmProject(_ proposalID: UUID) {
        guard let projectSetup, let plan = conversation.beginProject(proposalID) else { return }
        let audit = self.audit
        Task { [weak self] in
            do {
                try await projectSetup.perform(plan) { step in
                    Task { @MainActor in self?.conversation.updateProject(proposalID) { $0.progress = step } }
                }
                // The name of the project is the user's own and is recorded like any launch target.
                audit.record(action: "project_create", target: plan.name, outcome: "ok", detail: plan.visibility.rawValue)
                guard let self else { return }
                self.reloadRegistry()
                var result = "Created \(plan.repository) and pushed the first commit"
                if let entry = self.registry.entries.first(where: { $0.kind == .project && $0.url.standardizedFileURL == plan.folder.standardizedFileURL }) {
                    self.launch(entry, clearInput: false)
                    result += ". Opening it in \(self.registry.editor.name)"
                }
                self.conversation.updateProject(proposalID) { $0.state = .done(result); $0.progress = nil }
                self.announce("Project created")
            } catch {
                audit.record(action: "project_create", target: plan.name, outcome: "error", detail: error.localizedDescription)
                self?.conversation.updateProject(proposalID) { $0.state = .failed(error.localizedDescription); $0.progress = nil }
                self?.announce("The project was not fully set up")
            }
        }
    }

    func declineProject(_ proposalID: UUID) {
        guard conversation.declineProject(proposalID) else { return }
        audit.record(action: "project_create", outcome: "declined")
    }

    /// The user chose not to add a previewed event.
    func decline(_ proposalID: UUID) {
        guard conversation.declineProposal(proposalID) else { return }
        audit.record(action: "calendar_change", outcome: "declined")
    }

    /// Looks up which calendar the event would go into, to show on the preview.
    private func fillCalendarName(for proposalID: UUID) {
        guard let calendarWriter else { return }
        Task { [weak self] in
            guard let name = try? await calendarWriter.defaultCalendarName() else { return }
            self?.conversation.updateProposal(proposalID) { $0.calendarName = name }
        }
    }

    /// Opens a search source in the browser. Only ordinary web pages, and
    /// only ones that are listed under an answer in this conversation.
    func open(_ source: SearchResult) {
        guard conversation.messages.contains(where: { $0.sources.contains(source) }),
              source.url.scheme?.lowercased() == "https" else { return }
        NSWorkspace.shared.open(source.url)
        audit.record(action: "open_source", target: source.host, outcome: "ok")
    }

    /// Speaks a change aloud for VoiceOver users.
    private func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }

    // MARK: Labels

    /// The "which model answered" line under an answer.
    static func sourceLabel(model: String?, details: AnswerDetails, joules: Double? = nil) -> String? {
        guard let model else { return nil }
        var parts: [String] = []
        switch details.route {
        case "local":
            parts.append("\(model), on this Mac")
        case "chatgpt":
            parts.append(model == ChatGPT.model ? "ChatGPT, through Codex" : "ChatGPT \(model), through Codex")
        case "claude":
            parts.append(Self.claudeName(model))
            if let effort = details.effort { parts.append("\(effort) effort") }
        default:
            return model == "mock" ? "Mock reply, no model used" : "Answered by \(model)"
        }
        if (details.searches ?? 0) > 0 { parts.append("searched the web") }
        if (details.calendarReads ?? 0) > 0 { parts.append("read your calendar") }
        if let total = details.totalMilliseconds {
            parts.append(String(format: "%.1f s", Double(total) / 1000))
        }
        // "About": the chip's counters are the whole Mac's, so this is the answer's estimated share.
        if let joules { parts.append("about " + ChipEnergy.label(joules: joules)) }
        return parts.joined(separator: " \u{00B7} ")
    }

    static func claudeName(_ model: String) -> String {
        switch model {
        case "claude-haiku-5-5": return "Claude Haiku 5.5"
        case "claude-sonnet-5-5": return "Claude Sonnet 5.5"
        case "claude-opus-5-5": return "Claude Opus 5.5"
        case "claude-fable-5-2": return "Claude Fable 5.2"
        default: return model
        }
    }

    /// Numbers only: which model, which route, how long, how many tokens.
    static func auditDetail(model: String?, details: AnswerDetails) -> String {
        var parts = ["model \(model ?? "unknown")"]
        if let route = details.route { parts.append("route \(route)") }
        if let reason = details.reason { parts.append("why: \(reason)") }
        if let effort = details.effort { parts.append("effort \(effort)") }
        if let input = details.inputTokens { parts.append("in \(input) tokens") }
        if let output = details.outputTokens { parts.append("out \(output) tokens") }
        if let load = details.loadMilliseconds { parts.append("load \(load) ms") }
        if let total = details.totalMilliseconds { parts.append("total \(total) ms") }
        if let searches = details.searches, searches > 0 { parts.append("web searches \(searches)") }
        if let reads = details.calendarReads, reads > 0 { parts.append("calendar reads \(reads)") }
        return parts.joined(separator: ", ")
    }
}
