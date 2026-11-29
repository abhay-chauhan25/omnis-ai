import Foundation
import Testing
@testable import OmnisCore

@Suite struct ChipEnergyTests {
    @Test func unitsBecomeJoules() {
        #expect(ChipEnergy.joules(2_500, unit: "mJ") == 2.5)
        #expect(ChipEnergy.joules(2_500_000, unit: "uJ") == 2.5)
        #expect(ChipEnergy.joules(2_500_000_000, unit: "nJ ") == 2.5)
        #expect(ChipEnergy.joules(3, unit: "J") == 3)
        #expect(ChipEnergy.joules(3, unit: "ticks") == nil)
        #expect(ChipEnergy.joules(3, unit: "") == nil)
    }

    @Test func onlyTotalsAreCountedNotTheSameEnergyCoreByCore() {
        // The names the chip in this Mac reports, with made-up values.
        let energy = ChipEnergy(counters: ["CPU Energy": 4, "PACC0_CPU": 3, "PACC0_CPU0": 1, "EACC_CPU": 1, "ECPUDTL00": 0.5,
                                           "GPU Energy": 10, "GPU": 10, "GPU SRAM": 0.25, "ANE": 2, "DRAM": 1.5,
                                           "AMCC": 9, "DISP": 9, "DCS": 9], seconds: 5)
        #expect(energy.processor == 4)
        #expect(energy.graphics == 10.25)
        #expect(energy.neural == 2)
        #expect(energy.memory == 1.5)
        #expect(energy.joules == 17.75)
        #expect(abs(energy.watts - 3.55) < 0.0001)
    }

    @Test func missingCountersCountAsNothing() {
        let energy = ChipEnergy(counters: ["CPU Energy": 1], seconds: 0)
        #expect(energy.joules == 1)
        #expect(energy.watts == 0)
    }

    @Test func energyAboveIdleNeverGoesBelowZero() {
        let answer = ChipEnergy(graphics: 30, seconds: 2)
        #expect(abs(answer.joules(aboveIdleWatts: 0.7) - 28.6) < 0.0001)
        #expect(ChipEnergy(processor: 1, seconds: 10).joules(aboveIdleWatts: 0.7) == 0)
        #expect(answer.joules(aboveIdleWatts: -5) == 30)
    }

    @Test func labelsAreShort() {
        #expect(ChipEnergy.label(joules: 0.42) == "0.4 J")
        #expect(ChipEnergy.label(joules: 8.66) == "8.7 J")
        #expect(ChipEnergy.label(joules: 37.7) == "38 J")
        #expect(ChipEnergy.label(joules: 1_240) == "1.2 kJ")
        #expect(ChipEnergy.label(watts: 0.68) == "0.7 W")
        #expect(ChipEnergy.label(watts: 30.6) == "31 W")
    }

    /// The real counters, on a Mac that has them. Only checks the reading is sane: it is the whole Mac's.
    @Test func theChipReportsSomethingPlausible() async throws {
        guard let meter = ChipEnergyMeter() else { return }
        let used = try #require(await meter.watch(seconds: 0.4))
        #expect(used.seconds > 0.3)
        #expect(used.joules > 0)
        #expect(used.watts < 200)
        #expect(used.processor >= 0)
    }
}
