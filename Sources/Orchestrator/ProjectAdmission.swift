import CaseKinds
import Domain
import Foundation
@_spi(Orchestration) import Lifecycle

extension ProjectIsolation {
    func check(_ request: any CommandInput, store: any ProjectLookup) throws {
        guard case .services = self else { throw issue }
        let names: Set<String>
        switch request.command {
        case .status: return
        case .project(let action, nil, _), .lifecycle(let action, nil):
            guard [.start, .stop, .restart].contains(action) else { throw issue }
            names = request.targets
        case .exec, .execute, .detached: names = [request.service]
        case .interfaces(let selected, _, _), .logs(let selected, _, _): names = Set(selected)
        default: throw issue
        }

        try verify(names, in: store.membership(project: request.project))
    }
}


struct ServiceAccess: Hashable {
    enum Kind: Hashable {
        case declaration, execution, restoration
        case stop(OperationID)
    }
    let kind: Kind
    let targets: Set<String>
    let dependencies: Set<String>
    let ports: Set<String>

    func conflicts(with other: Self) -> Bool {
        switch (kind, other.kind) {
        case (.declaration, .declaration), (.declaration, .restoration), (.restoration, .declaration):
            return true
        default: break
        }
        return !targets.isDisjoint(with: other.targets)
            || !dependencies.isDisjoint(with: other.targets)
            || !targets.isDisjoint(with: other.dependencies)
    }
}

@CaseKind
enum Resource: Hashable {
    case project(String, ports: Set<String> = [])
    case services(String, ServiceAccess)
    case images

    var project: String? {
        switch self {
        case .images: nil
        case .project(let name, _), .services(let name, _): name
        }
    }

    static func observing(_ owner: Owner) -> Self {
        .services(
            owner.project,
            ServiceAccess(
                kind: .execution,
                targets: [owner.service],
                dependencies: [],
                ports: []
            )
        )
    }

    static func restoring(_ owner: Owner, _ attempt: RestorationAttempt) -> Self {
        .services(
            owner.project,
            ServiceAccess(
                kind: .restoration,
                targets: [owner.service],
                dependencies: Set(attempt.dependencyTargets.keys),
                ports: attempt.ports
            )
        )
    }

    var isRestoration: Bool {
        guard case .services(_, let access) = self else { return false }
        return access.kind == .restoration
    }

    var executionTarget: String? {
        guard case .services(_, let access) = self,
            access.kind != .declaration, access.targets.count == 1
        else { return nil }
        return access.targets.first
    }

    var ports: Set<String> {
        switch self {
        case .project(_, let ports): ports
        case .services(_, let access): access.ports
        case .images: []
        }
    }

    func conflicts(with other: Resource) -> Bool {
        if !ports.isDisjoint(with: other.ports) { return true }
        switch (self, other) {
        case (.images, .images): return true
        case (.images, _), (_, .images): return false
        case (.services(let a, let lhs), .services(let b, let rhs)):
            return a == b && lhs.conflicts(with: rhs)
        default: return project == other.project
        }
    }
}


extension Daemon {
    func requiredResources(for request: any CommandInput, operation: OperationScope) async -> [Resource] {
        let project = Resource.project(request.project)
        switch request.command {
        case .imageList, .loadImage, .prepareImages: return [.images]
        case .up, .foregroundUp: return [request.declarationResource, .images]
        case .down: return [await existingResource(for: request, action: .down), .images]
        case .project(let action, _, _), .lifecycle(let action, _):
            if action == .up { return [request.declarationResource, .images] }
            if action == .exec { return [project] }
            if action == .start || action == .restart || action == .stop,
                let workspace = workspaces[request.project]
            {
                let selected = operation.orderedTargets ?? request.targets
                if action == .stop { return await workspace.stopClaims(for: selected, by: operation.id) }
                return await workspace.executionClaims(for: selected, action: action)
            }
            return [await existingResource(for: request, action: action)]
        case .health, .status, .exec, .execute, .detached, .logs, .interfaces: return []
        }
    }

    private func existingResource(for request: any CommandInput, action: Action) async -> Resource {
        guard let workspace = workspaces[request.project] else { return request.declarationResource }
        return await workspace.resource(for: request.targets, action: action)
    }
}


extension Workspace {
    /// Two accepted stops can overlap. Keep their release notices distinct
    /// while deriving conflicts from the same names and dependencies.
    func stopClaims(for selected: Set<String>, by request: OperationID) async -> [Resource] {
        let names = selected.isEmpty ? Set(targets([]).map(\.owner.service)) : selected
        guard !names.isEmpty else { return [.project(project)] }
        var claims = [Resource]()
        for name in names.sorted() {
            claims.append(await resource(for: [name], kind: .stop(request)))
        }
        return claims
    }

    /// Admission takes the whole set atomically. Each service can then
    /// relinquish its own ports and dependency reads at publication.
    func executionClaims(for selected: Set<String>, action: Action) async -> [Resource] {
        let names = selected.isEmpty ? Set(targets([]).map(\.owner.service)) : selected
        guard names.count > 1 else { return [await resource(for: selected, action: action)] }
        var claims = [Resource]()
        for name in names.sorted() {
            let claim = await resource(for: [name], action: action)
            guard case .services = claim else { return [await resource(for: selected, action: action)] }
            claims.append(claim)
        }
        return claims
    }

    func resource(for selected: Set<String>, action: Action) async -> Resource {
        await resource(for: selected, kind: action == .down ? .declaration : .execution)
    }

    private func resource(for selected: Set<String>, kind: ServiceAccess.Kind) async -> Resource {
        var dependencies = Set<String>()
        var ports = Set<String>()
        let targets = selected.isEmpty ? Set(self.targets([]).map(\.owner.service)) : selected
        var pending = Array(targets)
        var incomplete = false
        while let name = pending.popLast() {
            guard let member = try? existing(name), let boot = await member.savedBoot else {
                incomplete = true
                continue
            }
            if targets.contains(name) {
                ports.formUnion(boot.spec.ports.map(\.endpoint))
            }
            for dependency in boot.spec.dependsOn where dependencies.insert(dependency).inserted {
                pending.append(dependency)
            }
        }
        if selected.isEmpty { return .project(project, ports: ports) }
        if incomplete {
            guard case .stop = kind else { return .project(project, ports: ports) }
        }
        return .services(
            project,
            ServiceAccess(
                kind: kind,
                targets: selected,
                dependencies: dependencies,
                ports: ports
            )
        )
    }
}


/// A waiter must not follow a service name to another disk. A reservation
/// becoming an assignment preserves identity, as does an unrelated revision.
struct ProjectTicket: Sendable {
    private let project: String
    private let action: Action
    private let selected: Set<String>
    private let declared: Set<String>
    private(set) var membership: ProjectMembership?
    private let dependencyScopes: [String: Set<String>]
    private var externalNames: Set<String> {
        dependencyScopes.values.reduce(into: Set<String>()) { $0.formUnion($1) }.subtracting(launchTargets)
    }
    private let initial: AdmissionSnapshot

    struct Generation: Equatable, Sendable {
        let project: ProjectID?
        let dependencyScopes: [String: Set<String>]
        let bindings: [String: ServiceBinding]
        let decisions: Set<AdmissionSnapshot.Decision>
        let revisions: [String: UInt64]

        // A participant may also be another participant's dependency.
        // Only resource scheduling can subtract names already selected.
        func dependencyIdentities() throws -> [String: ContainerID] {
            var identities = [String: ContainerID]()
            for name in Set(dependencyScopes.values.joined()) {
                guard let id = bindings[name]?.id else { throw Problem("Missing dependency: \(name)") }
                identities[name] = id
            }
            return identities
        }
    }

    var launchTargets: Set<String> {
        if !selected.isEmpty { return selected }
        if action == .up { return declared }
        return Set(membership?.services.keys.map { $0 } ?? [])
    }

    var generation: Generation {
        let names = ServiceSelection(selected).resolve(in: Set(membership?.services.keys.map { $0 } ?? []))
        let bindings = names.union(externalNames).map { ($0, membership?[$0] ?? .vacant) }
        return Generation(
            project: membership?.id,
            dependencyScopes: dependencyScopes,
            bindings: Dictionary(uniqueKeysWithValues: bindings),
            decisions: initial.decisions(affecting: selection),
            revisions: initial.revisions.filter { names.contains($0.key) }
        )
    }

    init?(_ request: any CommandInput, in store: any ProjectLookup) throws {
        guard let action = request.command.mutation, !request.project.isEmpty else { return nil }
        try self.init(
            project: request.project,
            action: action,
            selected: CommandPreparation(request, action: action).targets,
            declared: Set(request.definition?.services.keys.map { $0 } ?? []),
            store: store
        )
    }

    init(restarting owner: Owner, in store: any ProjectLookup) throws {
        try self.init(project: owner.project, action: .restart, selected: [owner.service], store: store)
    }

    private init(
        project: String,
        action: Action,
        selected: Set<String>,
        declared: Set<String> = [],
        store: any ProjectLookup
    ) throws {
        self.project = project
        self.action = action
        self.selected = selected
        self.declared = declared
        if action == .stop {
            // A corrupt transaction may still leave a verifiable live stop target.
            initial = try store.stopSnapshot(project: project)
        } else {
            initial = try store.admissionSnapshot(project: project)
        }
        let membership = initial.membership
        self.membership = membership

        // Lock escalation can discard ServiceAccess. The dependency witnesses
        // belong to this request even when a later survey needs a project lock.
        guard action == .start || action == .restart, let membership else {
            dependencyScopes = [:]
            return
        }
        let roots = ServiceSelection(selected).resolve(in: Set(membership.services.keys))
        var edges = [String: [String]]()
        var pending = Array(roots)
        while let name = pending.popLast() {
            guard edges[name] == nil, let expected = membership[name].id else { continue }
            let observed = try store.inspect(project: project, service: name)
            guard let record = observed.record, record.id == expected else {
                throw Problem("Unavailable service: \(project)/\(name)")
            }
            edges[name] = record.boot.spec.dependsOn
            pending += record.boot.spec.dependsOn
        }
        dependencyScopes = Dictionary(
            uniqueKeysWithValues: roots.map { root in
                var required = Set<String>()
                var remaining = edges[root] ?? []
                while let name = remaining.popLast() {
                    if required.insert(name).inserted { remaining += edges[name] ?? [] }
                }
                return (root, required)
            }
        )
    }

    /// A grant is scoped to the owners admitted before any asynchronous
    /// preparation. Only up may turn a declared vacancy into a new reservation.
    func verifyDispatch(_ owner: Owner, in current: ProjectMembership) throws {
        guard [.up, .start, .restart].contains(action), owner.project == project,
            membership == nil || membership?.id == current.id,
            selected.isEmpty || selected.contains(owner.service)
        else { throw Problem("Dispatch outside admitted project") }

        let name = owner.service
        switch membership?[name] ?? .vacant {
        case .vacant:
            guard action == .up, declared.contains(name), case .reserved = current[name] else {
                throw Problem("Unadmitted launch: \(name)")
            }
        case .assigned(let id), .reserved(_, let id):
            guard current[name].id == id else { throw Problem("Dispatch owner changed: \(name)") }
        }
        for dependency in dependencyScopes[name] ?? [] {
            guard let original = membership?[dependency].id, current[dependency] == .assigned(original) else {
                throw Problem("Dispatch dependency changed: \(dependency)")
            }
        }
    }

    private var selection: Set<String> {
        selected.isEmpty ? [] : selected.union(externalNames)
    }

    func verifyDependencies(in store: any ProjectLookup, resources: [Resource] = []) throws {
        guard action == .start || action == .restart else { return }
        var required = externalNames
        for case .services(_, let access) in resources {
            required.formUnion(access.dependencies.subtracting(access.targets))
        }
        for name in required {
            guard let expected = membership?[name].id,
                case .available(let record) = try store.inspect(project: project, service: name),
                record.id == expected
            else { throw Problem("Unavailable dependency: \(project)/\(name)") }
        }
    }

    mutating func validate(
        in store: any ProjectLookup,
        resources: [Resource] = [],
        beforeMutation: Bool = false
    ) throws {
        let current: ProjectMembership?
        if beforeMutation && action != .stop {
            let observed = try store.admissionSnapshot(project: project)
            let pending = observed.decisions(affecting: selection)
            guard pending.isSubset(of: initial.decisions(affecting: selection)) else {
                throw Problem("Project decision changed while waiting: \(project)")
            }
            for (name, revision) in generation.revisions where observed.revisions[name] != revision {
                if action == .down && observed.membership?[name].id == nil { continue }
                throw Problem("Command changed while waiting: \(project)/\(name)")
            }
            current = observed.membership
        } else {
            do {
                current = try store.membership(project: project)
            } catch {
                // A stop can still use the original IDs and pinned live handles.
                // Failure to read does not authorize a new name or any deletion.
                guard action == .stop, membership != nil else { throw error }
                return
            }
        }
        var names = selected
        if names.isEmpty {
            names.formUnion(membership?.services.keys.map { $0 } ?? [])
            names.formUnion(current?.services.keys.map { $0 } ?? [])
        }
        names.formUnion(externalNames)
        for case .services(_, let access) in resources {
            names.formUnion(access.dependencies)
        }

        let cleanup = action == .down || action == .stop
        // Concurrent first declarations may share the first project they observe.
        // All selected names must still be free, including declared dependencies.
        let creating = action == .up && membership == nil && !selected.isEmpty
        guard membership?.id == current?.id || creating || (cleanup && current == nil) else {
            throw Problem("Project replaced while waiting: \(project)")
        }
        for name in names {
            let expected = membership?[name] ?? .vacant
            let observed = current?[name] ?? .vacant
            let assigned = expected.id.map { observed == .assigned($0) } ?? false
            guard expected == observed || assigned || (cleanup && observed == .vacant) else {
                throw Problem("Service replaced while waiting: \(project)/\(name)")
            }
        }
        if creating { membership = current }
    }
}


/// Preparing a command may settle prior work, but never initiates a VM launch.
/// Only the original command may dispatch its selected services.
struct CommandPreparation: Sendable, Equatable {
    let project: String
    let targets: Set<String>
    let action: Action

    init(retrying owner: Owner) {
        project = owner.project
        targets = [owner.service]
        action = .start
    }

    init(_ request: any CommandInput, action: Action) {
        self.action = action
        project = request.project
        if action == .up, case .services(_, let access) = request.declarationResource {
            targets = access.targets
        } else {
            targets = request.targets
        }
    }

    func includes(_ owner: Owner) -> Bool {
        owner.project == project && (targets.isEmpty || targets.contains(owner.service))
    }
}


extension CommandInput {
    var definition: ProjectSpec? {
        switch command {
        case .up(let spec, _, _), .foregroundUp(let spec, _, _): spec
        case .project(.up, let specs?, _): ProjectSpec(name: project, services: specs)
        case .lifecycle(.up, let spec?): ProjectSpec(name: project, services: [service: spec])
        default: nil
        }
    }

    var needsImageNetwork: Bool {
        guard case .prepareImages(let project, let intent, _) = command else { return false }
        if case .build = intent { return true }
        let reservations = NetworkReservations(
            project.services,
            unattached: project.unattachedNetworks ?? []
        )
        return !reservations.subnets.isEmpty
    }

    func requiresNetwork(in storage: any NetworkStore) throws -> Bool {
        guard let definition, let names = try? definition.order(roots: Array(targets)) else { return false }
        if names.contains(where: {
            definition.services[$0]?.networks.isEmpty == false || definition.sources[$0]?.build != nil
        }) {
            return true
        }

        // Even a local-only selection can change the project declaration.
        guard case .lifecycle = command else {
            let proposed = NetworkReservations(
                definition.services,
                unattached: definition.unattachedNetworks ?? []
            )
            return try ReservationPlan(.up, anchor: storage, declaration: proposed, selected: targets).update
                != nil
        }
        return false
    }

    fileprivate var declarationResource: Resource {
        let definition = self.definition
        let affected = (try? definition?.order(roots: Array(targets))).map(Set.init) ?? targets
        let ports = affected.flatMap { definition?.services[$0]?.ports.map(\.endpoint) ?? [] }
        if targets.isEmpty { return .project(project, ports: Set(ports)) }
        return .services(
            project,
            ServiceAccess(
                kind: .declaration,
                targets: affected,
                dependencies: [],
                ports: Set(ports)
            )
        )
    }

    var targets: Set<String> {
        switch command {
        case .lifecycle: [service]
        case .project(_, _, let names), .down(let names, _), .up(_, let names, _),
            .foregroundUp(_, let names, _):
            Set(names)
        default: []
        }
    }
}


extension CandidateSnapshot {
    /// Resolution finishes before admission. Only creation of a new disk
    /// still needs the tag and its pinned digest after that point.
    var finishedImageReads: Bool {
        guard intent.action == .up, decision == .open, intent.members.count == status.members.count else {
            return false
        }
        return intent.members.allSatisfy { name, spec in
            guard let member = status.members[name] else { return false }
            return spec.demand != .create || member.materialized
        }
    }
}
