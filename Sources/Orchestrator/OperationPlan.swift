import Domain
import Networking

/// One observation per controller. No runtime handles cross into the planner.
struct Observation: Sendable {
    let owner: Owner
    let state: State
    let saved: BootConfig?
    let hasLease: Bool
    let removing: Bool
}


/// A restart is admitted as a restart. Its stop can be scheduled earlier than
/// its start without recording a user request to stay stopped.
struct Change: Sendable {
    let owner: Owner
    let action: Action

    let steps: [Step]
    let stopBeforeStart: Bool
    let reconcile: Bool

    let boot: BootConfig?
    let reservation: [Attachment]?

    init(_ action: Action, current: Observation, resolved: BootConfig? = nil) throws {
        let original = Lifecycle.plan(current.state, action)
        let recovering = original == .reconcile
        let afterRecovery: State = current.saved == nil ? .absent : .stopped
        let plan = recovering ? Lifecycle.plan(afterRecovery, action) : original

        guard case .perform(let steps) = plan, action != .exec else {
            throw Problem("Cannot \(action) \(current.owner.service) while \(current.state)")
        }
        if current.removing && action != .down {
            throw Problem("Removal of \(current.owner.service) is unfinished. Retry down.")
        }

        let boot = resolved ?? current.saved
        if action == .up {
            guard let resolved else { throw Problem("Missing configuration: \(current.owner.service)") }

            if let saved = current.saved, saved != resolved {
                let fields = resolved.spec.differences(from: saved.spec)
                let reason = fields.isEmpty ? "image digest or defaults" : fields.joined(separator: ", ")

                throw Problem(
                    "Configuration changed (\(current.owner.service): \(reason)). Use down then up to recreate. down deletes writable layers."
                )
            }
        }

        self.owner = current.owner
        self.action = action

        stopBeforeStart = action == .restart && steps.first == .stop
        self.steps = stopBeforeStart ? Array(steps.dropFirst()) : steps
        self.reconcile = recovering

        self.boot = boot
        self.reservation = steps.contains(.start) && !current.hasLease ? boot?.spec.networks : nil
    }
}


struct ProjectSelection {
    let ordered: [String]
    let excluded: [String: Set<String>]

    init(
        _ action: Action,
        desired: [String: Spec]?,
        selected: [String],
        current: [String: Observation]
    ) throws {
        let saved = current.compactMapValues { $0.saved?.spec }
        let project = current.values.first?.owner.project ?? ""
        let definition = ProjectSpec(name: project, services: desired ?? saved)

        if action == .up {
            guard desired?.isEmpty == false else { throw Problem("Missing services") }

            let orphans = Set(saved.keys).subtracting(definition.services.keys)
            if selected.isEmpty && !orphans.isEmpty {
                throw Problem(
                    "Removed services: \(orphans.sorted().joined(separator: ", ")). Use down explicitly to remove their writable layers."
                )
            }
        } else if action != .down && action != .stop {
            for id in selected where saved[id] == nil {
                throw Problem("Unknown service: \(id)")
            }
        }

        let order = try definition.order(roots: action == .up ? selected : [], allowMissing: action != .up)
        let ids = action == .up || selected.isEmpty ? order : order.filter(selected.contains)
        self.ordered = action == .stop || action == .down ? ids.reversed() : ids

        let included = Set(ids)
        var reserved = [String: Set<String>]()
        for (name, spec) in definition.services where !included.contains(name) {
            for link in spec.networks {
                if let ip = link.ip { reserved[link.network.name, default: []].insert(ip) }
            }
        }

        excluded = reserved
    }
}
