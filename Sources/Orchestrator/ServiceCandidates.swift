import Domain
import Foundation
@_spi(Orchestration) import Lifecycle

/// The queue revision is only a wakeup. A wait is satisfied by an
/// observation of the original candidate or its exact terminal receipt.
struct ServiceDependencies: Sendable {
    enum Outcome: Sendable {
        case available
        case failed(String)
        case pending([String])
    }

    private struct Peer: Sendable {
        let id: TransactionID
        let member: CandidateMember
        let gate: LaunchPublication
        let controller: Controller
        let observe: @Sendable () throws -> ServiceObservation
    }

    private let intent: ProjectIntent
    private let peers: [String: Peer]
    let queue: ResourceQueue

    init(_ intent: ProjectIntent, projects: [ProjectResources]) throws {
        guard let first = projects.first, let anchor = first.targets.first else {
            throw Problem("Empty service selection")
        }
        queue = anchor.controller.launches.resources
        self.intent = intent
        var registered = [String: Peer]()
        for project in projects {
            guard let participant = project.targets.first else { throw Problem("Missing candidate") }
            let owner = participant.change.owner
            guard
                let gate = project.gates[owner], let id = intent.members[owner.service]?.prior,
                project.intent.members[owner.service]?.prior == id, registered[owner.service] == nil
            else { throw Problem("Missing service identity") }
            let member = CandidateMember(owner.service, id)
            let transaction = project.transaction
            let journal = project.storage
            registered[owner.service] = Peer(
                id: project.transaction,
                member: member,
                gate: gate,
                controller: participant.controller,
                observe: {
                    try journal.observeService(member, candidate: transaction, request: intent.operation)
                }
            )
        }
        guard registered.count == intent.members.count else { throw Problem("Incomplete service selection") }
        peers = registered
    }

    private func observe(_ peer: Peer) throws -> ServiceObservation {
        let result = try peer.observe()
        guard result == .detached else { return result }
        // Internal selections without a CLI request have no request_members row.
        if let expected = intent.members[peer.member.name]?.preserving {
            return peer.controller.availability.stillPublishes(expected) ? .achieved : .failed
        }
        return peer.gate.isPublished ? .achieved : .failed
    }

    func waiting(
        for key: CandidateMember,
        status: CandidateStatus.Member
    ) async throws -> [ResourceQueue.Version] {
        guard let member = intent.members[key.name], member.prior == key.id else {
            throw Problem("Service identity changed")
        }
        let retiring = member.demand == .replace && !status.replaced
        let names = retiring ? replacingDependents(of: key.name) : member.boot?.spec.dependsOn ?? []
        var inputs = [ResourceQueue.Version]()
        for name in names {
            guard let peer = peers[name] else { continue }
            let resource = ResourceQueue.Key.project(peer.id)
            let version = await queue.version(of: resource)
            switch try observe(peer) {
            case .active(let stopped) where !retiring || !stopped:
                guard let version else { throw Problem("Missing service owner: \(name)") }
                inputs.append(version)
            default: break
            }
        }
        return inputs
    }

    private func replacingDependents(of dependency: String) -> [String] {
        intent.members.compactMap { name, member in
            member.demand == .replace && member.boot?.spec.dependsOn.contains(dependency) == true
                ? name : nil
        }.sorted()
    }

    /// Completion of a failed peer releases its queue slot, not its VM.
    /// Reject this member in its own candidate so the failure is durable.
    func requireRetiredDependents(of dependency: String) async throws {
        for name in replacingDependents(of: dependency) {
            guard let peer = peers[name] else { throw Problem("Missing dependent: \(name)") }
            switch try observe(peer) {
            case .achieved, .active(replaced: true): continue
            case .active(replaced: false), .failed, .pending, .detached:
                guard await peer.controller.residentAttempt == nil else {
                    throw Problem("Waiting for \(name) to stop")
                }
            }
        }
    }

    func dependencies(of name: String) throws -> Outcome {
        var missing = [String]()
        for dependency in intent.members[name]?.boot?.spec.dependsOn ?? [] {
            guard let peer = peers[dependency] else { continue }
            switch try observe(peer) {
            case .achieved: continue
            case .active, .pending:
                guard intent.action == .restart else { return .failed(dependency) }
                missing.append(dependency)
            case .failed, .detached: return .failed(dependency)
            }
        }
        return missing.isEmpty ? .available : .pending(missing.sorted())
    }
}


struct ServiceCandidates: Sendable {
    let projects: [ProjectResources]
    private let links: ServiceDependencies
    private let selection: ServiceReceipts.Selection

    init(_ projects: [ProjectResources], _ intent: ProjectIntent) throws {
        let dependencies = try ServiceDependencies(intent, projects: projects)
        links = dependencies
        selection = ServiceReceipts.Selection(intent)
        self.projects = projects.map { $0.scheduled(with: dependencies) }
    }

    func enqueue(
        cancellation: CancellationFence,
        notice: ResourceNotice? = nil
    ) async throws -> ServiceReceipts {
        let entries = projects.map {
            (ResourceQueue.Key.project($0.transaction), CandidateReconciliation($0))
        }
        let receipts = try await links.queue.submitGroup(entries, cancellation: cancellation, notice: notice)
        return ServiceReceipts(selection: selection, receipts: receipts)
    }

    func result() async throws -> [ContainerStatus] {
        let cancellation = CancellationFence()
        return try await withTaskCancellationHandler {
            let reports = try await enqueue(cancellation: cancellation)
            for receipt in reports.receipts { _ = try? await receipt.value() }
            guard let outcome = await reports.read() else { throw Problem("Missing service receipts") }
            return try outcome.get()
        } onCancel: {
            cancellation.revoke()
        }
    }
}


struct ServiceReceipts: Sendable {
    struct Selection: Sendable {
        let names: [String]
        let dependencies: [String: [String]]

        init(_ intent: ProjectIntent) {
            names = intent.order
            dependencies =
                intent.action == .start
                ? intent.members.mapValues { $0.boot?.spec.dependsOn ?? [] } : [:]
        }
    }

    let selection: Selection
    let receipts: [ResourceResult<[ContainerStatus]>]

    func read() async -> Result<[ContainerStatus], Error>? {
        var outcomes = [String: Result<[ContainerStatus], Error>]()
        for (name, receipt) in zip(selection.names, receipts) {
            guard let outcome = await receipt.observation() else { return nil }
            outcomes[name] = outcome
        }
        return Result { try report(outcomes) }
    }

    private func report(_ outcomes: [String: Result<[ContainerStatus], Error>]) throws -> [ContainerStatus] {
        let failures = outcomes.values.compactMap { outcome -> Error? in
            if case .failure(let error) = outcome { return error }
            return nil
        }
        if failures.count == 1, let pending = failures.first as? RecoveryPending { throw pending }
        var report = ServiceResults()
        let unavailable = Set(
            outcomes.compactMap { name, outcome in
                if case .failure = outcome { return name }
                return nil
            }
        )
        for name in selection.names {
            guard let outcome = outcomes[name] else { throw Problem("Missing service result") }
            switch outcome {
            case .success(let values): report.succeeded += values
            case .failure(let error):
                if let dependency = selection.dependencies[name]?.first(where: unavailable.contains) {
                    report.wait(name, for: dependency)
                } else if let partial = error as? ServiceResults {
                    report.include(partial)
                } else {
                    report.record(error, for: name)
                }
            }
        }
        return try report.result()
    }
}
