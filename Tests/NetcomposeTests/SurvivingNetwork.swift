import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Session
import Testing

@testable import Orchestrator

/// Run the network owner in the parent process. SIGKILL destroys only
/// the writer, leaving the exact registrations, leases and bindings alive.
actor SurvivingNetwork: NetworkService {
    private let network = FakeRuntime().networks
    private var requests = [NetworkCommand]()

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        requests.append(command)
        return try await network.perform(command)
    }

    nonisolated func serve(at endpoint: URL) throws -> Listener {
        let listener = try Listener(home: endpoint)
        try listener.serve { request in
            do {
                let command = try JSONDecoder().decode(NetworkCommand.self, from: Data(request.service.utf8))
                let result = try await self.perform(command)
                let data = try JSONEncoder().encode(result)
                return Output(code: 0, stdout: String(decoding: data, as: UTF8.self))
            } catch {
                return Output(code: 2, stderr: String(describing: error))
            }
        }
        return listener
    }

    static func connection(to endpoint: URL?) -> any NetworkService {
        if let endpoint { return Client(endpoint: endpoint) }
        return FakeRuntime().networks
    }

    private struct Client: NetworkService {
        let endpoint: URL

        func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
            let encoded = try JSONEncoder().encode(command)
            let request = Request(
                project: "demo",
                service: String(decoding: encoded, as: UTF8.self),
                command: .status
            )
            let result = try await Task.detached { try Transport.call(request, home: endpoint) }.value
            guard result.code == 0 else { throw Problem(result.stderr) }
            return try JSONDecoder().decode(NetworkSnapshot.self, from: Data(result.stdout.utf8))
        }
    }

    func beginRecovery() async throws -> NetworkSnapshot {
        requests.removeAll()
        return try await network.perform(.inspect)
    }

    func awaitReservedCommit(_ id: TransactionID, on daemon: Daemon, clock: ManualClock) async throws {
        guard let pending = await daemon.confirmations[id] else { return }
        let remaining = pending.deadline - clock.now
        if remaining > .zero {
            try #require(remaining <= .seconds(1))
            try await clock.advanceBeforeAlarm(at: pending.deadline)
            try #require(clock.now < pending.deadline)
            let before = try await network.perform(.inspect)
            try #require(before.transactions[id] != nil)
            clock.advance(by: pending.deadline - clock.now)
        }
        try await daemon.waitForConfirmations([id])
    }

    func verifyRecovery(
        of transaction: TransactionID,
        from before: NetworkSnapshot,
        committed: Bool
    ) async throws {
        let after = try await network.perform(.inspect)
        try #require(after.instance == before.instance)
        try #require(after.bindings.isEmpty)
        try #require(after.leases.isEmpty)
        try #require(after.transactions.isEmpty)

        var decisions = [TransactionID]()
        var detached = Set<Owner>()
        for request in requests {
            switch request {
            case .abort(let id):
                try #require(!committed)
                try #require(detached == Set(before.bindings.keys))
                decisions.append(id)
            case .commit(let id):
                try #require(committed)
                decisions.append(id)
            case .detach(let binding):
                let owner = binding.lease.owner
                try #require(before.bindings[owner] == binding)
                let first = detached.insert(owner).inserted
                try #require(first)
            case .attach, .activate, .acquire, .prepare:
                throw Problem("Recovery must not recreate a launch or its allocation")
            case .restore(let batch):
                try #require(batch.isEmpty)
            case .release(let lease):
                try #require(before.leases[lease.owner] == lease)
            default: break
            }
        }
        // An existing receipt proves the decision was already applied.
        // A vanished writer cannot authorize a second apply.
        try #require(decisions == (before.transactions[transaction] == nil ? [] : [transaction]))
    }
}
