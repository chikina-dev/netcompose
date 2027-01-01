import Domain
import Foundation
import NetworkAPI

/// Exclusions belong to one management session. Its handoff discards them
/// in networkd. An owner from an old session never mutates a new one.
struct SubnetExclusion: Sendable {
    let id: UUID
    let ranges: Set<String>
    enum Registration: Sendable {
        case confirmed
        case uncertain(NetworkEpoch?)
    }

    var registration: Registration = .confirmed
    var attempts = 0
    var due: ContinuousClock.Instant

    mutating func reserve(at now: ContinuousClock.Instant) -> Bool {
        guard now >= due, attempts < 3 else { return false }
        attempts += 1
        due = now + (attempts == 1 ? .seconds(3) : .seconds(10))
        return true
    }
}

extension Daemon {
    func keepingAvailable<Value: Sendable>(
        _ ranges: Set<String>,
        during operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        let claim = try await reserveExclusion(ranges)
        let result: Result<Value, Error>
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        await releaseExclusion(claim)
        return try result.get()
    }

    func reserveExclusion(_ ranges: Set<String>) async throws -> SubnetExclusion? {
        guard !ranges.isEmpty else { return nil }
        let claim = SubnetExclusion(id: UUID(), ranges: ranges, due: clock.now)
        do {
            try await runtime.networkService.exclude(claim.id, ranges: ranges)
            return claim
        } catch {
            var uncertain = claim
            uncertain.registration = .uncertain(nil)
            await releaseExclusion(uncertain)
            throw error
        }
    }

    func releaseExclusion(_ claim: SubnetExclusion?) async {
        guard let claim else { return }
        let service = runtime.networkService
        let id = claim.id
        // The original caller may already be cancelled. The first release
        // belongs to the network owner and cannot change the project decision.
        do {
            _ = try await Task { try await service.exclude(id, ranges: nil) }.value
        } catch {
            var pending = claim
            let due = clock.now + .seconds(1)
            pending.due = due
            exclusions[id] = pending
            if !closing { await scheduler().request(.exclusion(id), at: due) }
        }
    }

    func reviewExclusion(_ id: UUID) async -> ContinuousClock.Instant? {
        guard let original = exclusions[id] else { return nil }
        guard original.due <= clock.now else { return original.due }
        do {
            let observed = try await runtime.networkService.readOnlySnapshot()
            guard var current = exclusions[id], !closing, !Task.isCancelled else { return nil }
            if let ranges = observed.exclusions[id] {
                guard ranges == current.ranges else { throw Problem("Exclusion owner changed: \(id)") }
                current.registration = .confirmed
            } else {
                // A read does not retire an in-flight registration. Only a received
                // release or a new management epoch can rule out a late arrival.
                switch current.registration {
                case .uncertain(nil):
                    current.registration = .uncertain(NetworkEpoch(observed))
                case .uncertain(let prior?) where prior == NetworkEpoch(observed):
                    break
                default:
                    exclusions[id] = nil
                    return nil
                }
            }
            guard current.reserve(at: clock.now) else { return current.attempts < 3 ? current.due : nil }
            exclusions[id] = current
            try await runtime.networkService.exclude(id, ranges: nil)
            exclusions[id] = nil
            return nil
        } catch {
            guard let pending = exclusions[id] else { return nil }
            if pending.attempts == 3 {
                FileHandle.standardError.write(Data("Subnet exclusion \(id) still pending: \(error)\n".utf8))
                return nil
            }
            return max(pending.due, clock.now + .seconds(1))
        }
    }
}
