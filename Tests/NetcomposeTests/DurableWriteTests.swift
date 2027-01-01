import Darwin
import Domain
import Foundation
import Images
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct Writer {
    typealias Step = DurableWrite.Step
    let home: URL
    let file: ContainerFiles
    let change: NetworkChange
    let attempt: UUID
    var addresses: NetworkReservations {
        NetworkReservations([:], unattached: [NetworkConfig(name: "lan", subnet: "10.81.0.0/24")])
    }

    init(home: URL, change: NetworkChange, attempt: UUID) throws {
        self.home = home
        file = try ContainerFiles(home: home, project: "demo", service: "app")
        self.change = change
        self.attempt = attempt
    }

    func prepare(_ step: Step) async throws {
        if step == .releaseSubnet || step == .finishRelease {
            try NetworkReservationStore(file).save(addresses)
            if step == .finishRelease { try await apply(.releaseSubnet) }
            return
        }

        let boot = BootConfig(spec: Spec(image: "app", command: ["run"]), digest: "sha", arguments: ["run"])
        let pending = try await file.prepare(boot, runtime: FakeRuntime())
        if step != .activation { _ = try file.activatedFixture(pending) }
        switch step {
        case .activation, .finish, .deferAbort, .finishAbort:
            try await apply(.admission)
            if step == .finish { try await apply(.activation) }
            if step == .finishAbort { try await apply(.deferAbort) }
        case .confirmStop: try await apply(.requestStop)
        case .dispatch, .resolve:
            try await apply(.requestRestart)
            if step == .resolve { try await apply(.dispatch) }
        case .finishImage: try await apply(.stageImage)
        case .completeShutdown: try await apply(.handoff)
        default: break
        }
    }

    func apply(_ step: Step) async throws {
        let id = change.id
        switch step {
        case .admission: _ = try file.begin(change, deleting: [:], declaration: addresses)
        case .activation:
            let record = try #require(try file.load())
            try file.decide(id, activating: [record], leases: [:], declaration: addresses)
        case .finish: try file.simulateCompletion(id)
        case .requestStop: try file.recordStops([try #require(try file.load())])
        case .confirmStop:
            let member = try Controller(files: file, runtime: FakeRuntime())
            try file.confirmStop(try #require(try await member.stopCompletion()))
        case .requestRestart:
            let record = try #require(try file.load())
            let target = ["app": record.id]
            _ = try file.begin(
                change,
                deleting: [:],
                declaration: nil,
                restarting: target,
                localTargets: target
            )
        case .dispatch: try file.recordLaunch(try #require(try file.load()).id, request: id, attempt: attempt)
        case .resolve:
            try file.settleRestart(
                .init(target: try #require(try file.load()).id, expected: .dispatched(attempt))
            )
        case .deferAbort: try file.deferAbort(id)
        case .finishAbort: try file.finishAbort(AbortCompletion(project: file.project, id: id))
        case .releaseSubnet: try NetworkReservationStore.clear(in: home, project: "demo")
        case .finishRelease:
            try file.finishRelease(
                ReleaseCompletion(project: file.project, release: try #require(try file.pendingRelease()))
            )
        case .stageImage, .finishImage:
            let journal = try ImageRemovalJournal(home: home, project: "demo")
            let record = try #require(try file.load())
            let use = ImageUse(project: "demo", service: "app", boot: record.boot)
            let plan = try journal.stage(current: step == .stageImage ? [use] : [], selected: [], mode: .all)
            if step == .finishImage { try journal.finish(plan) }
        case .handoff: try ShutdownHandoff(home: home).record(.network)
        case .completeShutdown:
            let handoff = ShutdownHandoff(home: home)
            try handoff.complete(shutdownProof(#require(try handoff.current()).target))
        }
    }

    func inspect(_ step: Step) throws -> [String: Int] {
        func flag(_ condition: Bool) -> Int { condition ? 1 : 0 }
        let operation = try file.pendingOperation()
        let id = change.id
        switch step {
        case .admission:
            return ["transaction": flag(operation?.change.id == id)]
        case .activation, .finish:
            let record = try #require(try file.load())
            return [
                "operation": flag(operation?.change.id == id),
                "commit": flag(try file.committed(id)),
                "registered": flag(record.pendingCreation == nil),
                "addresses": flag(try file.reservations() == addresses),
            ]
        case .requestStop, .confirmStop:
            let record = try #require(try file.load())
            return [
                "manual": flag(record.manuallyStopped),
                "unconfirmed": flag(try file.interruptedStops().contains(record.id)),
            ]
        case .requestRestart, .dispatch, .resolve:
            let target = try #require(try file.load()).id
            let state: Int
            switch try file.restartIntent(target) {
            case nil: state = 0
            case .requested(let transaction): state = transaction == id ? 1 : -1
            case .dispatched(let token): state = token == attempt ? 2 : -1
            }
            return ["attempt": state, "target": flag(operation?.localTargets?["app"] == target)]
        case .deferAbort, .finishAbort:
            return ["transaction": flag(operation != nil), "abort": flag(try file.pendingAbort() == id)]
        case .releaseSubnet, .finishRelease:
            return [
                "reservation": flag(try file.reservations() == addresses),
                "release": flag(try file.pendingRelease() != nil),
            ]
        case .stageImage, .finishImage:
            let journal = try ImageRemovalJournal(home: home, project: "demo")
            let record = try #require(try file.load())
            let use = ImageUse(project: "demo", service: "app", boot: record.boot)
            let saved = try journal.database.read { try $0.get(journal.key) }
            return ["tag owner": saved.map { $0 == [use] ? 1 : -1 } ?? 0]
        case .handoff, .completeShutdown:
            let marker = ShutdownHandoff(home: home)
            return [
                "handoff": flag(try marker.pending() == .network),
                "target": flag(try marker.targets().contains("demo")),
            ]
        }
    }
}

extension RecoveryContractTests {
    @Test(.serialized, arguments: DurableWrite.required)
    func deathWithoutReturningATransactionResult(_ input: DurableWrite) async throws {
        try await RecordedScenario.durableWrite(input).verify()
    }

    func runDurableWrite(_ input: DurableWrite, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let change = NetworkChange(project: "demo", requests: [:])
        let attempt = UUID()
        let writer = try Writer(home: location, change: change, attempt: attempt)
        try await writer.prepare(input.step)
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [
                location = location as URL, input = input as DurableWrite,
                change = change as NetworkChange, attempt = attempt as UUID
            ] in
            let child = try Writer(home: location, change: change, attempt: attempt)
            if input.timing == .after { try await child.apply(input.step) }
            try terminateWriter(at: input.id, witness: location.appendingPathComponent("writer"))
        }
        let witness = try String(contentsOf: home.appendingPathComponent("writer"), encoding: .utf8)
        trace.mark("writer")
        trace.check("reached", expected: true, actual: witness == input.id)
        for pass in 1...2 {
            trace.mark("read-\(pass)")
            let reader = try Writer(home: location, change: change, attempt: attempt)
            let facts = try reader.inspect(input.step)
            trace.check("observed", expected: true, actual: Set(facts.keys) == Set(input.expected.keys))
            for (name, expected) in input.expected.sorted(by: { $0.key < $1.key }) {
                trace.check(name, expected: expected, actual: facts[name] ?? -1)
            }
        }
    }
}
