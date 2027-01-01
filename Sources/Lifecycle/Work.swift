import Domain
import Foundation
import NetworkAPI
import Synchronization

/// Before a removal owns the command head it may only interrupt the
/// exact running attempts that were verified in the failed transaction.
public final class RemovalIntakeFailure: Error {
    package let cause: any Error
    private let order: StopOrder
    private let attempts: Mutex<[ContainerID: UUID]>
    let targets: Set<ContainerID>

    @_spi(Persistence) public init(
        _ cause: any Error,
        group: TransactionID,
        revisions: [String: UInt64],
        attempts: [ContainerID: UUID]
    ) {
        self.cause = cause
        order = .admitted(group, revisions: revisions)
        self.attempts = Mutex(attempts)
        targets = Set(attempts.keys)
    }

    func take(_ generation: VMGeneration) -> StopOrder? {
        attempts.withLock { remaining in
            guard remaining[generation.container] == generation.attempt else { return nil }
            remaining[generation.container] = nil
            return order
        }
    }
}


/// The complete deletion set was verified, but its stop intent could not
/// be written. Only a pinned emergency stop remains available.
public struct RemovalStopWriteFailure: Error {
    package let cause: any Error
    let targets: Set<ContainerID>

    @_spi(Persistence) public init(_ cause: any Error, targets: Set<ContainerID>) {
        self.cause = cause
        self.targets = targets
    }
}

/// Admission retains the mutable request. A participant may only check
/// revocation, consume its dispatch or serialize a decision with revocation.
package protocol CommandIntake: Sendable {
    var submission: OperationRequest? { get }
    func didAccept()
    func recordStop(_ write: (OperationRequest?) throws -> SavedStops) throws -> SavedStops
    func acceptCandidate<Value: Sendable>(_ write: () throws -> Value) throws -> Value
    func acceptRestart<Value: Sendable>(
        _ expected: RestartOperation,
        write: () throws -> Value
    ) throws -> Value
    func check() throws
}

package protocol CommandAuthority: CommandIntake {
    var stopObservation: NetworkEpoch? { get }
    var deadline: ContinuousClock.Instant { get }
    func observeImageUse(_ candidate: CandidateSnapshot)
    func withAllocation<Value>(for owner: Owner, _ body: () throws -> Value) throws -> Value
    func validateReply(_ owner: Owner) throws
    func dispatch(_ owner: Owner, in membership: ProjectMembership, reserving: () throws -> Void) throws
    func beginDelivery(_ owner: Owner, authorizing: () throws -> Void) throws
    func commit(_ decide: () throws -> Void) throws
}


/// Only a bound operation can cross the explicit admission boundary.
/// Restoration has its own entry with a verified restoration attempt.
package struct SubmittedCommand<Permit: CommandAuthority>: Sendable {
    package let permit: Permit?

    init(permit: Permit?) { self.permit = permit }

    package func intake(for work: [Work]) throws -> CandidateIntake {
        guard let first = work.first else { throw Problem("Empty submission") }
        if let permit {
            try permit.check()
            guard let request = permit.submission,
                work.allSatisfy({
                    $0.command?.submission?.id == request.id && $0.change.action == request.action
                        && $0.change.owner.project == request.project
                })
            else { throw Problem("Candidate outside submitted command") }
        }
        return CandidateIntake(first, submitted: permit)
    }

    package init(validating permit: Permit, project: String, action: Action) throws {
        try permit.check()
        guard let request = permit.submission, request.project == project, request.action == action else {
            throw Problem("Command has no submission")
        }
        self.permit = permit
    }
}

package struct Work: Sendable {
    package let controller: Controller
    package let change: Change
    package let permit: MutationPermit
    package let command: (any CommandAuthority)?
    package var dependencies = [String: DependencySource]()

    package init(
        controller: Controller,
        change: Change,
        permit: MutationPermit,
        command: (any CommandAuthority)? = nil
    ) {
        self.controller = controller
        self.change = change
        self.permit = permit
        self.command = command
    }

}

/// The transaction boundary accepts only frozen values and a scoped writer.
/// No VM, catalog, disk operator or network connection crosses this boundary.
package struct CandidateIntake {
    private let command: (any CommandIntake)?
    private let storage: any ProjectIntake

    private let action: Action
    private let restored: (Owner, ContainerID)?

    fileprivate init(_ first: Work, submitted: (any CommandIntake)?) {
        command = submitted ?? first.command
        storage = first.controller.projectIntake
        action = first.change.action
        restored = nil
    }

    init(restoring owner: Owner, id: ContainerID, in storage: any ProjectIntake) {
        command = nil
        self.storage = storage
        action = .start
        restored = (owner, id)
    }

    package struct Registration: ~Copyable, Sendable {
        package let request: OperationRequest?
        fileprivate init(_ command: (any CommandIntake)?) {
            request = command?.submission
        }
    }

    private func accept<T: Sendable>(_ write: () throws -> T) throws -> T {
        try Task.checkCancellation()
        if let command { return try command.acceptCandidate(write) }
        return try write()
    }

    func authorizeRestart(_ work: Work) throws {
        guard action == .restart, restored == nil, work.change.action == action,
            work.command?.submission?.id == command?.submission?.id
        else { throw Problem("Missing restart authority") }
        try command?.check()
    }

    package func starts(_ intents: [ProjectIntent]) throws -> [NetworkChange] {
        guard action == .start, !intents.isEmpty,
            intents.allSatisfy({ $0.action == action && $0.operation == command?.submission?.id })
        else { throw Problem("Invalid start submission") }
        if let (owner, target) = restored {
            guard intents.count == 1, intents[0].members.count == 1,
                intents[0].members[owner.service]?.prior == target
            else { throw Problem("Restoration target changed") }
        }
        return try accept { try storage.beginStarts(intents, registration: Registration(command)) }
    }

    package func group(
        _ intent: ProjectIntent,
        change: NetworkChange,
        declaration: NetworkReservations?
    ) throws -> NetworkChange {
        guard restored == nil, action == intent.action, intent.operation == command?.submission?.id,
            action == .up || action == .down
        else { throw Problem("Invalid group submission") }
        return try accept {
            try storage.begin(
                change,
                intent: intent,
                declaration: declaration,
                registration: Registration(command)
            )
        }
    }
}


/// The admission contains no mutation permit. Each owner borrows its
/// own slot only after receiving its key.
package struct Participant: Sendable {
    package let controller: Controller
    package private(set) var change: Change
    package let command: (any CommandAuthority)?
    package let dependencies: [String: DependencySource]

    package init(_ work: Work) {
        controller = work.controller
        change = work.change
        command = work.command
        dependencies = work.dependencies
    }

    package func resolved(_ images: [String: BootConfig]) throws -> Self {
        guard let image = images[change.owner.service] else { throw Problem("Missing prepared image") }
        var target = self
        target.change = try change.binding(image)
        return target
    }

    package func bind(_ slots: ControllerMutations) throws -> Work {
        var item = Work(
            controller: controller,
            change: change,
            permit: try slots.permit(for: controller),
            command: command
        )
        item.dependencies = dependencies
        return item
    }

    package func borrow<T: Sendable>(_ body: @Sendable (Work) async throws -> T) async throws -> T {
        try await Controller.withMutations([controller]) { slots in
            try await body(bind(slots))
        }
    }
}

/// Only the VM owner writes this observation. A consumer can retain a
/// generation, but cannot turn internal availability into publication.
package final class DependencySource: Sendable {
    struct Live: Sendable {
        let observation: VMObservation
        let gate: LaunchPublication
    }
    private let state = Mutex<Live?>(nil)

    func observe(_ live: Live?) {
        state.withLock { $0 = live }
    }

    var resident: VMObservation? { state.withLock { $0?.observation } }

    func runningGeneration(for gate: LaunchPublication) -> VMGeneration? {
        state.withLock { value in
            guard let value, value.gate === gate else { return nil }
            return value.observation.current.live?.generation
        }
    }

    package func stillPublishes(_ expected: PublishedGeneration) -> Bool {
        state.withLock { source in
            guard let source, let live = source.observation.current.live, source.gate.isPublished else {
                return false
            }
            return PublishedGeneration(live, publication: source.gate.transaction) == expected
        }
    }

    package func available(in candidate: TransactionID?) -> ContainerID? {
        state.withLock { value in
            guard let source = value, let live = source.observation.current.live,
                source.gate.isPublished
                    || (source.gate.transaction == candidate && source.gate.outcome == .pending)
            else { return nil }
            return live.generation.container
        }
    }
}
