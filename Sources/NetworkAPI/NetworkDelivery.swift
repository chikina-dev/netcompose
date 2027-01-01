import Domain
import Foundation

/// Calls use independent XPC connections. A later call can overtake a live
/// peer, but cannot revive a request the sender has already abandoned.
package struct NetworkDelivery: Codable, Sendable {
    private let number: UInt64
    private let concurrent: Set<UInt64>
    private let exclusions: Set<UUID>

    package struct Sender {
        private var next: UInt64 = 0
        private enum Scope: Hashable {
            case owner(Owner)
            case exclusion(UUID)
            case project(String)
            case transaction(TransactionID)
        }

        private struct InFlight {
            let scopes: Set<Scope>
            var owners: Set<Owner>?

            mutating func survives(_ newer: Set<Scope>) -> Bool {
                guard !scopes.isDisjoint(with: newer) else { return true }
                // Each registered restoration has its own generation fence.
                // A conflicting declaration still invalidates its project.
                guard let owners else { return false }
                let remaining = owners.filter {
                    !newer.contains(.owner($0)) && !newer.contains(.project($0.project))
                }
                self.owners = remaining
                return !remaining.isEmpty
            }
        }

        private var active = [UInt64: InFlight]()
        private var exclusions = Set<UUID>()

        package init() {}

        /// Independent owners may overlap. A later change to the same
        /// resource revokes the older request, including its delayed reply.
        private func scopes(_ command: NetworkCommand) -> Set<Scope> {
            switch command {
            case .inspect, .handoff, .retireRequests: []
            case .exclude(let id, _): [.exclusion(id)]
            case .attach(let link), .activate(let link), .detach(let link): [.owner(link.lease.owner)]
            case .release(let lease): [.owner(lease.owner)]
            case .acquire(let request): [.owner(request.registration.owner)]
            case .advance(let entry, _, _): [.owner(entry.owner)]
            case .builder: [.owner(.builder)]
            case .define(let definition): [.project(definition.project)]
            case .declare(let project, _, _): [.project(project)]
            case .prepare(let change): [.project(change.project), .transaction(change.id)]
            case .cancelPrepare(let target, _): [.project(target.project), .transaction(target.transaction)]
            case .commit(let id), .abort(let id), .claimAbort(let id, _, _, _): [.transaction(id)]
            case .acknowledge(let receipt): [.transaction(receipt.transaction)]
            case .restore(let requests): Set(requests.map { .owner($0.owner) })
            }
        }

        package mutating func begin(for command: NetworkCommand) throws -> NetworkDelivery {
            guard next < .max else { throw Problem("Network request sequence exhausted") }
            next += 1
            if case .exclude(let id, let ranges) = command {
                if ranges == nil { exclusions.remove(id) } else { exclusions.insert(id) }
            }
            let affected = scopes(command)
            for number in active.keys {
                if active[number]?.survives(affected) == false { active[number] = nil }
            }
            var owners: Set<Owner>?
            if case .restore(let batch) = command, batch.allSatisfy({ $0.registration != nil }) {
                owners = Set(batch.map(\.owner))
            }
            let delivery = NetworkDelivery(number: next, concurrent: Set(active.keys), exclusions: exclusions)
            active[next] = InFlight(scopes: affected, owners: owners)
            return delivery
        }

        // Retrying the same handoff can reach a receiver which has already
        // accepted cleanup requests. Never reuse their sequence numbers.
        package mutating func invalidate() {
            active.removeAll()
            exclusions.removeAll()
        }

        package func isCurrent(_ delivery: NetworkDelivery) -> Bool { active[delivery.number] != nil }

        /// A partial response contains only the still-authorized allocations.
        package func verified(
            _ response: NetworkSnapshot,
            for delivery: NetworkDelivery
        ) throws -> NetworkSnapshot {
            guard let request = active[delivery.number] else { throw Problem("Expired network response") }
            guard let owners = request.owners else { return response }
            var result = response
            result.leases = response.leases.filter { owners.contains($0.key) }
            result.retryable.formIntersection(owners)
            result.issues = response.issues.filter { owners.contains($0.key) }
            return result
        }

        package mutating func finish(_ delivery: NetworkDelivery) {
            active[delivery.number] = nil
        }
    }


    package struct Receiver {
        private var latest: UInt64 = 0
        private var outstanding = Set<UInt64>()

        /// Only the newest delivery describes current ownership. A late
        /// concurrent call must not drop a peer's live subnet exclusion.
        package private(set) var exclusions = Set<UUID>()

        package init() {}

        package mutating func accept(_ delivery: NetworkDelivery) throws {
            if delivery.number <= latest {
                guard outstanding.remove(delivery.number) != nil else {
                    throw Problem("Expired network request")
                }
                return
            }

            // A missing number is eligible only while the sender still awaits
            // it. Never re-admit a number consumed by an earlier delivery.
            outstanding = delivery.concurrent.filter {
                $0 < delivery.number && ($0 > latest || outstanding.contains($0))
            }
            latest = delivery.number
            exclusions = delivery.exclusions
        }
    }
}
