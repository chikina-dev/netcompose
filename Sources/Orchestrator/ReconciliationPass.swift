import Domain

enum WorkPriority: Int, Sendable {
    case stop, save, verify, cleanup, launch
}

/// Identity includes the owner, operation generation and meaningful stage.
/// Retrying later or changing an error message must not change this identity.
struct PendingWork<ID: Hashable & Sendable>: Sendable {
    enum Readiness: Sendable {
        case ready
        case until(ContinuousClock.Instant)
        case prerequisite(ID)
        case resource
        case blocked(Problem)
    }

    let id: ID
    let priority: WorkPriority
    let readiness: Readiness
}


/// The owner supplies a fresh observation after each attempt. A failed or
/// unchanged stage cannot starve independent work during this pass.
struct ReconciliationPass<ID: Hashable & Sendable> {
    typealias Item = PendingWork<ID>
    typealias Instant = ContinuousClock.Instant

    enum Decision: Equatable {
        case perform(ID)
        case yield
        case wait(Instant?)
        case complete
    }

    private let limit: Int
    private var attempted = Set<ID>()
    private(set) var stalled = Set<ID>()
    private(set) var blocked = [ID: Problem]()

    init(limit: Int = 32) {
        precondition(limit > 0)
        self.limit = limit
    }

    mutating func next(from work: [Item], at now: Instant) throws -> Decision {
        stalled.removeAll(keepingCapacity: true)
        blocked.removeAll(keepingCapacity: true)
        guard !work.isEmpty else { return .complete }

        var observed = Set<ID>()
        var dependencies = [ID: ID]()
        var earliest: Instant?
        var candidate: Item?

        for item in work {
            guard observed.insert(item.id).inserted else {
                throw Problem("Duplicate recovery stage: \(item.id)")
            }

            switch item.readiness {
            case .ready, .until:
                if case .until(let deadline) = item.readiness, deadline > now {
                    earliest = min(earliest ?? deadline, deadline)
                    continue
                }
                if attempted.contains(item.id) {
                    stalled.insert(item.id)
                    continue
                }
                if let best = candidate, best.priority.rawValue <= item.priority.rawValue { continue }
                candidate = item
            case .prerequisite(let other):
                dependencies[item.id] = other
            case .resource:
                continue
            case .blocked(let issue):
                blocked[item.id] = issue
            }
        }

        if let candidate {
            guard attempted.count < limit else { return .yield }
            attempted.insert(candidate.id)
            return .perform(candidate.id)
        }

        // A dependency outside this observation is an external wait.
        for root in dependencies.keys {
            var path = PrerequisitePath(root)
            while let current = path.next, let dependency = dependencies[current] {
                try path.require(dependency)
            }
        }
        return .wait(earliest)
    }
}
