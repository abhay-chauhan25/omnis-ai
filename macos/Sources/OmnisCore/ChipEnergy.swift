import Foundation
import OmnisChipCounters

/// The energy the Mac's chip used over a stretch of time, in joules, by part.
///
/// This is the whole Mac, not one program: the chip does not say who the energy
/// was for. A joule is one watt for one second; a watt-hour is 3,600 joules.
public struct ChipEnergy: Equatable, Sendable {
    /// The processor cores.
    public var processor: Double
    /// The graphics processor, which is what runs a local model.
    public var graphics: Double
    /// The Neural Engine, which is what runs Apple's built-in model.
    public var neural: Double
    /// The memory chips.
    public var memory: Double
    public var seconds: Double

    public init(processor: Double = 0, graphics: Double = 0, neural: Double = 0, memory: Double = 0, seconds: Double) {
        self.processor = processor
        self.graphics = graphics
        self.neural = neural
        self.memory = memory
        self.seconds = seconds
    }

    public var joules: Double { processor + graphics + neural + memory }
    public var watts: Double { seconds > 0 ? joules / seconds : 0 }

    /// What was used beyond what the Mac would have used sitting idle for the same time. Never below zero.
    public func joules(aboveIdleWatts idle: Double) -> Double {
        max(0, joules - max(0, idle) * seconds)
    }

    /// A counter's reading in joules, or nil for a unit this does not know.
    public static func joules(_ value: Int64, unit: String) -> Double? {
        switch unit.trimmingCharacters(in: .whitespaces) {
        case "J": return Double(value)
        case "mJ": return Double(value) / 1_000
        case "uJ", "\u{00B5}J", "\u{03BC}J": return Double(value) / 1_000_000
        case "nJ": return Double(value) / 1_000_000_000
        default: return nil
        }
    }

    /// Adds up the chip's named counters. The chip reports a total for each part and also the
    /// same energy again core by core, so only the totals are taken.
    public init(counters: [String: Double], seconds: Double) {
        func sum(prefix: String) -> Double { counters.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +) }
        self.init(processor: counters["CPU Energy"] ?? 0,
                  graphics: (counters["GPU Energy"] ?? 0) + sum(prefix: "GPU SRAM"),
                  neural: sum(prefix: "ANE"),
                  memory: sum(prefix: "DRAM"),
                  seconds: seconds)
    }

    /// "38 J", "1.2 kJ", "0.4 J": short enough to sit under an answer.
    public static func label(joules: Double) -> String {
        if joules >= 1_000 { return String(format: "%.1f kJ", joules / 1_000) }
        if joules >= 10 { return String(format: "%.0f J", joules) }
        return String(format: "%.1f J", joules)
    }

    /// "0.7 W", "31 W".
    public static func label(watts: Double) -> String {
        String(format: watts >= 10 ? "%.0f W" : "%.1f W", watts)
    }
}

/// Reads the chip's energy counters. Costs almost nothing: one system call a reading, no other
/// program is run, and nothing is read between readings.
public final class ChipEnergyMeter: @unchecked Sendable {
    private let subscription: IOReportSubscription
    private let channels: CFMutableDictionary
    private let lock = NSLock()

    /// A moment to measure from.
    public struct Mark: @unchecked Sendable {
        fileprivate let reading: CFDictionary
        fileprivate let time: TimeInterval
    }

    /// Nil on a Mac whose chip or system does not offer the counters.
    public init?() {
        guard let found = IOReportCopyChannelsInGroup("Energy Model" as CFString, nil, 0, 0, 0),
              let wanted = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, found) else { return nil }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let made = IOReportCreateSubscription(nil, wanted, &subscribed, 0, nil),
              let kept = subscribed?.takeRetainedValue() else { return nil }
        subscription = made
        channels = kept
    }

    public func mark() -> Mark? {
        lock.withLock {
            guard let reading = IOReportCreateSamples(subscription, channels, nil) else { return nil }
            return Mark(reading: reading, time: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// What the chip used from the mark until now.
    public func used(since start: Mark) -> ChipEnergy? {
        guard let end = mark(), let change = IOReportCreateSamplesDelta(start.reading, end.reading, nil) else { return nil }
        let list = (change as NSDictionary)["IOReportChannels"] as? [NSDictionary] ?? []
        var counters: [String: Double] = [:]
        for item in list {
            let channel = item as CFDictionary
            guard let name = IOReportChannelGetChannelName(channel) as String?,
                  let unit = IOReportChannelGetUnitLabel(channel) as String?,
                  let joules = ChipEnergy.joules(IOReportSimpleGetIntegerValue(channel, 0), unit: unit) else { continue }
            counters[name, default: 0] += joules
        }
        guard !counters.isEmpty else { return nil }
        return ChipEnergy(counters: counters, seconds: end.time - start.time)
    }

    /// Watches for a while and returns what the chip used: the Mac's power when nothing is asked of OMNIS.
    public func watch(seconds: Double) async -> ChipEnergy? {
        guard let start = mark() else { return nil }
        try? await Task.sleep(for: .seconds(seconds))
        return used(since: start)
    }
}

/// Works out what one answer cost: what the chip used while it was written, less what the Mac was
/// already using just before. The counters are the whole Mac's, so this is an estimate of the
/// answer's share, not a reading of OMNIS alone.
public struct AnswerEnergy: Equatable, Sendable {
    /// Used when the Mac was not watched for long enough beforehand to know its resting power.
    public static let assumedRestingWatts = 1.0
    public static let shortestRest = 2.0

    public static func restingWatts(_ rest: ChipEnergy?) -> Double {
        guard let rest, rest.seconds >= shortestRest else { return assumedRestingWatts }
        return rest.watts
    }

    public static func joules(answer: ChipEnergy, rest: ChipEnergy?) -> Double {
        answer.joules(aboveIdleWatts: restingWatts(rest))
    }
}

/// Keeps a running total of the energy answers on this Mac have used, a day at a time.
/// Numbers only: nothing about what was asked.
public final class EnergyLedger: @unchecked Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var joules: Double
        public var answers: Int
        public init(joules: Double = 0, answers: Int = 0) {
            self.joules = joules
            self.answers = answers
        }

        /// "9 answers on this Mac, 412 J (0.11 Wh)"
        public var label: String {
            guard answers > 0 else { return "No answers on this Mac yet today" }
            let wattHours = joules / 3_600
            let hours = wattHours >= 10 ? String(format: "%.0f", wattHours) : String(format: wattHours >= 1 ? "%.1f" : "%.2f", wattHours)
            return "\(answers) answer\(answers == 1 ? "" : "s") on this Mac, \(ChipEnergy.label(joules: joules)) (\(hours) Wh)"
        }
    }

    public static let daysKept = 60
    private let file: URL
    private let lock = NSLock()
    private let calendar: Calendar

    public init(file: URL, calendar: Calendar = .current) {
        self.file = file
        self.calendar = calendar
    }

    private func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func read() -> [String: Day] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Day].self, from: $0) } ?? [:]
    }

    public func add(joules: Double, on date: Date = Date()) {
        guard joules.isFinite, joules >= 0 else { return }
        lock.withLock {
            var days = read()
            var day = days[key(date)] ?? Day()
            day.joules += joules
            day.answers += 1
            days[key(date)] = day
            // Dates sort as text, so the oldest are first.
            for old in days.keys.sorted().dropLast(Self.daysKept) { days[old] = nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(days) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    public func day(_ date: Date = Date()) -> Day {
        lock.withLock { read()[key(date)] ?? Day() }
    }
}

public extension OmnisPaths {
    static var energyFile: URL { supportDirectory.appendingPathComponent("energy.json") }
}
