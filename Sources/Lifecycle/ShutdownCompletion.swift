import CaseKinds
import Domain
import Foundation
import NetworkAPI

package enum ShutdownPhase: String, CaseIterable, Codable, Sendable {
    case guests, network, networkProcess
}

/// Version and membership must travel together, including progress made
/// by the current recovery attempt. A snapshot alone cannot clear work.
package struct ShutdownTarget: Equatable, Sendable {
    package let revision: UUID?
    package let phase: ShutdownPhase
    package let projects: Set<String>
    package let attempt: Int
    package let verified: Bool?
    package let identities: [String: ProjectID]?
    package let retired: [String: ProjectID]?

    package init(
        revision: UUID?,
        phase: ShutdownPhase,
        projects: Set<String>,
        attempt: Int,
        verified: Bool?,
        identities: [String: ProjectID]?,
        retired: [String: ProjectID]?
    ) {
        self.revision = revision
        self.phase = phase
        self.projects = projects
        self.attempt = attempt
        self.verified = verified
        self.identities = identities
        self.retired = retired
    }

    /// A later project cannot prove that the previous home was empty.
    /// A project retired after shutdown still has its own receipt to prove.
    package var requiresVacantHome: Bool { projects.isEmpty && verified != true }

    package var permitsAutomaticRecovery: Bool {
        verified == true || (0..<3).contains(attempt)
    }

    package func retiredOwner(of name: String) -> ProjectID? {
        guard projects.contains(name), let id = identities?[name], retired?[name] == id else { return nil }
        return id
    }

    /// The shutdown fence follows a project generation, never its name.
    /// An explicit command on a newly bound generation still passes the
    /// ordinary membership and admission checks for that generation.
    package func permitsExplicitCommand(in name: String, current: ProjectID) -> Bool {
        guard projects.contains(name) else { return true }
        if let retired = retiredOwner(of: name) { return retired != current }
        return identities?[name] == current
    }

    package var outstanding: Set<String> {
        projects.filter { retiredOwner(of: $0) == nil }
    }
}


@Receipt
package struct ShutdownCompletion: ~Copyable, Sendable {
    package let target: ShutdownTarget
    package let recovered: Set<String>
}


package enum HomeRecovery {
    /// A verified network handoff is issued only after the session has
    /// restored its reservations. A detached snapshot is not a session.
    package static func complete(
        _ handoff: ShutdownTarget,
        recovered: consuming VerifiedRecovery,
        in store: any LifecycleStorage,
        session: NetworkSession.Ready,
        unavailable: Set<String>,
        builderInUse: Bool
    ) throws {
        let network = recovered.network
        let epoch = NetworkEpoch(session.snapshot)
        try epoch.verify(network)
        let pending = try store.includingRetirements(since: handoff)
        guard pending.attempt > 0 else { throw Problem("Unreserved shutdown recovery") }
        let work = store.durableWork()
        let current = RecoveryPlanner.projects(local: try work.verifiedProjects(), network: network)
        let unfinished = work.unfinished.union(work.isolation.keys).union(unavailable)
        let builder = try RecoveryPlanner.builder(network, inUse: builderInUse)
        let proof = try verify(
            pending,
            recovered: recovered,
            current: current,
            remaining: unfinished,
            sessionConfirmed: true,
            builderConfirmed: builder.isEmpty
        )
        try store.complete(proof)
    }

    static func verify(
        _ handoff: ShutdownTarget,
        recovered: consuming VerifiedRecovery,
        current: Set<String>,
        remaining: Set<String>,
        sessionConfirmed: Bool,
        builderConfirmed: Bool
    ) throws -> ShutdownCompletion {
        let targets = Set(recovered.targets)
        guard sessionConfirmed, builderConfirmed, remaining.isEmpty,
            targets.isSuperset(of: handoff.outstanding), targets.isSuperset(of: current)
        else { throw Problem("Incomplete home recovery") }

        return ShutdownCompletion(target: handoff, recovered: targets)
    }
}


/// The VM is the only hard prerequisite. A failed history write leaves
/// shutdown incomplete but cannot suppress an independent network release.
struct ShutdownResources: ResourceReconciliation {
    enum Proposal: CaseIterable { case vm, stop, exit, allocation }

    let owner: Controller
    var observations = [Proposal: Swift.Result<Void, Error>]()

    func nextProposal() async -> Proposal? {
        if await owner.hasGuest { return .vm }
        return Proposal.allCases.first { $0 != .vm && observations[$0] == nil }
    }

    mutating func apply(_ proposal: Proposal) async throws {
        let member = owner
        do {
            try await Controller.withMutations([member]) { slots in
                let permit = try slots.permit(for: member)
                switch proposal {
                case .vm: try await member.retireForShutdown(permit)
                case .stop: try await member.saveShutdownStop(permit)
                case .exit: try await member.saveShutdownExit(permit)
                case .allocation:
                    let claim = try await member.allocationReturn(using: permit)
                    try await claim.apply(to: member, using: permit)
                }
            }
            observations[proposal] = .success(())
        } catch {
            if proposal == .vm { throw error }
            observations[proposal] = .failure(error)
        }
    }

    func resolve() throws {
        let errors = Proposal.allCases.compactMap { key -> String? in
            guard case .failure(let error) = observations[key] else { return nil }
            return String(describing: error)
        }
        if !errors.isEmpty { throw Problem(errors.joined(separator: ". ")) }
    }
}


extension Controller {
    package nonisolated func shutdown() async throws {
        await closeAdmission()
        try await Controller.withMutations([self]) { slots in
            try await self.freezeForShutdown(using: slots.permit(for: self))
        }
        try await ShutdownResources(owner: self).converge(on: launches.resources, as: .shutdown(identity))
    }
}
