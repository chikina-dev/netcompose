import CaseKinds
import Domain
import Foundation

/// A point-in-time projection. Only the domain that supplied an item may
/// act on it, after rechecking the current generation.
@WorkGroup
struct ContainerWork {
    let stop: StopAuthority
    let restart: Restart
    let publication: PublicationWork
    let network: AttachmentWork
}


extension StopAuthority {
    enum Work: Sendable { case saveIntent, confirmAbsence }

    var pendingWork: [Work] {
        switch intent {
        case .none: confirmation == nil && retirement == nil ? [] : [.confirmAbsence]
        case .interrupting, .unsaved: [.saveIntent]
        case .interrupted: [.confirmAbsence]
        }
    }
}


extension Restart {
    enum Work: Sendable { case saveExit(UUID) }

    var pendingWork: [Work] {
        guard let exit = pendingExit else { return [] }
        return [.saveExit(exit.generation)]
    }
}


struct PublicationWork {
    enum Work: Sendable {
        case withdraw(TransactionID)
        case confirm(TransactionID)
    }

    let withdrawing: TransactionID?
    let decision: TransactionID?

    var pendingWork: [Work] {
        var work = [Work]()
        if let withdrawing { work.append(.withdraw(withdrawing)) }
        if let decision { work.append(.confirm(decision)) }
        return work
    }
}


struct AttachmentWork {
    enum Work: Sendable {
        case observe
        case release(NetworkRelease?)
    }

    let needsObservation: Bool
    let cleanup: NetworkCoordinator.Cleanup
    let stoppedWithLease: Bool

    var pendingWork: [Work] {
        var work = [Work]()
        if needsObservation { work.append(.observe) }
        if cleanup.kind != .clear || stoppedWithLease { work.append(.release(cleanup.record)) }
        return work
    }
}


extension ContainerWork.Work {
    var obligation: Controller.Obligation {
        switch self {
        case .stop(.saveIntent): .saveStop
        case .stop(.confirmAbsence): .confirmStop
        case .restart(.saveExit): .saveExit
        case .publication(.withdraw): .withdraw
        case .publication(.confirm): .decision
        case .network(.observe): .observe
        case .network(.release): .release
        }
    }
}


/// Deadlines are observations of retained work. The earliest instant
/// wakes the owner, but never selects a VM or grants a retry.
struct ContainerDeadlines: Sendable {
    typealias Instant = ContinuousClock.Instant

    let launch: Instant?
    let exitReturn: Instant?
    let retryReturn: Instant?
    let restart: Restart.Wakeup?

    var next: Instant? { [launch, exitReturn, retryReturn, restart?.deadline].compactMap { $0 }.min() }

    enum Allocation: Equatable { case exit, retry }

    func allocation(at now: Instant) -> Allocation? {
        if let exitReturn, exitReturn <= now { return .exit }
        if let retryReturn, retryReturn <= now { return .retry }
        return nil
    }

    func restart(for id: ContainerID, at now: Instant) -> Restart.Wakeup.Event? {
        guard let restart, restart.container == id, restart.deadline <= now else { return nil }
        return restart.event
    }
}
