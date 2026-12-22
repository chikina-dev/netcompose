import Domain
import Foundation
import Networking

public protocol Runtime: Sendable {
    var networks: NetworkManager { get }

    func resolve(_ spec: Spec) async throws -> BootConfig
    func unpack(_ config: BootConfig, to disk: URL) async throws

    /// On error the adapter must release any VM it started.
    func launch(_ config: BootConfig, directory: URL, links: [BoundLink]) async throws -> any Guest
}


public enum Execution: Sendable {
    public enum Input: Sendable { case none, pipe, terminal }
    case detached
    case attached(SessionIO, input: Input)
}


public protocol Guest: Sendable {
    func execute(_ arguments: [String], mode: Execution) async throws -> Int32
    func wait() async throws -> Int32
    func stop() async throws
}
