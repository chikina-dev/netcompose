import Domain
import Foundation
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct OwnershipFixture {
    let files: ContainerFiles
    let runtime = FakeRuntime()
    let old: Record
    let physical: StorageIdentity
    let transaction: NetworkChange
    let stopped: StoppedTarget
    let journal: RetirementJournal
    var receipt: DiskRetirement?
    var creation: NetworkChange?
    var replacement: Record?

    init(home: URL) async throws {
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        journal = RetirementJournal(home: home)
        let controller = try Controller(files: files, runtime: runtime)
        try await controller.apply(.up, spec: Spec(image: "app", command: ["run"]))
        try await controller.apply(.stop)
        old = try #require(try files.load())
        physical = try StorageIdentity(in: files.directory)
        transaction = try files.begin(
            NetworkChange(project: files.project, requests: [:]),
            deleting: [files.service: old.id],
            declaration: nil
        )
        stopped = try await controller.stoppedTarget(for: transaction.id)
    }

    func observe() throws -> OwnershipNode {
        let binding: OwnershipNode.Binding
        switch try files.membership()?[files.service] ?? .vacant {
        case .vacant:
            try #require(try files.load() == nil)
            binding = .free
        case .reserved(let tx, let id):
            try #require(tx == creation?.id && id != old.id)
            binding = .reserved
        case .assigned(let id):
            let expected = id == old.id ? old : replacement
            try #require(expected?.id == id)
            try #require(try files.load() == expected)
            binding = id == old.id ? .original : .replacement
        }
        let operations = try files.pendingOperations()
        let active = operations.first { $0.change.id == transaction.id }
        let decision: OwnershipNode.Decision = active.map { $0.committed ? .committed : .open } ?? .settled
        let pending = try journal.pending()
        try #require(pending.allSatisfy { $0.id == old.id && $0.operation == transaction.id })
        let live = files.root.appendingPathComponent(old.id.description)
        let trash = files.root.appendingPathComponent(".deleting-\(old.id)")
        let paths = try [live, trash].filter { try ContainerFiles.isDirectory($0) }
        try #require(paths.count <= 1)
        if let path = paths.first { try #require(try StorageIdentity(in: path) == physical) }
        return OwnershipNode(
            binding: binding,
            decision: decision,
            disk: paths.isEmpty ? .gone : paths[0] == live ? .live : .trash,
            receipt: pending.isEmpty ? .none : pending[0].movePending == true ? .pending : .moved
        )
    }

    mutating func perform(_ event: ModelEvent<OwnershipNode>) async throws {
        let fault: WriteInterruption?
        switch (event.action, event.outcome) {
        case (.decide, .before): fault = try WriteInterruption(beforeOwnershipRelease: files.home)
        case (.move, .after): fault = try WriteInterruption(beforeMoveReceipt: files.home)
        case (.purge, .after): fault = try WriteInterruption(in: files.home, diskCleanup: .before)
        default: fault = nil
        }
        defer { try? fault?.remove() }
        do {
            switch event.action {
            case .begin: throw ModelViolation.invalid("duplicate begin")
            case .decide:
                try files.decide(
                    transaction.id,
                    stopped: [stopped],
                    activating: [],
                    leases: [:],
                    declaration: nil
                )
                let saved = try #require(try journal.pending().first)
                receipt = saved
            case .settle:
                try files.finish(Reconciler.localCommit(transaction, storage: files).completion)
            case .reserve:
                do {
                    creation = try files.begin(
                        NetworkChange(project: files.project, requests: [:]),
                        creating: [files.service],
                        deleting: [:],
                        declaration: nil
                    )
                } catch {
                    guard try files.pendingOperation()?.change.id == transaction.id else { throw error }
                }
            case .assign:
                let request = try #require(creation)
                let prepared = try await files.prepareDisk(old.boot, transaction: request.id, using: runtime)
                let record = prepared.take()
                try files.decide(request.id, activating: [record], leases: [:], declaration: nil)
                try files.finish(Reconciler.localCommit(request, storage: files).completion)
                replacement = try files.load()
            case .move:
                receipt = try journal.move(#require(receipt))
            case .purge, .replay:
                try journal.reclaim(#require(receipt).resourceKey, under: .automatic)
            case .read: break
            }
        } catch {
            guard let fault, fault.observed(String(describing: error)) else { throw error }
            return
        }
        guard fault == nil else { throw ModelViolation.invalid("missed SQL fault: \(event.label)") }
    }
}


extension ModelConformance {
    @Test func ownership() async throws {
        let graph = try ModelGraph<OwnershipNode>.load(from: directory)
        typealias Event = ModelEvent<OwnershipNode>
        var observations = 0
        func run(_ events: [Event]) async throws {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            var fixture = try await OwnershipFixture(home: home)
            var candidates = try graph.start("disk", observed: fixture.observe())
            var prefix = [String]()
            for event in events {
                prefix.append(event.label)
                try await fixture.perform(event)
                let observed = try fixture.observe()
                guard let next = try? graph.step(candidates, event, matching: { $0 == observed }) else {
                    throw ModelViolation.invalid("Ownership \(prefix.joined(separator: " -> ")): \(observed)")
                }
                candidates = next
                observations += 1
            }
        }

        for edge in graph.edges {
            let trial = try Evidence.Trial(edge.requirements())
            try await run(graph.path(to: edge).map(\.input))
            try trial.finish(.passed)
        }
        var traces = 0
        for cut in 0...4 {
            let trial = try Evidence.Trial([IndependentHistory.rule("Ownership/\(cut)")])
            var cleanup = [Event(.move, .after), Event(.move), Event(.purge, .after), Event(.purge)]
            cleanup.insert(contentsOf: [Event(.settle), Event(.reserve), Event(.assign)], at: cut)
            try await run(
                [Event(.decide, .before), Event(.decide), Event(.reserve)] + cleanup + [Event(.replay)]
            )
            try trial.finish(.passed)
            traces += 1
        }
        print(
            "Ownership: \(graph.edges.count) paths, \(traces) independent traces, \(observations) observations"
        )
    }
}
