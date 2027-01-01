import Domain
import Foundation
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension ModelConformance {
    // The forward replay covers the visibility rule, including abstract
    // notification orderings. Only the daemon histories below observe sends.
    @Test func dependencyVisibility() async throws {
        let relation = try Evidence.Trial(["contract/dependency/completeRelation"])
        let graph = try ModelGraph<DependencyNode>.load(from: directory)
        try relation.finish(.passed)
        for edge in graph.edges {
            let trial = try Evidence.Trial(edge.requirements())
            try await replay(graph.path(to: edge))
            try trial.finish(.passed)
        }
        print("Dependency: \(graph.stateCount) states, \(graph.edges.count) checked transitions")
    }

    @Test func relocatedDependencyAttempt() throws {
        typealias Graph = ModelGraph<DependencyNode>
        let trial = try Evidence.Trial(["mutation/dependency/relocatedAttempt"])
        let graph = try Graph.read(from: directory)
        let export = try JSONDecoder().decode(ModelExport<DependencyNode>.self, from: graph.canonical())
        var rows = try #require(export.workers.first)
        let index = try #require(rows.firstIndex { $0.action == .attempt && $0.source.guest == .staged })
        let missing = rows[index]
        let consumed = try #require(
            rows.first { $0.action == .attempt && $0.source.guest == .published }?.target
        )
        let extra = ModelEdge(action: .attempt, outcome: .ok, source: consumed, target: consumed)
        rows[index] = extra
        let changed = ModelExport(
            model: export.model,
            version: export.version,
            nodeCount: export.nodeCount,
            generated: export.generated,
            workers: [rows]
        )
        let data = try JSONEncoder().encode(changed)
        let raw = try Graph(data: data)
        try #require(raw.stateCount == graph.stateCount && raw.edges.count == graph.edges.count)

        // A baseline reports a changed ID. It cannot say which relation is right.
        func rules(_ graph: Graph) throws -> Set<String> {
            try Set(graph.edges.flatMap { try $0.requirements() })
        }
        let revision = try ScopeRevision(previous: rules(graph), current: rules(raw))
        try #require(revision.removed == [DependencyNode.rule(missing)])
        try #require(revision.added == [DependencyNode.rule(extra)])

        // Even when the baseline is the mutant itself, the contract must reject it.
        let violation = try #require(throws: ModelViolation.self) { try Graph.validated(data) }
        try #require(violation.description.contains(missing.key) && violation.description.contains(extra.key))
        try trial.finish(.passed)
    }

    private func replay(_ path: [ModelEdge<DependencyNode>]) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await LaunchFixture(home: home)
        let disk = try #require(await fixture.app.containerID)
        let source = fixture.app.availability
        let attempt = TransactionID()
        let worker = ContainerID()
        let membership = ProjectMembership(id: ProjectID(), assigned: ["app": disk, "worker": worker])
        let owner = Owner(project: "demo", service: "worker")
        let boot = await fixture.runtime.resolve(Spec(image: "worker", command: ["run"], dependsOn: ["app"]))
        let record = Record(
            id: worker,
            service: "worker",
            boot: boot,
            manuallyStopped: false,
            pendingCreation: nil
        )
        let dependencies = LaunchDependencies(["app"], in: membership).observing(["app": disk])
        let input = LaunchInput(
            owner: owner,
            record: record,
            reason: .requested(attempt),
            transaction: attempt,
            membership: membership,
            dependencies: dependencies,
            lease: Lease(instance: InstanceID(), owner: owner, links: [], requests: []),
            history: RestartHistory(),
            demand: .requested(attempt),
            stopping: false,
            occupied: false,
            disk: worker,
            deadline: nil
        )
        let clock = ManualClock()
        let sources = ["app": source]
        let staged = input.observing(sources)
        let initial = LaunchAssessment(staged, at: clock.now)
        try #require(initial.results[.dependencies] == .waiting(.running(["app": disk])))
        try #require(LaunchAssessment(input.observing([:]), at: clock.now) == initial)
        var schedule = Schedule<ContainerID>()
        schedule.request(worker, at: clock.now)


        for edge in path {
            switch edge.action {
            case .stage: throw Problem("Unexpected second initialization")
            case .publish:
                try await fixture.commit()
                await fixture.hold()
                try await fixture.adopt()
                try await fixture.publish()
                try fixture.files.simulateCompletion(fixture.id)
            case .exit:
                let entered = AsyncStream<Void>.makeStream()
                let release = AsyncStream<Void>.makeStream()
                defer { release.continuation.finish() }
                await fixture.vm.pauseBeforeStop {
                    entered.continuation.finish()
                    for await _ in release.stream {}
                }
                await fixture.vm.exit(0)
                for await _ in entered.stream {}
                try #require((source.available(in: fixture.id) == disk) == edge.target.view.internal)
                try #require((source.available(in: attempt) == disk) == edge.target.view.external)
                try #require(!LaunchAssessment(input.observing(sources), at: clock.now).ready)
                release.continuation.finish()
                try await LifecycleRegressionTests().waitFor("observed dependency exit") {
                    await fixture.app.state == .exited
                }
            case .restore:
                try await fixture.app.apply(.start)
            case .lose:
                schedule.replace(worker, at: nil)
            case .scan:
                schedule.request(worker, at: clock.now)
            case .attempt:
                try #require(schedule.next != nil)
                let proposal = LaunchAssessment(input.observing(sources), at: clock.now)
                try #require(!edge.source.consumed && proposal.ready == edge.target.consumed, "\(edge.key)")
            }
            // The staged observation remains reproducible even after publication.
            try #require(LaunchAssessment(staged, at: clock.now) == initial)
            let expected = edge.target.view
            try #require((source.available(in: fixture.id) == disk) == expected.internal)
            try #require((source.available(in: attempt) == disk) == expected.external)
            try #require((await fixture.runtime.launchRequests == 3) == expected.changed)
            try #require((schedule.next != nil) == edge.target.notice)
        }
        try await fixture.app.shutdown()
    }
}
