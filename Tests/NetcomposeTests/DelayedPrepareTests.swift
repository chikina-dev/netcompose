import Domain
import Foundation
import NetworkAPI
import Networking
import Testing

@testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor DelayedPrepare: NetworkService {
    enum Fault: String, CaseIterable, Sendable {
        case inspect, beforeCancellation, afterCancellation
    }

    let manager = FakeRuntime().networks
    private let fault: Fault
    private var held: NetworkChange?
    private var interrupted = false
    private var deliverOnCancel = false

    func raceWithCancellation() { deliverOnCancel = true }

    init(_ fault: Fault) { self.fault = fault }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .prepare(let request):
            held = request
            throw Problem("Prepare still in flight")

        case .inspect where held != nil && !interrupted && fault == .inspect:
            interrupted = true
            throw Problem("Inspection unavailable")

        case .cancelPrepare where !interrupted && fault != .inspect:
            interrupted = true
            if fault == .afterCancellation { try await manager.perform(command) }
            throw Problem("Cancellation not confirmed")

        case .cancelPrepare where deliverOnCancel:
            deliverOnCancel = false
            try await deliver()
            return try await manager.perform(command)

        default:
            return try await manager.perform(command)
        }
    }

    func deliver() async throws {
        let request = try #require(held)
        let order = try #require(request.order)
        _ = try await manager.receive(.prepare(request), session: order.session)
    }
}


@Suite struct DelayedPrepareTests {
    @Test(arguments: DelayedPrepare.Fault.allCases, [false, true])
    private func retryWithoutOriginalRequest(_ fault: DelayedPrepare.Fault, reconcile: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/delayedPrepare/\(fault.rawValue)/reconcile=\(reconcile) -> reject after cleanup"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }

        let network = DelayedPrepare(fault)
        let files = try ContainerFiles(home: home, project: "demo", service: "web")
        let owner = Owner(project: "demo", service: "web")
        let subnet = NetworkConfig(name: "lan", subnet: "10.2.0.0/24")
        let change = NetworkChange(project: "demo", requests: [owner: [Attachment(subnet)]])
        var request = try files.begin(change, deleting: [:], declaration: nil)
        do {
            _ = try await NetworkCoordinator.prepare(&request, networks: network, storage: files)
            Issue.record("Prepare was expected to be delayed")
        } catch {
            try #require(String(describing: error) == "Prepare still in flight")
        }

        try await #require(throws: Problem.self) {
            try await Reconciler.cancel(
                WithdrawalSettlement(untracked: request.id),
                storage: files,
                networks: network
            )
        }
        try #require(try files.pendingAbort() == change.id)
        let reopened = try ContainerFiles(home: home, project: "demo", service: "web")
        let before = try await network.perform(.inspect)
        if case .inspect = fault, reconcile {
            let check = try Evidence.Trial(["boundary/executed/network/missingAbortTarget"])
            let owner = try Evidence.Trial(["boundary/executed/network/missingAbortOwner"])
            try files.db.update { try $0.write(files.abortKey, nil) }
            try #require(throws: Problem.self) { try reopened.pendingAbort() }
            try #require(try ContainerFiles.operationNames(in: home).contains("demo"))
            await #expect(throws: Problem.self) {
                try await Reconciler.drainAbort(storage: reopened, networks: network)
            }
            try files.db.update { try $0.put(files.abortKey, change.id) }
            try owner.finish(.passed)
            let bytes = try files.db.update { rows in
                let saved = try #require(try rows.data(files.abortTarget))
                try rows.write(files.abortTarget, nil)
                return saved
            }
            await #expect(throws: Problem.self) {
                try await Reconciler.reconcile(
                    project: "demo",
                    snapshot: before,
                    storage: reopened,
                    networks: network
                )
            }
            try #require(try reopened.pendingAbort() == change.id)
            try files.db.update { try $0.write(files.abortTarget, bytes) }
            try check.finish(.passed)
        }
        if reconcile {
            try await Reconciler.reconcile(
                project: "demo",
                snapshot: before,
                storage: reopened,
                networks: network
            )
        } else {
            try await Reconciler.drainAbort(storage: reopened, networks: network)
        }
        try #require(try reopened.pendingAbort() == nil)
        await NetworkCoordinator.deliverNotices(for: before.instance, storage: reopened, networks: network)
        try #require(try reopened.pendingAcknowledgements().isEmpty)
        let rejected = try await #require(throws: Problem.self) { try await network.deliver() }
        try #require(rejected.description == "Expired network declaration")
        let after = try await network.perform(.inspect)
        try #require(after.session == before.session)
        try #require(after.transactions.isEmpty && after.leases.isEmpty && after.registrations.isEmpty)
        try #require(after.receipts.isEmpty)
        let projectID = try #require(request.desired?.id)
        let previous = try #require(after.registrationNumbers[.project(projectID)])
        var next = NetworkChange(project: owner.project, requests: [:], retireProject: true)
        next.desired = request.desired
        next.instance = after.instance
        next.order = RegistrationOrder(session: after.session, number: previous + 1)
        _ = try await network.manager.perform(.prepare(next))
        try await #require(throws: Problem.self) { try await network.deliver() }
        let during = try await network.perform(.inspect)
        try #require(during.transactions == [next.id: owner.project])
        try #require(during.registrations.isEmpty && during.leases.isEmpty)
        _ = try await network.manager.perform(.commit(next.id))
        try await #require(throws: Problem.self) { try await network.deliver() }
        let handoff = SessionHandoff(instance: after.instance, previous: after.session)
        let fresh = try await network.perform(.handoff(handoff))
        try #require(fresh.registrationNumbers.isEmpty)
        try await #require(throws: Problem.self) { try await network.deliver() }
        let final = try await network.perform(.inspect)
        try #require(final.transactions.isEmpty && final.leases.isEmpty && final.registrations.isEmpty)
        var replacement = NetworkChange(project: owner.project, requests: request.requests)
        replacement.instance = fresh.instance
        replacement.desired = request.desired
        replacement.desired?.containers?[owner.service] = ContainerID()
        replacement.order = RegistrationOrder(session: fresh.session, number: 1)
        let accepted = try await network.manager.receive(.prepare(replacement), session: fresh.session)
        let allocated = try #require(accepted.leases[owner])
        try await #require(throws: Problem.self) { try await network.deliver() }
        let retained = try await network.perform(.inspect)
        try #require(
            retained.leases[owner] == allocated && retained.transactions[replacement.id] == owner.project
        )
        _ = try await network.manager.perform(.abort(replacement.id))
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func prepareArrivesDuringReconciliation(journaled: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/cancelRace/journaled=\(journaled) -> no provisional owner"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }

        let network = DelayedPrepare(.inspect)
        let files = try ContainerFiles(home: home, project: "demo", service: "web")
        let owner = Owner(project: "demo", service: "web")
        let change = NetworkChange(
            project: owner.project,
            requests: [owner: [Attachment(NetworkConfig(name: "lan", subnet: "10.2.0.0/24"))]]
        )
        var request = try files.begin(change, deleting: [:], declaration: nil)
        do {
            _ = try await NetworkCoordinator.prepare(&request, networks: network, storage: files)
            Issue.record("Expected a delayed prepare")
        } catch {
            try #require(String(describing: error) == "Prepare still in flight")
        }

        if journaled { try files.deferAbort(request.id) }
        try await #require(throws: Problem.self) { try await network.perform(.inspect) }
        await network.raceWithCancellation()
        let snapshot = try await network.perform(.inspect)
        try #require(snapshot.transactions.isEmpty)
        try await Reconciler.reconcile(
            project: owner.project,
            snapshot: snapshot,
            storage: files,
            networks: network
        )
        if !journaled { try files.simulateCompletion(request.id) }
        let after = try await network.perform(.inspect)
        try #require(after.receipts[request.id]?.decision == .abort)
        try #require(after.transactions.isEmpty && after.leases.isEmpty && after.registrations.isEmpty)
        await NetworkCoordinator.deliverNotices(for: after.instance, storage: files, networks: network)
        try await #require(throws: Problem.self) { try await network.deliver() }
        try trial.finish(.passed)
    }
}


private actor HoldingInspection: NetworkService {
    private let manager = FakeRuntime().networks
    private let file: ContainerFiles
    private var paused: CheckedContinuation<Void, Never>?
    private var didHold = false
    private(set) var sends = 0
    var holding: Bool { paused != nil }

    init(file: ContainerFiles) { self.file = file }
    func release() {
        paused?.resume()
        paused = nil
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .prepare = command { sends += 1 }
        let state = try await manager.perform(command)
        if case .inspect = command, !didHold,
            let id = try file.pendingOperations().first?.change.id,
            try file.candidate(id).enables(.network(id))
        {
            didHold = true
            await withCheckedContinuation { paused = $0 }
        }
        return state
    }
}

extension RecoveryContractTests {
    @Test(arguments: [true, false])
    func closeDuringPrepareInspection(closing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/network/inspectionClose/\(closing)"])
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let channel = HoldingInspection(file: file)
        let daemon = try await setup(FakeRuntime(networkService: channel))
        let input = request(.project(.up, ["app": connected], []))
        let task = Task { await daemon.handle(input) }
        let deadline = ContinuousClock.now + .seconds(20)
        while await !channel.holding && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let reached = await channel.holding
        if closing { await daemon.beginShutdown() }
        await channel.release()
        let result = await task.value
        try #require(reached)
        try #require(await channel.sends == (closing ? 0 : 1))
        try #require((result.code == 0) == !closing)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
