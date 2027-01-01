import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// Only work owned by a previous declaration can be delivered here.
/// Admission itself has no abort or lease-return capability.
struct NetworkPrerequisites: ResourceReconciliation {
    enum Key: Equatable, Sendable {
        case disk(ContainerID)
        case network(TransactionID)
        case container(ContainerID)
        case allocation(ContainerID)
    }

    let anchor: Controller
    let action: Action
    let command: (any CommandAuthority)?
    private var pending = [Key]()
    private enum Allocation {
        case observed(Controller, NetworkSnapshot, selected: Bool)
        case retained(Controller, AllocationRelease)
    }
    private var disks = [ContainerID: Controller]()
    private var owners = [ContainerID: Allocation]()
    private var preparation: PreparationPermit?

    static func observe(
        _ members: [Controller],
        in snapshot: NetworkSnapshot,
        for request: CommandPreparation,
        using permit: PreparationPermit
    ) async throws {
        guard let first = members.first else { return }
        var resources = Self(anchor: first, action: request.action, command: nil, preparation: permit)
        for member in members {
            try permit.check(at: member.clock.now)
            guard let id = await member.containerID else { continue }
            let selected = request.includes(member.owner)
            let owner = Allocation.observed(member, snapshot, selected: selected)
            guard resources.owners.updateValue(owner, forKey: id) == nil else {
                throw Problem("Duplicate preparation owner")
            }
            if selected && request.action != .down { resources.pending.append(.container(id)) }
            resources.pending.append(.allocation(id))
        }
        try await resources.converge(on: first.launches.resources)
    }

    static func review(
        _ members: [Controller],
        before action: Action,
        command: (any CommandAuthority)?
    ) async throws {
        guard action != .stop, let first = members.first else { return }
        var resources = Self(anchor: first, action: action, command: command)
        if action == .up || action == .down, let id = try first.pendingNetworkAbort() {
            resources.pending.append(.network(id))
        }
        for member in members {
            if action != .down, let id = try await member.pendingLogOwner {
                guard resources.disks.updateValue(member, forKey: id) == nil else {
                    throw Problem("Duplicate log owner")
                }
                resources.pending.append(.disk(id))
            }
            guard let release = try await member.outstandingAllocation() else { continue }
            guard let id = release.target,
                resources.owners.updateValue(.retained(member, release), forKey: id) == nil
            else { throw Problem("Missing or duplicate allocation owner") }
            resources.pending.append(.allocation(id))
        }
        if !resources.pending.isEmpty { try await resources.converge(on: first.launches.resources) }
    }

    func nextProposal() -> Key? { pending.first }

    mutating func apply(_ key: Key) async throws {
        guard key == pending.first else { throw Problem("Superseded network work") }
        try Task.checkCancellation()
        try command?.check()
        try preparation?.check(at: anchor.clock.now)
        switch key {
        case .disk(let id):
            guard let member = disks[id] else { throw Problem("Missing log owner") }
            try await DiskResource.reconcile(id, on: member)
        case .container(let id):
            guard case .observed(let member, _, true) = owners[id], await member.containerID == id else {
                throw Problem("Superseded dispatch observation")
            }
            try await member.settleStoppedDispatch()
        case .network(let id):
            do {
                try await anchor.reviewAbort(id)
            } catch let deferred as NetworkRetryDeferred {
                let clock = anchor.clock
                let wait = NetworkRetrySchedule.remaining(until: deferred.until, at: clock.wallNow)
                let wake = clock.now + wait
                guard wait > .zero, (command?.deadline).map({ wake < $0 }) != false else { throw deferred }
                try await clock.sleep(until: wake, tolerance: nil)
                return
            }
        case .allocation(let id):
            switch owners[id] {
            case .retained(let member, let release):
                try await release.prepare(member, for: action)
            case .observed(let member, let snapshot, let selected):
                guard await member.containerID == id else { throw Problem("Allocation owner changed") }
                if selected, action == .up,
                    try await member.reconcileNetworkWork(beforeLaunch: false)
                {
                    break
                }
                let needed = await member.needsNetworkObservation
                if needed || (selected && (action == .down || action == .up)) {
                    try await member.recoverStoppedNetwork(observed: snapshot)
                }
            case nil:
                throw Problem("Missing return observation")
            }
        }
        pending.removeFirst()
    }

    func resolve() throws {
        guard pending.isEmpty else { throw Problem("Network prerequisites pending") }
    }
}


/// Unlike discovery, a final ownership check must pass the active network
/// session gate. Its caller only receives an observation, never the driver.
struct NetworkSurvey: ResourceReconciliation {
    enum Proposal { case inspect }
    private let networks: any NetworkService
    private var snapshot: NetworkSnapshot?

    init(networks: any NetworkService) { self.networks = networks }

    func nextProposal() -> Proposal? { snapshot == nil ? .inspect : nil }

    mutating func apply(_ proposal: Proposal) async throws {
        guard nextProposal() == proposal else { throw Problem("Network survey already delivered") }
        try Task.checkCancellation()
        snapshot = try await networks.inspect()
    }

    func resolve() throws -> NetworkSnapshot {
        guard let snapshot else { throw Problem("Missing network survey") }
        return snapshot
    }
}
