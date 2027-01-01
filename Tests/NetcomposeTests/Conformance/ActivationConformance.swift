import Domain
import Foundation
import NetworkAPI
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// Hold the decision boundary open while the two actual controllers own
/// their launches. Each step uses the SQLite journal and the runtime gates.
private final class ActivationFixture: Sendable {
    let runtime = FakeRuntime()
    let clock = ManualClock()
    let notice: @Sendable () -> RestartTicket?
    let workspace: Workspace
    let first, second: Controller
    let resident: FakeGuest
    let files, created: ContainerFiles
    let reusedID: ContainerID
    let batch: BatchPublication
    let work: [Work]
    let request: NetworkChange

    init(home: URL) async throws {
        let launchScope = LaunchScope()
        let captured = Mutex<RestartTicket?>(nil)
        notice = { captured.withLock { $0 } }
        workspace = Workspace(
            project: "demo",
            home: home,
            runtime: runtime,
            launches: launchScope,
            clock: clock
        ) { member, ticket in
            captured.withLock { $0 = ticket }
            await FixtureDeadlines.admit(member, ticket: ticket, home: home)
        }
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        created = try ContainerFiles(home: home, project: "demo", service: "z")
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(1))
        let other = Spec(image: "app", command: ["run"])
        _ = try await workspace.run(
            .up,
            specs: ["app": spec, "z": other, "resident": other],
            selected: ["app", "resident"]
        )
        _ = try await workspace.run(.stop, selected: ["app"])
        let previous = try #require(try files.load())
        reusedID = previous.id
        first = try await workspace.existing("app")
        second = try await workspace.existing("z")
        resident = try #require(await runtime.guests[Owner(project: "demo", service: "resident")])

        request = try files.begin(
            NetworkChange(project: "demo", requests: [first.owner: [], second.owner: []]),
            creating: ["z"],
            deleting: [:],
            declaration: nil,
            participants: ["app", "z"]
        )
        batch = BatchPublication(
            transaction: request.id,
            project: workspace.publications,
            participants: [first.owner, second.owner]
        )
        var staged = [Work]()
        for (member, definition) in [(first, spec), (second, other)] {
            let change = try await Change(
                .up,
                current: member.observe(),
                resolved: runtime.resolve(definition)
            )
            let lease = Lease(instance: InstanceID(), owner: member.owner, links: [], requests: [])
            staged += try await member.stageLaunch(change, gate: LaunchPublication(batch), reservation: lease)
        }
        work = staged

    }

    func observe() async throws -> ActivationNode.View {
        let operation = try files.pendingOperation()
        let decision: ActivationNode.Decision = operation.map { $0.committed ? .commit : .open } ?? .none
        let rows = await workspace.status()
        try #require(rows.first { $0.service == "resident" }?.state == .running)
        try #require(await resident.code == nil)
        try #require(try files.load()?.id == reusedID)
        let sources = [first, second].map(LogSource.init)
        return try await ActivationNode.View(
            decision: decision,
            published: batch.isPublished,
            first: rows.first { $0.service == "app" }?.state ?? .absent,
            second: rows.first { $0.service == "z" }?.state ?? .absent,
            created: created.inspect().record != nil,
            launches: runtime.launchRequests,
            terminal: LogSource.canFinishFollowing(sources)
        )
    }

    private func resolve() async throws {
        for item in work { try await item.controller.settleActivation(request.id, committed: true) }
    }

    func perform(_ input: ModelEvent<ActivationNode>) async throws {
        switch input.action {
        case .stage: throw ModelViolation.invalid("duplicate activation")
        case .commit:
            if input.outcome == .before {
                let fault = try WriteInterruption(projectOperationIn: files.home, removing: false)
                defer { try? fault.remove() }
                let failure = try await #require(throws: Problem.self) {
                    try await files.commitStaged(request.id, started: work, leases: [:])
                }
                try #require(fault.observed(failure.description))
            } else {
                try await files.commitStaged(request.id, started: work, leases: [:])
                await batch.holdUndecided(work, started: work)
                if input.outcome == .ok { try await resolve() }
            }
        case .withdraw:
            await batch.holdUndecided(work, started: work)
            try await workspace.reconcile(
                runtime.networks.perform(.inspect),
                operations: files.pendingOperations()
            )
        case .resolve: try await resolve()
        case .rejectAbort:
            let before = try await observe()
            let running = await [first.hasGuest, second.hasGuest]
            for item in work { _ = await item.controller.rollbackLaunch(request.id) }
            let after = await [first.hasGuest, second.hasGuest]
            try #require(after == running)
            try #require(try await observe() == before)
            try #require(try files.pendingOperation()?.committed == true)
        case .partial:
            let confirmation = try Reconciler.localCommit(request, storage: files)
            try await #require(throws: Problem.self) {
                try await Controller.publishRecovered(
                    confirmation,
                    among: [first],
                    networks: runtime.networks
                )
            }
        case .publish:
            try await workspace.reconcile(
                runtime.networks.perform(.inspect),
                operations: files.pendingOperations()
            )
            // Observe the same quiescent point as the publish transition in TLC.
            if await first.hasPendingDelivery, (await first.restartDeadline ?? clock.now) <= clock.now {
                try await until { await !first.hasPendingDelivery }
            }
            try await Controller.withMutations([first]) { _ in }
        case .stop: try await second.apply(.stop)
        case .exit7:
            let guest = try #require(await runtime.guests[first.owner])
            await guest.exit(7)
            try await until { await first.state == .exited }
            try await Controller.withMutations([first]) { _ in }
            try #require(try files.restartHistory(reusedID).lastExit?.code == 7)
        case .deadline:
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
            try await until { await !first.hasPendingDelivery }
            try await Controller.withMutations([first]) { _ in }
        case .late:
            let earlier = try #require(notice())
            await FixtureDeadlines.admit(first, ticket: earlier, home: files.home)
            clock.advance(by: .seconds(60))
            try await Controller.withMutations([first, second]) { _ in }
        case .read: break
        }
    }

    private func until(_ ready: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while await !ready() {
            guard ContinuousClock.now < limit else { throw ModelViolation.invalid("activation timeout") }
            await Task.yield()
        }
    }
}


extension LifecycleRegressionTests {
    @Test func activationDuringMetadataTraffic() async throws {
        let trial = try Evidence.Trial(["boundary/executed/activation/competing"])
        defer { try? FileManager.default.removeItem(at: home) }

        try await MetadataTraffic.during(in: home) {
            let group = try await ActivationFixture(home: home)
            let before = try await group.observe()
            try #require(before.decision == .open && !before.published)
            try await group.perform(.init(.commit, .ok))
            let confirmed = try await group.observe()
            try #require(confirmed.decision == .commit && !confirmed.published)
            try await group.perform(.init(.publish))
            let after = try await group.observe()
            try #require(after.published && after.first == .running && after.second == .running)
            try await group.workspace.shutdown()
        }
        try trial.finish(.passed)
    }
}


extension ModelConformance {
    @Test func activation() async throws {
        let graph = try ModelGraph<ActivationNode>.load(from: directory)
        typealias Event = ModelEvent<ActivationNode>
        var observations = 0
        func run(_ inputs: [Event]) async throws {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let fixture = try await ActivationFixture(home: home)
            var candidates = try await graph.start("group", observed: fixture.observe())
            var prefix = [String]()
            do {
                for event in inputs {
                    prefix.append(event.label)
                    try await fixture.perform(event)
                    let observed = try await fixture.observe()
                    candidates = try graph.step(candidates, event) { $0 == observed }
                    observations += 1
                }
                try await fixture.workspace.shutdown()
            } catch {
                try? await fixture.workspace.shutdown()
                throw ModelViolation.invalid("Activation \(prefix.joined(separator: " -> ")): \(error)")
            }
        }

        for edge in graph.edges {
            let trial = try Evidence.Trial(edge.requirements())
            try await run(graph.path(to: edge).map(\.input))
            try trial.finish(.passed)
        }
        var traces = 0
        for cut in 0...3 {
            var order = [Event(.exit7), Event(.deadline), Event(.exit7)]
            order.insert(Event(.stop), at: cut)
            let deadline = try #require(order.firstIndex(of: Event(.deadline)))
            for offset in 0...(deadline + 1) {
                let trial = try Evidence.Trial([IndependentHistory.rule("Activation/\(cut)/\(offset)")])
                var events = order
                events.insert(Event(.publish), at: offset)
                try await run(
                    [Event(.commit, .after), Event(.rejectAbort), Event(.resolve)] + events + [Event(.late)]
                )
                try trial.finish(.passed)
                traces += 1
            }
        }
        print(
            "Activation: \(graph.edges.count) paths, \(traces) independent traces, \(observations) observations"
        )
    }
}
