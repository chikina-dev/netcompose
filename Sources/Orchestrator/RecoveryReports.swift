import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

/// Multiple sources can describe the same obligation. Its identity is
/// independent of the message, of its observer and of the current deadline.
private enum PendingKey: Hashable {
    case request(String)
    case transaction(String, TransactionID)
    case declaration(String, TransactionID)
    case acknowledgement(InstanceID, TransactionID)
    case damagedNotice(String)
    case disk(String)
    case images(String)
    case handoff(ContainerHandoff.Kind, String)
    case policy(Owner, ContainerID?, UUID)
    case restart(Owner, ContainerID?)
    case allocation(Owner, ContainerID?)
    case member(Owner, ContainerID?, Controller.Obligation)
    case hosts(Owner, UUID)
    case exclusion(UUID)
    case project(String)
    case shutdown
    case builder
}


private struct Report {
    private struct Row {
        let project: String?
        let reason: String
    }

    private var rows = [PendingKey: Row]()
    private var unknown = [String]()
    private var projects = [String: RecoveryEvidence]()
    private var interfaces = Set<String>()
    var progress = ""

    mutating func add(_ key: PendingKey, _ reason: String, in project: String? = nil) {
        rows[key] = Row(project: project, reason: reason)
    }

    mutating func failed(_ error: any Error) { unknown.append(String(describing: error)) }

    mutating func set(_ evidence: RecoveryEvidence, for name: String) {
        projects[name] = evidence
    }

    mutating func unavailable(_ values: [String], in project: String) {
        interfaces.formUnion(values)
        projects[project, default: RecoveryEvidence()].blockers += values
    }

    /// A project-only witness is a fallback. Refined rows and a quarantine
    /// for the same physical disk must not create another obligation.
    mutating func finishProjects(_ names: Set<String>, unfinished: Set<String>) {
        let represented = Set(rows.values.compactMap(\.project))
        for name in names.subtracting(represented) {
            let quarantined = projects[name]?.quarantine != nil
            if name.hasPrefix("@disk/"), quarantined {
                let key = PendingKey.disk(String(name.dropFirst("@disk/".count)))
                if rows[key] == nil { add(key, "verify disk ownership", in: name) }
            } else if unfinished.contains(name) || quarantined {
                add(.project(name), "resume cleanup", in: name)
            }
        }
    }

    func lines(network: NetworkSnapshot?) -> [String] {
        var evidence = projects
        var global = [String]()
        for row in rows.values {
            if let name = row.project {
                evidence[name, default: RecoveryEvidence()].remaining.append(row.reason)
            } else {
                global.append(row.reason)
            }
        }

        var output = ["netcomposed running"] + global.sorted() + unknown.sorted()
        if !progress.isEmpty { output.append(progress) }
        if let network { output.append("netcompose-networkd running \(network.instance)") }
        let total = unknown.isEmpty ? String(rows.count) : "unknown (confirmed \(rows.count))"
        let isolated = evidence.values.count { $0.quarantine != nil }
        output.append("pending operations \(total), isolated projects \(isolated)")
        output += interfaces.sorted().map { "unverified interface \($0)" }
        for name in evidence.keys.sorted() {
            guard var item = evidence[name] else { continue }
            item.blockers.sort()
            item.remaining.sort()
            output.append("\(name): \(RecoveryPlanner.assess(item).description)")
        }
        if !interfaces.isEmpty || network == nil {
            output.append(
                "Check the network service. Stop affected VMs before restarting them if the connection was lost."
            )
        }
        return output
    }
}


extension Report {
    fileprivate mutating func include(_ work: DurableWork) {
        for issue in work.unknown.values { failed(issue) }
        for (id, pending) in work.operations.pending {
            add(.request(id.uuidString), "Operation pending: \(id) \(pending.reason)", in: pending.project)
        }
        for (id, issue) in work.operations.issues {
            add(.request(id), "Operation pending: \(id) \(issue)")
        }
        for notice in work.notices.pending {
            add(
                .acknowledgement(notice.instance, notice.transaction),
                "Network acknowledgement pending: \(notice.instance)/\(notice.transaction)"
            )
        }
        for (key, problem) in work.notices.issues {
            add(.damagedNotice(key), "Network acknowledgement \(String(reflecting: key)): \(problem)")
        }

        for (id, operation) in work.stages {
            add(.disk(id.description), "Staged disk pending: \(id) (\(operation))")
        }
        for item in work.retired { add(.disk(item.id.description), item.description) }
        for item in work.handoffs {
            let key: PendingKey
            let message: String
            switch item.kind {
            case .logs:
                key = .handoff(.logs, item.key)
                message = item.verified ? "Log cleanup pending" : "Unverified log checkpoint"
            case .exit:
                if let owner = item.owner, let id = UUID(uuidString: item.key) {
                    key = .member(owner, ContainerID(id), .saveExit)
                } else {
                    key = .handoff(.exit, item.key)
                }
                message = item.verified ? "Guest exit pending" : "Unverified guest exit"
            }
            let prefix = item.owner.map { "\($0.service): " } ?? ""
            add(key, "\(prefix)\(message) (\(item.key))", in: item.owner?.project)
        }

        for (name, uses) in work.images.projects {
            let services = uses.map(\.service).sorted().joined(separator: ", ")
            let detail = services.isEmpty ? "" : " (\(services))"
            add(.images(name), "image removal pending\(detail). Retry down --rmi.", in: name)
        }
        for (name, issue) in work.images.issues { add(.images(name), issue.description, in: name) }

        // The persisted keys are independently observable even when a
        // sibling record cannot be decoded. A verified read can refine them.
        for (name, ids) in work.owners.transactions {
            for id in ids { add(.transaction(name, id), "check transaction \(id)", in: name) }
        }
        let cleanup = work.network
        for (name, release) in cleanup.declarations {
            add(.declaration(name, release.id), "release subnets \(release.id)", in: name)
        }
        for key in cleanup.allocations {
            add(
                .allocation(key.owner, key.target),
                "\(key.owner.service): release network (\(key.target))",
                in: key.owner.project
            )
        }
        for (id, owner) in cleanup.returns {
            add(.allocation(owner, id), "\(owner.service): release network (\(id))", in: owner.project)
        }
        for (owner, retry) in cleanup.retries {
            let reason: String
            switch retry {
            case .waiting(let target, let wait): reason = "network retry from \(wait.until) (\(target))"
            case .exhausted(let target, let attempt): reason = "allocation \(target)/\(attempt)"
            }
            add(.restart(owner, retry.target), "\(owner.service): \(reason)", in: owner.project)
        }
        if let target = work.shutdown {
            let state =
                target.permitsAutomaticRecovery
                ? "Pending work will be checked at startup." : "Automatic retries exhausted."
            add(.shutdown, "Pending shutdown (\(target.phase.rawValue)). \(state)")
        }
    }

    fileprivate mutating func include(_ work: Controller.PendingWork, for owner: Owner) {
        if let exit = work.policyExit {
            let due = work.retryAt.map { ", eligible from \($0)" } ?? ""
            add(
                .policy(owner, work.target, exit),
                "\(owner.project)/\(owner.service): restarting (exit \(exit)\(due))",
                in: owner.project
            )
        }
        for obligation in work.obligations {
            let key: PendingKey
            switch obligation {
            case .decision, .withdraw:
                if let id = work.transaction {
                    key = .transaction(owner.project, id)
                } else {
                    key = .member(owner, work.target, obligation)
                }
            case .restore: key = .restart(owner, work.target)
            case .release: key = .allocation(owner, work.target)
            case .saveStop, .confirmStop, .retireExited, .saveExit, .observe:
                key = .member(owner, work.target, obligation)
            }
            let disk = work.target.map { " (\($0))" } ?? ""
            let reason = obligation == .withdraw ? "withdrawal cleanup pending" : obligation.rawValue
            add(key, "\(owner.service): \(reason)\(disk)", in: owner.project)
        }
    }
}


/// Read a single declaration phase for each transaction. The peer can
/// reveal a missing owner, but cannot change the local decision.
private struct ProjectSurvey {
    let store: any HomeInspection
    let network: NetworkSnapshot?
    let scheduled: Set<Owner>

    func inspect(_ name: String, report: inout Report, evidence: inout RecoveryEvidence) throws {
        let anchor = try store.projectReport(name)
        let local = try store.admissionSnapshot(project: name)
        for service in try store.dispatchedServices(project: name) {
            let owner = Owner(project: name, service: service)
            report.add(
                .restart(owner, local.membership?[service].id),
                "\(service) launch result unknown, check VM and restart policy",
                in: name
            )
        }
        func cleanup(_ action: String, _ id: TransactionID) throws -> String {
            let detail = "\(action) \(id)"
            guard try anchor.cleanupExhausted(id) else { return detail }
            if try anchor.ownsRemoteAbort(id) {
                return detail
                    + " (retries exhausted, explicit action required: run down for the whole project)"
            }
            return detail + " (retries exhausted, explicit action required)"
        }

        for (id, phase) in local.phases {
            let reason: String
            switch phase {
            case .open: reason = "open \(id)"
            case .withdrawing: reason = try cleanup("abort", id) + " (cleanup pending)"
            case .committed: reason = try cleanup("commit", id)
            }
            report.add(.transaction(name, id), reason, in: name)
        }
        for (service, target) in try anchor.outstandingStops() {
            let owner = Owner(project: name, service: service)
            report.add(
                .member(owner, target, .confirmStop),
                "\(service): confirm stops (\(target))",
                in: name
            )
        }
        if let abort = try anchor.pendingAbort() {
            report.add(.transaction(name, abort), try cleanup("abort", abort), in: name)
        }
        if let release = try anchor.pendingRelease() {
            report.add(.declaration(name, release.id), try cleanup("release subnets", release.id), in: name)
        }

        var expected = Set<Owner>()
        for file in try store.serviceReports(name) {
            // Pending creations belong to the transaction. Inventory verifies
            // their physical owner and the peer reports provisional leases.
            if case .reserved = local.membership?[file.service] { continue }
            guard case .available(let record) = try file.inspect(), !record.boot.spec.networks.isEmpty else {
                continue
            }
            let owner = Owner(project: name, service: file.service)
            expected.insert(owner)
            if !scheduled.contains(owner), try file.allocationRecoveryExhausted(record.id) {
                let names = record.boot.spec.networks.map { $0.network.name }.joined(separator: ", ")
                evidence.blockers.append(
                    "\(file.service): network allocation retries exhausted (\(names)). Retry start."
                )
            }
        }
        guard let network else {
            if !expected.isEmpty { evidence.blockers.append("network state unknown") }
            return
        }
        for (id, project) in network.transactions where project == name {
            for lease in network.provisional[id, default: []] where network.leases[lease.owner] == lease {
                expected.insert(lease.owner)
            }
        }
        for owner in RecoveryPlanner.unresolvedOwners(in: network, scope: [name], expected: expected) {
            evidence.blockers.append("\(owner.project)/\(owner.service): unresolved network owner")
            report.add(
                .allocation(owner, local.membership?[owner.service].id),
                "\(owner.service): check network ownership",
                in: name
            )
        }
    }
}


extension Daemon {
    func health() async throws -> Output {
        var report = Report()
        let network: NetworkSnapshot?
        do { network = try await networkObserver.readOnlySnapshot() } catch {
            network = nil
            report.failed(Problem("netcompose-networkd unavailable: \(error)"))
        }
        switch await builder?.networkUse ?? .idle {
        case .idle:
            if let network, let work = BuilderNetwork(network) { report.add(.builder, work.description) }
        case .awaitingStop(let id):
            report.add(.builder, "Builder stop pending: \(id), waiting for VM absence")
        case .retiring(let job): report.add(.builder, job.description)
        case .running: break
        }
        if let directory = runtime.guestNames {
            for (owner, binding) in await directory.pending {
                report.add(
                    .hosts(owner, binding),
                    "\(owner.project)/\(owner.service): hosts update pending (\(binding))"
                )
            }
        }
        report.progress = await restorationProgress()
        var interfaces = [String: [String]]()
        for (name, workspace) in workspaces {
            for member in await workspace.targets([]) {
                let (work, unavailable) = await member.pendingWork(in: network)
                report.include(work, for: member.owner)
                if work.releaseExhausted {
                    interfaces[name, default: []].append(
                        "\(member.owner.service): network cleanup retries exhausted. Retry stop."
                    )
                }
                interfaces[name, default: []] += unavailable
            }
        }

        let work = store.durableWork()
        report.include(work)
        for pending in exclusions.values {
            let status = pending.attempts == 3 ? "retries exhausted" : "release pending"
            report.add(
                .exclusion(pending.id),
                "subnet exclusion \(pending.id): \(status) (\(pending.attempts)/3)"
            )
        }
        if let network {
            for (id, name) in network.transactions {
                report.add(.transaction(name, id), "reconcile network \(id)", in: name)
            }
        }

        let isolation = isolated.merging(work.isolation) { old, _ in old }
        let local = work.projectNames.union(workspaces.keys).union(isolation.keys)
        let survey = ProjectSurvey(store: store, network: network, scheduled: hostRetries.owners)
        for name in RecoveryPlanner.projects(local: local, network: network) {
            var evidence = RecoveryEvidence()
            evidence.active = recovery?.contains(name) == true
            evidence.quarantine = isolation[name]?.description
            if evidence.quarantine == nil || work.unfinished.contains(name) {
                do { try survey.inspect(name, report: &report, evidence: &evidence) } catch {
                    evidence.quarantine = evidence.quarantine ?? String(describing: error)
                }
            }
            if !work.unknown.isEmpty {
                evidence.blockers.append("unverified: " + work.unknown.keys.sorted().joined(separator: ", "))
            }
            report.set(evidence, for: name)
            report.unavailable(interfaces[name, default: []], in: name)
        }

        for (owner, entry) in hostRetries.entries {
            report.add(
                .restart(owner, entry.attempt.target),
                "\(owner.service): \(entry.reason(at: clock)) (\(entry.attempt.target))",
                in: owner.project
            )
        }
        report.finishProjects(local, unfinished: work.unfinished)
        return clients.render(.lines(report.lines(network: network)))
    }
}
