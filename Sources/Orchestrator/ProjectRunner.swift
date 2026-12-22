import Domain
import Networking

public struct ProjectRunner: Sendable {
    private let runtime: any Runtime

    public init(runtime: any Runtime) { self.runtime = runtime }

    public func run(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        members: [String: Controller]
    ) async throws -> [ContainerStatus] {
        // Hold mutation slots through admission, execution and recovery. A
        // queued process exit cannot invalidate a plan between two awaits.
        let projects = Set(members.values.map { $0.owner.project })
        guard projects.count <= 1, members.allSatisfy({ $0.key == $0.value.owner.service }) else {
            throw Problem("Invalid project membership")
        }

        let locked = members.sorted { $0.key < $1.key }.map(\.value)
        for controller in locked {
            await controller.enter()
        }

        let result: Result<[ContainerStatus], Error>
        do {
            result = .success(try await perform(action, specs: specs, selected: selected, members: members))
        } catch {
            result = .failure(error)
        }

        for controller in locked.reversed() {
            await controller.leave()
        }

        return try result.get()
    }

    private func perform(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        members: [String: Controller]
    ) async throws -> [ContainerStatus] {
        var current = [String: Observation]()
        for (name, controller) in members {
            current[name] = try await controller.observe()
        }

        let selection = try ProjectSelection(action, desired: specs, selected: selected, current: current)

        var work = [Work]()
        for id in selection.ordered {
            guard let controller = members[id], let snapshot = current[id] else {
                throw Problem("Unknown service: \(id)")
            }

            var boot: BootConfig?
            if action == .up, let spec = specs?[id] {
                boot = try await runtime.resolve(spec)
            }

            let change = try Change(action, current: snapshot, resolved: boot)
            work.append(Work(controller: controller, change: change))
        }

        var batch = try await Batch.reserve(work, networks: runtime.networks, excluding: selection.excluded)
        return try await batch.execute(work)
    }
}


private struct Work: Sendable {
    let controller: Controller
    let change: Change
}


/// An allocation belongs to this batch only until it is handed to a controller.
/// Existing leases never enter the batch. Cleanup never asks a VM to give back
/// a lease owned by another operation.
private struct Batch {
    let networks: NetworkManager
    var pending: [Owner: Lease]
    var created = [Controller]()

    static func reserve(
        _ work: [Work],
        networks: NetworkManager,
        excluding: [String: Set<String>]
    ) async throws -> Batch {
        var requests = [Owner: [Attachment]]()
        for item in work { requests[item.change.owner] = item.change.reservation }

        let leases = try await networks.reserve(requests, excluding: excluding)
        return Batch(networks: networks, pending: leases)
    }


    mutating func execute(_ work: [Work]) async throws -> [ContainerStatus] {
        do {
            for item in work.reversed() where item.change.stopBeforeStart {
                try await item.controller.stopForRestart()
            }

            var results = [ContainerStatus]()
            for item in work {
                let change = item.change
                if change.steps.contains(.prepare) { created.append(item.controller) }

                let lease = pending.removeValue(forKey: change.owner)
                let status = try await item.controller.execute(change, taking: lease)
                results.append(status)
            }

            return results
        } catch {
            let failures = await rollback()
            if failures.isEmpty { throw error }
            throw Problem("\(error). Cleanup incomplete: \(failures.joined(separator: ", "))")
        }
    }

    private func rollback() async -> [String] {
        for lease in pending.values { await networks.release(lease) }

        var failures = [String]()
        for controller in created.reversed() {
            do {
                try await controller.rollbackCreation()
            } catch {
                failures.append("\(controller.owner.service): \(error)")
            }
        }

        return failures
    }
}
