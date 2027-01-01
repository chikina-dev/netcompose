import Domain
import Foundation
import LocalAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

private struct Inventory: ProjectLookup {
    let projectID = ProjectID()
    var app = ContainerID()
    var db = ContainerID()

    func admissionSnapshot(project: String) -> AdmissionSnapshot {
        AdmissionSnapshot(membership: membership(project: project), operations: [])
    }

    func membership(project: String) -> ProjectMembership? {
        ProjectMembership(id: projectID, assigned: ["app": app, "db": db])
    }

    func inspect(project: String, service: String) -> Storage {
        let spec = Spec(image: "local", command: ["run"], dependsOn: service == "app" ? ["db"] : [])
        return .available(
            Record(
                id: service == "app" ? app : db,
                service: service,
                boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
                manuallyStopped: false,
                pendingCreation: false
            )
        )
    }
}


/// Exercise the admission node directly. SQLite, network observations and
/// client disconnects are exercised separately through the daemon.
private struct AdmissionFixture {
    let clock = ManualClock()
    let owner = Owner(project: "demo", service: "app")
    var admission = Admission()
    var inventory = Inventory()
    let operation: OperationScope
    var permit: CommandPermit?
    var retry: RetrySchedule
    var repairs = 0
    var launches = 0

    init(automatic: Bool) throws {
        let request = Request(
            project: owner.project,
            service: owner.service,
            command: .lifecycle(.start, nil)
        )
        let command =
            automatic ? CommandPreparation(retrying: owner) : CommandPreparation(request, action: .start)
        let ticket =
            try automatic
            ? ProjectTicket(restarting: owner, in: inventory)
            : #require(try ProjectTicket(request, in: inventory))
        operation = admission.register(command, ticket: ticket, at: clock.now)
        retry = .deferred(RestartTicket(container: inventory.app, exit: UUID(), deadline: clock.now))
    }

    var view: AdmissionNode.View {
        AdmissionNode.View(
            phase: operation.phase.rawValue,
            repairs: repairs,
            launches: launches,
            retry: retry.deferred != nil
        )
    }

    mutating func apply(_ action: AdmissionNode.Action) throws {
        switch action {
        case .register: throw ModelViolation.invalid("duplicate registration")
        case .queue: operation.waiting()
        case .replacement:
            inventory.app = ContainerID()
            retry = .deferred(RestartTicket(container: inventory.app, exit: UUID(), deadline: clock.now))
        case .dependency: inventory.db = ContainerID()
        case .deadline: clock.advance(by: .seconds(30))
        case .repair:
            let grant = try operation.prepare(in: inventory, clock: clock)
            try grant.check(at: clock.now)
            repairs += 1
            let intent = Controller.ReconciliationIntent.prepareCommand(superseding: [inventory.app])
            if intent.disposition(for: inventory.app) == .cancel { retry.cancel() }
        case .grant:
            permit = try operation.admit(in: inventory, resources: [.project(owner.project)], clock: clock)
        case .dispatch:
            guard let permit else { throw CancellationError() }
            let current = try #require(inventory.membership(project: owner.project))
            try permit.dispatch(owner, in: current, reserving: {})
            launches += 1
        case .stop: _ = admission.stop(in: owner.project, targets: [owner.service])
        case .siblingStop: _ = admission.stop(in: owner.project, targets: ["sibling"])
        case .disconnect: operation.revoke()
        case .close: admission.close()
        case .finish: admission.finish(operation)
        }
    }
}


extension ModelConformance {
    @Test func admission() throws {
        let graph = try ModelGraph<AdmissionNode>.load(from: directory)
        var observations = 0
        func check(_ inputs: [AdmissionNode.Action], automatic: Bool) throws {
            var fixture = try AdmissionFixture(automatic: automatic)
            var candidates = try graph.start("launch", observed: fixture.view)
            var prefix = [String]()
            for action in inputs {
                prefix.append(action.rawValue)
                do {
                    try fixture.apply(action)
                } catch is CancellationError {
                    // A denied dispatch must still match the complete observed history.
                } catch is Problem where fixture.operation.phase == .revoked {}
                do {
                    candidates = try graph.step(candidates, ModelEvent(action)) { $0 == fixture.view }
                } catch {
                    throw ModelViolation.invalid(
                        "Admission automatic=\(automatic), \(prefix.joined(separator: " -> ")): \(fixture.view)"
                    )
                }
                observations += 1
            }
        }

        for edge in graph.edges {
            let trial = try Evidence.Trial(edge.requirements())
            try check(graph.path(to: edge).map(\.action), automatic: false)
            try trial.finish(.passed)
        }

        // These histories are generated without consulting the graph. Include
        // an old retry notification and both orders of stop and dispatch.
        let disruptions: [AdmissionNode.Action] = [
            .stop, .disconnect, .close, .deadline, .replacement, .dependency,
        ]
        var reverse = 0
        for automatic in [false, true] {
            func verify(_ name: String, _ inputs: [AdmissionNode.Action]) throws {
                let trial = try Evidence.Trial([IndependentHistory.rule("Admission/\(automatic)/\(name)")])
                try check(inputs, automatic: automatic)
                try trial.finish(.passed)
                reverse += 1
            }
            for event in disruptions {
                for queued in [false, true] {
                    let prefix: [AdmissionNode.Action] = queued ? [.queue] : []
                    try verify(
                        "\(event.rawValue)/\(queued)",
                        prefix + [event, .repair, .grant, .dispatch, .finish]
                    )
                }
            }
            try verify("before", [.repair, .grant, .stop, .dispatch, .finish])
            try verify("after", [.grant, .dispatch, .stop, .dispatch, .finish])
            try verify("sibling", [.siblingStop, .grant, .dispatch, .dispatch, .finish])
        }
        print(
            "Admission: \(graph.edges.count) paths, \(reverse) independent traces, \(observations) observations"
        )
    }
}
