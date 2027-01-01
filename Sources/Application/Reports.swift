import Domain
import Foundation
import NetworkAPI
import Orchestrator
import Session

enum Reports {
    static func lines(_ lines: [String]) -> Output {
        Output(stdout: lines.map { $0 + "\n" }.joined())
    }

    static func changes(
        _ statuses: [ContainerStatus],
        before: [String] = [],
        after: [String] = []
    ) -> Output {
        let rows = statuses.map { "\($0.service) \($0.state.rawValue)" }
        let identities = Dictionary(uniqueKeysWithValues: statuses.map { ($0.service, $0.identity) })

        return Output(stdout: (before + rows + after).map { $0 + "\n" }.joined(), identities: identities)
    }

    static func launchFailure(_ error: Error, prepared: [String]) -> Output {
        let reason = error is CancellationError ? "cancelled" : "failed: \(error)"
        return Output(
            code: 1,
            stdout: lines(prepared).stdout,
            stderr: "netcompose: Service startup \(reason)\nPrepared images were kept.\n"
        )
    }

    static func status(_ states: [ContainerStatus], awaitingNetwork: Set<String> = []) -> Output {
        lines(
            ["SERVICE\tSTATE\tEXIT"]
                + states.map {
                    let code = $0.lastExit.map(String.init) ?? "-"
                    let waiting = awaitingNetwork.contains($0.service) && $0.state != .running
                    let state = $0.restartPending || waiting ? "restarting" : $0.state.rawValue
                    return "\($0.service)\t\(state)\t\(code)"
                }
        )
    }


    static func interfaces(
        _ targets: [InterfaceSource],
        lookup: HostLookup,
        network: String?,
        quiet: Bool
    ) async throws -> Output {
        // Absence is part of the observation. An unpublished member that
        // appears during host lookup invalidates the entire selection.
        var observations = [(InterfaceSource, (UUID, [Link])?)]()
        for instance in targets { observations.append((instance, await instance.snapshot)) }
        let gateways = Set(observations.flatMap { $0.1?.1.map(\.gateway) ?? [] })
        let snapshot = await lookup(gateways)

        var lines = [String]()
        var names = [String]()
        for (instance, observed) in observations {
            guard await instance.snapshot?.0 == observed?.0 else {
                throw Problem("Interfaces changed during lookup. Try again.")
            }

            guard let (_, links) = observed else { continue }
            for link in links where network == nil || network == link.network {
                let host = snapshot.device(gateway: link.gateway, mac: link.mac)
                if let host { names.append(host) }

                lines.append(
                    [
                        instance.service, link.network, "\(link.ip)/\(link.prefix)", link.mac,
                        link.guest, host ?? "-",
                    ].joined(separator: "\t")
                )
            }
        }

        if quiet {
            guard lines.count == 1, let name = names.first else {
                throw Problem(
                    "Expected one confirmed host interface. Specify SERVICE and --network, or retry after traffic."
                )
            }
            return Output(stdout: name + "\n")
        }

        let header = "SERVICE\tNETWORK\tIPV4\tMAC\tGUEST\tHOST"
        return Output(stdout: ([header] + lines).joined(separator: "\n") + "\n")
    }
}


extension SharedRequests {
    func render(_ result: CommandResponse) -> Output {
        switch result {
        case .lines(let lines): Reports.lines(lines)
        case .changes(let states, let before, let after):
            Reports.changes(states, before: before, after: after)
        case .status(let states, let waiting): Reports.status(states, awaitingNetwork: waiting)
        case .launchFailure(let error, let prepared): Reports.launchFailure(error, prepared: prepared)
        }
    }
}
