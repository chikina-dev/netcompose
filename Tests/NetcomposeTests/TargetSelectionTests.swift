import Domain
import Foundation
import LocalAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

struct TargetSelectionTests {
    let project = ProjectID()
    let app = ContainerID()
    let db = ContainerID()
    let owner = Owner(project: "demo", service: "app")

    private var membership: ProjectMembership {
        ProjectMembership(id: project, assigned: ["app": app, "db": db])
    }

    @Test(arguments: TargetCase.allCases)
    func admissionContract(_ scenario: TargetCase) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        switch scenario {
        case .exactResult, .missingResult, .extraResult, .duplicateResult, .staleResult:
            try verifyResults(scenario)
        case .reserved, .unverifiable, .replacedWhileWaiting, .resolved, .noController:
            try await verifyStopPlan(scenario)
        case .revoked, .differentProject, .successor, .dependencyReplaced, .independent:
            try verifyGrant(scenario)
        case .isolated, .isolatedDependency, .missingDependency, .stalePartition, .differentReservation,
            .closed:
            try verifyDispatch(scenario)
        }
        try trial.finish(.passed)
    }

    private func verifyResults(_ scenario: TargetCase) throws {
        let all = TargetSet(ServiceSelection([]), membership: membership, observed: ["app", "retired"])
        let expected = all.map { _, binding in binding.id?.rawValue }
        try #require(Set(expected.entries.keys) == ["app", "db", "retired"])

        func stopped(_ name: String, _ id: ContainerID) -> ContainerStatus {
            ContainerStatus(identity: id.rawValue, service: name, state: .stopped, lastExit: nil)
        }
        var results = [stopped("db", db), stopped("app", app)]
        switch scenario {
        case .exactResult:
            try expected.verify(results) { $0 }
            return
        case .missingResult: results.removeLast()
        case .duplicateResult: results.append(stopped("app", app))
        case .extraResult: results.append(stopped("unexpected", app))
        case .staleResult: results[1] = stopped("app", ContainerID())
        default: throw Problem("Unexpected result scenario")
        }
        try #require(throws: Problem.self) { try expected.verify(results) { $0 } }
    }

    private func verifyStopPlan(_ scenario: TargetCase) async throws {
        var current: ProjectMembership? = membership
        var expected = ["app"]
        switch scenario {
        case .reserved:
            var reserved = ProjectMembership(id: project, assigned: ["db": db])
            try reserved.reserve("app", for: TransactionID(), id: app)
            current = reserved
        case .unverifiable: current = nil
        case .replacedWhileWaiting:
            current = ProjectMembership(id: project, assigned: ["app": ContainerID(), "db": db])
        case .resolved:
            current = ProjectMembership(id: project, assigned: ["db": db])
            expected = []
        case .noController: break
        default: throw Problem("Unexpected stop scenario")
        }
        let plan = try await StopPlan.resolve(
            selection: ServiceSelection(["app"]),
            original: membership,
            current: current,
            members: [],
            metadataUnavailable: current == nil
        )
        try #require(plan.unresolved == expected)
        try #require(plan.controllers.isEmpty)
        let retained = scenario == .noController ? ["app": app] : [:]
        try #require(plan.unavailable?.targets ?? [:] == retained)
    }
}


private struct Inventory: ProjectLookup {
    let original: ProjectMembership

    func membership(project: String) -> ProjectMembership? { original }

    func admissionSnapshot(project: String) -> AdmissionSnapshot {
        AdmissionSnapshot(membership: original, operations: [])
    }

    func inspect(project: String, service: String) throws -> Storage {
        guard let id = original[service].id else { return .absent }
        return .available(Self.record(id, service: service))
    }

    static func record(_ id: ContainerID, service: String, creating: Bool = false) -> Record {
        let spec = Spec(image: "local", command: ["run"], dependsOn: service == "app" ? ["db"] : [])
        return Record(
            id: id,
            service: service,
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: creating
        )
    }
}

private struct Partition: RestrictedInventory {
    let projectID: ProjectID
    let permitted: [String: ContainerID]
    let available = [any ManagedStorage]()
    let blocked: Set<String>
}


extension TargetSelectionTests {
    private func verifyGrant(_ scenario: TargetCase) throws {
        let clock = ManualClock()
        let store = Inventory(original: membership)
        let request = Request(project: "demo", service: "", command: .project(.start, nil, ["app"]))
        var admission = Admission()
        let operation = admission.register(
            CommandPreparation(request, action: .start),
            ticket: try ProjectTicket(request, in: store),
            at: clock.now
        )
        defer { admission.finish(operation) }
        let grant = try operation.admit(in: store, resources: [.project("demo")], clock: clock)

        let changed: ProjectMembership
        switch scenario {
        case .revoked:
            _ = admission.stop(in: "demo", targets: ["app"])
            changed = membership
        case .differentProject:
            changed = ProjectMembership(id: ProjectID(), assigned: ["app": app, "db": db])
        case .successor:
            changed = ProjectMembership(id: project, assigned: ["app": ContainerID(), "db": db])
        case .dependencyReplaced:
            changed = ProjectMembership(id: project, assigned: ["app": app, "db": ContainerID()])
        case .independent:
            changed = ProjectMembership(
                id: project,
                assigned: ["app": app, "db": db, "other": ContainerID()]
            )
            try grant.dispatch(owner, in: changed, reserving: {})
            try #require(throws: (any Error).self) { try grant.dispatch(owner, in: changed, reserving: {}) }
            return
        default: throw Problem("Unexpected grant scenario")
        }
        try #require(throws: (any Error).self) { try grant.dispatch(owner, in: changed, reserving: {}) }
    }

    private func verifyDispatch(_ scenario: TargetCase) throws {
        let scope = LaunchScope()
        let current = membership
        let record = Inventory.record(app, service: "app")
        try scope.admit(record, for: owner, in: current, creating: nil, command: nil, reserving: {})
        switch scenario {
        case .closed: scope.close()
        case .isolated: scope.isolation["demo"] = .shared(Problem("Unverified project"))
        case .isolatedDependency:
            scope.isolation["demo"] = .services(
                Partition(projectID: project, permitted: ["app": app], blocked: ["db"])
            )
        case .stalePartition:
            scope.isolation["demo"] = .services(
                Partition(projectID: project, permitted: ["app": ContainerID(), "db": db], blocked: [])
            )
        case .missingDependency:
            let missing = ProjectMembership(id: project, assigned: ["app": app])
            try #require(throws: Problem.self) {
                try scope.admit(record, for: owner, in: missing, creating: nil, command: nil, reserving: {})
            }
            return
        case .differentReservation:
            let tx = TransactionID()
            var pending = ProjectMembership(id: project, assigned: ["db": db])
            try pending.reserve("app", for: tx, id: app)
            let creating = Inventory.record(app, service: "app", creating: true)
            try scope.admit(creating, for: owner, in: pending, creating: tx, command: nil, reserving: {})
            try #require(throws: Problem.self) {
                try scope.admit(
                    creating,
                    for: owner,
                    in: pending,
                    creating: TransactionID(),
                    command: nil,
                    reserving: {}
                )
            }
            return
        default: throw Problem("Unexpected dispatch scenario")
        }
        try #require(throws: (any Error).self) {
            try scope.admit(record, for: owner, in: current, creating: nil, command: nil, reserving: {})
        }
    }
}
