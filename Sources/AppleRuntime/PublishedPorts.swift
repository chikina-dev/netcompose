import Domain
import Foundation
import Lifecycle
import Network

/// A VM owns the actual listeners. A failed batch releases every socket it opened.
struct PublishedPorts: Sendable {
    private let listeners: [LoopbackListener]

    static func open(
        _ ports: [PublishedPort],
        address: String?,
        publication: LaunchPublication
    ) async throws -> Self {
        guard !ports.isEmpty else { return Self(listeners: []) }
        guard let address else { throw Problem("Port forwarding needs a network interface") }

        var listeners = [LoopbackListener]()
        for port in ports {
            do {
                let listener = try LoopbackListener(port, address: address, publication: publication)
                listeners.append(listener)
                try await listener.start()
            } catch {
                for listener in listeners { await listener.stop() }
                throw Problem("Cannot publish \(port.endpoint): \(error)")
            }
        }

        return Self(listeners: listeners)
    }

    func close() async {
        for listener in listeners { await listener.stop() }
    }
}


/// The listener and both ends of each relay are confined to the same serial queue.
private final class LoopbackListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "netcompose.forward")
    private let listener: NWListener
    private let destination: NWEndpoint
    private let publication: LaunchPublication
    private let transport: PublishedPort.Transport

    private var starting: CheckedContinuation<Void, Error>?
    private var stopping = [CheckedContinuation<Void, Never>]()
    private var closed = false
    private var connections = [UUID: RelayPair]()

    init(_ port: PublishedPort, address: String, publication: LaunchPublication) throws {
        self.publication = publication
        guard let local = NWEndpoint.Port(rawValue: port.published),
            let remote = NWEndpoint.Port(rawValue: port.target)
        else { throw Problem("Invalid port") }

        let parameters: NWParameters = port.transport == .tcp ? .tcp : .udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: local)
        listener = try NWListener(using: parameters)
        destination = .hostPort(host: NWEndpoint.Host(address), port: remote)
        transport = port.transport
    }


    func start() async throws {
        try await withCheckedThrowingContinuation { ready in
            queue.async { [self] in
                self.starting = ready
                self.listener.stateUpdateHandler = { [weak self] in self?.update($0) }
                self.listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                self.listener.start(queue: self.queue)
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { stopped in
            queue.async {
                if self.closed {
                    stopped.resume()
                    return
                }

                self.stopping.append(stopped)
                self.listener.cancel()
            }
        }
    }

    private func update(_ state: NWListener.State) {
        switch state {
        case .ready:
            starting?.resume()
            starting = nil

        case .waiting(let error), .failed(let error):
            starting?.resume(throwing: error)
            starting = nil
            listener.cancel()

        case .cancelled:
            closed = true
            starting?.resume(throwing: CancellationError())
            starting = nil

            for pair in connections.values { pair.cancel() }
            connections.removeAll()

            for waiter in stopping { waiter.resume() }
            stopping.removeAll()

        default: break
        }
    }


    private func accept(_ client: NWConnection) {
        guard !closed, stopping.isEmpty, publication.acceptsConnections else {
            client.cancel()
            return
        }

        let id = UUID()
        let upstream = NWConnection(to: destination, using: transport == .tcp ? .tcp : .udp)
        let pair = RelayPair(client, upstream, datagrams: transport == .udp) { [weak self] in
            self?.connections.removeValue(forKey: id)
        }

        connections[id] = pair
        pair.start(on: queue)
    }
}


private final class RelayPair: @unchecked Sendable {
    private let client: NWConnection
    private let guest: NWConnection
    private let datagrams: Bool
    private let remove: @Sendable () -> Void

    private var expiry: DispatchSourceTimer?
    private var ended = 0
    private var closed = false

    init(
        _ client: NWConnection,
        _ guest: NWConnection,
        datagrams: Bool,
        remove: @escaping @Sendable () -> Void
    ) {
        self.client = client
        self.guest = guest
        self.datagrams = datagrams
        self.remove = remove
    }

    func start(on queue: DispatchQueue) {
        if datagrams {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.finish() }
            timer.schedule(deadline: .now() + 60)
            timer.activate()
            expiry = timer
        }

        for connection in [client, guest] {
            connection.stateUpdateHandler = { [weak self] state in
                // TCP may still deliver buffered data after .failed. Its pending
                // receive or send completion owns the end of the stream.
                switch state {
                case .waiting: self?.finish()
                case .failed where self?.datagrams == true: self?.finish()
                default: break
                }
            }
            connection.start(queue: queue)
        }

        relay(from: client, to: guest)
        relay(from: guest, to: client)
    }

    /// One outstanding write per direction bounds buffering. TCP EOF closes
    /// only the corresponding write side so a final reply can still arrive.
    private func relay(from source: NWConnection, to target: NWConnection) {
        guard !closed else { return }

        let receive: @Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = {
            [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            guard error == nil else { return finish() }

            forward(data, eof: complete && !datagrams, from: source, to: target)
        }

        if datagrams {
            source.receiveMessage(completion: receive)
        } else {
            source.receive(minimumIncompleteLength: 1, maximumLength: 65536, completion: receive)
        }
    }


    private func forward(_ data: Data?, eof: Bool, from source: NWConnection, to target: NWConnection) {
        expiry?.schedule(deadline: .now() + 60)

        let sent = NWConnection.SendCompletion.contentProcessed { [weak self] error in
            guard let self, !closed else { return }
            guard error == nil else { return finish() }

            if eof {
                ended += 1
                if ended == 2 { finish() }
            } else {
                relay(from: source, to: target)
            }
        }

        target.send(
            content: data,
            contentContext: eof ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: sent
        )
    }


    private func finish() {
        cancel()
        remove()
    }

    func cancel() {
        closed = true
        expiry?.cancel()
        client.cancel()
        guest.cancel()
    }
}
