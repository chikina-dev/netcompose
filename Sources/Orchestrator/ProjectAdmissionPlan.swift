import CaseKinds
import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

struct ProjectAdmission: Sendable {
    private let resolve: @Sendable (Spec) async throws -> BootConfig
    private let networks: any NetworkService

    init(runtime: any ImageResolver & NetworkAccess) {
        resolve = runtime.resolve
        networks = runtime.networkService
    }

    /// Validate saved configuration before any pulls or builds. Runtime state and
    /// image identity are checked again under the mutation slots at execution.
    static func preflightUp(
        specs: [String: Spec],
        selected: [String],
        members: [String: Controller]
    ) async throws {
        let current = try await observations(for: .up, members: members)
        let selection = try ProjectSelection(.up, desired: specs, selected: selected, current: current)

        for id in selection.ordered {
            guard let snapshot = current[id], let desired = specs[id] else { continue }
            try await members[id]?.checkAdmission(for: .up)
            try snapshot.validateStorage(for: .up)
            try snapshot.validateReuse(desired)
            try await members[id]?.verifyStorage()
        }
    }


    @CaseKind
    enum Source: Sendable {
        case compose(unattached: [NetworkConfig] = [], foreground: Bool = false)
        case standalone

        var foreground: Bool {
            if case .compose(_, let attached) = self { return attached }
            return false
        }

        func reservations(
            for specs: [String: Spec]?,
            retaining current: [String: Observation],
            selected: Set<String>
        ) throws -> NetworkReservations? {
            guard case .compose(let unused, _) = self, let specs else { return nil }
            // YAML declares future reservations. Unselected disks still own
            // their old networks even if YAML changes their configuration.
            var protected = unused
            var owners = specs
            if !selected.isEmpty {
                for (name, member) in current where !selected.contains(name) {
                    guard member.prior?.pendingCreation != true, let saved = member.saved?.spec else {
                        continue
                    }
                    protected += saved.networks.map(\.network)
                    if owners[name] == nil { owners[name] = saved }
                }
            }
            var ranges = [String: String]()
            for network in protected + specs.values.flatMap({ $0.networks.map(\.network) }) {
                guard let range = network.subnet else { continue }
                if let other = ranges.updateValue(range, forKey: network.name), other != range {
                    throw Problem("Conflicting network definition: \(network.name)")
                }
            }
            return NetworkReservations(owners, unattached: protected)
        }
    }

    /// Both emergency and attached stops retain controller identity across
    /// suspension. Never look up a service name again to dispatch the stop.
    func admitPinnedStop(
        _ targets: [Controller],
        including unavailable: VerifiedStops? = nil,
        command: CommandPermit? = nil
    ) async throws -> StopReconciliation? {
        guard let first = targets.first else { return nil }
        guard targets.allSatisfy({ $0.owner.project == first.owner.project }) else {
            throw Problem("Stop spans multiple projects")
        }
        if let command, let saved = command.interruptedStop {
            return try await StopReconciliation.resume(targets, saved: saved, command: command)
        }
        return try await Controller.withMutations(targets) { slots in
            let members = Dictionary(uniqueKeysWithValues: targets.map { ($0.owner.service, $0) })
            let current = try await Self.observations(for: .stop, members: members)
            let order = try ProjectSelection(.stop, desired: nil, selected: [], current: current).ordered
            let work = try order.map { name in
                guard let member = members[name], let snapshot = current[name] else {
                    throw Problem("Stop target changed: \(name)")
                }
                return try Work(
                    controller: member,
                    change: Change(.stop, current: snapshot),
                    permit: slots.permit(for: member),
                    command: command
                )
            }
            return try StopReconciliation.admit(work, including: unavailable, command: command)
        }
    }

    func admit(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        members: [String: Controller],
        source: Source = .compose(),
        submission: SubmittedCommand<CommandPermit>
    ) async throws -> (selection: AdmittedSelection, targets: TargetSet<UUID>) {
        let command = submission.permit
        let projects = Set(members.values.map { $0.owner.project })
        guard projects.count <= 1, members.allSatisfy({ $0.key == $0.value.owner.service }) else {
            throw Problem("Invalid project membership")
        }

        let targeted = !selected.isEmpty
        var names = Set(selected)
        if targeted, action == .up, let specs, let project = projects.first {
            names = try Set(ProjectSpec(name: project, services: specs).order(roots: selected))
        }
        let locked = members.filter { !targeted || names.contains($0.key) }.map(\.value)
        try await NetworkPrerequisites.review(locked, before: action, command: command)
        let (admission, expected) = try await Controller.withMutations(locked) { slots in
            try command?.check()
            return try await perform(
                action,
                specs: specs,
                selected: selected,
                members: members,
                source: source,
                slots: slots,
                submission: submission
            )
        }
        return (admission, expected)
    }

    private static func observations(
        for action: Action,
        members: [String: Controller]
    ) async throws -> [String: Observation] {
        var result = [String: Observation]()
        for (name, controller) in members {
            result[name] = try await controller.observe(for: action)
        }
        return result
    }

    private func perform(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        members: [String: Controller],
        source: Source,
        slots: ControllerMutations,
        submission: SubmittedCommand<CommandPermit>
    ) async throws -> (AdmittedSelection, TargetSet<UUID>) {
        let command = submission.permit
        let current = try await Self.observations(for: action, members: members)
        let plan = try ReservationPlan(
            action,
            anchor: members.values.first,
            declaration: try source.reservations(for: specs, retaining: current, selected: Set(selected)),
            selected: Set(selected)
        )
        let selection = try ProjectSelection(
            action,
            desired: specs,
            selected: selected,
            current: current,
            reservations: plan.inherited
        )

        if action != .up && action != .stop, let membership = command?.membership {
            let admitted = TargetSet(ServiceSelection(Set(selected)), membership: membership, observed: [])
            try admitted.requireAssignedOwners(in: current, planned: Set(selection.ordered))
        }
        let expected = try TargetSet(planned: selection.ordered, members: members)

        let selectedNames = Set(selection.ordered)
        let sources = members.mapValues(\.availability)
        var work = [Work]()
        for id in selection.ordered {
            if action != .stop { try Task.checkCancellation() }
            guard let controller = members[id], let snapshot = current[id] else {
                throw Problem("Unknown service: \(id)")
            }

            try await controller.checkAdmission(for: action)
            let change: Change
            if action == .up, let spec = specs?[id] {
                switch command?.submission?.command {
                case .up, .foregroundUp: change = try Change(action, current: snapshot, imageSource: spec)
                default: change = try await Change(action, current: snapshot, resolved: resolve(spec))
                }
            } else {
                change = try Change(action, current: snapshot)
            }
            var item = Work(
                controller: controller,
                change: change,
                permit: try slots.permit(for: controller),
                command: command
            )
            item.dependencies = sources
            if action == .restart, let spec = change.boot?.spec {
                for dependency in spec.dependsOn where !selectedNames.contains(dependency) {
                    guard sources[dependency]?.available(in: nil) != nil else {
                        throw Problem("Waiting for \(dependency)")
                    }
                }
            }
            work.append(item)
        }

        let admission = try await ProjectResources.submit(
            work,
            networks: networks,
            submission: submission,
            excluding: selection.excluded,
            update: plan.update,
            retireProject: action == .down && selected.isEmpty,
            foreground: source.foreground
        )
        return (admission, expected)
    }
}
