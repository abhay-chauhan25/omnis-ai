import Foundation
import Testing
@testable import OmnisCore

@Suite struct FeaturesTests {
    @Test func theCoreIsAlwaysThereAndAddOnsAreAChoice() throws {
        let some = Features(enabled: ["mail", "notes"])
        for core in ["reminders", "apps", "memory", "calendar"] { #expect(some.allows(service: core)) }
        #expect(some.allows(service: "mail") && some.allows(service: "notes"))
        #expect(!some.allows(service: "system") && !some.allows(service: "server") && !some.allows(service: "browser"))
        #expect(some.servicesOff.contains("shortcut") && !some.servicesOff.contains("mail"))
        // Every add-on has a different id, and no service belongs to two.
        #expect(Set(Features.addOns.map(\.id)).count == Features.addOns.count)
        let services = Features.addOns.flatMap(\.services)
        #expect(Set(services).count == services.count)
    }

    @Test func noFileMeansEverythingIsOnAndAChoiceIsKept() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("omnis-features-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(Features.load(from: file) == .all)
        try Features(enabled: ["voice", "mail", "not a real one"]).save(to: file)
        #expect(Features.load(from: file).enabled == ["voice", "mail"])
        try "rubbish".write(to: file, atomically: true, encoding: .utf8)
        #expect(Features.load(from: file) == .all)
    }

    @Test func theCheckupSaysWhatIsMissingAndWhatWasLeftOut() {
        var facts = Checkup.Facts()
        facts.claude = true
        facts.python = true
        facts.shortcuts = ["OMNIS Weather"]
        let lines = Checkup.lines(facts, features: Features(enabled: ["weather", "clock"]))
        func state(_ name: String) -> Checkup.Line.State? { lines.first { $0.name.contains(name) }?.state }
        #expect(state("Claude Code") == .ready)
        #expect(state("OMNIS Weather") == .ready)
        #expect(state("OMNIS Timer") == .missing)
        #expect(state("Ollama") == .off && state("Voice models") == .off)
        let report = Checkup.report(lines)
        #expect(report.contains("MISSING  Shortcut") && report.contains("Start Timer") && report.contains("off      Ollama"))
    }
}
