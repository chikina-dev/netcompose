import Domain
import Foundation
import NetworkAPI
import SpecRules

import struct ContainerizationExtras.IPv4Address

/// A strong reference holds a host network reservation. The adapter releases it on deinit.
public protocol NetworkSegment: AnyObject, Sendable {
    var subnet: String { get }
}

private struct Key: Hashable {
    let project: String
    let network: String
}

private struct NetworkController {
    let generation = Generation()
    let config: NetworkConfig
    let handle: any NetworkSegment
    var pool: AddressPool
}


public actor NetworkManager {
    package nonisolated let instance = InstanceID()
    private var session = Generation()
    private var deliveries = NetworkDelivery.Receiver()
    private var registrations = Registrations()
    private var projects = NetworkProjects()
    private var pending = [TransactionID: Prepared]()
    private var completed = [TransactionID: NetworkReceipt]()
    private var handoff: SessionHandoff?
    private var builderRequest: BuilderRegistration?
    private var registrationNumbers = [RegistrationScope: UInt64]()
    private var attachments = NetworkAttachments()

    private let open: @Sendable (NetworkConfig) throws -> any NetworkSegment

    private var networks: [Key: NetworkController] = [:]
    private var leases: [Owner: Lease] = [:]

    public init(open: @escaping @Sendable (NetworkConfig) throws -> any NetworkSegment) {
        self.open = open
    }


    package func rememberSubnets(_ subnets: Set<String>, for project: String) {
        projects.remember(subnets, for: project)
    }

    package func reservedSubnets(replacing overrides: [String: Set<String>] = [:]) -> Set<String> {
        // Until the decision is delivered, both the old and the proposed
        // declaration can own a range. A claim expires with its transaction.
        var reserved = projects.reserved(replacing: overrides)
        for preparation in pending.values {
            if let ranges = preparation.change.subnets { reserved.formUnion(ranges) }
        }
        return reserved
    }


    /// No suspension during admission: validate and allocate on a private copy.
    /// An error cannot publish a partially allocated set of links.
    public func reserve(
        _ requests: [Owner: [Attachment]],
        excluding: [String: Set<String>] = [:],
        subnetOverrides: [String: Set<String>] = [:],
        previous: [Owner: [Link]] = [:]
    ) throws -> [Owner: Lease] {
        try reserve(
            requests,
            excluding: excluding,
            subnetOverrides: subnetOverrides,
            previous: previous,
            authorizedBy: registrations
        )
    }

    private func reserve(
        _ requests: [Owner: [Attachment]],
        excluding: [String: Set<String>],
        subnetOverrides: [String: Set<String>],
        previous: [Owner: [Link]],
        authorizedBy registry: Registrations
    ) throws -> [Owner: Lease] {
        let fresh = try requests.filter { owner, list in
            if let current = registry.entries[owner], current.requests != list {
                throw Problem("Network requests do not match registration")
            }
            guard let existing = leases[owner] else { return true }
            try registry.validateReuse(existing, requests: list)
            guard attachments[owner] == nil else { throw Problem("Network allocation still attached") }
            return false
        }

        var draft = ReservationDraft(networks: networks)
        do {
            try draft.provision(fresh, avoiding: reservedSubnets(replacing: subnetOverrides), open: open)
            var created = try draft.allocate(
                fresh,
                instance: instance,
                excluding: excluding,
                previous: previous
            )

            for owner in created.keys {
                created[owner]?.registration = registry.entries[owner]
            }

            networks = draft.networks
            leases.merge(created) { original, _ in original }
            return leases.filter { requests[$0.key] != nil }
        } catch {
            draft.discard()
            throw error
        }
    }

    /// Open every requested subnet before automatic selection. Isolate failures
    /// by VM, so a failed multi-NIC allocation cannot affect unrelated VMs.
    package func restore(
        _ projects: [ProjectSpec],
        reservations: [String: NetworkReservations] = [:]
    ) -> [Owner: Result<Lease, Error>] {
        for (project, snapshot) in reservations {
            rememberSubnets(Set(snapshot.subnets.values), for: project)
        }
        let requests = RestorationRequest.requests(projects, reservations: reservations)
        return restoreRequests(requests)
    }

    private func restoreRequests(_ requests: [RestorationRequest]) -> [Owner: Result<Lease, Error>] {
        var draft = ReservationDraft(networks: networks)
        var results = [Owner: Result<Lease, Error>]()
        for request in requests {
            let fixed = request.links.filter { $0.network.subnet != nil }
            do {
                guard request.registration == registrations.entries[request.owner],
                    request.registration?.transaction == nil,
                    request.registration.map({ $0.requests == request.links }) ?? true
                else { throw Problem("Stale restoration request") }
                var candidate = draft
                try candidate.provision([request.owner: fixed], open: open)
                draft = candidate
            } catch {
                results[request.owner] = .failure(error)
            }
        }

        networks = draft.networks
        defer { networks = networks.filter { !$0.value.pool.isEmpty } }

        for request in requests where results[request.owner] == nil {
            results[request.owner] = Result {
                if let registration = request.registration {
                    let input = NetworkAcquisition(
                        registration: registration,
                        previous: request.previous,
                        excluding: request.reserved
                    )
                    return try acquire(input)
                }
                let allocations = try reserve(
                    [request.owner: request.links],
                    excluding: request.reserved,
                    previous: [request.owner: request.previous]
                )
                guard let lease = allocations[request.owner] else {
                    throw Problem("Missing network allocation")
                }
                return lease
            }
        }
        return results
    }


    package func interfaces(
        for binding: NetworkBinding,
        session expected: Generation?
    ) throws -> [any NetworkSegment] {
        guard expected == session, attachments[binding.lease.owner]?.binding == binding else {
            throw Problem("Expired network attachment")
        }
        return try bind(binding.lease)
    }

    package func bind(_ lease: Lease) throws -> [any NetworkSegment] {
        guard leases[lease.owner] == lease else { throw Problem("Expired network lease") }

        try registrations.validateReuse(lease, requests: lease.requests)
        return try lease.links.map { link in
            let key = Key(project: lease.owner.project, network: link.network)
            guard let segment = networks[key] else { throw Problem("Network unavailable: \(link.network)") }
            return segment.handle
        }
    }

    public func release(_ lease: Lease) {
        guard let detached = try? NetworkAttachment.detached(lease, current: attachments[lease.owner])
        else { return }
        release(detached)
    }

    private func release(_ detached: consuming NetworkAttachment.Detached) {
        let lease = detached.release()
        guard leases[lease.owner] == lease else { return }
        leases.removeValue(forKey: lease.owner)
        registrations.released(lease)

        for link in lease.links.reversed() {
            let key = Key(project: lease.owner.project, network: link.network)
            networks[key]?.pool.release(lease.owner)
            if networks[key]?.pool.isEmpty == true { networks.removeValue(forKey: key) }
        }
    }
}


/// Isolates host reservations and tentative pool mutations until every
/// attachment has an address. Rollback never drops a pre-existing handle.
private struct ReservationDraft {
    var networks: [Key: NetworkController]
    private var opened = [Key]()

    init(networks: [Key: NetworkController]) { self.networks = networks }


    mutating func provision(
        _ requests: [Owner: [Attachment]],
        avoiding excluded: Set<String> = [],
        open: (NetworkConfig) throws -> any NetworkSegment
    ) throws {
        let owners = requests.keys.sorted { ($0.project, $0.service) < ($1.project, $1.service) }

        var automatic = [(Key, NetworkConfig)]()
        for owner in owners {
            var seen = Set<String>()
            for request in requests[owner] ?? [] {
                let spec = request.network
                try validateAttachment(request)
                guard seen.insert(spec.name).inserted else { throw Problem("Repeated network: \(spec.name)") }

                let key = Key(project: owner.project, network: spec.name)
                if spec.subnet == nil {
                    automatic.append((key, spec))
                } else {
                    try provision(key, config: spec, open: open)
                }
            }
        }

        guard !automatic.isEmpty else { return }
        let excludedPools = try excluded.sorted().map(AddressPool.init)
        for (key, config) in automatic {
            try provision(key, config: config, avoiding: excludedPools, open: open)
        }
    }

    private mutating func provision(
        _ key: Key,
        config: NetworkConfig,
        avoiding excluded: [AddressPool] = [],
        open: (NetworkConfig) throws -> any NetworkSegment
    ) throws {
        if let existing = networks[key] {
            guard existing.config == config else {
                throw Problem("Conflicting definitions for \(config.name)")
            }
            return
        }

        if let cidr = config.subnet { _ = try AddressPool.parse(cidr) }
        let (handle, pool) = try Self.selectSegment(for: config, avoiding: excluded, open: open)
        guard config.subnet == nil || config.subnet == handle.subnet else {
            throw Problem("Host returned a different subnet for \(config.name)")
        }

        if let conflict = networks.first(where: { pool.overlaps($0.value.pool) }) {
            throw Problem("\(handle.subnet) overlaps \(conflict.key.project)/\(conflict.key.network)")
        }

        networks[key] = NetworkController(config: config, handle: handle, pool: pool)
        opened.append(key)
    }

    /// vmnet chooses another range while a rejected candidate is still held.
    /// No rejected handle escapes this selection, including on error.
    private static func selectSegment(
        for config: NetworkConfig,
        avoiding excluded: [AddressPool],
        open: (NetworkConfig) throws -> any NetworkSegment
    ) throws -> (any NetworkSegment, AddressPool) {
        var skipped = [String: any NetworkSegment]()
        defer { skipped.removeAll() }

        while true {
            try Task.checkCancellation()
            let handle = try open(config)
            let pool = try AddressPool(handle.subnet)
            guard excluded.contains(where: { pool.overlaps($0) }) else { return (handle, pool) }
            guard skipped[handle.subnet] == nil else {
                throw Problem("Host repeated reserved subnet \(handle.subnet) for \(config.name)")
            }
            skipped[handle.subnet] = handle
        }
    }

    mutating func discard() {
        for key in opened.reversed() { networks.removeValue(forKey: key) }
    }


    mutating func allocate(
        _ requests: [Owner: [Attachment]],
        instance: InstanceID,
        excluding: [String: Set<String>],
        previous: [Owner: [Link]]
    ) throws -> [Owner: Lease] {
        var links = [Owner: [(index: Int, link: Link)]]()
        for item in orderedAttachments(requests) {
            let key = Key(project: item.owner.project, network: item.request.network.name)
            guard let controller = networks[key],
                let address = try networks[key]?.pool.allocate(
                    item.request,
                    owner: item.owner,
                    excluding: excluding[key.network] ?? [],
                    preferred: previous[item.owner]?.first { $0.network == key.network }?.ip
                )
            else {
                throw Problem("Missing pool for \(key.network)")
            }

            let link = Link(
                generation: controller.generation,
                network: key.network,
                guest: "eth\(item.index)",
                ip: address.ip,
                mac: address.mac,
                gateway: controller.pool.range.gateway.description,
                prefix: Int(controller.pool.range.prefix.length)
            )
            links[item.owner, default: []].append((item.index, link))
        }

        var result = [Owner: Lease]()
        for (owner, list) in requests {
            let ordered = (links[owner] ?? []).sorted { $0.index < $1.index }.map(\.link)
            result[owner] = Lease(instance: instance, owner: owner, links: ordered, requests: list)
        }

        return result
    }
}


private struct Prepared {
    var abortClaim: UUID? = nil
    let change: NetworkChange
    let allocations: [Owner: Lease]
    let fresh: [Lease]
}


extension NetworkManager: NetworkService {
    // Validation and application are one actor turn. No request admitted
    // under the retired generation can acquire a resource after the barrier.
    package func receive(
        _ command: NetworkCommand,
        session expected: Generation?,
        delivery: NetworkDelivery? = nil
    ) throws -> NetworkSnapshot {
        if case .inspect = command { return try perform(command) }
        if case .handoff(let request) = command {
            guard expected == request.previous else { throw Problem("Mismatched network handoff") }
            return try perform(command)
        }
        guard expected == session else { throw Problem("Expired network request") }
        if let delivery {
            try deliveries.accept(delivery)
            // A timed-out release converges on the next authorized mutation.
            projects.retainExclusions(deliveries.exclusions)
        }
        return try perform(command)
    }

    @discardableResult
    public func perform(_ command: NetworkCommand) throws -> NetworkSnapshot {
        var snapshot = NetworkSnapshot(instance: instance)
        switch command {
        case .handoff(let request):
            guard request.instance == instance else { throw Problem("Network service changed") }
            if handoff != request {
                guard request.previous == session else { throw Problem("Expired network request") }
                rotateSession(request)
                projects.retainExclusions([])
            }
            return try perform(.inspect)

        case .acknowledge(let result):
            guard result.instance == instance else { throw Problem("Network service changed") }
            completed[result.transaction] = nil

        case .retireRequests:
            rotateSession()

        case .inspect:
            snapshot.exclusions = projects.exclusions
            snapshot.declarations = projects.declarations
            snapshot.protectedSubnets = projects.subnets
            snapshot.leases = leases
            snapshot.receipts = completed
            snapshot.registrationNumbers = registrationNumbers
            snapshot.registrations = registrations.entries
            snapshot.transactions = pending.mapValues(\.change.project)
            snapshot.preparations = pending.mapValues {
                NetworkSnapshot.Preparation(project: $0.change.desired?.id, claim: $0.abortClaim)
            }
            snapshot.provisional = pending.mapValues(\.fresh)

        case .builder(let request):
            try applyBuilder(request)
            snapshot.registrations = registrations.entries

        case .define(let definition):
            try define(definition)
            snapshot.registrations = registrations.entries
        case .acquire(let acquisition):
            do {
                let lease = try acquire(acquisition)
                snapshot.leases[lease.owner] = lease
            } catch let conflict as DeclarationConflict {
                snapshot.conflicts[acquisition.registration.owner] = conflict.id
            }
        case .advance(let registration, let operation, let retiring):
            let owner = registration.owner
            if let held = leases[owner],
                pending.values.contains(where: { preparation in
                    preparation.change.removing.contains(held) || preparation.fresh.contains(held)
                })
            {
                throw Problem("Allocation belongs to an unresolved network decision")
            }
            if let attached = attachments[owner]?.binding {
                guard retiring == attached, attached.lease.id == leases[owner]?.id else {
                    throw Problem("Network attachment still active")
                }
                snapshot.bindings[owner] = attached
            }
            if let held = leases[owner] {
                try registrations.validateReuse(held, requests: registration.requests)
            }
            let updated = try registrations.advance(registration, operation: operation)
            leases[owner]?.registration = updated
            snapshot.registrations[owner] = updated
            snapshot.leases[owner] = leases[owner]
        case .cancelPrepare(let target, let order):
            try cancelPrepare(target, through: order)

        case .prepare(let change):
            snapshot.leases = try prepare(change)

        case .commit(let id):
            try resolve(id, commit: true)
            snapshot.receipts[id] = completed[id]
        case .claimAbort(let id, let peer, let project, let claim):
            guard peer == instance, let prepared = pending[id], prepared.change.desired?.id == project,
                prepared.abortClaim == nil || prepared.abortClaim == claim
            else { throw Problem("Unverified abort claim") }
            pending[id]?.abortClaim = claim

        case .abort(let id):
            try resolve(id, commit: false)

        case .attach(let binding):
            _ = try bind(binding.lease)
            try attachments.apply(.attach, binding: binding, current: leases[binding.lease.owner])
        case .activate(let binding):
            try attachments.apply(.activate, binding: binding, current: leases[binding.lease.owner])
        case .detach(let binding):
            try attachments.apply(.detach, binding: binding, current: leases[binding.lease.owner])

        case .release(let lease):
            release(try NetworkAttachment.detached(lease, current: attachments[lease.owner]))
            // A stale release can be safely ignored but must not attest to absence.
            snapshot.leases[lease.owner] = leases[lease.owner]

        case .restore(let requests):
            snapshot.protectedSubnets = projects.subnets
            for (owner, result) in restoreRequests(requests) {
                switch result {
                case .success(let lease): snapshot.leases[owner] = lease
                case .failure(let error):
                    snapshot.issues[owner] = String(describing: error)
                    if error is HostUnavailable { snapshot.retryable.insert(owner) }
                }
            }

        case .declare(let project, let subnets, let retiring):
            if subnets.isEmpty {
                guard !leases.keys.contains(where: { $0.project == project }),
                    !pending.values.contains(where: { $0.change.project == project })
                else { throw Problem("Network project still in use: \(project)") }
                try registrations.verifyRetirement(project, owner: retiring)
                try projects.release(project, retiring: retiring)
                registrations.retire(project)
            } else {
                guard retiring == nil else { throw Problem("Invalid subnet retirement") }
                projects.remember(subnets, for: project)
            }
            return try perform(.inspect)
        case .exclude(let id, let ranges):
            projects.exclude(ranges, for: id)
        }
        snapshot.session = session
        snapshot.handoff = handoff
        attachments.publish(into: &snapshot)
        return snapshot
    }

    private func rotateSession(_ next: SessionHandoff? = nil) {
        session = Generation()
        deliveries = NetworkDelivery.Receiver()
        handoff = next
        registrationNumbers.removeAll()
        builderRequest = nil
    }


    private func applyBuilder(_ change: BuilderRegistration) throws {
        guard change.order.session == session else { throw Problem("Expired builder session") }
        if builderRequest == change { return }
        guard change.order.number > registrationNumbers[.builder, default: 0] else {
            throw Problem("Expired builder request")
        }

        switch change.action {
        case .register:
            try registrations.registerBuilder(change, instance: instance)
        case .unregister:
            if let entry = registrations.entries[.builder] {
                guard entry.identity == .builder(change.id), attachments[.builder] == nil else {
                    throw Problem("Builder still attached or replaced")
                }
                if let lease = leases[.builder] { release(lease) }
                registrations.unregisterBuilder()
            }
        }
        builderRequest = change
        registrationNumbers[.builder] = change.order.number
    }


    private func define(_ input: NetworkDefinition) throws {
        let project = input.project
        let declaration = input.declaration
        try projects.validate(input)
        try verifyReservations(input.reservations, in: project, removing: [])

        var next = registrations
        try next.add(declaration, project: project, instance: instance)
        for (owner, held) in leases where owner.project == project {
            try next.validateReuse(held, requests: held.requests)
        }

        registrations = next
        projects.install(input)
    }

    private struct DeclarationConflict: Error {
        let id: TransactionID
    }

    private func acquire(_ input: NetworkAcquisition) throws -> Lease {
        let entry = input.registration
        try registrations.validate(entry)
        let owner = entry.owner
        var reserved = projects.protectedAddresses(for: input)

        if let prepared = pending.values.first(where: { $0.change.project == owner.project }) {
            let change = prepared.change
            guard !change.retireProject, change.desired?.connections[owner.service] == entry.requests,
                change.desired?.containers?[owner.service]
                    == projects.declarations[owner.project]?.containers?[owner.service]
            else { throw DeclarationConflict(id: change.id) }
            let before = reserved
            let protected = change.reservations?.reserved(excluding: [owner.service]) ?? [:]
            reserved.merge(protected) { $0.union($1) }

            change.desired?.protectAddresses(ofPeersOf: owner, in: &reserved)

            if leases[owner] == nil {
                try checkCompatibility(
                    entry,
                    with: prepared,
                    before: before,
                    combined: reserved
                )
            }
        }

        for request in entry.requests {
            if let ip = request.ip, reserved[request.network.name]?.contains(ip) == true {
                throw Problem("IPv4 \(ip) on \(request.network.name) is reserved")
            }
        }
        let result = try reserve(
            [owner: entry.requests],
            excluding: reserved,
            previous: [owner: input.previous]
        )
        guard let lease = result[owner], lease.registration?.identity == entry.identity,
            lease.registration?.generation == entry.generation
        else { throw Problem("Allocation belongs to another network owner") }
        return lease
    }

    /// Check temporary scarcity without opening a host segment or consuming a partial lease.
    private func checkCompatibility(
        _ entry: NetworkRegistration,
        with prepared: Prepared,
        before: [String: Set<String>],
        combined: [String: Set<String>]
    ) throws {
        let owner = entry.owner
        for request in entry.requests {
            let name = request.network.name
            let protected = combined[name, default: []]
            let key = Key(project: owner.project, network: name)
            let original = networks[key]?.pool
            let initial: AddressPool
            if let original {
                initial = original
            } else if let subnet = request.network.subnet {
                initial = try AddressPool(subnet)
            } else {
                continue
            }

            var candidate = initial
            if request.ip.map(protected.contains) != true,
                (try? candidate.allocate(request, owner: owner, excluding: protected)) != nil
            {
                continue
            }

            let prior = before[name, default: []]
            var aborted = initial
            for lease in prepared.fresh { aborted.release(lease.owner) }
            if request.ip.map(prior.contains) != true,
                (try? aborted.allocate(request, owner: owner, excluding: prior)) != nil
            {
                throw DeclarationConflict(id: prepared.change.id)
            }

            var committed = initial
            for lease in prepared.change.removing { committed.release(lease.owner) }
            let remaining = prepared.change.reservations?.reserved(excluding: [owner.service])[name] ?? []
            if request.ip.map(remaining.contains) != true,
                (try? committed.allocate(request, owner: owner, excluding: remaining)) != nil
            {
                throw DeclarationConflict(id: prepared.change.id)
            }
        }
    }


    private func cancelPrepare(_ target: PrepareTarget, through order: RegistrationOrder) throws {
        guard target.instance == instance, order.session == session else {
            throw Problem("Expired network cancellation")
        }
        let id = target.transaction
        let receipt = NetworkReceipt(project: target.project, projectID: target.projectID, decision: .abort)
        if let prior = completed[id] {
            guard prior == receipt else { throw Problem("Conflicting network decision") }
            return
        }

        // Prepare may arrive between the client's inspection and this actor turn.
        if let prepared = pending[id] {
            guard try PrepareTarget(prepared.change) == target else {
                throw Problem("Mismatched network cancellation")
            }
            try resolve(id, commit: false)
            return
        }

        let scope = RegistrationScope.project(target.projectID)
        registrationNumbers[scope] = max(order.number, registrationNumbers[scope, default: 0])
        completed[id] = receipt
    }


    /// A disjoint start may have acquired an address after the project
    /// survey. Compare the full declaration with this actor's live leases
    /// before changing registrations or reserving any new address.
    private func verifyReservations(
        _ reservations: NetworkReservations,
        in project: String,
        removing: [Lease]
    ) throws {
        for (owner, lease) in leases where owner.project == project && !removing.contains(lease) {
            let protected = reservations.reserved(excluding: [owner.service])
            for link in lease.links where protected[link.network]?.contains(link.ip) == true {
                throw Problem("IPv4 \(link.ip) on \(link.network) is already held by \(owner.service)")
            }
        }
    }

    private func protectedAddresses(for change: NetworkChange) throws -> [String: Set<String>] {
        var reserved = change.excluding
        let participants = Set(change.requests.keys.map(\.service))
        for (service, links) in projects.declarations[change.project]?.connections ?? [:] {
            guard !participants.contains(service) else { continue }
            for link in links {
                if let ip = link.ip { reserved[link.network.name, default: []].insert(ip) }
            }
        }

        for link in change.requests.values.joined() {
            if let ip = link.ip, reserved[link.network.name]?.contains(ip) == true {
                throw Problem("IPv4 \(ip) on \(link.network.name) is reserved")
            }
        }
        return reserved
    }


    private func prepare(_ change: NetworkChange) throws -> [Owner: Lease] {
        guard change.instance == nil || change.instance == instance else {
            throw Problem("Network transaction addressed to a different instance")
        }
        if let existing = pending[change.id] {
            guard existing.change == change else { throw Problem("Transaction ID reused") }
            return existing.allocations
        }
        guard completed[change.id] == nil else { throw Problem("Network transaction already resolved") }
        if let order = change.order {
            guard let project = change.desired?.id, order.session == session,
                order.number > registrationNumbers[.project(project), default: 0]
            else { throw Problem("Expired network declaration") }

            registrationNumbers[.project(project)] = order.number
        }

        guard !change.retireProject || change.requests.isEmpty,
            change.requests.keys.allSatisfy({ $0.project == change.project }),
            change.removing.allSatisfy({ $0.owner.project == change.project && leases[$0.owner] == $0 }),
            !pending.values.contains(where: { $0.change.project == change.project })
        else { throw Problem("Stale or conflicting network change") }

        try projects.validate(change)
        if let proposal = change.reservations {
            try verifyReservations(proposal, in: change.project, removing: change.removing)
        }
        var proposed = registrations
        if !change.retireProject, let declaration = change.desired {
            try proposed.add(declaration, project: change.project, instance: instance, transaction: change.id)
        }
        if change.retireProject {
            for (owner, lease) in leases where owner.project == change.project {
                guard change.removing.contains(lease) else {
                    throw Problem("Unaccounted allocation during project retirement: \(owner.service)")
                }
            }
        } else if let desired = change.desired {
            for (owner, lease) in leases where owner.project == change.project {
                guard case .container(let project, let id) = lease.registration?.identity else { continue }
                if project != desired.id || desired.containers?[owner.service] != id {
                    guard change.removing.contains(lease) else {
                        throw Problem("Network change would abandon an allocation")
                    }
                }
            }
        }
        let protected = try protectedAddresses(for: change)
        let existing = Set(leases.keys)
        let overrides = change.subnets.map { [change.project: $0] } ?? [:]
        let allocations = try reserve(
            change.requests,
            excluding: protected,
            subnetOverrides: overrides,
            previous: [:],
            authorizedBy: proposed
        )
        registrations = proposed
        pending[change.id] = Prepared(
            change: change,
            allocations: allocations,
            fresh: allocations.values.filter { !existing.contains($0.owner) }
        )
        return allocations
    }

    private func resolve(_ id: TransactionID, commit: Bool) throws {
        guard !commit || pending[id]?.abortClaim == nil else { throw Problem("Abort already claimed") }
        guard let prepared = pending[id] else {
            guard completed[id]?.decision == (commit ? .commit : .abort) else {
                throw Problem("Unknown or conflicting network decision")
            }
            return
        }

        let retiring = commit ? prepared.change.removing : prepared.fresh
        guard
            retiring.allSatisfy({ expected in
                guard let actual = leases[expected.owner], actual.id == expected.id else { return true }
                return actual == expected
            })
        else { throw Problem("Retiring lease registration changed") }
        guard retiring.allSatisfy({ attachments[$0.owner]?.binding.lease.id != $0.id }) else {
            throw Problem("Lease still attached")
        }
        for lease in retiring { release(lease) }
        for lease in prepared.allocations.values where lease.links.isEmpty { release(lease) }
        if commit { projects.commit(prepared.change) }
        registrations.resolve(prepared.change, commit: commit)
        pending[id] = nil
        completed[id] = NetworkReceipt(
            project: prepared.change.project,
            projectID: prepared.change.desired?.id,
            decision: commit ? .commit : .abort
        )
    }
}


extension Declaration {
    func protectAddresses(ofPeersOf owner: Owner, in reserved: inout [String: Set<String>]) {
        for (service, links) in connections where service != owner.service {
            for link in links {
                if let ip = link.ip { reserved[link.network.name, default: []].insert(ip) }
            }
        }
    }
}
