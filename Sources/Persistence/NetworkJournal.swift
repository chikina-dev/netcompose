import Domain
import Foundation
import Lifecycle
import NetworkAPI

extension ContainerFiles {
    func pendingNetworkRelease(_ id: ContainerID) throws -> NetworkRelease? {
        try db.read { rows in
            guard let intent = try rows.get(index), intent.id == id else {
                throw Problem("Network release target changed")
            }
            return intent.networkRelease
        }
    }

    /// The command head was fixed on candidate acceptance. A newly read
    /// revision cannot authorize a stopped candidate, even on the same disk.
    func checkAllocationCandidate(_ writer: CandidateWriter?, owner: Intent, in rows: Records) throws {
        guard let writer else { return }
        guard case .allocation(let tx, let target) = writer.key,
            target == CandidateMember(service, owner.id), let current = try membership(in: rows),
            current[service] == .assigned(owner.id)
        else { throw Problem("Allocation target changed: \(service)") }

        let key = try operationKey(tx, in: rows)
        guard let operation = try rows.get(key), operation.change.id == tx, !operation.committed,
            let intent = operation.intent, writer.belongs(to: intent),
            operation.launchRevisions?[service] == owner.commandRevision,
            intent.operation == nil || owner.head?.operation == tx,
            try rows.candidateStatus(operation, intent: intent).enables(writer.key)
        else { throw Problem("Allocation candidate superseded: \(service)") }
        try rows.checkOperation(operation, key: key.name, project: current.id)
        try rows.checkLaunchRequest(intent, tx: tx, target: target, membership: current)
    }

    func reserveReturn(_ request: ReturnReservation) throws -> NetworkRelease {
        let id = request.target
        var reserved: NetworkRelease?
        try updateNetworkIntent(id) { rows, intent in
            try checkAllocationCandidate(request.candidate, owner: intent, in: rows)
            try request.validateOwner(
                revision: intent.allocationRevision,
                stopped: intent.manuallyStopped,
                history: intent.history,
                demand: intent.restart
            )
            let release = try request.reserving(from: intent.networkRelease)
            if release.allocation != nil, let held = try rows.allocation(for: id) {
                guard release.accepts(held.lease), request.expected?.accepts(held.lease) != false
                else { throw Problem("Network allocation changed") }
            }
            intent.networkRelease = release
            if let id = request.deliveryID { intent.allocationDispatch = .reserved(id) }
            reserved = release
        }
        guard let reserved else { throw Problem("Unconfirmed return reservation") }
        return reserved
    }

    /// Stop and delivery compete for the same write transaction. Leave the
    /// cleanup record to its owner regardless of which operation wins.
    func beginAllocationDelivery(_ delivery: AllocationDelivery) throws {
        let claim = delivery.admission
        let token = claim.deliveryID
        var rejection: (any Error)?
        try updateNetworkIntent(claim.target) { rows, intent in
            guard delivery.owner == Owner(project: project, service: service),
                intent.networkRelease == claim.pending, intent.allocationDispatch == .reserved(token),
                let current = try membership(in: rows), current[service] == .assigned(claim.target)
            else { throw Problem("Allocation delivery unavailable: \(service)") }
            try rows.checkDisk(intent, project: current.id, service: service)
            do {
                try checkAllocationCandidate(claim.candidate, owner: intent, in: rows)
                try delivery.check(
                    revision: intent.allocationRevision,
                    stopped: intent.manuallyStopped,
                    history: intent.history,
                    demand: intent.restart
                )
                intent.allocationDispatch = .started(token)
            } catch {
                intent.allocationDispatch = .unsent(token)
                rejection = error
            }
        }
        if let rejection { throw rejection }
    }

    func resolveNetworkRelease(_ receipt: NetworkResolution) throws {
        guard receipt.owner == Owner(project: project, service: service) else {
            throw Problem("Network completion owner changed")
        }
        try updateNetworkIntent(receipt.target) { rows, intent in
            guard intent.networkRelease == receipt.pending else {
                throw Problem("Stale network completion: \(service)")
            }
            if let lease = receipt.accepted {
                guard let project = try projectMetadata(in: rows) else {
                    throw Problem("Missing allocation owner")
                }
                try rows.retain(lease, for: receipt.owner, project: project.id, target: receipt.target)
            } else if receipt.pending.allocation != nil {
                try rows.release(receipt)
            }
            intent.networkRelease = nil
            if receipt.restored {
                intent.resetAllocation()
            }
        }
    }

    private struct NetworkDecision: Equatable {
        let intent: Intent
        let allocation: AllocationRecord?
    }

    /// Re-read the complete decision, including owner and allocation, after
    /// an uncertain commit. A matching nil release alone is insufficient.
    func updateNetworkIntent(_ id: ContainerID, _ change: (inout Intent) throws -> Void) throws {
        try updateNetworkIntent(id) { _, intent in try change(&intent) }
    }

    func updateNetworkIntent(
        _ id: ContainerID,
        _ change: (Records, inout Intent) throws -> Void
    ) throws {
        _ = try db.commit { rows in
            guard let prior = try rows.get(index), prior.id == id, !prior.deleting else {
                throw Problem("Network owner changed: \(service)")
            }
            let before = try NetworkDecision(intent: prior, allocation: rows.allocation(for: id))
            var next = prior
            try change(rows, &next)
            if prior != next {
                guard try rows.get(index) == prior else { throw Problem("Allocation owner changed") }
                if prior.allocationAttempts != nil, next.allocationAttempts == nil {
                    try rows.settleHostAttempts(next)
                }
                try rows.put(index, next)
            }
            if next.networkRelease == nil { try rows.observeStopRelease(id) }
            let after = try NetworkDecision(intent: next, allocation: rows.allocation(for: id))
            return (prior: before, next: after)
        } verify: { rows, witness in
            guard let current = try rows.get(index), let project = try rows.get(projectKey) else {
                return .unknown
            }
            try rows.checkProject(project, named: self.project)
            try rows.checkDisk(current, project: project.id, service: service)
            let decision = try NetworkDecision(intent: current, allocation: rows.allocation(for: id))
            return .compare(decision, prior: witness.prior, next: witness.next)
        }
    }


    func networkDefinition() throws -> NetworkDefinition {
        let saved = try load()
        return try db.read { rows in
            guard let metadata = try rows.get(projectKey) else {
                throw Problem("Missing network definition for \(project)")
            }
            var declaration = metadata.state
            var members = declaration.containers ?? metadata.inventory?.containers ?? [:]
            if let saved, !saved.boot.spec.networks.isEmpty {
                guard try rows.get(index)?.id == saved.id,
                    members[service] == nil || members[service] == saved.id
                else { throw Problem("Network owner changed: \(service)") }
                members[service] = saved.id
                declaration.connections[service] = saved.boot.spec.networks
            }
            declaration.containers = members
            let fixed = try rows.get(NetworkReservationStore(self).key) ?? NetworkReservations()
            return NetworkDefinition(project: project, declaration: declaration, reservations: fixed)
        }
    }


    func retiringBindings(
        _ transaction: TransactionID,
        during delivery: RetirementDelivery
    ) throws -> [Owner: NetworkBinding] {
        try db.read { rows in
            guard let current = try projectOperation(in: rows), current.change.id == transaction,
                current.committed
            else { return [:] }
            let bindings = current.change.retiringBindings ?? [:]
            for (owner, binding) in bindings {
                guard let lease = current.change.removing.first(where: { $0.owner == owner }),
                    binding.lease == lease
                        || current.inheritedReturns?[owner]?.permitsRetirement(
                            of: lease,
                            binding: binding
                        ) == true
                else { throw Problem("Retiring attachment changed") }
            }
            switch delivery {
            case .initial:
                // A VM retired by this transaction already attempted its
                // detach. Only an earlier stop can hand over a pending one.
                return bindings.filter { current.inheritedReturns?[$0.key] != nil }
            case .recovery:
                return bindings
            }
        }
    }

    func restoreDefinition(
        members: [String: ContainerID],
        services: [String: Spec],
        reservations: NetworkReservations
    ) throws -> NetworkDefinition? {
        try db.read { rows in
            guard let metadata = try rows.get(projectKey), !metadata.retiring else { return nil }

            var declaration = metadata.state
            var registered = [String: ContainerID]()
            for (name, id) in members {
                guard let links = services[name]?.networks, !links.isEmpty else { continue }
                let key = Key<Intent>(index.namespace, name)
                guard let stored = try rows.get(key), stored.id == id, !stored.deleting,
                    stored.pendingCreation != true
                else { throw Problem("Network owner changed during restoration: \(name)") }

                if let existing = declaration.containers?[name], existing != id {
                    throw Problem("Inconsistent network registration for \(name)")
                }
                registered[name] = id
                declaration.connections[name] = links
            }
            guard !registered.isEmpty || !reservations.isEmpty else { return nil }
            declaration.containers = registered
            return NetworkDefinition(project: project, declaration: declaration, reservations: reservations)
        }
    }


    /// An abort can outlive the project operation. Its peer must survive that transition.
    var abortTarget: Key<PrepareTarget> { Key("abort-targets", project) }

    func unconfirmedPrepare() throws -> PrepareTarget? {
        try db.read { rows in
            if let id = try rows.get(abortKey) {
                guard let target = try rows.get(abortTarget) else { return nil }
                guard target.transaction == id, target.project == project else {
                    throw Problem("Mismatched network cancellation")
                }
                return target
            }

            // The write moving the request into the abort journal may itself have failed.
            guard let original = try projectOperation(in: rows), !original.committed else { return nil }
            guard original.change.project == project else { throw Problem("Mismatched network project") }
            return try PrepareTarget(original.change)
        }
    }

    func bindNetwork(_ reservation: PrepareReservation) throws {
        try bindNetwork(reservation.request.id, to: reservation.instance, reservation: reservation)
    }

    func bindNetwork(
        _ id: TransactionID,
        to instance: InstanceID,
        reservation: PrepareReservation? = nil
    ) throws {
        try db.update { rows in
            guard var value = try projectOperation(in: rows), value.change.id == id,
                !value.committed, value.change.needsNetwork,
                value.change.instance == nil || value.change.instance == instance
            else { throw Problem("Network transaction changed before prepare") }

            if let intent = value.intent {
                let snapshot = try rows.candidateStatus(value, intent: intent)
                guard let reservation, let writer = reservation.writer, writer.key == .network(id),
                    writer.belongs(to: intent), value.change.instance == nil,
                    value.change == reservation.request,
                    try intent.networkRequirements(in: project) == value.change.requests,
                    snapshot.enables(.network(id))
                else { throw Problem("Network declaration not ready") }
            } else if reservation?.writer != nil {
                throw Problem("Missing network candidate")

            }
            value.change.instance = instance
            try rows.put(operation, value)
        }
    }

    func acknowledge(_ proof: DeliveredNotice) throws {
        let receipt = proof.receipt
        try db.update { rows in
            guard let stored = try rows.get(receipt.key) else { return }
            guard stored == receipt else { throw Problem("Network receipt changed") }
            try rows.put(receipt.key, nil)
        }
    }

    func hasPendingAcknowledgement(_ notice: PendingAcknowledgement) throws -> Bool {
        try db.read { rows in
            guard let saved = try rows.get(notice.key) else { return false }
            guard saved == notice else { throw Problem("Network receipt changed: \(notice.key.name)") }
            return true
        }
    }

    func acknowledgementInventory() throws -> AcknowledgementInventory {
        try db.read { rows in
            var inventory = AcknowledgementInventory()
            for name in try rows.keys(PendingAcknowledgement.namespace) {
                let key = Key<PendingAcknowledgement>(PendingAcknowledgement.namespace, name)
                switch try rows.inspect(key) {
                case .available(let receipt) where receipt.key.name == name:
                    inventory.pending.append(receipt)
                case .damaged(let failure):
                    inventory.issues[name] = failure
                case .available, .absent:
                    inventory.issues[name] = Problem("Invalid network acknowledgement: \(name)")
                }
            }
            return inventory
        }
    }
}


extension Records {
    func queueAcknowledgement(_ transaction: TransactionID, peer: InstanceID?) throws {
        guard let peer else { return }

        let receipt = PendingAcknowledgement(instance: peer, transaction: transaction)
        try put(receipt.key, receipt)
    }
}


extension PendingAcknowledgement {
    fileprivate static var namespace: String { "network-acknowledgements" }

    fileprivate var key: Key<Self> {
        Key(Self.namespace, "\(instance)/\(transaction)")
    }
}
