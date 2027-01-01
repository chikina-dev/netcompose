import Foundation
import TestModel
import Testing

struct ObligationTrackerTests {
    private typealias Tracker = ObligationTracker<Int, String>

    @Test func transferRetainsSubjectAndRejectsOldOwners() throws {
        var tracker = Tracker()
        try tracker.require(1, by: "runtime")
        try tracker.require(2, by: "runtime")

        #expect(throws: Tracker.Violation.duplicateOrigin) { try tracker.require(1, by: "runtime") }
        #expect(throws: Tracker.Violation.unknownSubject) { try tracker.resolve(3, by: "runtime") }

        try tracker.transfer(1, from: "runtime", acceptedBy: "journal")
        #expect(throws: Tracker.Violation.wrongOwner) { try tracker.resolve(1, by: "runtime") }
        #expect(throws: Tracker.Violation.wrongOwner) {
            try tracker.transfer(2, from: "journal", acceptedBy: "worker")
        }
        #expect(tracker.outstanding == [1, 2])

        try tracker.resolve(1, by: "journal")
        #expect(throws: Tracker.Violation.duplicateResolution) { try tracker.resolve(1, by: "journal") }
        #expect(tracker.outstanding == [2])
        try tracker.resolve(2, by: "runtime")
        #expect(tracker.outstanding.isEmpty)
    }

    @Test(arguments: 0..<8)
    func retentionWakeupAndReportingAreIndependent(_ flags: Int) throws {
        var tracker = Tracker()
        try tracker.require(1, by: "lease")
        let assessment = try tracker.assessRetry(
            1,
            retained: flags & 1 == 1 ? "lease" : "successor",
            scheduled: flags & 2 != 0,
            reported: flags & 4 != 0
        )
        #expect(assessment.owned == (flags & 1 != 0))
        #expect(assessment.scheduled == (flags & 2 != 0))
        #expect(assessment.reported == (flags & 4 != 0))
        #expect(tracker.outstanding == [1])
    }

    @Test func everyRequiredObservationIsCheckedAndReplayable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        for scenario in ObligationScenario.allCases {
            let input = RecordedScenario.obligation(scenario)
            let facts = scenario.facts
            var trace = RecordedTrace(input: input)
            for fact in facts {
                #expect(trace.outcome == .unchecked)
                trace.mark(fact.step)
                trace.check(fact.name, expected: fact.value, actual: fact.value)
            }
            #expect(trace.outcome == .passed)
            for omitted in facts.indices {
                var missing = RecordedTrace(input: input)
                for index in facts.indices where index != omitted {
                    let fact = facts[index]
                    missing.mark(fact.step)
                    missing.check(fact.name, expected: fact.value, actual: fact.value)
                }
                #expect(missing.outcome == .unchecked)
            }

            trace.check("synthetic failure", expected: 0, actual: 1)
            let path = try ScenarioResult.recorded(trace).save("original", in: directory)
            guard case .recorded(let loaded) = try ScenarioResult.load(path) else {
                Issue.record("Unexpected scenario format")
                continue
            }
            #expect(loaded.input == input)
            #expect(loaded.reproduces(trace))
        }
    }
}
