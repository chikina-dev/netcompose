import Domain
import Foundation
import Session
import Synchronization

/// An expired submission cannot acquire even the fallback authority
/// used when an owned guest must stop during a storage outage.
package protocol StopRejection: Error {}

package struct StopSuperseded: StopRejection, CustomStringConvertible {
    package init() {}
    package var description: String { "Stop target or command changed during admission" }
}

package struct StopAdmissionExpired: StopRejection, CustomStringConvertible {
    package init() {}
    package var description: String { "Timed out waiting for admission" }
}

/// A caller may go away while its operation is being reconciled. Only
/// the admitted generation can turn this immutable request into work.
package struct OperationRequest: CommandInput, Codable, Sendable {
    package let id: UUID
    package let project: String
    package let service: String
    package let command: ServiceCommand
    package let identities: [String: UUID]?
    package let action: Action
    package private(set) var incarnation: ProjectID?
    package let targets: [String: ContainerID?]
    package let expectedRevisions: [String: UInt64]
    package let dependencies: [String: ContainerID]
    package let dependencyScopes: [String: Set<String>]?

    package func dependencies(for target: String) -> [String: ContainerID] {
        guard let names = dependencyScopes?[target] else { return dependencies }
        return dependencies.filter { names.contains($0.key) }
    }
    package let expires: Date
    package private(set) var removalTargets: [ImageUse]?
    package private(set) var removalIssuer: UUID?
    package private(set) var foregroundSession: UUID?
    package private(set) var foregroundOwners: [String: UUID]?

    package private(set) var retained: [String: PublishedGeneration]?

    /// Pin reuse to the same immutable request as the original disk selection.
    /// Only the first up may enter admission before the project has an ID.
    /// Bind it in the transaction that assigns its vacant names.
    package func assigningProject(_ project: ProjectID) throws -> Self {
        guard action == .up, incarnation == nil, targets.values.allSatisfy({ $0 == nil }) else {
            throw Problem("Operation already has a project")
        }
        var bound = self
        bound.incarnation = project
        return bound
    }

    package func retaining(_ intents: [ProjectIntent]) throws -> Self {
        var generations = [String: PublishedGeneration]()
        for intent in intents {
            for (name, member) in intent.members where member.demand == .preserve {
                guard intent.operation == id, intent.action == action, action == .up || action == .start,
                    let expected = member.preserving, targets[name] == .some(expected.container),
                    generations.updateValue(expected, forKey: name) == nil
                else { throw Problem("Invalid preservation target: \(name)") }
            }
        }
        var request = self
        request.retained = generations.isEmpty ? nil : generations
        return request
    }

    package func publishedBy(_ intent: ProjectIntent) throws -> Self {
        guard case .foregroundUp = command, intent.operation == id,
            let owners = intent.foregroundOwners, !owners.isEmpty, Set(owners.keys) == Set(targets.keys)
        else { throw Problem("Missing foreground owners") }
        var bound = self
        bound.foregroundOwners = owners
        return bound
    }

    package func coversRemoval(of name: String) -> Bool {
        guard action == .down else { return false }
        switch command {
        case .project(.down, _, let selected), .down(let selected, _):
            return selected.isEmpty || selected.contains(name)
        case .lifecycle(.down, _): return service == name
        default: return false
        }
    }

    package func withRemovalTargets(_ targets: Set<ImageUse>) -> Self {
        var stored = self
        stored.removalTargets = targets.sorted { $0.service < $1.service }
        return stored
    }

    package init(
        id: UUID,
        input: any CommandInput,
        action: Action,
        membership: ProjectMembership?,
        targets: Set<String>,
        expectedRevisions: [String: UInt64] = [:],
        dependencies: [String: ContainerID] = [:],
        dependencyScopes: [String: Set<String>]? = nil,
        expires: Date,
        foreground: ForegroundSession? = nil,
        removal: RemovalIssuer? = nil
    ) {
        if case .foregroundUp = input.command { foregroundSession = foreground?.id }
        if action == .down { removalIssuer = removal?.id }
        self.id = id
        project = input.project
        service = input.service
        command = input.command
        identities = input.identities
        self.action = action
        incarnation = membership?.id
        self.targets = Dictionary(uniqueKeysWithValues: targets.map { ($0, membership?[$0].id) })
        self.expectedRevisions = expectedRevisions
        self.dependencies = dependencies
        self.dependencyScopes = dependencyScopes
        self.expires = expires
    }
}

package struct OperationResult: Codable, Sendable, Equatable {
    package enum Outcome: String, Codable, Sendable { case achieved, failed, superseded, pending }
    package let code: Int32
    package let stdout: String
    package let stderr: String
    package let identities: [String: UUID]?
    package let outcomes: [String: Outcome]

    /// Presentation data only. The matching member row, never a wait
    /// message, decides whether this request is still outstanding.
    package struct Wait: Codable, Sendable, Equatable {
        package let service: String
        package let reason: String

        package init(_ service: String, _ reason: String) {
            self.service = service
            self.reason = reason
        }

        package var line: String { "\(service) pending: \(reason)" }
    }

    package let waits: [Wait]?

    package init(
        code: Int32,
        stdout: String,
        stderr: String,
        identities: [String: UUID]?,
        outcomes: [String: Outcome],
        waits: [Wait] = []
    ) {
        self.waits = waits.isEmpty ? nil : waits
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
        self.identities = identities
        self.outcomes = outcomes
    }
}

/// Presentation cannot supply, replace or invent a member's receipt.
package struct OperationResponse: Sendable {
    package let code: Int32
    package let stdout: String
    package let stderr: String
    package let identities: [String: UUID]?

    /// A waiting member can be superseded while another service is still
    /// running. Keep messages scoped until the writer reads the final set.
    package struct Diagnostics: Sendable {
        package let failures: [String]
        package let waits: [OperationResult.Wait]

        package init(failures: [String], waits: [OperationResult.Wait]) {
            self.failures = failures
            self.waits = waits
        }

        package var lines: [String] { failures + waits.map(\.line) }
    }

    package let diagnostics: Diagnostics?
    package fileprivate(set) var completedSession: UUID?

    package init(
        code: Int32,
        stdout: String,
        stderr: String,
        identities: [String: UUID]?,
        diagnostics: Diagnostics? = nil
    ) {
        self.diagnostics = diagnostics
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
        self.identities = identities
    }
}

package final class RemovalIssuer: Sendable {
    fileprivate let id = UUID()
    private let images = Mutex(true)
    package init() {}

    /// All references to the live admission share one delivery. Reading
    /// its persisted UUID cannot issue a replacement after a crash.
    func checkImages(for request: OperationRequest) throws {
        guard request.removalIssuer == id, case .down = request.command else {
            throw Problem("Foreign image removal request")
        }
    }

    func consumeImages(for request: OperationRequest) throws {
        try checkImages(for: request)
        try images.withLock { available in
            guard available else { throw Problem("Image removal already delivered") }
            available = false
        }
    }
}

/// A key locates a retirement. An override also has to match a live
/// command in the journal or the initial committed transfer.
package struct DiskReclamationPermit: Sendable {
    package enum Origin: Sendable {
        case scheduled
        case transfer(RetiredDiskKey)
        case command(UUID, UUID)
    }

    package let origin: Origin
    private init(_ origin: Origin) { self.origin = origin }
    package static let automatic = Self(.scheduled)

    package static func initial(_ key: RetiredDiskKey, decision: CommittedRemoval) throws -> Self {
        guard try decision.key(for: key.owner, matching: key.id) == key else {
            throw Problem("Unrelated disk transfer")
        }
        return Self(.transfer(key))
    }

    package static func accepted(_ id: UUID, issuer: RemovalIssuer) -> Self {
        Self(.command(id, issuer.id))
    }
}

/// Only the live session can observe its attachment end. The stored UUID
/// lets the journal compare owners but cannot recreate this object.
package final class ForegroundSession: Sendable {
    fileprivate let id = UUID()
    private let bound = Mutex(false)

    package init() {}

    package struct End: Sendable {
        package let reason: SessionIO.AttachmentEnd
        fileprivate let session: UUID

        package func closing(_ response: OperationResponse) throws -> OperationResponse {
            guard reason != .shutdown, response.code == 0, response.completedSession == nil else {
                throw Problem("Foreground delivery incomplete")
            }
            var final = response
            final.completedSession = session
            return final
        }
    }

    package func observe(_ io: SessionIO) async throws -> End {
        try bound.withLock { active in
            guard !active else { throw Problem("Foreground session already attached") }
            active = true
        }
        for await reason in io.attachmentEnd {
            return End(reason: reason, session: id)
        }
        throw Problem("Missing attachment end")
    }
}

/// Keep the original key for diagnostics. An invalid ID must not become
/// a wakeup for another request when decoded or normalized.
package struct OperationInventory: Sendable {
    package var ids: Set<UUID> { Set(pending.keys) }
    package struct Pending: Sendable {
        package let project: String
        package let action: Action
        package let members: Set<String>

        package init(_ request: OperationRequest) {
            project = request.project
            action = request.action
            members = Set(request.targets.keys)
        }

        package var reason: String {
            let targets = members.isEmpty ? "" : " (" + members.sorted().joined(separator: ", ") + ")"
            return "\(project) \(action.rawValue)\(targets): awaiting completion evidence"
        }
    }

    package var pending = [UUID: Pending]()
    package var isEmpty: Bool { ids.isEmpty && issues.isEmpty }
    package var issues = [String: Problem]()

    package init() {}
}

/// The disk of a newly created member becomes known after admission.
/// Read the assignment and the result at the same journal revision.
package struct OperationProgress: Sendable {
    package let achieved: Set<ContainerID>
    package let terminalCode: Int32?

    package init(achieved: Set<ContainerID>, terminalCode: Int32?) {
        self.achieved = achieved
        self.terminalCode = terminalCode
    }
}

package protocol OperationReader: Sendable {
    func progress(_ id: UUID) throws -> OperationProgress?
    func pendingRequest(_ id: UUID) throws -> OperationRequest?
    func result(_ id: UUID) throws -> OperationResult?
    func operationInventory() throws -> OperationInventory
}

package protocol OperationJournal: OperationReader {
    func verifyForegroundPublication(_ id: UUID, identities: [String: UUID]) throws
    func capture(_ id: UUID, response: OperationResponse?) throws -> OperationResult?
}
