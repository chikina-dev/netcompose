import Lifecycle

/// Names are visible only after creation. A failed VM stop must not hand
/// its live interfaces back to the allocator.
struct GuestStartup: Sendable {
    let create: @Sendable () async throws -> Void
    let installNames: @Sendable () async throws -> Void
    let startProcess: @Sendable () async throws -> Void
    let stop: @Sendable () async throws -> Void
    let detach: @Sendable () async throws -> Void

    struct DetachFailure: Error, CustomStringConvertible {
        let cause: Error
        let cleanup: Error
        var description: String { "\(cause). Network cleanup pending: \(cleanup)" }
    }

    /// Preparation owns the attachment only until the VM owner takes it.
    /// Never catch a startup error as another failure to prepare.
    static func launch(
        prepare: () async throws -> (GuestStartup, any Guest),
        onPreparationFailure: () async -> Void
    ) async -> GuestStartResult {
        let prepared: (GuestStartup, any Guest)
        do { prepared = try await prepare() } catch {
            await onPreparationFailure()
            return .absent(error)
        }
        let (startup, guest) = prepared
        return await startup.run(guest)
    }

    private func run(_ guest: any Guest) async -> GuestStartResult {
        do {
            try Task.checkCancellation()
            try await create()
            try Task.checkCancellation()
            try await installNames()
            try Task.checkCancellation()
            try await startProcess()
        } catch {
            let cause = error
            do {
                try await Task { try await stop() }.value
            } catch {
                return .retained(IncompleteLaunch(guest: guest, cause: cause, cleanup: error))
            }

            do {
                try await Task { try await detach() }.value
            } catch {
                return .absent(DetachFailure(cause: cause, cleanup: error))
            }
            return .absent(cause)
        }
        return .running(guest)
    }
}
