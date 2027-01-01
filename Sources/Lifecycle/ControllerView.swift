import Domain
import Foundation
import NetworkAPI

/// One synchronous observation supplies ps, exec, interface and log access.
/// No host probes or waits on the mutation queue are needed to read it.
struct ControllerView {
    private(set) var live: LiveGeneration?
    let state: State
    let canReadLogs: Bool
    let interfaces: (UUID, [Link])?

    init(
        owner: Owner,
        phase: State,
        storage: Storage,
        execution: ExecutionObservation?,
        activation: VMGeneration?,
        publication: ActivationLifecycle.Outcome?,
        lease: Lease?,
        binding: NetworkBinding?,
        stop: StopIntent,
        closing: Bool
    ) {
        let readable = storage.availableRecord != nil && (publication == nil || publication == .published)
        guard phase == .running else {
            state = phase
            canReadLogs = readable
            interfaces = nil
            return
        }

        guard let running = execution?.live else {
            switch execution {
            case .stopping, .retiring, .absent:
                state = publication == .pending ? .starting : .stopping
                canReadLogs = readable
            default:
                state = .failed
                canReadLogs = false
            }
            interfaces = nil
            return
        }

        let resident = running.generation
        guard resident == activation, let record = storage.record,
            resident.container == record.id, record.service == owner.service,
            let lease, lease.owner == owner, binding?.id == resident.attempt,
            binding?.lease == lease, lease.requests == record.boot.spec.networks,
            lease.links.count == lease.requests.count
        else {
            state = .failed
            canReadLogs = false
            interfaces = nil
            return
        }

        if closing || stop != .none {
            state = .stopping
        } else if publication == .pending {
            state = .starting
        } else if publication == .published && readable && !record.manuallyStopped {
            live = running
            state = .running
        } else {
            state = .failed
        }

        interfaces = live.map { ($0.generation.attempt, lease.links) }
        canReadLogs = readable && state != .failed
    }
}


extension ContainerStatus {
    var starting: Self {
        Self(identity: identity, service: service, state: .starting, lastExit: nil)
    }
}
