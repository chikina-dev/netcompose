import AppleRuntime
import Domain
import Foundation
import Networking
import Orchestrator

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

    static func status(_ states: [ContainerStatus]) -> Output {
        lines(
            ["SERVICE\tSTATE\tEXIT"]
                + states.map {
                    let code = $0.lastExit.map(String.init) ?? "-"
                    return "\($0.service)\t\($0.state.rawValue)\t\(code)"
                }
        )
    }


    static func interfaces(
        _ targets: [Controller],
        network: String?,
        quiet: Bool
    ) async throws -> Output {
        var selected = [(Controller, UUID, [Link])]()
        for instance in targets {
            if let (generation, links) = await instance.interfaceSnapshot {
                selected.append((instance, generation, links))
            }
        }

        let gateways = Set(selected.flatMap { $0.2.map(\.gateway) })
        let snapshot = await HostInterfaces.snapshot(gateways: gateways)

        var lines = [String]()
        var names = [String]()
        for (instance, generation, links) in selected {
            guard await instance.interfaceSnapshot?.0 == generation else {
                throw Problem("Interfaces changed during lookup. Try again.")
            }

            for link in links where network == nil || network == link.network {
                let host = snapshot.device(gateway: link.gateway, mac: link.mac)
                if let host { names.append(host) }

                lines.append(
                    [
                        instance.owner.service, link.network, "\(link.ip)/\(link.prefix)", link.mac,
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
