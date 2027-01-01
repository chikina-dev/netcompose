import Domain
import Foundation
import Lifecycle
import NetworkAPI

protocol MemberDriver: Sendable {
    associatedtype Observation: Sendable
    func prepareSource() async throws
    func perform(_ current: CandidateSnapshot, member: CandidateStatus.Member) async throws -> Observation
}

extension MemberDriver {
    func prepareSource() async throws { throw Problem("Only a disk can stage an image") }
}


extension ContainerOwner: MemberDriver {
    func perform(
        _ current: CandidateSnapshot,
        member: CandidateStatus.Member
    ) async throws -> ResourceObservation.Container {
        guard let spec = current.intent.members[name] else { throw Problem("Missing member declaration") }
        let (activation, live) = await observeVM()
        let dependencies = spec.boot?.spec.dependsOn ?? []
        let replacing = current.intent.action == .restart
        let facts = MemberFacts(
            demand: spec.demand,
            activation: activation,
            ownsVM: live,
            replacementStopped: member.replaced,
            allocationReady: member.allocated,
            stopRequested: member.fenced,
            dependencyFailed: dependencies.first { current.status.members[$0]?.failure != nil }
        )

        switch facts.proposal {
        case .stopReplacement:
            return .replaced(try await stopReplacement())
        case .acquire:
            switch try self.dependencies() {
            case .available: break
            case .failed(let dependency):
                if replacing { try await skipReplacement() }
                throw Problem("Waiting for \(dependency)")
            case .pending(let missing):
                try await wait(for: missing)
                return .waiting(missing)
            }
            return .requireAllocation
        case .fence, .enroll:
            guard !member.enrolled else { throw Problem("Activation disappeared") }
            try await enroll(member.lease)
            return spec.demand == .remove ? .fenced : .enrolled
        case .createDisk: return .requireDisk(.materialize)
        case .checkpoint: return .requireDisk(.checkpoint)
        case .dispatch:
            guard let lease = member.attachment else { throw Problem("Missing attachment receipt") }
            return try await dispatch(lease)
        case .stop:
            return .stopped(try await stop())
        case .satisfied:
            guard spec.demand == .remove && !live else { throw Problem("Unobserved activation") }
            return .stopped(try await stoppedTarget())
        case .unavailable(let dependency):
            if replacing { try await skipReplacement() }
            throw Problem("Waiting for \(dependency)")
        }
    }
}


extension DiskOwner: MemberDriver {
    struct Waiting: Error, Sendable {
        let owner: CandidateMember
        let clock: any LifecycleClock
        let limit: ContinuousClock.Instant?
    }

    func perform(
        _ current: CandidateSnapshot,
        member: CandidateStatus.Member
    ) async throws -> DiskObservation {
        guard let demand = member.disk else { throw Problem("Missing disk declaration") }
        return try await apply(demand)
    }
}


extension AllocationOwner: MemberDriver {
    func perform(
        _ current: CandidateSnapshot,
        member: CandidateStatus.Member
    ) async throws -> ResourceObservation.Allocation {
        if member.requiresAttachment { return .attached(try await attachment()) }
        switch current.intent.action {
        case .up where current.intent.members[owner.service]?.allocation == []:
            return .acquired(Lease(instance: InstanceID(), owner: owner, links: [], requests: []))
        case .up, .down: return .acquired(current.status.prepared?[owner])
        case .start, .restart: return .acquired(try await acquire())
        default: throw Problem("No allocation declaration")
        }
    }
}
