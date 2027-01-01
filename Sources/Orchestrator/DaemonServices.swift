import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

package protocol ImageService: ImageRemovalCatalog {
    func recover() async throws
    func list() async throws -> [String]
    func load(_ url: URL, bootstrap: Bool) async throws -> [String]
    func prepare(_ project: ProjectSpec, intent: ImageIntent, selected: [String]) async throws -> [String]
    func adoptLegacyTags(_ uses: [ImageUse]) async throws
}

package enum BuilderUse: Sendable {
    case idle
    case running
    case awaitingStop(BuilderID)
    case retiring(BuilderNetwork)
}

package protocol BuilderLifecycle: Sendable {
    var networkUse: BuilderUse { get async }
    func retireNetwork(_ work: BuilderNetwork) async throws
    func suspendNetwork() async throws
    func resumeNetwork() async
    func cancel() async
    func shutdown() async throws
}


extension BuilderLifecycle {
    package var ownsNetwork: Bool {
        get async {
            if case .idle = await networkUse { return false }
            return true
        }
    }
}


/// Transferred into the daemon actor. Registering a subscriber and admitting
/// its execution must happen in the same turn, without a second actor hop.
package protocol ClientDelivery: AnyObject {
    func begin(_ io: SessionIO?) -> UUID
    func end(_ id: UUID)
    func disconnect()
    func drain(_ continuation: CheckedContinuation<Void, Never>)

    var tasks: [Task<Void, Never>] { get }
    func separate(_ request: any CommandInput)
    func separate(operation: UUID)
    @discardableResult func register(
        _ request: any CommandInput,
        key: SharingKey,
        client: UUID,
        continuation: CheckedContinuation<Output, Never>,
        start: (UUID) -> Task<Void, Never>
    ) -> UUID
    func cancel(_ client: UUID)
    func finish(_ id: UUID, result: Output)

    func render(_ result: CommandResponse) -> Output
}


package enum CommandResponse {
    case lines([String])
    case changes([ContainerStatus], before: [String] = [], after: [String] = [])
    case status([ContainerStatus], awaitingNetwork: Set<String>)
    case launchFailure(Error, prepared: [String])
}


/// The delivery layer can follow the selected streams. Only an attached
/// selection can request cleanup, and only for the identities it observed.
package struct LogSelection: Sendable {
    let workspace: Workspace
    package let services: [String]
    package let matching: [String: UUID]?
    let attached: Bool
    var operation: UUID?

    package var project: String { workspace.project }

    package func sources() async -> [LogSource] {
        await workspace.targets(services).map(LogSource.init)
    }

    func permitsStop(_ identities: [String: UUID]) -> Bool {
        guard attached, !identities.isEmpty else { return false }
        if !services.isEmpty && !Set(identities.keys).isSubset(of: services) { return false }
        guard let matching else { return true }
        return identities.allSatisfy { matching[$0.key] == $0.value }
    }
}


package struct LogSource: Sendable {
    let controller: Controller
    package var state: State { get async { await controller.state } }
    package var status: ContainerStatus { get async { await controller.status } }

    /// The readers retain the original controllers, even if a service name
    /// has already been reassigned. No client I/O runs inside the slots.
    package static func canFinishFollowing(
        _ sources: [LogSource],
        commit: @Sendable () throws -> Bool = { true }
    ) async throws -> Bool {
        let members = sources.map(\.controller)
        // A busy slot means work is still in flight. Poll again so a
        // disconnected client never waits behind that work to request stop.
        return try await Controller.withMutations(members, ifBusy: false) { slots in
            for member in members {
                guard try await member.canFinishFollowing(using: slots.permit(for: member)) else {
                    return false
                }
            }
            return try commit()
        }
    }

    package func openLogs() async throws -> (ContainerStatus, FileHandle, FileHandle) {
        try await controller.openLogs()
    }

    package func readLogs(_ file: FileHandle, identity: UUID, upToCount limit: Int) async throws -> Data? {
        try await controller.readLogs(file, identity: identity, upToCount: limit)
    }
}


package protocol HostDevices: Sendable {
    func device(gateway: String, mac: String) -> String?
}

package typealias HostLookup = @Sendable (Set<String>) async -> any HostDevices

package struct InterfaceSource: Sendable {
    let controller: Controller
    package var service: String { controller.owner.service }
    package var snapshot: (UUID, [Link])? { get async { await controller.interfaceSnapshot } }
}

package typealias InterfaceReport = @Sendable ([InterfaceSource], String?, Bool) async throws -> Output
