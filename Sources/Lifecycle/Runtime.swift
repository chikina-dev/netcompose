import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Session

public protocol ImageResolver: Sendable {
    func resolve(_ spec: Spec) async throws -> BootConfig
}

public protocol NetworkAccess: Sendable {
    var networkService: any NetworkService { get }
    func detach(_ binding: NetworkBinding) async throws
}

/// The driver retains the handle until it proves absence or transfers it
/// to the VM owner. A launch error alone cannot establish absence.
package enum GuestStartResult: Sendable {
    case running(any Guest)
    case absent(any Error)
    case retained(IncompleteLaunch)
}

package protocol GuestFactory: Sendable {
    func launch(_ request: consuming GuestLaunch) async -> GuestStartResult
}


/// A hosts file belongs to a running VM. A later incarnation must never
/// inherit an outstanding write to the same service name.
package protocol GuestNames: Sendable {
    var pending: [Owner: UUID] { get async }
    func refresh(_ owner: Owner, binding: UUID) async throws
}

package protocol RuntimeFactory: GuestFactory, ImageResolver, DiskUnpacker, NetworkAccess {
    var guestNames: (any GuestNames)? { get }
}

extension RuntimeFactory {
    package var guestNames: (any GuestNames)? { nil }
}


public enum Execution: Sendable {
    public enum Input: Sendable { case none, pipe, terminal }
    case detached
    case attached(SessionIO, input: Input)
}


public protocol Guest: Sendable {
    func execute(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) async throws -> Int32
    func wait() async throws -> Int32
    func stop() async throws
}


public struct IncompleteLaunch: Error, CustomStringConvertible {
    let guest: any Guest
    let cause: Error
    public let description: String

    public init(guest: any Guest, cause: Error, cleanup: Error) {
        self.guest = guest
        self.cause = cause
        self.description = "\(cause). VM cleanup pending: \(cleanup)"
    }
}
