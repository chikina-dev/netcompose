import Domain
import Foundation
import LocalAPI
import Testing

@_spi(RecoveryAdmission) @testable import Lifecycle
@testable import Orchestrator

struct DaemonKindTests {
    @Test(arguments: Request.Command.Kind.allCases)
    func commandAdmissionAndStreaming(_ kind: Request.Command.Kind) {
        let project = ProjectSpec(name: "demo", services: [:])
        func check(_ command: Request.Command, action: Action? = nil, streaming: Bool = false) {
            let request = Request(project: project.name, service: "app", command: command)
            #expect(command.kind == kind)
            #expect(command.mutation == action)
            #expect(request.streams == streaming)
        }

        switch kind {
        case .project:
            for action in Action.allCases { check(.project(action, nil, []), action: action) }
        case .lifecycle:
            for action in Action.allCases { check(.lifecycle(action, nil), action: action) }
        case .up: check(.up(project, selected: [], build: false), action: .up)
        case .foregroundUp:
            check(.foregroundUp(project, selected: [], build: true), action: .up, streaming: true)
        case .down: check(.down([], .local), action: .down)

        case .prepareImages: check(.prepareImages(project, .pull, selected: []))
        case .imageList: check(.imageList)
        case .loadImage: check(.loadImage("archive"))
        case .health: check(.health)
        case .status: check(.status)
        case .interfaces: check(.interfaces(services: [], network: nil, quiet: false))
        case .logs: check(.logs([], follow: false, attached: false), streaming: true)
        case .exec: check(.exec(["true"]))
        case .execute: check(.execute(["true"], interactive: false, tty: false), streaming: true)
        case .detached: check(.detached(["true"]))
        }
    }


    @Test func onlyComposeOwnsUnattachedReservationsAndForegroundWork() throws {
        let network = NetworkConfig(name: "unused", subnet: "10.7.0.0/24")
        let sources: [ProjectAdmission.Source] = [
            .standalone, .compose(), .compose(unattached: [network], foreground: true),
        ]
        #expect(Set(sources.map(\.kind)) == Set(ProjectAdmission.Source.Kind.allCases))
        #expect(sources.map(\.foreground) == [false, false, true])
        #expect(
            try sources.map { try $0.reservations(for: [:], retaining: [:], selected: [])?.subnets } == [
                nil, [:], ["unused": "10.7.0.0/24"],
            ]
        )
        #expect(try sources.allSatisfy { try $0.reservations(for: nil, retaining: [:], selected: []) == nil })
    }

    @Test func everyAdmissionResourceHasASymmetricConflictRule() {
        let app = ServiceAccess(kind: .execution, targets: ["app"], dependencies: [], ports: [])
        let resources: [Resource] = [.project("demo"), .services("demo", app), .images]
        #expect(Set(resources.map(\.kind)) == Set(Resource.Kind.allCases))
        for lhs in resources {
            for rhs in resources {
                let conflict = (lhs.kind == .images) == (rhs.kind == .images)
                #expect(lhs.conflicts(with: rhs) == conflict)
            }
        }
        #expect(!Resource.services("demo", app).conflicts(with: .services("other", app)))
    }


    @Test func networkResetWidensTheLockWithoutChangingTheSelectedProject() {
        let start = Request(project: "demo", service: "app", command: .lifecycle(.start, nil))
        let preparation = CommandPreparation(start, action: .start)
        let purposes: [Daemon.RecoveryPurpose] = [.restore, .session, .command(preparation)]
        #expect(Set(purposes.map(\.kind)) == Set(Daemon.RecoveryPurpose.Kind.allCases))

        let events: [Daemon.Reconciliation] = [.networkChanged, .project("demo")]
        #expect(Set(events.map(\.kind)) == Set(Daemon.Reconciliation.Kind.allCases))

        var scopes = Set<Daemon.RecoveryScope.Kind>()
        for event in events {
            for reset in [false, true] {
                let (scope, selected) = event.target(needsNetworkReset: reset)
                let global = reset || event.kind == .networkChanged
                scopes.insert(scope.kind)

                #expect(selected == (event.kind == .project ? "demo" : ""))
                #expect(scope.kind == (global ? .home : .projects))
                #expect(scope.contains("demo"))
                #expect(scope.contains("other") == global)
                #expect(!scope.isAvailable([Resource.project("demo")]))
                #expect(scope.isAvailable([Resource.project("other")]) == !global)
            }
        }
        #expect(scopes == Set(Daemon.RecoveryScope.Kind.allCases))
    }

    @Test func retriesOnlySelectTheirOriginalOwner() throws {
        let owner = Owner(project: "demo", service: "app")
        let other = Owner(project: "demo", service: "other")
        var authority = RestorationAuthority()
        let attempt = authority.begin(ContainerID(), afterDaemonRestart: true)

        var schedule = HostRetries()
        let now = ContinuousClock.now
        schedule.schedule([owner: attempt], at: now)
        let due = schedule.select([owner: attempt], at: now + .seconds(90))
        let explicit = RestorationBudget(explicit: owner.project)
        let modes: [ResourceInventory.Mode] = [.startup, .reconcile(explicit), .retry(due)]
        #expect(try explicit.charge(for: owner, clock: ManualClock()) == nil)
        let foreign = Owner(project: owner.project + "-other", service: owner.service)
        #expect(throws: OwnershipConflict.self) { try explicit.charge(for: foreign, clock: ManualClock()) }
        #expect(Set(modes.map(\.kind)) == Set(ResourceInventory.Mode.Kind.allCases))
        for mode in modes {
            #expect(mode.automatic == (mode.kind != .reconcile))
            let selection = try #require(mode.selection(for: owner))
            #expect(selection.atStartup == (mode.kind == .startup))
            #expect(selection.previous == (mode.kind == .retry ? attempt : nil))
            #expect((mode.selection(for: other) == nil) == (mode.kind == .retry))
        }
    }

    @Test func onlyWaitingHostWorkRegistersADeadline() {
        let now = ContinuousClock.now
        let states: [HostWork] = [.idle, .waiting(now), .running]
        #expect(Set(states.map(\.kind)) == Set(HostWork.Kind.allCases))
        #expect(states.map(\.deadline) == [nil, now, nil])
    }


    @Test(.timeLimit(.minutes(1)))
    func repeatedShutdownSharesTheDrainUntilResourcesAreReleased() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let key = Resource.project("demo")
        try await #require(daemon.enter(key))

        var phases = [await daemon.lifecycle]
        let closing = Task { try await daemon.shutdown() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await !daemon.closing && ContinuousClock.now < deadline { await Task.yield() }
        phases.append(await daemon.lifecycle)

        let repeated = Task { try await daemon.shutdown() }
        await daemon.leave(key)
        try await closing.value
        try await repeated.value
        phases.append(await daemon.lifecycle)

        #expect(phases == [.serving, .draining, .stopped])
        #expect(Set(phases) == Set(DaemonLifecycle.allCases).subtracting([.starting]))
        try await daemon.shutdown()
        #expect(await daemon.lifecycle == .stopped)
    }
}
