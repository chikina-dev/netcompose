import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

struct ServiceResults: Error, CustomStringConvertible {
    var succeeded = [ContainerStatus]()
    private(set) var unavailable = Set<String>()
    private var errors = [String]()
    private var waiting = [String]()
    private var pending = [OperationResult.Wait]()
    private(set) var confirmations = Set<TransactionID>()

    var code: Int32 {
        if !errors.isEmpty { return 1 }
        return pending.isEmpty ? 0 : 2
    }
    var diagnostics: OperationResponse.Diagnostics {
        .init(failures: errors + waiting, waits: pending)
    }
    var description: String { diagnostics.lines.joined(separator: "\n") }

    mutating func wait(_ service: String, for dependency: String) {
        unavailable.insert(service)
        waiting.append("\(service) skipped: dependency \(dependency) is unavailable")
    }

    mutating func deferRestart(_ service: String, reason: String) {
        unavailable.insert(service)
        pending.append(.init(service, reason))
    }

    mutating func record(_ error: Error, for service: String) {
        unavailable.insert(service)
        if let unknown = error as? UnknownDecision { confirmations.insert(unknown.transaction) }
        if let work = error as? RecoveryPending, work.needsConfirmation {
            confirmations.insert(work.transaction)
        }
        if error is RecoveryPending || error is PendingNetworkRelease {
            pending.append(.init(service, String(describing: error)))
        } else {
            errors.append("\(service): \(error)")
        }
    }

    mutating func include(_ peer: Self) {
        succeeded += peer.succeeded
        unavailable.formUnion(peer.unavailable)
        errors += peer.errors
        waiting += peer.waiting
        pending += peer.pending
        confirmations.formUnion(peer.confirmations)
    }

    func result() throws -> [ContainerStatus] {
        guard unavailable.isEmpty else { throw self }
        return succeeded
    }
}


struct PreparedLaunchFailure: Error {
    let cause: Error
    let images: [String]
}

extension Daemon {
    func render(_ outcome: Result<Output, Error>) -> Output {
        do {
            return try outcome.get()
        } catch let failure as PreparedLaunchFailure {
            return clients.render(.launchFailure(failure.cause, prepared: failure.images))
        } catch let unknown as UnknownDecision {
            return Output(code: 1, stderr: "netcompose: \(unknown)\n")
        } catch let result as ServiceResults {
            let completed = clients.render(.changes(result.succeeded))
            return Output(code: result.code, stdout: completed.stdout, stderr: "\(result)\n")
        } catch let pending as PendingNetworkRelease {
            return Output(code: 2, stderr: "\(pending)\n")
        } catch let pending as RecoveryPending {
            if pending.allRetired && !pending.needsConfirmation {
                let result = clients.render(.changes(pending.statuses))
                return Output(
                    code: 0,
                    stdout: result.stdout,
                    stderr: pending.removalFailures.joined(separator: "\n") + "\n"
                )
            }
            return Output(code: 2, stderr: "\(pending)\n")
        } catch is CancellationError {
            return Output(code: 1, stderr: "Request cancelled\n")
        } catch {
            return Output(code: 1, stderr: "netcompose: \(error)\n")
        }
    }


}
