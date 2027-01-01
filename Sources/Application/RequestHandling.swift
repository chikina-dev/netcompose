import Domain
import Foundation
import LocalAPI
import Orchestrator
import Session

package enum RequestHandling {
    package static func delivery() -> sending any ClientDelivery { SharedRequests() }

    package static func interfaces(lookup: @escaping HostLookup) -> InterfaceReport {
        { targets, network, quiet in
            try await Reports.interfaces(targets, lookup: lookup, network: network, quiet: quiet)
        }
    }

    package static func serve(_ endpoint: CommandEndpoint, on listener: Listener, build: String) throws {
        try listener.serve(
            build: build,
            streaming: { request, io in await endpoint.streams.stream(request, io: io) },
            { request, registrations in
                if let id = request.observation { return await endpoint.result(id) }
                return await endpoint.submit(request, registrations)
            }
        )
    }
}


extension StreamEndpoint {
    package func stream(_ request: Request, io: SessionIO) async -> Int32 {
        do {
            let attached: Bool
            switch request.command {
            case .foregroundUp, .logs(_, _, true): attached = true
            default: attached = false
            }
            let session = try await open(io, attached)
            do {
                let result = try await serve(request, io: io)
                await close(session, io)
                return result
            } catch {
                await close(session, io)
                throw error
            }
        } catch {
            try? await io.send(Output(code: 1, stderr: "netcompose: \(error)\n"))
            return 1
        }
    }

    private func serve(_ request: Request, io: SessionIO) async throws -> Int32 {
        switch request.command {
        case .foregroundUp:
            return try await foreground(request, io: io)

        case .execute:
            return try await execute(request, io)

        case .logs(_, let follow, let attached):
            let selection = try await logs(request)
            try await logs(selection, follow: follow, attached: attached, io: io)
            return 0

        default: throw Problem("Invalid stream request")
        }
    }


    private func logs(_ selection: LogSelection, follow: Bool, attached: Bool, io: SessionIO) async throws {
        // With pinned identities cleanup already has an owner if opening a
        // log fails. Otherwise only successfully opened readers identify it.
        if attached, let expected = selection.matching {
            try await followAttached(selection, identities: expected, io: io) {
                let session = try await LogSession(selection)
                return try await session.send(to: io, follow: follow)
            }
            return
        }

        let session = try await LogSession(selection)
        if attached {
            try await followAttached(selection, identities: session.identities, io: io) {
                try await session.send(to: io, follow: follow)
            }
        } else {
            try await session.send(to: io, follow: follow)
        }
    }


    private func foreground(_ request: Request, io: SessionIO) async throws -> Int32 {
        let (result, selection) = try await io.whileConnected { await self.launch(request) }
        guard let selection, let identities = selection.matching else {
            if !io.disconnected { try await io.send(result) }
            return result.code
        }

        do {
            try await followAttached(selection, identities: identities, io: io) {
                guard result.code == 0 else { throw Problem(result.stderr) }
                try await io.send(result)
                let logs = try await LogSession(selection)
                return try await logs.send(to: io, follow: true)
            }
        } catch {
            _ = try await finish(result, String(describing: error))
            throw error
        }
        return try await finish(result, nil)
    }

    private func followAttached(
        _ selection: LogSelection,
        identities: [String: UUID],
        io: SessionIO,
        send: () async throws -> LogSession.Delivery
    ) async throws {
        let handoff = await attach(selection, identities, io)
        var streamError: Error?
        do {
            if !io.disconnected {
                let result = try await send()
                io.finishAttachment(result == .complete ? .completed : .client)
            }
        } catch {
            streamError = error
            io.finishAttachment(.client)
        }

        do {
            try await handoff.value
        } catch {
            let prefix = streamError.map { "\($0). " } ?? ""
            let problem = Problem("\(prefix)Cannot stop foreground project \(selection.project): \(error)")
            if io.disconnected { FileHandle.standardError.write(Data("\(problem)\n".utf8)) }
            throw problem
        }
        if let streamError { throw streamError }
    }
}
