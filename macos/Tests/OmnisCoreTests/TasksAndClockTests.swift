import Foundation
import Testing
@testable import OmnisCore

@Suite struct TaskStoreTests {
    private func store(_ clock: Clock = Clock()) -> (TaskStore, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-tasks-\(UUID().uuidString).json")
        return (TaskStore(file: file, now: { clock.now }), file)
    }

    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    @Test func tasksAreAddedTidiedAndKeptOnDisk() {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(store.add("  Finish the\nlab report  "))
        #expect(!store.add("   "))
        #expect(store.add(String(repeating: "x", count: 500)))
        let tasks = store.tasks()
        #expect(tasks.map(\.text).first == "Finish the lab report")
        #expect(tasks[1].text.count == TaskStore.maxCharacters)
        #expect(TaskStore(file: file).tasks().count == 2)
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test func highlightedComeFirstAndFinishedLast() {
        let clock = Clock()
        let (store, file) = store(clock)
        defer { try? FileManager.default.removeItem(at: file) }
        for name in ["one", "two", "three"] { store.add(name); clock.now += 1 }
        let ids = Dictionary(uniqueKeysWithValues: store.tasks().map { ($0.text, $0.id) })
        store.toggleHighlight(ids["three"]!)
        store.toggleDone(ids["one"]!)
        #expect(store.tasks().map(\.text) == ["three", "two", "one"])
        store.toggleHighlight(ids["three"]!)
        store.toggleDone(ids["one"]!)
        #expect(store.tasks().map(\.text) == ["one", "two", "three"])
        store.remove(ids["two"]!)
        #expect(store.tasks().map(\.text) == ["one", "three"])
    }

    @Test func aFinishedTaskIsClearedAwayAfterADay() {
        let clock = Clock()
        let (store, file) = store(clock)
        defer { try? FileManager.default.removeItem(at: file) }
        store.add("old"); store.add("open")
        store.toggleDone(store.tasks().first { $0.text == "old" }!.id)
        clock.now += TaskStore.keepDone - 10
        #expect(store.tasks().count == 2)
        clock.now += 20
        #expect(store.tasks().map(\.text) == ["open"])
    }

    @Test func aFileThatCannotBeReadIsPutAsideNotWrittenOver() throws {
        let (store, file) = store()
        let aside = file.deletingPathExtension().appendingPathExtension("unreadable.json")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: aside) }
        try "[{\"text\": \"precious\", broken".write(to: file, atomically: true, encoding: .utf8)
        #expect(store.tasks().isEmpty)
        store.add("new")
        #expect(try String(contentsOf: aside, encoding: .utf8).contains("precious"))
        #expect(store.tasks().map(\.text) == ["new"])
    }

    @Test func aPastedListBecomesOneTaskALine() {
        let pasted = """
        - [ ] Complete the lab Project
        - [x] Accept the offer

        * Buy a tree, and LED lights
        2) Factory reset old MacBook
        \u{2022} Explore Ruview
        plain line
        - [ ]
        """
        let parsed = TaskStore.parse(pasted)
        #expect(parsed.map(\.text) == ["Complete the lab Project", "Accept the offer", "Buy a tree, and LED lights",
                                       "Factory reset old MacBook", "Explore Ruview", "plain line"])
        #expect(parsed.map(\.done) == [false, true, false, false, false, false])
        #expect(TaskStore.parse("milk, eggs , bread").map(\.text) == ["milk", "eggs", "bread"])
        #expect(TaskStore.parse("Talk to Sam, then Matthew").map(\.text) == ["Talk to Sam, then Matthew"])
        #expect(TaskStore.parse("  \n \n").isEmpty)
    }

    @Test func pastingKeepsItsOrderAndDoesNotAddTwice() {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(store.addAll("- [ ] one\n- [ ] two\n- [ ] three") == (3, 0))
        #expect(store.tasks().map(\.text) == ["one", "two", "three"])
        #expect(store.addAll("TWO\nfour") == (1, 0))
        #expect(store.tasks().map(\.text) == ["one", "two", "three", "four"])
        let many = (0..<TaskStore.maxTasks).map { "task \($0)" }.joined(separator: "\n")
        #expect(store.addAll(many) == (TaskStore.maxTasks - 4, 4))
    }

    @Test func aTaskCanBeAddedWithAPriorityAndAStar() {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(store.addAll("call the bank", priority: .high, highlighted: true) == (1, 0))
        // A priority written with the task wins; a task pasted as finished is not starred.
        #expect(store.addAll("low: tidy desk\n- [x] old thing\nplain", priority: .critical, highlighted: true) == (3, 0))
        let all = Dictionary(uniqueKeysWithValues: store.tasks().map { ($0.text, $0) })
        #expect(all["call the bank"]?.priority == .high && all["call the bank"]?.highlighted == true)
        #expect(all["tidy desk"]?.priority == .low && all["plain"]?.priority == .critical)
        #expect(all["old thing"]?.highlighted == false && all["plain"]?.highlighted == true)
        #expect(store.addAll("nothing chosen") == (1, 0))
        #expect(store.tasks().first { $0.text == "nothing chosen" }.map { $0.priority == nil && !$0.highlighted } == true)
    }

    @Test func aTasksWordsCanBeChanged() {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        store.add("inish Omnis project")
        let id = store.tasks()[0].id
        store.toggleHighlight(id)
        #expect(store.rename(id, to: "  Finish OMNIS\nproject "))
        #expect(!store.rename(id, to: "   "))
        #expect(!store.rename(id, to: "Finish OMNIS project"))
        #expect(!store.rename(UUID(), to: "nobody"))
        let task = store.tasks()[0]
        #expect(task.text == "Finish OMNIS project")
        #expect(task.highlighted)
        #expect(TaskStore(file: file).tasks()[0].text == "Finish OMNIS project")
    }

    @Test func aSpokenTaskIsHeard() {
        #expect(TaskPhrases.taskToAdd("Add finish the lab report to my to-do list.") == "Finish the lab report")
        #expect(TaskPhrases.taskToAdd("add buy a Christmas tree to my to do list") == "Buy a Christmas tree")
        #expect(TaskPhrases.taskToAdd("Put call the registrar on my todo list please") == "Call the registrar")
        #expect(TaskPhrases.taskToAdd("Can you add prep for the job interview to my tasks?") == "Prep for the job interview")
        #expect(TaskPhrases.taskToAdd("Add to my to-do list: review the lab notes") == "Review the lab notes")
        #expect(TaskPhrases.taskToAdd("New task, cancel the Intuit interview") == "Cancel the Intuit interview")
        #expect(TaskPhrases.taskToAdd("Add a task to email Professor Lee") == "Email Professor Lee")
        #expect(TaskPhrases.taskToAdd("Add prep for the interview to my to-do list as high priority.") == "Prep for the interview (high)")
        #expect(TaskPriority.split("Prep for the interview (high)").priority == .high)
        for other in ["Add milk to my list", "Add milk to my shopping list", "Remind me to call mom", "What's on my to-do list",
                      "Add an event to my calendar", "add x to my to-do list", "How do I add things to a to-do list in Notion and sync"] {
            #expect(TaskPhrases.taskToAdd(other) == nil, "\(other)")
        }
    }

    @Test func aPriorityWrittenWithATaskIsTaken() {
        func split(_ text: String) -> String { let s = TaskPriority.split(text); return "\(s.priority?.rawValue ?? "none")|\(s.text)" }
        #expect(split("high: finish report") == "high|finish report")
        #expect(split("[Critical] call the registrar") == "critical|call the registrar")
        #expect(split("!low tidy desk") == "low|tidy desk")
        #expect(split("Buy LED lights (optional)") == "optional|Buy LED lights")
        #expect(split("Prep for job interview as high priority") == "high|Prep for job interview")
        #expect(split("urgent: accept the offer") == "critical|accept the offer")
        #expect(split("Review high school notes") == "none|Review high school notes")
        #expect(split("Low battery fix") == "none|Low battery fix")
        #expect(TaskStore.parse("- [ ] critical: a\n- [ ] b").map(\.priority) == [.critical, nil])
    }

    @Test func theListIsSortedAndFiltered() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func task(_ text: String, _ priority: TaskPriority?, at seconds: Double, done: Bool = false, highlighted: Bool = false) -> TaskItem {
            TaskItem(text: text, done: done, highlighted: highlighted, added: start.addingTimeInterval(seconds), priority: priority)
        }
        let tasks = [task("banana", .low, at: 1), task("apple", .critical, at: 2), task("cherry", nil, at: 3), task("date", .optional, at: 4, highlighted: true),
                     task("elder", .critical, at: 5, done: true), task("fig", .high, at: 6)]
        #expect(TaskStore.arranged(tasks).map(\.text) == ["date", "apple", "fig", "cherry", "banana", "elder"])
        #expect(TaskStore.arranged(tasks, sort: .newest).map(\.text) == ["fig", "date", "cherry", "apple", "banana", "elder"])
        #expect(TaskStore.arranged(tasks, sort: .oldest).map(\.text) == ["banana", "apple", "cherry", "date", "fig", "elder"])
        #expect(TaskStore.arranged(tasks, sort: .name, hideDone: true).map(\.text) == ["apple", "banana", "cherry", "date", "fig"])
        #expect(TaskStore.arranged(tasks, only: [.critical, .medium]).map(\.text) == ["apple", "cherry", "elder"])
        #expect(TaskStore.arranged(tasks, only: [.critical], hideDone: true).map(\.text) == ["apple"])
    }

    @Test func aPriorityIsSetAndAnOlderListStillOpens() throws {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        // A list saved before priorities had none written in it.
        try "[{\"added\":1800000000,\"done\":false,\"highlighted\":false,\"id\":\"\(UUID().uuidString)\",\"text\":\"old one\"}]".write(to: file, atomically: true, encoding: .utf8)
        let old = try #require(store.tasks().first)
        #expect(old.level == .medium)
        store.setPriority(old.id, .critical)
        store.add("low: water plants")
        #expect(TaskStore(file: file).tasks().map { "\($0.level.rawValue) \($0.text)" } == ["critical old one", "low water plants"])
    }

    @Test func theListCannotGrowWithoutEnd() {
        let (store, file) = store()
        defer { try? FileManager.default.removeItem(at: file) }
        for index in 0..<TaskStore.maxTasks { #expect(store.add("task \(index)")) }
        #expect(!store.add("one too many"))
    }
}

@Suite struct ClockToolsTests {
    private actor Seen {
        var calls: [(arguments: [String], input: String)] = []
        func add(_ arguments: [String], _ input: String) { calls.append((arguments, input)) }
    }

    private func tools(_ seen: Seen, status: Int32 = 0, output: String = "") -> ClockTools {
        ClockTools(run: { _, arguments, _ in
            let input = arguments.firstIndex(of: "--input-path").flatMap { try? String(contentsOfFile: arguments[$0 + 1], encoding: .utf8) } ?? ""
            await seen.add(arguments, input)
            return CommandResult(status: status, output: output)
        })
    }

    @Test func theDashboardCanStartAClockTimer() async throws {
        let seen = Seen()
        try await tools(seen).startTimer(minutes: 45)
        let calls = await seen.calls
        #expect(calls.count == 1 && calls[0].input == "45" && calls[0].arguments.prefix(2) == ["run", ClockTools.timerShortcut])
        await #expect(throws: ToolRefusal.self) { try await tools(seen).startTimer(minutes: 0) }
        await #expect(throws: ToolRefusal.self) { try await tools(seen).startTimer(minutes: 1_441) }
        #expect(await seen.calls.count == 1)
        do { try await tools(Seen(), status: 1, output: "Couldn't find shortcut").startTimer(minutes: 5); Issue.record("should refuse") }
        catch let refusal as ToolRefusal { #expect(refusal.reason.contains("not set up")) }
    }

    @Test func lengthsAndTimesAreReadStrictly() {
        #expect(ClockTools.minutes("25") == 25)
        #expect(ClockTools.minutes("25 minutes") == 25)
        #expect(ClockTools.minutes("1.5 hours") == 90)
        #expect(ClockTools.minutes("1 hour 30 minutes") == 90)
        #expect(ClockTools.minutes("1 hour and 5 mins") == 65)
        #expect(ClockTools.minutes("2h30m") == 150)
        #expect(ClockTools.minutes("120 seconds") == 2)
        #expect(ClockTools.minutes("90 seconds") == nil)
        #expect(ClockTools.minutes("30 seconds") == nil)
        #expect(ClockTools.minutes("5 months") == nil)
        #expect(ClockTools.minutes("25 minutes please") == nil)
        #expect(ClockTools.minutes("0") == nil)
        #expect(ClockTools.minutes("2 days") == nil)
        #expect(ClockTools.minutes("99999") == nil)
        #expect(ClockTools.minutes("5; rm -rf") == nil)
        #expect(ClockTools.time("7:30 am").map { [$0.hour, $0.minute] } == [7, 30])
        #expect(ClockTools.time("7pm").map { [$0.hour, $0.minute] } == [19, 0])
        #expect(ClockTools.time("12 am").map { [$0.hour, $0.minute] } == [0, 0])
        #expect(ClockTools.time("12:15 p.m.").map { [$0.hour, $0.minute] } == [12, 15])
        #expect(ClockTools.time("19:05").map { [$0.hour, $0.minute] } == [19, 5])
        for bad in ["25:00", "7:61", "13 pm", "tomorrow", "", "7:30 am please", "7:3"] { #expect(ClockTools.time(bad) == nil, "\(bad)") }
        #expect(ClockTools.spoken(hour: 0, minute: 5) == "12:05 AM")
        #expect(ClockTools.spoken(hour: 19, minute: 30) == "7:30 PM")
        #expect(ClockTools.length(90) == "1 hour 30 minutes")
    }

    @Test func aTimerStartsAtOnceWithOnlyTheMinutesHandedOver() async throws {
        let seen = Seen()
        let outcome = try await tools(seen).run(tool: "clock_timer", arguments: ["length": "25 minutes", "shortcut": "Send Message"],
                                                access: ToolAccess(opens: true))
        guard case .done(let content, _) = outcome else { Issue.record("not done"); return }
        #expect(content.contains("25 minutes"))
        let calls = await seen.calls
        #expect(calls.count == 1)
        #expect(Array(calls[0].arguments.prefix(2)) == ["run", "OMNIS Timer"])
        #expect(calls[0].input == "25")
        #expect(!calls[0].arguments.contains("Send Message"))
    }

    @Test func noTimerFromAChatThatHoldsAFileOrWithoutALength() async {
        let seen = Seen()
        await #expect(throws: ToolRefusal.self) { _ = try await tools(seen).run(tool: "clock_timer", arguments: ["length": "5"], access: ToolAccess()) }
        await #expect(throws: ToolRefusal.self) { _ = try await tools(seen).run(tool: "clock_timer", arguments: [:], access: ToolAccess(opens: true)) }
        #expect(await seen.calls.isEmpty)
    }

    @Test func anAlarmIsOnlyPreparedUntilConfirmed() async throws {
        let seen = Seen()
        let clock = tools(seen)
        guard case .proposal(let proposal) = try await clock.run(tool: "clock_alarm", arguments: ["time": "7:30 am"], access: ToolAccess()) else {
            Issue.record("not a proposal"); return
        }
        #expect(proposal.title == "7:30 AM")
        #expect(await seen.calls.isEmpty)
        #expect(try await clock.perform(proposal) == "Alarm set for 7:30 AM")
        let calls = await seen.calls
        #expect(Array(calls[0].arguments.prefix(2)) == ["run", "OMNIS Alarm"])
        #expect(calls[0].input == "7:30 AM")
    }

    @Test func aMissingShortcutIsExplained() async {
        let seen = Seen()
        let clock = tools(seen, status: 1, output: "Error: Couldn\u{2019}t find shortcut")
        await #expect(throws: ToolRefusal(ClockTools.setUpHint("OMNIS Timer", action: "Start Timer"))) {
            _ = try await clock.run(tool: "clock_timer", arguments: ["length": "5"], access: ToolAccess(opens: true))
        }
    }
}
