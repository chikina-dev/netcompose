import Domain
import Foundation
import Lifecycle

/// A transfer and an unlink have different durable owners. Once transferred,
/// the retirement inventory can rediscover the disk without the project.
struct DiskTransfer: ResourceReconciliation {
    let file: any ManagedStorage
    let target: ContainerID
    private(set) var receipt: RetiredDiskKey?

    func nextProposal() throws -> ContainerID? {
        guard receipt == nil, case .blocked(.retiring(let record)) = try file.inspect(), record.id == target
        else {
            return nil
        }
        return target
    }

    mutating func apply(_ id: ContainerID) throws {
        guard id == target, receipt == nil else { throw Problem("Stale disk transfer") }
        receipt = try file.transferInterruptedRemoval(matching: id)
    }

    func resolve() -> RetiredDiskKey? { receipt }
}

struct DiskReclamationOwner: ResourceReconciliation {
    let key: RetiredDiskKey
    let disks: any DiskReclamation
    let permit: DiskReclamationPermit
    private(set) var confirmed = false

    func nextProposal() -> RetiredDiskKey? { confirmed ? nil : key }

    mutating func apply(_ delivery: RetiredDiskKey) throws {
        guard delivery == key, !confirmed else { throw Problem("Stale retirement") }
        try disks.reclaim(delivery, under: permit)
        confirmed = true
    }

    func resolve() throws {
        guard confirmed else { throw Problem("Unconfirmed disk retirement") }
    }
}

/// A deadline follows one physical retirement. Reusing a service name
/// or observing a different operation cannot retarget the old notification.
struct RetirementDeadline: Equatable, Sendable {
    let key: RetiredDiskKey
    let deadline: ContinuousClock.Instant

    init?(_ item: PendingRetirement, clock: any LifecycleClock) {
        guard let delay = item.retryDelay else { return nil }
        key = item.key
        let remaining = item.retryAt.map {
            max(0, min(Double(delay.components.seconds), $0.timeIntervalSince(clock.wallNow)))
        }
        deadline = clock.now + (remaining.map { .seconds($0) } ?? delay)
    }
}


extension Daemon {
    func reclaimDisk(_ key: RetiredDiskKey, under permit: DiskReclamationPermit = .automatic) async throws {
        let owner = DiskReclamationOwner(key: key, disks: store.disks, permit: permit)
        try await owner.converge(on: launches.resources, as: .retirement(key))
    }

    @discardableResult
    func resumeRetirements(
        project: String? = nil,
        selected: Set<String> = [],
        authorization: DiskReclamationPermit? = nil
    ) async -> [String] {
        let automatic = authorization == nil
        var failures = [String]()
        do {
            for item in try store.retirements() {
                guard project == nil || project == item.project,
                    selected.isEmpty || selected.contains(item.service)
                else { continue }

                guard !automatic || item.canRetry else { continue }
                if automatic, let deadline = item.retryAt, deadline > clock.wallNow {
                    scheduleRetirement(item.key)
                    continue
                }
                do {
                    try await reclaimDisk(item.key, under: authorization ?? .automatic)
                    retirementDeadlines[item.id] = nil
                } catch let failure as PendingDiskRemoval {
                    failures.append(failure.description)
                    scheduleRetirement(item.key)
                } catch {
                    failures.append(String(describing: error))
                    FileHandle.standardError.write(Data("Disk cleanup \(item.id): \(error)\n".utf8))
                }
            }
        } catch {
            failures.append(String(describing: error))
            FileHandle.standardError.write(Data("Cannot inspect retired disks: \(error)\n".utf8))
        }
        return failures
    }

    func scheduleRetirement(_ key: RetiredDiskKey) {
        guard !closing else { return }
        do {
            let deadline = try registerRetirement(key)
            guard let deadline else { return }
            let scheduler = scheduler()
            timers.track { await scheduler.request(.retirement(key), at: deadline) }
        } catch {
            FileHandle.standardError.write(Data("Disk cleanup pending for \(key.id): \(error)\n".utf8))
        }
    }

    private func registerRetirement(_ key: RetiredDiskKey) throws -> ContinuousClock.Instant? {
        let id = key.id
        let current = try store.retirements().first { $0.key == key }
        guard let current, current.canRetry else {
            if retirementDeadlines[id]?.key == key { retirementDeadlines[id] = nil }
            return nil
        }
        if retirementDeadlines[id]?.key != current.key {
            retirementDeadlines[id] = RetirementDeadline(current, clock: clock)
        }
        return retirementDeadlines[id]?.deadline
    }

    func reviewRetirement(_ key: RetiredDiskKey) async -> ContinuousClock.Instant? {
        guard serving, !Task.isCancelled else { return nil }
        do {
            let id = key.id
            guard let entry = retirementDeadlines[id], entry.key == key else {
                return try registerRetirement(key)
            }
            guard entry.deadline <= clock.now else { return entry.deadline }
            guard let item = try store.retirements().first(where: { $0.id == id }),
                item.key == entry.key, item.canRetry
            else {
                retirementDeadlines[id] = nil
                return nil
            }

            do {
                try await reclaimDisk(item.key)
                retirementDeadlines[id] = nil
                return nil
            } catch is PendingDiskRemoval {
                retirementDeadlines[id] = nil
                return try registerRetirement(key)
            }
        } catch {
            // A failed read or reservation does not exhaust the original budget.
            FileHandle.standardError.write(Data("Disk cleanup pending for \(key.id): \(error)\n".utf8))
            return clock.now + .seconds(1)
        }
    }
}
