import Domain
import Foundation
import Orchestrator
import Session

/// Sharing ends at the next overlapping command, even if the previous call
/// hasn't returned yet. In particular stop → start → stop has two distinct stops.
final class SharedRequests: ClientDelivery {
    typealias Key = SharingKey
    private var sessions = ClientSessions()

    func begin(_ io: SessionIO?) -> UUID { sessions.begin(io) }
    func end(_ id: UUID) { sessions.end(id) }
    func disconnect() { sessions.disconnect() }
    func drain(_ continuation: CheckedContinuation<Void, Never>) { sessions.drain(continuation) }

    private struct Flight {
        var key: Key?
        let task: Task<Void, Never>
        let detached: Bool
        var clients: [UUID: CheckedContinuation<Output, Never>]
    }

    private var flights = [UUID: Flight]()
    var tasks: [Task<Void, Never>] { flights.values.map(\.task) }

    func separate(operation: UUID) { flights[operation]?.key = nil }

    func separate(_ request: any CommandInput) {
        for (id, flight) in flights where flight.key?.overlaps(request) == true {
            separate(operation: id)
        }
    }

    @discardableResult func register(
        _ request: any CommandInput,
        key: Key,
        client: UUID,
        continuation: CheckedContinuation<Output, Never>,
        start: (UUID) -> Task<Void, Never>
    ) -> UUID {
        if let id = flights.first(where: { $0.value.key == key })?.key {
            flights[id]?.clients[client] = continuation
            return id
        }
        separate(request)
        let id = UUID()
        flights[id] = Flight(
            key: key,
            task: start(id),
            detached: key.continuesWithoutClients,
            clients: [client: continuation]
        )
        return id
    }

    func cancel(_ client: UUID) {
        guard let id = flights.first(where: { $0.value.clients[client] != nil })?.key,
            let continuation = flights[id]?.clients.removeValue(forKey: client)
        else { return }

        if flights[id]?.clients.isEmpty == true, flights[id]?.detached == false {
            flights[id]?.key = nil
            flights[id]?.task.cancel()
        }
        continuation.resume(returning: Output(code: 1, stderr: "Request cancelled\n"))
    }

    func finish(_ id: UUID, result: Output) {
        guard let flight = flights.removeValue(forKey: id) else { return }
        for client in flight.clients.values { client.resume(returning: result) }
    }
}


/// Requests that do not launch VMs can still outlive the listener. Keep
/// streams until their handler returns, including foreground cleanup.
private struct ClientSessions {
    private var active = Set<UUID>()
    private var streams = [UUID: SessionIO]()
    private var waiters = [CheckedContinuation<Void, Never>]()

    mutating func begin(_ io: SessionIO? = nil) -> UUID {
        let id = UUID()
        active.insert(id)
        streams[id] = io
        return id
    }

    mutating func end(_ id: UUID) {
        streams[id] = nil
        active.remove(id)
        guard active.isEmpty else { return }
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func disconnect() {
        for io in streams.values { io.disconnect(forShutdown: true) }
    }

    mutating func drain(_ continuation: CheckedContinuation<Void, Never>) {
        if active.isEmpty { continuation.resume() } else { waiters.append(continuation) }
    }
}
