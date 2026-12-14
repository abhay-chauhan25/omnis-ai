import Foundation
import Testing
@testable import OmnisCore

@Suite struct MorningBriefTests {
    @Test func theUsualWaysOfAskingAreHeard() {
        for said in ["Good morning", "good morning!", "Good morning, OMNIS.", "morning brief", "Give me my morning brief",
                     "brief me", "Brief me, please.", "daily briefing", "Morning."] {
            #expect(MorningBrief.isAsked(said), "\(said)")
        }
    }

    @Test func ordinaryTalkIsNotTakenForIt() {
        for said in ["", "Good morning, can you text Sam I'm running late", "what's on this morning", "brief history of Rome",
                     "is it a good morning for a run", "send a brief to my advisor", "good night"] {
            #expect(!MorningBrief.isAsked(said), "\(said)")
        }
    }

    /// The request has to read as being about email, or the school inbox would be refused to it.
    @Test func theRequestIsAllowedToReadEmail() {
        #expect(PersonalIntent.asksAboutMail(MorningBrief.request))
    }
}

@Suite struct WeatherToolsTests {
    private func tools(status: Int32, output: String = "", writes: String? = nil) -> WeatherTools {
        WeatherTools(run: { _, arguments, _ in
            if let writes, let index = arguments.firstIndex(of: "--output-path") {
                try? writes.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
            }
            return CommandResult(status: status, output: output)
        })
    }

    @Test func theShortcutsWordsComeBackFenced() async throws {
        let outcome = try await tools(status: 0, writes: "Mostly Cloudy\n\n54\u{00B0}F\n").run(tool: "weather_now", arguments: [:], access: ToolAccess())
        guard case .read(let content, let note) = outcome else { Issue.record("not a read"); return }
        #expect(content.contains("Mostly Cloudy"))
        #expect(content.contains("54"))
        #expect(note == "Checked the weather")
    }

    @Test func onlyTheNamedShortcutIsRunAndNothingFromTheModelReachesIt() async throws {
        let seen = Seen()
        let tools = WeatherTools(run: { program, arguments, _ in
            await seen.set(program.path, arguments)
            return CommandResult(status: 1, output: "Error: The operation couldn\u{2019}t be completed. Couldn\u{2019}t find shortcut")
        })
        await #expect(throws: ToolRefusal(WeatherTools.setUpHint)) {
            _ = try await tools.run(tool: "weather_now", arguments: ["shortcut": "Send Message", "name": "x"], access: ToolAccess())
        }
        let (program, arguments) = await seen.value
        #expect(program == "/usr/bin/shortcuts")
        #expect(Array(arguments.prefix(2)) == ["run", "OMNIS Weather"])
        #expect(!arguments.contains("Send Message"))
    }

    @Test func aFailureOrAnEmptyAnswerIsSaidPlainly() async {
        await #expect(throws: ToolRefusal.self) { _ = try await tools(status: 1, output: "boom").run(tool: "weather_now", arguments: [:], access: ToolAccess()) }
        await #expect(throws: ToolRefusal.self) { _ = try await tools(status: 0, writes: "  \n").run(tool: "weather_now", arguments: [:], access: ToolAccess()) }
        await #expect(throws: ToolRefusal.self) { _ = try await tools(status: 0).run(tool: "weather_other", arguments: [:], access: ToolAccess()) }
    }

    @Test func aLongAnswerIsCutShort() {
        #expect(WeatherTools.tidy(String(repeating: "line of weather\n", count: 400)).count <= 800)
    }

    private actor Seen {
        var value: (String, [String]) = ("", [])
        func set(_ program: String, _ arguments: [String]) { value = (program, arguments) }
    }
}

@Suite struct OutboundTests {
    private func record(_ action: String, detail: String? = nil, outcome: String = "ok", ago days: Double, now: Date) -> AuditLog.Record {
        AuditLog.Record(time: ISO8601DateFormatter().string(from: now.addingTimeInterval(-days * 86_400)), action: action, kind: nil,
                        target: nil, outcome: outcome, detail: detail)
    }

    @Test func usesAreCountedForTheLastWeekOnly() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let records = [
            record("ask", detail: "model x \u{00B7} route claude", ago: 1, now: now),
            record("ask", detail: "model x, route claude", ago: 6.9, now: now),
            record("ask", detail: "route claude", ago: 8, now: now),
            record("ask", detail: "route local", ago: 1, now: now),
            record("ask", detail: "route claude", outcome: "error", ago: 1, now: now),
            record("web_search", detail: "5 results", ago: 2, now: now),
            record("service", detail: "Checked the weather", ago: 0.1, now: now),
            record("messages_change", ago: 3, now: now),
            record("ask", detail: "model gpt-6.2-sol, route chatgpt", ago: 2, now: now),
        ]
        var settings = Outbound.Settings()
        settings.webSearch = true
        let rows = Dictionary(uniqueKeysWithValues: Outbound.rows(settings, records: records, now: now).map { ($0.id, $0) })
        #expect(rows["claude"]?.uses == 2)
        #expect(rows["web"]?.uses == 1)
        #expect(rows["weather"]?.uses == 1)
        #expect(rows["messages"]?.uses == 1)
        #expect(rows["claude"]?.active == true)
        // ChatGPT is counted on its own, never as Claude, and is open only while switched on.
        #expect(rows["chatgpt"]?.uses == 1 && rows["chatgpt"]?.state == "not installed" && rows["chatgpt"]?.active == false)
        settings.codexInstalled = true
        #expect(Outbound.rows(settings, records: []).first { $0.id == "chatgpt" }?.state == "off")
        settings.chatGPT = true
        #expect(Outbound.rows(settings, records: []).first { $0.id == "chatgpt" }?.active == true)
    }

    @Test func nothingIsShownAsOpenWhenItIsNot() {
        var settings = Outbound.Settings()
        settings.answeringOnThisMac = true
        var rows = Dictionary(uniqueKeysWithValues: Outbound.rows(settings, records: []).map { ($0.id, $0) })
        #expect(rows["claude"]?.active == false)
        #expect(rows["claude"]?.state == "off, answering on this Mac")
        #expect(rows["web"]?.active == false)
        #expect(rows["spotify"]?.state == "not connected")
        #expect(rows["github"]?.active == false)

        settings = Outbound.Settings()
        settings.offline = true
        settings.webSearch = true
        settings.spotifyConnected = true
        settings.gitHub = true
        rows = Dictionary(uniqueKeysWithValues: Outbound.rows(settings, records: []).map { ($0.id, $0) })
        settings.codexInstalled = true
        settings.chatGPT = true
        rows = Dictionary(uniqueKeysWithValues: Outbound.rows(settings, records: []).map { ($0.id, $0) })
        for id in ["claude", "chatgpt", "web", "spotify", "github", "weather", "project"] {
            #expect(rows[id]?.active == false, "\(id)")
            #expect(rows[id]?.state == "offline", "\(id)")
        }

        settings = Outbound.Settings()
        settings.claudeSetUp = false
        #expect(Outbound.rows(settings, records: []).first?.state == "not set up")
    }

    /// Every service that can reach outside the Mac has a row: a new one must be added here too.
    @Test func everyOutsideServiceHasARow() {
        let ids = Set(Outbound.rows(Outbound.Settings(), records: []).map(\.id))
        #expect(ids == ["claude", "chatgpt", "web", "spotify", "github", "weather", "location", "messages", "project", "apple"])
    }
}

@Suite struct EnergyLedgerTests {
    private func ledger() -> (EnergyLedger, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-energy-\(UUID().uuidString).json")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return (EnergyLedger(file: file, calendar: calendar), file)
    }

    @Test func aDayAddsUpAndTheNextStartsAgain() {
        let (ledger, file) = ledger()
        defer { try? FileManager.default.removeItem(at: file) }
        let monday = Date(timeIntervalSince1970: 1_800_000_000)
        ledger.add(joules: 30, on: monday)
        ledger.add(joules: 12.5, on: monday.addingTimeInterval(60))
        ledger.add(joules: 7, on: monday.addingTimeInterval(86_400))
        ledger.add(joules: -4, on: monday)
        ledger.add(joules: .nan, on: monday)
        #expect(ledger.day(monday) == EnergyLedger.Day(joules: 42.5, answers: 2))
        #expect(ledger.day(monday.addingTimeInterval(86_400)).answers == 1)
        #expect(ledger.day(monday.addingTimeInterval(-86_400)) == EnergyLedger.Day())
    }

    @Test func onlyTheLastDaysAreKept() {
        let (ledger, file) = ledger()
        defer { try? FileManager.default.removeItem(at: file) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for day in 0..<(EnergyLedger.daysKept + 5) { ledger.add(joules: 1, on: start.addingTimeInterval(Double(day) * 86_400)) }
        #expect(ledger.day(start).answers == 0)
        #expect(ledger.day(start.addingTimeInterval(Double(EnergyLedger.daysKept + 4) * 86_400)).answers == 1)
    }

    @Test func theLabelReadsPlainly() {
        #expect(EnergyLedger.Day().label == "No answers on this Mac yet today")
        #expect(EnergyLedger.Day(joules: 412, answers: 9).label == "9 answers on this Mac, 412 J (0.11 Wh)")
        #expect(EnergyLedger.Day(joules: 7_200, answers: 1).label == "1 answer on this Mac, 7.2 kJ (2.0 Wh)")
    }

    @Test func anAnswersShareLeavesOutWhatTheMacWasAlreadyUsing() {
        let answer = ChipEnergy(graphics: 60, seconds: 2)
        #expect(AnswerEnergy.joules(answer: answer, rest: ChipEnergy(processor: 15, seconds: 10)) == 57)
        // Not watched for long enough beforehand: an ordinary resting figure is assumed.
        #expect(AnswerEnergy.joules(answer: answer, rest: ChipEnergy(processor: 50, seconds: 0.5)) == 58)
        #expect(AnswerEnergy.joules(answer: answer, rest: nil) == 58)
    }
}
