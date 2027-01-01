import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A lease outlives the VM that used it. The disk index and the network
/// registration provide independent witnesses of its current owner.
struct AllocationRecord: Codable, Equatable {
    static let namespace = "allocations"
    let project: ProjectID
    let container: ContainerID
    let lease: Lease

    var key: Key<Self> { Key(Self.namespace, container.description) }

    var hasRegistration: Bool {
        guard let registration = lease.registration else { return false }
        return registration.identity == .container(project, container) && registration.accepts(lease)
    }

    func verify(owner: Owner, project: ProjectID, target: ContainerID) throws {
        guard self.project == project, container == target, lease.owner == owner, hasRegistration
        else { throw Problem("Allocation owner changed: \(owner.service)") }
    }
}


extension Records {
    func allocation(for id: ContainerID) throws -> AllocationRecord? {
        switch try inspectAllocation(id.description) {
        case .absent: return nil
        case .available(let record): return record
        case .damaged(let error): throw error
        }
    }

    fileprivate func inspectAllocation(_ name: String) throws -> Inspection<AllocationRecord> {
        let key = Key<AllocationRecord>(AllocationRecord.namespace, name)
        let entry = try inspect(key)
        guard case .available(let record) = entry else { return entry }
        guard record.key.name == name, record.hasRegistration, try ownsAllocation(record)
        else { return .damaged(Problem("Allocation binding changed: \(name)")) }
        return entry
    }

    /// The payload cannot vouch for its own project or service. Check
    /// its disk reference against the independently indexed owner.
    private func ownsAllocation(_ record: AllocationRecord) throws -> Bool {
        let owner = record.lease.owner
        let identity = try select(
            """
            SELECT c.id, c.project_id, p.name, c.service
            FROM records r JOIN disks d ON d.container_id=r.container_id
            JOIN containers c ON c.id=d.container_id
            JOIN projects p ON p.id=c.project_id
            WHERE r.namespace=? AND r.key=?
            """,
            [record.key.namespace, record.key.name]
        )
        return identity == [
            [record.container.description, record.project.description, owner.project, owner.service]
        ]
    }

    func retain(_ lease: Lease, for owner: Owner, project: ProjectID, target: ContainerID) throws {
        guard !lease.links.isEmpty else { return }
        let next = AllocationRecord(project: project, container: target, lease: lease)
        try next.verify(owner: owner, project: project, target: target)
        if let prior = try allocation(for: target) {
            try prior.verify(owner: owner, project: project, target: target)
            if prior == next { return }
        }
        try put(next.key, next)
    }

    /// The committed change takes custody of these exact leases. Standalone
    /// recovery must no longer compete with the network transaction for them.
    func handoffAllocations(
        of stopped: [StoppedTarget],
        to operation: Operation,
        project: ProjectID
    ) throws -> [Owner: NetworkRelease] {
        var inherited = [Owner: NetworkRelease]()
        var removing = [Owner: Lease]()
        for lease in operation.change.removing {
            guard removing.updateValue(lease, forKey: lease.owner) == nil else {
                throw Problem("Duplicate allocation during deletion")
            }
        }
        for target in stopped {
            let lease = removing.removeValue(forKey: target.owner)
            guard lease == target.allocation else { throw Problem("Deletion allocation changed") }
            let key = Key<Intent>("containers/" + target.owner.project, target.owner.service)
            if let pending = try get(key)?.networkRelease {
                guard let lease,
                    pending.permitsRetirement(
                        of: lease,
                        binding: operation.change.retiringBindings?[target.owner]
                    )
                else { throw Problem("Unverified allocation handoff: \(target.owner.service)") }
                inherited[target.owner] = pending
            }
            guard let held = try allocation(for: target.id) else { continue }
            try held.verify(owner: target.owner, project: project, target: target.id)
            guard let lease,
                lease == held.lease
                    || inherited[target.owner]?.provesTransfer(from: held.lease, to: lease) == true
            else {
                throw Problem("Unresolved allocation for \(target.owner.service)")
            }
            try replace(held.key, matching: held, with: nil)
        }
        guard removing.isEmpty else { throw Problem("Unconfirmed allocation in deletion") }
        return inherited
    }

    func release(_ completion: NetworkResolution) throws {
        guard let held = try allocation(for: completion.target) else { return }
        try held.verify(owner: completion.owner, project: held.project, target: completion.target)
        guard completion.pending.accepts(held.lease) else {
            throw Problem("Allocation changed before release")
        }
        try replace(held.key, matching: held, with: nil)
    }
}


extension ContainerFiles {
    func heldAllocation(_ id: ContainerID) throws -> Lease? {
        try db.read { rows in
            guard let held = try rows.allocation(for: id) else { return nil }
            guard let current = try membership(in: rows), current[service] == .assigned(id) else {
                throw Problem("Allocation has no current owner: \(id)")
            }
            try held.verify(owner: Owner(project: project, service: service), project: current.id, target: id)
            return held.lease
        }
    }

    func finishAllocation(_ completion: NetworkResolution) throws {
        guard completion.owner == Owner(project: project, service: service),
            completion.accepted == nil, completion.pending.allocation != nil
        else {
            throw Problem("Invalid allocation completion")
        }
        try db.update { rows in
            guard let intent = try rows.get(index), intent.id == completion.target,
                intent.networkRelease == nil, !intent.deleting
            else { throw Problem("Allocation completion superseded") }
            try rows.release(completion)
            try rows.observeStopRelease(completion.target)
        }
    }
}


extension Intent {
    /// The index, the executor and the status reader observe the same
    /// reservation. Neither the alarm nor its absence changes the deadline.
    func allocationRetry() throws -> NetworkCleanupInventory.Retry? {
        guard let budget = allocationAttempts else {
            return allocationPrerequisite.map { .waiting(id, AllocationWait(until: $0, final: false)) }
        }
        if budget.exhausted {
            guard let attempt = hostReservations?.last else {
                throw Problem("Missing allocation attempt: \(id)")
            }
            return .exhausted(id, attempt.id)
        }
        guard let date = budget.retryAt else { return nil }
        let effective = max(date, allocationPrerequisite ?? date)
        return .waiting(id, AllocationWait(until: effective, final: budget.started == 2))
    }
}


extension LocalStorage {
    func networkCleanup() throws -> NetworkCleanupInventory {
        try Database(home: home).read { rows in
            var inventory = NetworkCleanupInventory()
            for row in try rows.select(
                """
                SELECT coalesce(p.name,''),c.service,c.id FROM containers c
                LEFT JOIN projects p ON p.id=c.project_id
                WHERE c.host_count>0 OR c.prerequisite_due IS NOT NULL
                """
            ) {
                let owner = Owner(project: row[0], service: row[1])
                let key = Key<Intent>("containers/" + owner.project, owner.service)
                guard !row[0].isEmpty, case .available(let intent) = try rows.inspect(key),
                    intent.id.description == row[2], let retry = try? intent.allocationRetry()
                else {
                    inventory.issues["@allocation/" + row[2]] = Problem(
                        "Unverified allocation retry: \(row[2])"
                    )
                    continue
                }
                // Keep an older deadline as a budget constraint. It is
                // not an outstanding delivery of a superseding command.
                if case .waiting = retry, let prior = intent.hostReservations?.last,
                    prior.revision != intent.allocationRevision
                {
                    continue
                }
                inventory.retries[owner] = retry
            }
            for name in try rows.keys("retiring-subnets") {
                let key = Key<SubnetRelease>("retiring-subnets", name)
                switch try rows.inspect(key) {
                case .available(let release): inventory.declarations[name] = release
                case .damaged(let error): inventory.issues[name] = error
                case .absent: throw Problem("Network retirement changed within a read")
                }
            }

            for name in try rows.keys(AllocationRecord.namespace) {
                guard case .available(let record) = try rows.inspectAllocation(name) else {
                    inventory.issues["@allocation/\(name)"] = Problem("Damaged allocation \(name)")
                    let key = Key<AllocationRecord>(AllocationRecord.namespace, name)
                    if case .available(let value) = try rows.inspect(key),
                        let candidate = try? AllocationKey(value.lease, for: value.container)
                    {
                        inventory.unverified.insert(candidate)
                    }
                    continue
                }

                let owner = record.lease.owner
                let index = Key<Intent>("containers/" + owner.project, owner.service)
                guard case .available(let intent) = try rows.inspect(index), intent.id == record.container,
                    intent.networkRelease?.allocation == nil
                        || intent.networkRelease?.accepts(record.lease) == true,
                    let target = try? AllocationKey(record.lease, for: intent.id)
                else {
                    if let candidate = try? AllocationKey(record.lease, for: record.container) {
                        inventory.unverified.insert(candidate)
                    }
                    inventory.issues[owner.project] = Problem(
                        "Unverified allocation: \(owner.project)/\(owner.service)"
                    )
                    continue
                }
                if intent.networkRelease != nil || (intent.manuallyStopped && intent.restart == nil) {
                    inventory.allocations.insert(target)
                }
            }
            for row in try rows.select(
                """
                SELECT c.id,coalesce(p.name,''),c.service FROM containers c
                LEFT JOIN projects p ON p.id=c.project_id WHERE c.return_count>=0
                """
            ) {
                guard let uuid = UUID(uuidString: row[0]), !row[1].isEmpty else {
                    inventory.issues["@allocation/" + row[0]] = Problem("Unverified return for \(row[0])")
                    continue
                }
                inventory.returns[ContainerID(uuid)] = Owner(project: row[1], service: row[2])
            }
            return inventory
        }
    }
}
