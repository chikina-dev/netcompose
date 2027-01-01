import Domain
import Lifecycle
import NetworkAPI

struct ProjectSelection {
    let ordered: [String]
    let excluded: [String: Set<String>]

    init(
        _ action: Action,
        desired: [String: Spec]?,
        selected: [String],
        current: [String: Observation],
        reservations: NetworkReservations = NetworkReservations()
    ) throws {
        let saved = current.compactMapValues { item -> Spec? in
            switch action {
            case .down: return item.saved?.spec
            case .stop where item.hasGuest: return item.saved?.spec
            case .stop where item.removing: return nil
            default: return item.prior?.pendingCreation == true ? nil : item.saved?.spec
            }
        }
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
            for id in selected {
                if current[id]?.prior?.pendingCreation == true {
                    throw Problem("Interrupted creation of \(id). Use down to discard its incomplete disk.")
                }
                if saved[id] == nil { throw Problem("Unknown service: \(id)") }
            }
        }

        let order = try definition.order(roots: action == .up ? selected : [], allowMissing: action != .up)
        let ids = action == .up || selected.isEmpty ? order : order.filter(selected.contains)
        self.ordered = action == .stop || action == .down ? ids.reversed() : ids

        let included = Set(ids)
        var reserved = reservations.reserved(excluding: included)
        reserved.merge(NetworkReservations(saved).reserved(excluding: included)) { $0.union($1) }
        if action == .up {
            reserved.merge(NetworkReservations(definition.services).reserved(excluding: included)) {
                $0.union($1)
            }
            try Self.checkAddresses(of: ids, in: definition, current: current, reserved: reserved)
        }
        excluded = reserved
    }


    /// Unselected services may have changed or disappeared from the YAML.
    /// Their saved fixed addresses remain reserved until their disks are removed.
    private static func checkAddresses(
        of ids: [String],
        in definition: ProjectSpec,
        current: [String: Observation],
        reserved: [String: Set<String>]
    ) throws {
        var holders = [String: [String: String]]()
        for (name, member) in current {
            for link in member.links ?? [] {
                holders[link.network, default: [:]][link.ip] = name
            }
        }

        let selected = Set(ids)
        for (name, service) in definition.services {
            for link in service.networks {
                guard let ip = link.ip else { continue }
                let network = link.network.name
                if let holder = holders[network]?[ip], holder != name {
                    throw Problem("IPv4 \(ip) on \(network) is held by \(holder), requested by \(name)")
                }
                if selected.contains(name), reserved[network]?.contains(ip) == true {
                    throw Problem("IPv4 \(ip) on \(network) is reserved by an unselected service")
                }
                holders[network, default: [:]][ip] = name
            }
        }
    }
}
