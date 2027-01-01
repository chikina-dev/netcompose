import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import Session

extension OperationRequest {
    init(
        input: any CommandInput,
        operation: OperationScope,
        action: Action,
        observed: Set<String>,
        now: ContinuousClock.Instant,
        wallNow: Date = Date()
    ) throws {
        let selected = input.targets
        let membership = operation.membership
        let targets: Set<String>
        if action == .up, let definition = input.definition {
            targets = Set(try definition.order(roots: Array(selected)))
        } else {
            targets = ServiceSelection(selected).resolve(
                in: observed.union(membership?.services.keys.map { $0 } ?? [])
            )
        }
        let remaining = now.duration(to: operation.deadline).components
        let generation = operation.generation
        self.init(
            id: operation.id.value,
            input: input,
            action: action,
            membership: membership,
            targets: targets,
            expectedRevisions: generation?.revisions.filter { targets.contains($0.key) } ?? [:],
            dependencies: try generation?.dependencyIdentities() ?? [:],
            dependencyScopes: generation?.dependencyScopes,
            expires: input is ForegroundStop
                ? .distantFuture
                : wallNow.addingTimeInterval(
                    Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                ),
            foreground: operation.outputSession,
            removal: operation.removalIssuer
        )
    }
}

/// A successful write wakes the observer with an ID. Neither project jobs
/// nor their results grant permission to change the observed resources.
struct OperationInbox {
    private struct ForegroundResult {
        let publication: OperationResponse
        let session: ForegroundSession
        var end: ForegroundSession.End?
    }
    private var foregroundResponses = [UUID: ForegroundResult]()

    func followsForeground(_ id: UUID) -> Bool { foregroundResponses[id] != nil }

    func session(_ id: UUID, matching identities: [String: UUID]) -> ForegroundSession? {
        guard owns(id, identities: identities) else { return nil }
        return foregroundResponses[id]?.session
    }

    func owns(_ id: UUID, identities: [String: UUID]) -> Bool {
        foregroundResponses[id]?.publication.identities == identities
    }

    enum Notice: Sendable {
        case changed(UUID)
        case published(Output)
        case unavailable(Output)
    }

    struct Subscription: Sendable {
        let id: UUID
        private let current: @Sendable () throws -> OperationResult?
        let events: AsyncStream<Notice>

        fileprivate init(id: UUID, journal: any OperationReader, events: AsyncStream<Notice>) {
            self.id = id
            self.current = { try journal.result(id) }
            self.events = events
        }

        func read() async -> Output {
            // Subscription precedes the first read. A write racing that
            // read will still be buffered, even after the writer exits.
            if let result = try? current() { return result.output(for: id) }
            for await event in events {
                switch event {
                case .changed(id):
                    do {
                        if let result = try current() { return result.output(for: id) }
                    } catch {
                        return Output(code: 2, stderr: "Result unavailable: \(error)\n", operationID: id)
                    }
                case .changed: continue
                case .published(let output), .unavailable(let output): return output
                }
            }
            return Output(code: 2, stderr: "Operation pending\n", operationID: id)
        }
    }

    private var subscribers = [UUID: AsyncStream<Notice>.Continuation]()

    var waiting: Set<UUID> { Set(subscribers.keys) }
    func contains(_ id: UUID) -> Bool { subscribers[id] != nil }

    mutating func subscribe(_ id: UUID, journal: any OperationReader) -> Subscription {
        let reply = AsyncStream<Notice>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = reply.continuation
        return Subscription(id: id, journal: journal, events: reply.stream)
    }

    mutating func notify(_ id: UUID, _ notice: Notice) {
        guard let observer = subscribers.removeValue(forKey: id) else { return }
        observer.yield(notice)
        observer.finish()
    }

    /// Projection has access to the journal and presentation values only.
    /// Neither scheduling nor a live resource is part of this contract.
    mutating func capture(
        _ request: OperationRequest,
        output: Output,
        diagnostics: OperationResponse.Diagnostics? = nil,
        session: ForegroundSession,
        in store: any OperationJournal
    ) {
        let id = request.id
        let response = OperationResponse(
            code: output.code,
            stdout: output.stdout,
            stderr: output.stderr,
            identities: output.identities,
            diagnostics: diagnostics
        )
        do {
            if case .foregroundUp = request.command, output.code == 0,
                let identities = output.identities
            {
                // The live publication already needs an attachment owner.
                // A failed journal read can withhold output, never this handoff.
                foregroundResponses[id] = ForegroundResult(publication: response, session: session)
                try store.verifyForegroundPublication(id, identities: identities)
                notify(
                    id,
                    .published(
                        Output(
                            stdout: output.stdout,
                            stderr: output.stderr,
                            identities: identities,
                            operationID: id
                        )
                    )
                )
                return
            }
            guard try store.capture(id, response: response) != nil else {
                throw Problem("Missing admitted operation: \(id)")
            }
            notify(id, .changed(id))
        } catch {
            let unavailable = Output(
                code: output.code == 0 ? 2 : output.code,
                stdout: "",
                stderr: "\(output.stderr)Result pending: \(error)\n",
                identities: output.identities,
                operationID: id
            )
            notify(id, .unavailable(unavailable))
        }
    }


    mutating func recordForegroundEnd(
        _ end: ForegroundSession.End,
        id: UUID,
        matching identities: [String: UUID]
    ) throws {
        guard let current = foregroundResponses[id], current.publication.identities == identities,
            current.end == nil
        else { throw Problem("Foreground handoff changed") }
        foregroundResponses[id]?.end = end
    }

    @discardableResult
    mutating func finishForeground(
        _ output: Output,
        failure: String?,
        in store: any OperationJournal
    ) throws -> Int32 {
        guard let id = output.operationID, let session = foregroundResponses[id],
            session.publication.identities == output.identities
        else { throw Problem("Unknown foreground session") }
        guard failure != nil || session.end != nil else { throw Problem("Foreground still active") }

        defer { foregroundResponses[id] = nil }
        let published = session.publication
        let interruption =
            failure ?? (session.end?.reason == .shutdown ? "Foreground interrupted by shutdown" : nil)
        var response = OperationResponse(
            code: interruption == nil ? 0 : 1,
            stdout: published.stdout,
            stderr: interruption ?? published.stderr,
            identities: published.identities
        )
        if let end = session.end, interruption == nil {
            response = try end.closing(response)
        }
        guard let result = try store.capture(id, response: response), result.code == response.code else {
            throw Problem("Foreground completion was not confirmed")
        }
        return result.code
    }


    mutating func close() {
        for observer in subscribers.values { observer.finish() }
        subscribers.removeAll()
    }
}

extension OperationResult {
    fileprivate func output(for id: UUID) -> Output {
        Output(code: code, stdout: stdout, stderr: stderr, identities: identities, operationID: id)
    }
}

extension Daemon {
    package func observeResult(_ id: UUID) -> Output {
        do {
            if let result = try store.result(id) { return result.output(for: id) }
            if try store.pendingRequest(id) != nil {
                return Output(code: 2, stderr: "Operation pending\n", operationID: id)
            }
            throw Problem("Unknown operation")
        } catch {
            return Output(code: 1, stderr: "\(error)\n", operationID: id)
        }
    }

    func recoverOperations() throws {
        for id in reviewableOperations(try store.operationInventory()) {
            do { try reviewResult(id) } catch {
                FileHandle.standardError.write(Data("Operation \(id) pending: \(error)\n".utf8))
            }
        }
    }

    /// A damaged request is still outstanding. Only notify a subscriber
    /// whose exact canonical ID matches the failed row.
    func reviewableOperations(_ inventory: OperationInventory) -> Set<UUID> {
        for (key, issue) in inventory.issues {
            FileHandle.standardError.write(Data("Operation pending: \(issue)\n".utf8))
            guard let id = UUID(uuidString: key), id.uuidString == key,
                !ownsSubmission(id), !followsForeground(id)
            else { continue }
            inbox.notify(id, .unavailable(Output(code: 2, stderr: "\(issue)\n", operationID: id)))
        }
        return inventory.ids
    }

    /// A scan only reconciles outcomes. It cannot turn a stored request
    /// back into a dispatch. A live claimant owns its own first response.
    func reviewResult(_ id: UUID) throws {
        defer { if startupReview == nil { reviewAcceptedTargets() } }
        if try store.result(id) != nil {
            inbox.notify(id, .changed(id))
            return
        }
        guard !ownsSubmission(id), !admission.ownsStop(id), !followsForeground(id) else { return }
        if try store.capture(id, response: nil) != nil {
            inbox.notify(id, .changed(id))
        }
    }
}
