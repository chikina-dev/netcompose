import Domain
import Foundation
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// Count commands at the network boundary, even if the service would
/// silently accept a duplicate release of a missing allocation.
private actor ReleaseProbe: NetworkService {
    private let service = FakeRuntime().networks
    private(set) var releases = [Lease]()

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .release(let lease) = command { releases.append(lease) }
        return try await service.perform(command)
    }
}


/// The sender holds the stopped guest's lease. A matching SQLite record
/// transfers cleanup to the recovery worker. Both may retain evidence.
/// Interruptions drop the delivery, including the reply after a release.
struct ObligationFixture {
    typealias Action = ObligationNode.Action
    private enum Worker { case sender, receiver }
    private struct Execution {
        let worker: Worker
        let permit: MutationPermit
        let ticket: Schedule<ContainerID>.Ticket
    }

    private let files: ContainerFiles
    private let target: ContainerID
    private let owner = Owner(project: "demo", service: "app")
    private let peer = ReleaseProbe()
    private var network: NetworkCoordinator
    private var original: Lease?
    private var acknowledged: NetworkRelease?
    private var interruptions = 0

    private var slot = MutationSlot()
    private var queue = Schedule<ContainerID>()
    private var execution: Execution?

    init(home: URL) async throws {
        let runtime = FakeRuntime(networkService: peer)
        network = NetworkCoordinator(runtime: runtime)
        files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let spec = Spec(image: "app", command: ["run"], networks: [Attachment(NetworkConfig(name: "lan"))])
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        target = try files.activatedFixture(pending).id
    }

    private func journal() throws -> NetworkRelease? {
        let stored = try files.pendingNetworkRelease(target)
        if let stored {
            guard let original, stored.accepts(original), stored == acknowledged else {
                throw ModelViolation.invalid("I6: foreign release record")
            }
        }
        return stored
    }

    private func snapshot() async throws -> NetworkSnapshot {
        try await peer.perform(.inspect)
    }

    func observe() async throws -> ObligationNode {
        let state = try await snapshot()
        let durable = try journal()
        let remote = state.leases[owner]
        let released = await peer.releases
        guard released.allSatisfy({ $0 == original }),
            remote == nil || remote?.id == original?.id,
            state.bindings[owner] == nil
        else { throw ModelViolation.invalid("I6: unexpected allocation") }

        let outcome: ObligationNode.Outcome
        if original == nil {
            outcome = .new
        } else if network.lease != nil || durable != nil {
            outcome = .open
        } else if remote == nil {
            outcome = .done
        } else {
            guard remote?.registration?.transfer != nil, remote?.registration != original?.registration
            else { throw ModelViolation.invalid("I2: cleanup disappeared without a transfer") }
            outcome = .cancelled
        }

        if let execution { try slot.require(execution.permit) }
        return ObligationNode(
            outcome: outcome,
            sender: network.lease != nil,
            receiver: durable != nil,
            accepted: acknowledged != nil,
            runningSender: execution?.worker == .sender,
            runningReceiver: execution?.worker == .receiver,
            wake: queue.next != nil,
            losses: interruptions,
            effects: released.count
        )
    }


    mutating func perform(_ action: Action) async throws {
        switch action {
        case .begin: throw ModelViolation.invalid("Repeated initial event")
        case .accept:
            var definition = try files.networkDefinition()
            definition.declaration.networks["lan"] = NetworkID()
            let defined = try await peer.perform(.define(definition))
            let registration = try #require(defined.registrations[owner])
            let acquired = try await peer.perform(.acquire(.init(registration: registration)))
            let lease = try #require(acquired.leases[owner])
            try #require(registration.accepts(lease))
            original = lease
            network.lease = lease
            network.cleanup = .unconfirmed
            queue.request(target, at: .now)
        case .handoff:
            let lease = try #require(network.lease)
            let release = NetworkRelease(lease, binding: nil)
            let pending = try network.reserveReturn(
                .begin(
                    release,
                    for: target,
                    replacing: nil,
                    clock: ContinuousClock()
                ),
                in: files
            )
            try #require(try files.pendingNetworkRelease(target) == pending)
            acknowledged = pending
        case .forgetSender:
            try #require(try journal() != nil)
            network.lease = nil
        case .interrupt:
            if execution != nil { try relinquish() }
            queue.replace(target, at: nil)
            interruptions += 1
        case .rescan:
            let saved = try journal()
            guard saved != nil || network.lease != nil else { throw ModelViolation.invalid("I2: no owner") }
            queue.request(target, at: .now)
        case .start:
            let due = queue.takeDue(at: .now)
            let ticket = try #require(due.first)
            try #require(due.count == 1 && ticket.key == target)
            guard let permit = slot.claim() else { throw ModelViolation.invalid("I1: concurrent execution") }
            let worker: Worker = try journal() == nil ? .sender : .receiver
            execution = Execution(worker: worker, permit: permit, ticket: ticket)
        case .apply:
            let work = try #require(execution)
            let current = try await snapshot()
            let lease = try #require(current.leases[owner])
            try #require(lease == original)
            if work.worker == .receiver {
                try #require(try journal()?.accepts(lease) == true)
            } else {
                try #require(network.lease == lease)
            }
            try slot.dispatch(work.permit)
            _ = try await network.release(lease, binding: nil, repair: false)
        case .confirm:
            let current = try await snapshot()
            try #require(current.leases[owner] == nil)
            if let saved = try journal() {
                try files.resolveNetworkRelease(saved.resolve(.absent(current), owner: owner, target: target))
            }
            network.lease = nil
            network.cleanup = .clear
            try relinquish()
        case .cancel:
            try await reuseAllocation()
        case .read: break
        }
    }

    private mutating func relinquish() throws {
        let work = try #require(execution)
        slot.release(work.permit)
        queue.finish(work.ticket, next: nil)
        execution = nil
    }

    private mutating func reuseAllocation() async throws {
        let current = try await snapshot()
        let lease = try #require(current.leases[owner])
        try #require(lease == original)
        let reservation = try network.reserveTransfer(
            lease,
            after: nil,
            target: target,
            initiator: UUID(),
            window: AllocationWindow(clock: ContinuousClock(), command: nil),
            in: files
        )
        let transfer = try #require(network.cleanup.record)
        let updated = try await reservation.deliver()
        let receipt = try transfer.resolve(.accepted(#require(updated)), owner: owner, target: target)
        try files.resolveNetworkRelease(receipt)
        network.lease = nil
        network.cleanup = .clear
        queue.replace(target, at: nil)
    }
}
