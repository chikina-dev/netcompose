import Domain
import Foundation
import NetworkAPI

/// A name locates the declaration. Only the identity reserved at admission
/// can contribute evidence to it.
package struct CandidateMember: Codable, Sendable, Hashable {
    package let name: String
    package let id: ContainerID

    package init(_ name: String, _ id: ContainerID) {
        self.name = name
        self.id = id
    }
}

package enum ResourceObservation: Sendable {
    case network(RegistrationOrder?, [Owner: Lease])
    case container(CandidateMember, Container)
    case disk(CandidateMember, DiskObservation)
    case allocation(CandidateMember, Allocation)
    case failed(CandidateMember, String)

    fileprivate func matches(_ writer: ResourceKey, project: String) -> Bool {
        switch (self, writer) {
        case (.network, .network): true
        case (.container(let target, .stopped(let proof)), .container(let tx, let member)):
            target == member && proof.transaction == tx && proof.id == target.id
                && proof.owner == Owner(project: project, service: target.name)
        case (.container(let target, .replaced(let proof)), .container(let tx, let member)):
            target == member && proof.transaction == tx && proof.id == target.id
                && proof.owner == Owner(project: project, service: target.name)
        case (.disk(let target, let proof), .disk(let tx, let member)):
            target == member && proof.transaction == tx && proof.id == target.id
                && proof.owner == Owner(project: project, service: target.name)
        case (.container(let target, _), .container(_, let owner)),
            (.allocation(let target, _), .allocation(_, let owner)),
            (.failed(let target, _), .container(_, let owner)),
            (.failed(let target, _), .disk(_, let owner)),
            (.failed(let target, _), .allocation(_, let owner)):
            target == owner
        default: false
        }
    }

    package enum Allocation: Sendable {
        case acquired(Lease?)
        case attached(Lease)
    }

    package enum Container: Sendable {
        case replaced(ReplacementStop)
        case stopped(StoppedTarget)
        case fenced, enrolled
        case resident(UUID)
        case waiting([String])
        case settledFailure(String?)
        case requireDisk(DiskDeclaration)
        case requireAllocation
    }
}


package struct CandidateStatus: Equatable, Sendable {
    package struct Member: Encodable, Equatable, Sendable {
        package let target: CandidateMember
        package private(set) var replaced = false
        private enum VM: Codable, Equatable {
            case absent, enrolled
            case resident(UUID)
            case fenced, stopped
            case waiting([String])
            case rejected(String)
            case failed(String)
        }

        private enum Allocation: Codable, Equatable {
            case none, requested
            case ready(Lease?)
            case attached(Lease)
        }

        private enum Disk: Codable, Equatable {
            case unchanged
            case required(DiskDeclaration)
            case observed(DiskDeclaration)
        }

        private var vm = VM.absent
        private var allocation = Allocation.none
        private var storage = Disk.unchanged

        fileprivate init(target: CandidateMember) { self.target = target }

        private struct Stored: Decodable {
            let target: CandidateMember
            let replaced: Bool
            let vm: VM
            let allocation: Allocation
            let storage: Disk
        }

        package init(
            reading data: Data,
            expecting owner: CandidateMember,
            in intent: ProjectIntent,
            project: String
        ) throws {
            let raw = try JSONDecoder().decode(Stored.self, from: data)
            guard raw.target == owner, let spec = intent.members[owner.name] else {
                throw Problem("Observation owner changed")
            }
            self.init(target: owner)
            replaced = raw.replaced
            vm = raw.vm
            allocation = raw.allocation
            storage = raw.storage
            try validate(spec, action: intent.action, project: project)
        }

        fileprivate func validate(_ spec: ProjectIntent.Member, action: Action, project: String) throws {
            let demand = spec.demand
            let invalid = Problem("Inconsistent resource observation: \(target.name)")
            guard !replaced || demand == .replace else { throw invalid }
            if !demand.starts {
                guard allocation == .none, storage == .unchanged,
                    vm == .absent || (demand == .remove && (fenced || stopped))
                else { throw invalid }
                return
            }
            guard !fenced, !stopped, failure == nil || action == .start || action == .restart else {
                throw invalid
            }
            guard demand != .replace || replaced || (allocation == .none && !enrolled && !resident) else {
                throw invalid
            }
            if let missing = waitingDependencies {
                guard action == .restart, demand != .replace || replaced,
                    !missing.isEmpty, missing == Set(missing).sorted(),
                    Set(missing).isSubset(of: spec.boot?.spec.dependsOn ?? []),
                    (allocation == .none && storage == .unchanged)
                        || (attachment != nil && storage == .observed(.verify))
                else { throw invalid }
            }
            if let lease {
                guard lease.owner == Owner(project: project, service: target.name),
                    let spec = spec.boot?.spec, lease.requests == spec.networks,
                    lease.links.count == lease.requests.count,
                    Set(lease.links.map(\.network)) == Set(lease.requests.map(\.network.name))
                else { throw invalid }
            }
            let expected: DiskDeclaration =
                action == .up ? (demand == .create ? .materialize : .checkpoint) : .verify
            switch storage {
            case .unchanged:
                if resident || attachment != nil || (enrolled && action != .up) { throw invalid }
            case .required(let job):
                guard job == expected, allocated, attachment == nil, !resident, vm != .absent else {
                    throw invalid
                }
            case .observed(let job):
                guard job == expected, allocated, vm != .absent else { throw invalid }
            }
            if (enrolled && !allocated) || (resident && attachment == nil) { throw invalid }
        }

        package var enrolled: Bool { vm == .enrolled }
        package var fenced: Bool { vm == .fenced }
        package var stopped: Bool { vm == .stopped }
        package var resident: Bool { attempt != nil }
        package var attempt: UUID? {
            if case .resident(let id) = vm { return id }
            return nil
        }
        package var needsSettlement: Bool {
            if case .rejected = vm { return true }
            return false
        }
        package var waitingDependencies: [String]? {
            if case .waiting(let missing) = vm { return missing }
            return nil
        }
        package var failure: String? {
            if case .rejected(let reason) = vm { return reason }
            if case .failed(let reason) = vm { return reason }
            return nil
        }
        package var materialized: Bool { storage == .observed(.materialize) }

        package var disk: DiskDeclaration? {
            if case .required(let demand) = storage { return demand }
            return nil
        }
        package var allocationRequested: Bool { allocation == .requested }
        package var allocated: Bool {
            switch allocation {
            case .none, .requested: false
            case .ready, .attached: true
            }
        }

        package var requiresAttachment: Bool {
            guard enrolled, case .observed = storage, case .ready = allocation else { return false }
            return true
        }

        package var attachment: Lease? {
            if case .attached(let lease) = allocation { return lease }
            return nil
        }
        package var lease: Lease? {
            if case .ready(let lease) = allocation { return lease }
            return attachment
        }

        fileprivate mutating func accept(
            _ evidence: ResourceObservation,
            demand: ProjectIntent.Demand,
            action: Action
        ) throws {
            if case .container(_, .settledFailure(let detail)) = evidence, case .rejected(let reason) = vm {
                vm = .failed(detail ?? reason)
                return
            }
            guard failure == nil, waitingDependencies == nil, !resident, !stopped else {
                throw Problem("Member already settled")
            }
            if demand == .replace && !replaced {
                switch evidence {
                case .container(_, .replaced), .failed: break
                default: throw Problem("Previous generation not retired")
                }
            }
            switch evidence {
            case .container(_, .replaced) where demand == .replace && !replaced:
                replaced = true
            case .container(_, .fenced) where demand == .remove && !fenced:
                vm = .fenced
            case .container(_, .stopped) where fenced:
                vm = .stopped
            case .container(_, .waiting(let missing)) where action == .restart && demand.starts:
                vm = .waiting(missing)
            case .container(_, .requireAllocation) where demand.starts && allocation == .none && !enrolled:
                allocation = .requested
            case .allocation(_, .acquired(let value)) where allocationRequested:
                allocation = .ready(value)
            case .container(_, .enrolled) where demand.starts && !enrolled && allocated:
                vm = .enrolled
                if action != .up { storage = .required(.verify) }
            case .allocation(_, .attached(let value)) where requiresAttachment:
                allocation = .attached(value)
            case .container(_, .requireDisk(let request)) where enrolled && disk == nil:
                guard storage == .unchanged, request == (demand == .create ? .materialize : .checkpoint)
                else {
                    throw Problem("Disk declaration changed")
                }
                storage = .required(request)
            case .disk(_, let result) where disk == result.declaration:
                storage = .observed(result.declaration)
            case .container(_, .resident(let generation)) where enrolled && attachment != nil:
                guard demand != .create || storage == .observed(.materialize) else {
                    throw Problem("Disk not materialized")
                }
                vm = .resident(generation)
            case .failed(_, let reason):
                vm = .rejected(reason)
            default: throw Problem("Unexpected resource observation for \(target.name)")
            }
        }
    }

    package private(set) var revision: UInt64 = 0
    package private(set) var members: [String: Member]
    package private(set) var prepared: [Owner: Lease]?

    package init(revision: UInt64, members: [String: Member], prepared: [Owner: Lease]?) {
        self.revision = revision
        self.members = members
        self.prepared = prepared
    }

    package init(intent: ProjectIntent, creating: [String: ContainerID]) throws {
        members = [:]
        for (name, spec) in intent.members {
            guard let id = creating[name] ?? spec.prior else {
                throw Problem("Unassigned participant: \(name)")
            }
            members[name] = Member(target: CandidateMember(name, id))
        }
        if intent.action != .up && intent.action != .down { prepared = [:] }
    }

    package var failures: [String: String] { members.compactMapValues(\.failure) }

    package mutating func record(
        _ evidence: ResourceObservation,
        from writer: ResourceKey,
        for intent: ProjectIntent,
        change: NetworkChange
    ) throws {
        guard revision < UInt64(Int64.max) else { throw Problem("Candidate revision exhausted") }
        let snapshot = CandidateSnapshot(intent, change, self)
        guard snapshot.enables(writer), evidence.matches(writer, project: change.project) else {
            throw Problem("Unexpected resource writer")
        }
        switch evidence {
        case .network(_, let leases):
            guard prepared == nil, Set(leases.keys) == Set(change.requests.keys),
                leases.allSatisfy({ key, lease in
                    key == lease.owner && lease.requests == change.requests[key]
                        && (change.instance == nil || lease.instance == change.instance)
                })
            else { throw Problem("Network resources changed") }
            prepared = leases
        case .container(let target, _), .allocation(let target, _),
            .disk(let target, _),
            .failed(let target, _):
            guard let spec = intent.members[target.name],
                var member = members[target.name], member.target == target
            else { throw Problem("Unassigned resource owner") }
            if prepared == nil {
                guard case .container(_, .requireAllocation) = evidence, spec.needsNetworkGrant else {
                    throw Problem("Container has not declared the requested allocation")
                }
            }
            if case .failed = evidence, intent.action != .restart && intent.action != .start {
                throw Problem("Unexpected partial failure")
            }
            if case .allocation(_, .attached(let lease)) = evidence {
                guard lease.owner == Owner(project: change.project, service: target.name),
                    lease.requests == spec.boot?.spec.networks,
                    member.lease == nil || lease == member.lease
                else { throw Problem("Foreign attachment") }
            }
            if case .allocation(_, .acquired(let lease?)) = evidence {
                guard lease.owner == Owner(project: change.project, service: target.name),
                    lease.requests == spec.boot?.spec.networks
                else { throw Problem("Foreign allocation") }
            }
            if case .allocation(_, .acquired(let lease)) = evidence, intent.action == .up {
                let owner = Owner(project: change.project, service: target.name)
                let local =
                    spec.allocation == [] && lease?.requests.isEmpty == true && lease?.links.isEmpty == true
                guard local || lease == prepared?[owner] else {
                    throw Problem("Allocation differs from prepared network")
                }
            }
            try member.accept(evidence, demand: spec.demand, action: intent.action)
            if member.waitingDependencies != nil {
                try member.validate(spec, action: intent.action, project: change.project)
            }
            members[target.name] = member
        }
        revision += 1
    }
}

package struct CandidateSnapshot: Sendable, Equatable {
    package let intent: ProjectIntent
    package let request: NetworkChange
    package let status: CandidateStatus
    package enum Decision: Sendable { case open, withdrawing, committed }
    package let decision: Decision
    package var committed: Bool { decision == .committed }

    package init(
        _ intent: ProjectIntent,
        _ request: NetworkChange,
        _ status: CandidateStatus,
        decision: Decision = .open
    ) {
        self.decision = decision
        self.intent = intent
        self.request = request
        self.status = status
    }
}
