import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

struct ProjectResources: Sendable {
    private(set) var intent: ProjectIntent
    private let assignment: CandidateAssignment
    let request: NetworkChange
    let storage: any ProjectJournal
    let networks: any NetworkService
    let excluding: [String: Set<String>]
    private(set) var targets: [Participant]
    private(set) var peers: ServiceDependencies?
    let publication: BatchPublication
    let gates: [Owner: LaunchPublication]

    func beginWithdrawal(failure: String? = nil) throws {
        try assignment.withdraw(transaction, in: storage, failure: failure)
    }

    func withdrawal(_ snapshot: CandidateSnapshot, on queue: ResourceQueue) -> CandidateWithdrawal {
        CandidateWithdrawal(
            work: targets,
            assignment: assignment,
            decision: snapshot,
            storage: storage,
            networks: networks,
            queue: queue
        )
    }

    func authorizeDelivery(_ snapshot: CandidateSnapshot) throws -> CandidateDeliveryPermit {
        guard transaction == snapshot.request.id else { throw Problem("Candidate transaction changed") }
        return try assignment.delivery(for: transaction, in: storage)
    }

    var transaction: TransactionID { request.id }

    init(
        _ intent: ProjectIntent,
        assignment: CandidateAssignment,
        request: NetworkChange,
        work: [Work],
        network: any NetworkService,
        excluding: [String: Set<String>]
    ) throws {
        self.assignment = assignment
        self.intent = intent
        self.request = request
        targets = work.map(Participant.init)
        self.networks = network
        self.storage = try assignment.journal(for: request.id, on: work[0].controller)
        self.excluding = excluding
        let candidates = work.filter { $0.change.steps.contains(.start) }.map(\.change.owner)
        let batch = BatchPublication(
            transaction: request.id,
            project: work[0].controller.publications,
            participants: intent.action == .up ? Set(candidates) : nil
        )
        publication = batch
        gates = Dictionary(
            uniqueKeysWithValues: work.map { item in
                let gate =
                    intent.action == .up || intent.action == .down
                    ? batch : BatchPublication(transaction: request.id, project: item.controller.publications)
                return (item.change.owner, LaunchPublication(gate))
            }
        )
    }

    func scheduled(with peers: ServiceDependencies) -> Self {
        var project = self
        project.peers = peers
        return project
    }

    func resolve(_ images: [String: BootConfig], against current: CandidateSnapshot) throws -> Self {
        var updated = self
        updated.targets = try targets.map { try $0.resolved(images) }
        updated.intent = try storage.resolveImages(images, against: current)
        return updated
    }

    func snapshot() throws -> CandidateSnapshot {
        let current = try storage.candidate(transaction)
        guard current.intent == intent else { throw Problem("Project declaration changed") }
        return current
    }

    var networkOwner: NetworkOwner {
        let resource = NetworkResource(networks)
        return NetworkOwner(
            key: .network(transaction),
            prepare: { try await resource.prepare($0, using: $1, storage: storage) },
            record: { prepared, writer in
                try storage.record(
                    .network(prepared.order, prepared.leases),
                    from: writer,
                    against: prepared.snapshot
                )
                publication.beginPreparation()
            }
        )
    }
}

/// Exactly one physical owner and its gate. No lookup of other controllers.
struct MemberRegistration: Sendable {
    let key: CandidateMember
    fileprivate let peers: ServiceDependencies?
    fileprivate let target: Participant
    fileprivate let removalDependents: [Controller]
    fileprivate let gate: LaunchPublication
    fileprivate let storage: any ProjectJournal
    fileprivate let intent: ProjectIntent
    fileprivate let excluding: [String: Set<String>]

    init(_ target: Participant, in project: ProjectResources, current: CandidateSnapshot) throws {
        let owner = target.change.owner
        guard let key = current.status.members[owner.service]?.target, let gate = project.gates[owner],
            target.controller.owner == owner, gate.transaction == current.request.id
        else { throw Problem("Missing member binding") }
        self.key = key
        peers = project.peers
        self.target = target
        removalDependents =
            project.intent.action == .down
            ? project.targets.compactMap { peer in
                guard peer.change.prior?.boot.spec.dependsOn.contains(owner.service) == true else {
                    return nil
                }
                return peer.controller
            } : []
        self.gate = gate
        storage = project.storage
        intent = current.intent
        excluding = project.excluding
    }

    var container: MemberBinding<ContainerOwner> {
        MemberBinding(
            source: self,
            writer: .container(gate.transaction, key),
            driver: { ContainerOwner(access: $0) },
            wrap: { .container(key, $0) }
        )
    }

    var disk: MemberBinding<DiskOwner> {
        MemberBinding(
            source: self,
            writer: .disk(gate.transaction, key),
            driver: { DiskOwner(access: $0) },
            wrap: { .disk(key, $0) }
        )
    }

    var allocation: MemberBinding<AllocationOwner> {
        MemberBinding(
            source: self,
            writer: .allocation(gate.transaction, key),
            driver: { AllocationOwner(access: $0) },
            wrap: { .allocation(key, $0) }
        )
    }
}


/// Admission owns the slot. A resource receives only its own commands,
/// never the controller, the slot or a way to choose the writer.
private struct Delivery: Sendable {
    let registration: CandidateWriter
    let removalOrder: StopBlockers
    let peers: ServiceDependencies?
    let item: Work
    let gate: LaunchPublication
    let key: CandidateMember
    let intent: ProjectIntent
    let excluding: [String: Set<String>]

    var transaction: TransactionID { gate.transaction }
}

struct MemberBinding<Driver: MemberDriver>: CandidateOwner {
    fileprivate let source: MemberRegistration
    let writer: ResourceKey
    fileprivate let driver: @Sendable (Delivery) -> Driver
    fileprivate let wrap: @Sendable (Driver.Observation) -> ResourceObservation


    func reconcile(_ current: CandidateSnapshot, using registration: CandidateWriter) async throws {
        guard registration.key == writer else { throw Problem("Foreign member registration") }
        let key = source.key
        let storage = source.storage
        let intent = source.intent
        guard current.intent == intent, current.enables(writer),
            let status = current.status.members[key.name], status.target == key,
            source.target.change.owner == Owner(project: current.request.project, service: key.name)
        else { throw Problem("Missing admitted member") }

        try await source.target.borrow { item in
            try Task.checkCancellation()
            let context = Delivery(
                registration: registration,
                removalOrder: await StopBlockers(source.removalDependents),
                peers: source.peers,
                item: item,
                gate: source.gate,
                key: key,
                intent: intent,
                excluding: source.excluding
            )
            let role = driver(context)
            if current.stagingKeys.contains(writer) {
                // The network owner may have recorded its own disjoint fact.
                // The disk store rechecks the creation reservation itself.
                try await role.prepareSource()
                return
            }
            let latest = try storage.candidate(context.transaction)
            guard latest == current || latest.stillAuthorizes(writer, observed: current) else {
                throw Problem("Stale member observation")
            }

            let observation: ResourceObservation
            do {
                observation = wrap(try await role.perform(current, member: status))
            } catch let fault as StopPersistenceFailure {
                try await context.removalOrder.stop(item, after: .failure(fault))
                throw fault
            } catch let wait as DiskOwner.Waiting { throw wait } catch {
                if intent.action == .down {
                    try await item.controller.rejectMember(
                        error,
                        publication: source.gate,
                        using: item.permit
                    )
                }
                guard !status.needsSettlement, intent.action == .restart,
                    !(error is CancellationError && Task.isCancelled)
                else { throw error }
                observation = .failed(key, String(describing: error))
            }
            try storage.record(observation, from: registration, against: current)
        }
    }
}


struct DiskOwner: Sendable {
    fileprivate let access: Delivery

    func prepareSource() async throws {
        try await DiskResource.materialize(access.key, transaction: access.transaction, work: access.item)
    }

    func apply(_ demand: DiskDeclaration) async throws -> DiskObservation {
        let item = access.item
        if demand != .materialize,
            try await !item.controller.candidateDiskAvailable(item, transaction: access.transaction)
        {
            throw Waiting(owner: access.key, clock: item.controller.clock, limit: item.command?.deadline)
        }
        return try await DiskResource.apply(
            demand,
            to: item,
            transaction: access.transaction,
            gate: access.gate
        )
    }
}


struct AllocationOwner: Sendable {
    fileprivate let access: Delivery

    var owner: Owner { access.item.change.owner }

    func attachment() async throws -> Lease {
        try await access.item.controller.observeAttachment(access.registration, using: access.item.permit)
    }

    func acquire() async throws -> Lease? {
        let item = access.item
        let excluded = access.intent.protectedAddresses(for: owner.service, additional: access.excluding)
        if access.intent.action == .restart {
            try await item.controller.requireReplacementLaunch(access.transaction, using: item.permit)
        }
        return try await item.controller.acquireForLaunch(
            item,
            registration: access.registration,
            excluding: excluded
        )
    }
}


struct ContainerOwner: Sendable {
    fileprivate let access: Delivery

    var name: String { access.key.name }
    private var member: Controller { access.item.controller }

    func dependencies() throws -> ServiceDependencies.Outcome {
        try access.peers?.dependencies(of: name) ?? .available
    }

    func observeVM() async -> (ActivationStatus, Bool) {
        (await member.activationStatus(access.transaction), await member.hasGuest)
    }

    func stopReplacement() async throws -> ReplacementStop {
        try await access.peers?.requireRetiredDependents(of: name)
        return try await member.stopForRestart(access.transaction, using: access.item.permit)
    }

    func wait(for dependencies: [String]) async throws {
        try await member.waitForReplacement(
            access.transaction,
            dependencies: dependencies,
            deadline: access.item.command?.deadline,
            using: access.item.permit
        )
    }

    func enroll(_ lease: Lease?) async throws {
        try await member.enroll(
            access.item,
            allocation: lease,
            publication: access.gate,
            waitingFor: access.removalOrder
        )
    }

    func dispatch(_ lease: Lease) async throws -> ResourceObservation.Container {
        do {
            try await member.dispatchMember(access.registration, attachment: lease, using: access.item.permit)
        } catch {
            try await member.rejectMember(error, publication: access.gate, using: access.item.permit)
            if access.intent.action == .restart {
                let missing = try await member.waitingDependencies(for: access.key.id)
                if !missing.isEmpty { return .waiting(missing.map(\.service)) }
            }
            throw error
        }
        return .resident(try await member.observedAttempt(access.transaction, for: access.key.id))
    }

    func stop() async throws -> StoppedTarget {
        try await member.haltMember(for: access.transaction, using: access.item.permit)
        return try await stoppedTarget()
    }

    func stoppedTarget() async throws -> StoppedTarget {
        try await member.stoppedTarget(for: access.transaction)
    }

    func skipReplacement() async throws {
        try await member.skipRestart(access.transaction, using: access.item.permit)
    }
}


extension MemberBinding where Driver == ContainerOwner {
    func repair(in snapshot: CandidateSnapshot) throws -> MemberSettlement {
        guard snapshot.request.id == source.gate.transaction,
            snapshot.status.members[source.key.name]?.target == source.key
        else { throw Problem("Settlement owner changed") }
        return try MemberSettlement(source.target.controller, in: snapshot)
    }

    func settle(_ detail: String?, in snapshot: CandidateSnapshot, using registration: CandidateWriter) throws
    {
        try source.storage.record(
            .container(source.key, .settledFailure(detail)),
            from: registration,
            against: snapshot
        )
    }
}
