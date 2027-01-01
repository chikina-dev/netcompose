import Domain
import Foundation
import NetworkAPI
import Networking
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite struct NetworkJournalTests {
    @Test func lostHandoffReplyCannotRotateOrReviveASession() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff -> idempotent until superseded"])
        let networks = FakeRuntime().networks
        let initial = try await networks.perform(.inspect)
        let request = SessionHandoff(instance: initial.instance, previous: initial.session)
        let active = try await networks.receive(.handoff(request), session: initial.session)
        try #require(active.session != initial.session)

        let replay = try await networks.receive(.handoff(request), session: initial.session)
        try #require(replay.session == active.session)

        let next = SessionHandoff(instance: initial.instance, previous: active.session)
        let successor = try await networks.receive(.handoff(next), session: active.session)
        try await #require(throws: Problem.self) {
            try await networks.receive(.handoff(request), session: initial.session)
        }
        try #require(try await networks.perform(.inspect).session == successor.session)
        try trial.finish(.passed)
    }


    @Test func takeoverProtectsTheUnattachedIntervalAndLateAcquire() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/generation -> keep allocation, fence previous attempts"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let app = try Controller(files: files, runtime: runtime)
        let link = Attachment(NetworkConfig(name: "lan", subnet: "10.1.0.0/24"))
        let spec = Spec(image: "app", command: ["run"], networks: [link])
        try await app.apply(.up, spec: spec)

        let initial = try await runtime.networks.perform(.inspect)
        let first = try #require(initial.leases[app.owner])
        let oldBinding = try #require(initial.bindings[app.owner])
        try await app.apply(.restart)
        let next = try await runtime.networks.perform(.inspect)
        let current = try #require(next.leases[app.owner])
        let nextBinding = try #require(next.bindings[app.owner])
        try #require(first.id == current.id)
        try #require(first.links == current.links)
        try #require(first.registration?.generation != current.registration?.generation)
        try #require(oldBinding.id != nextBinding.id)
        try await #require(throws: Problem.self) { try await runtime.networks.perform(.detach(oldBinding)) }
        try await #require(throws: Problem.self) { try await runtime.networks.perform(.release(first)) }
        try #require(try await runtime.networks.perform(.inspect).isActive(nextBinding))

        try await app.apply(.stop)
        let stopped = try await runtime.networks.perform(.inspect)
        let prior = try #require(stopped.registrations[app.owner])
        try #require(stopped.leases[app.owner] == nil)

        let operation = UUID()
        let updated = try await runtime.networks.perform(.advance(prior, operation))
        let replay = try await runtime.networks.perform(.advance(prior, operation))
        try #require(updated.registrations == replay.registrations)
        try await #require(throws: Problem.self) {
            try await runtime.networks.perform(.advance(prior, UUID()))
        }
        try await #require(throws: Problem.self) {
            try await runtime.networks.perform(.acquire(NetworkAcquisition(registration: prior)))
        }
        try #require(try await runtime.networks.perform(.inspect).leases.isEmpty)
        try await app.apply(.down)
        try #require(try await runtime.networks.perform(.inspect).registrations.isEmpty)
        try trial.finish(.passed)
    }


    @Test func decisionEvidenceIsIndependentOfTheCurrentLease() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/decision -> distinguish replacement, missing and conflict"
        ])
        let project = "demo"
        let initial = InstanceID()
        var change = NetworkChange(project: project, requests: [:], subnets: ["10.1.0.0/24"])
        change.desired = Declaration()
        change.instance = initial
        let request = change
        func decision(_ snapshot: NetworkSnapshot?) throws -> RecoveryPlanner.ProjectDecision {
            try RecoveryPlanner.project(
                request,
                committed: true,
                removing: [:],
                foreground: [:],
                network: snapshot
            )
        }

        try #require(try decision(nil).transaction == nil)
        var same = NetworkSnapshot(instance: initial)
        same.declarations[project] = request.desired
        try #require(try decision(same).committed == request.id)
        same.declarations[project]?.revision += 1
        try #require(throws: Problem.self) { try decision(same) }
        same.receipts[request.id] = NetworkReceipt(
            project: project,
            projectID: request.desired?.id,
            decision: .abort
        )
        try #require(throws: Problem.self) { try decision(same) }

        // A valid receipt proves the decision even if the guest exited and its lease is gone.
        same.receipts[request.id] = NetworkReceipt(
            project: project,
            projectID: request.desired?.id,
            decision: .commit
        )
        try #require(try decision(same).committed == request.id)
        let replaced = NetworkSnapshot(instance: InstanceID())
        try #require(try decision(replaced).committed == request.id)
        try trial.finish(.passed)
    }


    @Test func oldOwnerCannotReattachAfterRecreationWithTheSameMAC() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/recreate -> preserve MAC, reject old allocation authority"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let controller = try Controller(files: files, runtime: runtime)
        let link = Attachment(NetworkConfig(name: "lan", subnet: "10.1.0.0/24"), ip: "10.1.0.3")
        let spec = Spec(image: "app", command: ["run"], networks: [link])
        try await controller.apply(.up, spec: spec)
        let first = try await runtime.networks.perform(.inspect)
        let old = try #require(first.bindings[controller.owner])
        let registration = try #require(first.registrations[controller.owner])
        try await controller.apply(.down)
        await #expect(throws: Problem.self) { try await controller.apply(.up, spec: spec) }
        let replacement = try Controller(files: files, runtime: runtime)
        try await replacement.apply(.up, spec: spec)
        let next = try await runtime.networks.perform(.inspect)
        let live = try #require(next.bindings[replacement.owner])
        try #require(old.lease.links.first?.mac == live.lease.links.first?.mac)
        try #require(next.registrations[replacement.owner]?.identity != registration.identity)

        try await #require(throws: Problem.self) {
            try await runtime.networks.perform(.acquire(NetworkAcquisition(registration: registration)))
        }
        try await #require(throws: Problem.self) { try await runtime.networks.perform(.attach(old)) }
        try await #require(throws: Problem.self) { try await runtime.networks.perform(.detach(old)) }
        try await runtime.networks.perform(.release(old.lease))
        try #require(try await runtime.networks.perform(.inspect).isActive(live))
        try await replacement.apply(.down)
        try trial.finish(.passed)
    }


    @Test func oldNoticeIsDiscardedOnlyAfterInstanceReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/noticeReplacement -> no delivery to successor"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "worker")
        let old = FakeRuntime().networks
        let change = NetworkChange(project: "demo", requests: [:], subnets: ["10.1.0.0/24"])
        var request = try files.begin(change, deleting: [:], declaration: nil)
        _ = try await NetworkCoordinator.prepare(&request, networks: old, storage: files)
        try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        try await old.perform(.commit(request.id))
        try files.simulateCompletion(request.id)
        try NetworkReservationStore.clear(in: home, project: "demo")
        let reopened = try ContainerFiles(home: home, project: "other", service: "other")
        try #require(try reopened.pendingAcknowledgements().count == 1)

        let replacement = FakeRuntime().networks
        let current = try await replacement.perform(.inspect)
        try #require(current.instance != old.instance)
        await NetworkCoordinator.deliverNotices(
            for: current.instance,
            storage: reopened,
            networks: replacement
        )
        try #require(try reopened.pendingAcknowledgements().isEmpty)
        try #require(try await old.perform(.inspect).receipts[request.id] != nil)
        try #require(try await replacement.perform(.inspect).receipts.isEmpty)
        try trial.finish(.passed)
    }


    @Test func cancellationBeforePreparePreventsLateRegistration() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/earlyAbort -> no registration"])
        let runtime = FakeRuntime()
        let networks = runtime.networks
        let initial = try await networks.perform(.inspect)
        var request = NetworkChange(project: "demo", requests: [:], subnets: ["10.1.0.0/24"])
        request.desired = Declaration()
        request.instance = initial.instance
        request.order = RegistrationOrder(session: initial.session, number: 1)
        let target = try #require(try PrepareTarget(request))
        let order = try #require(request.order)
        try await networks.perform(.cancelPrepare(target, order))
        try await #require(throws: Problem.self) { try await networks.perform(.prepare(request)) }
        let state = try await networks.perform(.inspect)
        try #require(state.transactions.isEmpty)
        try #require(state.registrations.isEmpty)
        try #require(state.leases.isEmpty)
        try trial.finish(.passed)
    }


    @Test(arguments: [RecoveryScenario.Timing.before, .after])
    func acknowledgementAndConfirmationCannotCommitSeparately(_ timing: RecoveryScenario.Timing) async throws
    {
        let trial = try Evidence.Trial([
            "boundary/constructed/ack/\(timing) -> retain decision until delivery is durable"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "job")
        let network = FakeRuntime().networks
        let change = NetworkChange(project: "demo", requests: [:], subnets: ["10.1.0.0/24"])
        var request = try files.begin(change, deleting: [:], declaration: nil)
        _ = try await NetworkCoordinator.prepare(&request, networks: network, storage: files)
        try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        let fault = try WriteInterruption(in: home, acknowledgement: timing)
        let pending = try await #require(throws: RecoveryPending.self) {
            try await Reconciler.commit(request, storage: files, networks: network)
        }
        try #require(fault.observed(pending.description))
        try fault.remove()

        let reopened = try ContainerFiles(home: home, project: "demo", service: "job")
        try #require(try reopened.pendingOperation()?.committed == true)
        try #require(try reopened.pendingAcknowledgements().isEmpty)
        let receipt = try await network.perform(.inspect)
        try #require(receipt.receipts[request.id]?.decision == .commit)
        try reopened.simulateCompletion(request.id)
        try #require(try reopened.pendingOperation() == nil)
        try #require(try reopened.pendingAcknowledgements().map(\.transaction) == [request.id])
        try trial.finish(.passed)
    }


    @Test(arguments: [NetworkDecision.commit, .abort])
    func receiptsSurviveLaterTransactionsAndDatabaseReopen(_ decision: NetworkDecision) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/receipts/\(decision.rawValue) -> acknowledge independently"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "job")
        let networks = FakeRuntime().networks
        var transactions = [TransactionID]()
        for _ in 1...2 {
            let change = NetworkChange(project: "demo", requests: [:], subnets: ["10.1.0.0/24"])
            var request = try files.begin(change, deleting: [:], declaration: nil)
            let state = try await NetworkCoordinator.prepare(&request, networks: networks, storage: files)
            let saved = try #require(try files.pendingOperation())
            try #require(saved.change.instance == state.instance)
            try #require(state.leases.isEmpty)
            try #require(saved.change.order == nil)
            transactions.append(request.id)

            switch decision {
            case .commit:
                try files.decide(request.id, activating: [], leases: [:], declaration: nil)
                try await networks.perform(.commit(request.id))
                try files.simulateCompletion(request.id)
            case .abort:
                try files.deferAbort(request.id)
                try await networks.perform(.abort(request.id))
                try files.finishAbort(AbortCompletion(project: files.project, id: request.id))
            }
            try await #require(throws: Problem.self) { try await networks.perform(.prepare(request)) }
        }

        let reopened = try ContainerFiles(home: home, project: "demo", service: "job")
        try #require(try reopened.pendingOperation() == nil)
        let pending = try reopened.pendingAcknowledgements()
        try #require(Set(pending.map(\.transaction)) == Set(transactions))
        let observed = try await networks.perform(.inspect)
        try #require(observed.receipts.count == 2)
        try #require(observed.receipts.values.allSatisfy { $0.decision == decision })

        let handoff = SessionHandoff(instance: observed.instance, previous: observed.session)
        let inherited = try await networks.receive(.handoff(handoff), session: observed.session)
        try #require(inherited.session != observed.session && inherited.receipts == observed.receipts)

        let lost = try #require(pending.first)
        try await networks.perform(.acknowledge(lost))
        let intermediate = try await networks.perform(.inspect)
        try #require(intermediate.receipts.count == 1)
        try #require(intermediate.receipts[lost.transaction] == nil)

        await NetworkCoordinator.deliverNotices(for: observed.instance, storage: reopened, networks: networks)
        try #require(try reopened.pendingAcknowledgements().isEmpty)
        try #require(try await networks.perform(.inspect).receipts.isEmpty)
        try trial.finish(.passed)
    }
}
