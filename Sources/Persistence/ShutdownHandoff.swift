import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A shutdown that could not retire all old requests must survive replacement
/// of the listener's lock file. The next full reconciliation owns this record.
struct ShutdownHandoff {
    typealias Phase = ShutdownPhase

    struct Entry: Codable, Sendable, Equatable {
        fileprivate var revision: UUID?
        let phase: Phase
        let projects: Set<String>
        fileprivate var attempts = RecoveryAttempts()
        fileprivate var verified: Bool?
        fileprivate var identities: [String: ProjectID]?
        fileprivate var retired: [String: ProjectID]?

        var target: ShutdownTarget {
            ShutdownTarget(
                revision: revision,
                phase: phase,
                projects: projects,
                attempt: attempts.started,
                verified: verified,
                identities: identities,
                retired: retired
            )
        }

        var outstanding: Set<String> { target.outstanding }
    }

    private let database: Database
    fileprivate static let storageKey = Key<Entry>("daemon", "shutdown")
    private var key: Key<Entry> { Self.storageKey }

    init(home: URL) { database = Database(home: home) }

    func record(_ phase: Phase) throws {
        let sources = try Migration.ShutdownSources(in: database.home)
        try database.update { rows in
            let projects = try Set(rows.keys("projects")).union(sources.pin(in: rows))
                .union(rows.keys("operations").map { String($0.prefix { $0 != "/" }) })
            let prior = try rows.get(key)
            let outstanding = prior?.outstanding ?? []
            // A later shutdown can inherit the recovery budget only with
            // its owners. Keep retired identities until the handoff is
            // verified. Never transfer a receipt to a new project by name.
            var retired = [String: ProjectID]()
            if let prior, prior.verified != true {
                for name in prior.projects.subtracting(projects) {
                    retired[name] = prior.target.retiredOwner(of: name)
                }
            }
            // The original project may have been removed before the first
            // handoff. Its outstanding declaration is then the sole owner.
            let releases = try Set(rows.keys("retiring-subnets")).subtracting(projects).subtracting(
                outstanding
            )
            for name in releases {
                let key = Key<SubnetRelease>("retiring-subnets", name)
                guard case .available(let release) = try rows.inspect(key), let owner = release.owner,
                    try rows.select(
                        "SELECT operation FROM network_windows WHERE project=? AND kind='subnets'",
                        [name]
                    ) == [[release.id.description]]
                else {
                    retired[name] = nil
                    continue
                }
                retired[name] = owner
            }
            let targets = projects.union(outstanding).union(retired.keys).union(releases)
            var identities = retired
            for name in targets where retired[name] == nil {
                if let old = prior?.identities?[name], outstanding.contains(name) {
                    identities[name] = old
                } else {
                    let project = Key<ProjectMetadata>("projects", name)
                    do {
                        identities[name] = try rows.get(project)?.id ?? sources.identity(of: name, in: rows)
                    } catch is DecodingError {
                        // Keep an unreadable target in scope. It has no proof of retirement.
                    }
                }
            }
            var entry = Entry(revision: UUID(), phase: phase, projects: targets, identities: identities)
            if !retired.isEmpty { entry.retired = retired }
            if let prior, prior.verified != true { entry.attempts = prior.attempts }
            try rows.replace(key, matching: prior, with: entry)
        }
    }

    func pending() throws -> Phase? {
        try database.read { try $0.get(key)?.phase }
    }

    func targets() throws -> Set<String> {
        try database.read { try $0.get(key)?.outstanding ?? [] }
    }

    func current() throws -> Entry? {
        try database.read { try $0.get(key) }
    }

    /// This attempt may itself have retired a project. Only those retirements
    /// can be folded into its evidence, never another attempt or shutdown.
    func includingRetirements(since expected: ShutdownTarget) throws -> ShutdownTarget {
        guard let latest = try current() else { throw Problem("Shutdown record missing") }
        var original = latest
        original.retired = expected.retired
        guard original.target == expected, latest.outstanding.isSubset(of: expected.outstanding) else {
            throw Problem("Shutdown changed")
        }
        return latest.target
    }

    @discardableResult
    func beginAutomaticRecovery(matching observed: ShutdownTarget? = nil) throws -> Entry? {
        let stored = try current()
        if let observed, observed != stored?.target { throw Problem("Shutdown handoff changed") }
        guard let expected = stored else { return nil }
        if expected.verified == true {
            try clear(expected)
            return nil
        }
        return try database.update { rows in
            var entry = expected
            entry.attempts = try entry.attempts.reservingNext()
            try rows.replace(key, matching: expected, with: entry)
            return entry
        }
    }

    /// A crash between verification and deletion must not spend another attempt.
    func complete(_ proof: consuming ShutdownCompletion) throws {
        guard let expected = try current(), expected.target == proof.target,
            proof.recovered.isSuperset(of: expected.outstanding)
        else { throw Problem("Shutdown changed") }

        var verified = expected
        verified.verified = true
        do {
            try database.update { rows in
                for name in expected.outstanding {
                    if let id = expected.identities?[name] {
                        let project = Key<ProjectMetadata>("projects", name)
                        guard try rows.get(project)?.id == id else {
                            throw Problem("Shutdown target changed")
                        }
                    }
                }
                try rows.replace(key, matching: expected, with: verified)
            }
        } catch {
            guard try current() == verified else { throw error }
        }
        try clear(verified)
    }

    private func clear(_ verified: Entry) throws {
        do {
            try database.update { rows in
                guard verified.verified == true else { throw Problem("Unverified shutdown") }
                try rows.replace(key, matching: verified, with: nil)
            }
        } catch {
            if try current() != nil { throw error }
        }
    }
}


extension Records {
    /// A conversion carries its pre-existing identity through the switch.
    /// It cannot fill an unknown target just because the name matches.
    func verifyMigratedProject(_ metadata: ProjectMetadata, named name: String) throws {
        guard let entry = try get(ShutdownHandoff.storageKey), entry.verified != true else { return }
        guard entry.outstanding.contains(name), entry.identities?[name] == metadata.id
        else { throw Problem("Migration outside the original shutdown targets: \(name)") }
    }

    func requireProjectCreation() throws {
        if try get(ShutdownHandoff.storageKey)?.target.requiresVacantHome == true {
            throw Problem("Previous shutdown is unverified. Retry up after home verification.")
        }
    }

    /// A missing name alone cannot prove that the original project retired.
    func retireProject(_ key: Key<ProjectMetadata>) throws {
        guard let project = try get(key) else { return }
        let marker = ShutdownHandoff.storageKey
        if let original = try get(marker), original.identities?[key.name] == project.id,
            original.verified != true
        {
            var updated = original
            var retired = original.retired ?? [:]
            retired[key.name] = project.id
            updated.retired = retired
            try replace(marker, matching: original, with: updated)
        }
        try put(key, nil)
        try change("DELETE FROM projects WHERE id=? AND name=?", [project.id.description, key.name])
    }
}
