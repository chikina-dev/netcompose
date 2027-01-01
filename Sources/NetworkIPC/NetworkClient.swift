import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Synchronization
@preconcurrency import XPC

package actor NetworkClient: NetworkService {
    private let endpoint: Endpoint
    private let requirement: String
    private var authority: NetworkEpoch?
    private var gate = NetworkSession.Gate()
    private var deliveries = NetworkDelivery.Sender()
    private var connection = UUID()

    package init(home: URL) throws {
        endpoint = Endpoint(home: home)
        requirement = try Endpoint.requirement(for: "netcompose-networkd")
    }

    package func establish(_ session: NetworkSession) async throws -> NetworkSession.Ready {
        try gate.begin()
        defer { gate.abandon() }
        connection = UUID()
        deliveries.invalidate()
        let opened = try await session.establish(using: self) { command in
            try await self.send(command).0
        }
        try gate.open(opened, authority: authority)
        return opened
    }

    @discardableResult
    package func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        try await exchange(command).0
    }

    package func readOnlySnapshot() async throws -> NetworkSnapshot {
        try await send(.inspect).0
    }

    package func reconnect() async throws -> NetworkSnapshot {
        try gate.disconnect()
        connection = UUID()
        deliveries.invalidate()
        authority = nil
        return try await perform(.inspect)
    }

    package func attach(_ binding: NetworkBinding) async throws -> [NativeObject] {
        let (_, reply) = try await exchange(.attach(binding))
        return try binding.lease.links.map { link in
            guard let value = xpc_dictionary_get_value(reply.value, link.id.description) else {
                throw Problem("Missing interface for \(link.network)")
            }
            return NativeObject(value)
        }
    }

    private func exchange(_ command: NetworkCommand) async throws -> (NetworkSnapshot, NativeObject) {
        try gate.admit(command, authority: authority)
        return try await send(command)
    }

    private func send(_ command: NetworkCommand) async throws -> (NetworkSnapshot, NativeObject) {
        let current = connection
        let previous = authority
        let target: InstanceID?
        let expected: Generation?
        if case .handoff(let request) = command {
            target = request.instance
            expected = request.previous
        } else {
            target = previous?.instance
            expected = previous?.session
        }

        let delivery = try deliveries.begin(for: command)
        defer { if current == connection { deliveries.finish(delivery) } }
        let request = NativeObject(xpc_dictionary_create_empty())
        try request.encode(
            Request(
                home: endpoint.home,
                instance: target,
                session: expected,
                delivery: delivery,
                command: command
            )
        )
        let reply = try await Call.send(request, to: endpoint.service, requirement: requirement)
        let response = try reply.decode(Response.self)

        guard current == connection, deliveries.isCurrent(delivery) else {
            throw Problem("Expired network response")
        }
        switch response {
        case .failure(let message): throw Problem(message)
        case .success(let result):
            guard target == nil || target == result.instance else {
                throw Problem("Network service restarted")
            }
            let observed = NetworkEpoch(result)
            switch command {
            case .handoff, .retireRequests:
                guard authority == previous || authority == observed else {
                    throw Problem("Stale network handoff")
                }
                authority = observed
            default:
                guard authority == nil || authority == observed else {
                    throw Problem("Network session changed")
                }
            }
            return (try deliveries.verified(result, for: delivery), reply)
        }
    }
}


private final class Call: @unchecked Sendable {
    let connection: xpc_connection_t
    let completion: Mutex<CheckedContinuation<NativeObject, Error>?>

    init(_ connection: xpc_connection_t, _ continuation: CheckedContinuation<NativeObject, Error>) {
        self.connection = connection
        completion = Mutex(continuation)
    }

    func finish(_ result: Result<NativeObject, Error>) {
        let continuation = completion.withLock { pending in
            defer { pending = nil }
            return pending
        }
        guard let continuation else { return }
        xpc_connection_cancel(connection)
        continuation.resume(with: result)
    }

    static func send(
        _ request: NativeObject,
        to name: String,
        requirement: String
    ) async throws -> NativeObject {
        let connection = xpc_connection_create_mach_service(name, nil, 0)
        guard xpc_connection_set_peer_code_signing_requirement(connection, requirement) == 0 else {
            throw Problem("Cannot authenticate network service")
        }
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        return try await withCheckedThrowingContinuation { continuation in
            let call = Call(connection, continuation)
            xpc_connection_send_message_with_reply(connection, request.value, .global()) { response in
                call.finish(.success(NativeObject(response)))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak call] in
                call?.finish(.failure(Problem("Network request timed out")))
            }
        }
    }
}
