import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test func concurrentFirstDeclarationsBindOnceAndOnlyForUnassignedNames() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/initialUp -> bind once to the first project with disjoint targets"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let workspace = await daemon.workspace(owner.project)

        let lookup = LocalStorage(home: home)
        func ticket(_ service: String, _ spec: Spec) throws -> ProjectTicket {
            let command = Request(project: owner.project, service: service, command: .lifecycle(.up, spec))
            return try #require(try ProjectTicket(command, in: lookup))
        }
        var east = try ticket("east", offline)
        var west = try ticket("west", offline)
        var dependent = try #require(
            try ProjectTicket(
                request(
                    .project(
                        .up,
                        [
                            "west": offline,
                            "east": Spec(image: image, command: ["run"], dependsOn: ["west"]),
                        ],
                        ["east"]
                    )
                ),
                in: lookup
            )
        )
        var all = try #require(try ProjectTicket(request(.project(.up, ["west": offline], [])), in: lookup))
        var stop = try #require(try ProjectTicket(request(.project(.stop, nil, ["east"])), in: lookup))

        try east.validate(in: lookup)
        _ = try await workspace.run(.up, specs: ["west": offline], selected: [])
        try east.validate(in: lookup)
        try #require(throws: Problem.self) { try west.validate(in: lookup) }
        try #require(throws: Problem.self) { try dependent.validate(in: lookup) }
        try #require(throws: Problem.self) { try all.validate(in: lookup) }
        try #require(throws: Problem.self) { try stop.validate(in: lookup) }

        _ = try await workspace.run(.down, selected: [])
        _ = try await workspace.run(.up, specs: ["west": offline], selected: [])
        try #require(throws: Problem.self) { try east.validate(in: lookup) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func queuedStopNeverFollowsAReusedName(replaceProject: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let port = PublishedPort(published: 8231, target: 80, transport: .tcp)
        let specs = ["app": Spec(image: image, command: ["run"], ports: [port], networks: connected.networks)]
        _ = try await project.run(.up, specs: specs, selected: [])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let before = try #require(try files.membership())

        // Hold only the name. The additional port claim proves the stop is
        // actually queued before the first writer replaces the container.
        let held = Resource.services(
            "demo",
            ServiceAccess(
                kind: .declaration,
                targets: ["app"],
                dependencies: [],
                ports: []
            )
        )
        try #require(await daemon.enter(held))
        let queued = Task { await daemon.handle(request(.project(.stop, nil, ["app"]))) }
        let probe = Resource.project("probe", ports: [port.endpoint])
        let deadline = ContinuousClock.now + .seconds(5)
        while await !daemon.isBusy(probe) {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }

        _ = try await project.run(.down, selected: replaceProject ? [] : ["app"])
        _ = try await project.run(.up, specs: specs, selected: [])
        let after = try #require(try files.membership())
        #expect((before.id != after.id) == replaceProject)
        #expect(before["app"].id != after["app"].id)
        await daemon.leave(held)
        let result = await queued.value
        #expect(result.code == 1)
        #expect(result.stderr.contains("replaced while waiting"))
        #expect(try await project.existing("app").state == .running)
        #expect(try files.load()?.manuallyStopped == false)
        try await daemon.shutdown()
    }

    @Test func selectedOperationsCheckTransitiveDependenciesAndLeaveSiblingsIndependent() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        let specs = [
            "db": offline,
            "api": Spec(image: image, command: ["api"], dependsOn: ["db"]),
            "web": Spec(image: image, command: ["web"], dependsOn: ["api"]),
            "worker": offline,
        ]
        _ = try await workspace.run(.up, specs: specs, selected: [])
        _ = try await workspace.run(.stop, selected: ["worker", "web"])
        let files = try ContainerFiles(home: home, project: owner.project, service: "db")
        let config = try files.directory.appendingPathComponent("config.json")
        let original = try Data(contentsOf: config)
        try Data().write(to: config)

        let blocked = await daemon.handle(request(.project(.start, nil, ["web"])))
        #expect(blocked.code == 1)
        #expect(try await workspace.existing("web").state == .stopped)
        let sibling = await daemon.handle(request(.project(.start, nil, ["worker"])))
        #expect(sibling.code == 0)
        #expect(try await workspace.existing("worker").state == .running)
        #expect(await runtime.launchRequests == 5)
        try original.write(to: config)
        try await daemon.shutdown()
    }

    @Test func automaticRestartWaitsForItsDependencyClaim() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        let port = PublishedPort(published: 8231, target: 80, transport: .tcp)
        let app = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            ports: [port],
            networks: connected.networks,
            dependsOn: ["db"]
        )
        _ = try await project.run(.up, specs: ["app": app, "db": offline], selected: [])
        let first = try #require(await runtime.guests[owner])
        let claim = await project.resource(for: ["db"], action: .restart)
        try #require(await daemon.enter(claim))
        await first.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let probe = Resource.project("probe", ports: [port.endpoint])
        let limit = ContinuousClock.now + .seconds(5)
        while await !daemon.isBusy(probe) {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        #expect(await runtime.launchRequests == 2)
        await daemon.leave(claim)
        let restarted = try await project.existing(owner.service)
        while await restarted.state != .running {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        #expect(await runtime.launchRequests == 3)
        try await daemon.shutdown()
    }

    @Test func metadataOutageStillStopsTheAdmittedGuest() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": offline], selected: [])
        let guest = try #require(await runtime.current)
        let database = home.appendingPathComponent("metadata.db")
        let backup = home.appendingPathComponent("metadata.hidden")
        try FileManager.default.moveItem(at: database, to: backup)
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false)
        let stop = request(.project(.stop, nil, ["app"]))
        let failed = await daemon.handle(stop)
        #expect(failed.code != 0)
        #expect(await guest.code == 0)

        try FileManager.default.removeItem(at: database)
        try FileManager.default.moveItem(at: backup, to: database)
        let retried = await daemon.handle(stop)
        #expect(retried.code == 0)
        #expect(await runtime.launchRequests == 1)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        #expect(try files.load()?.manuallyStopped == true)
        try await daemon.shutdown()
    }
}


struct ProjectAdmissionTests {
    @Test func sharingFollowsTheSelectedGeneration() throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/sharing generation"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let request = Request(project: "demo", service: "app", command: .lifecycle(.stop, nil))
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        var saved = ProjectMetadata()
        let app = ContainerID()

        func key(_ id: ContainerID, peer: ContainerID) throws -> SharingKey {
            saved.inventory = ProjectInventory(
                containers: ["app": id, "peer": peer],
                reservations: NetworkReservations()
            )
            try files.db.update { rows in
                try rows.execute(
                    "DELETE FROM service_bindings; DELETE FROM containers; DELETE FROM records; DELETE FROM projects"
                )
                try rows.insertProject(saved, named: "demo")
                for (name, container) in ["app": id, "peer": peer] {
                    try rows.registerContainer(container, project: saved.id, service: name)
                    try rows.assign(container, project: saved.id, service: name, reservation: nil)
                }
                try rows.put(files.projectKey, saved)
            }
            let ticket = try ProjectTicket(request, in: LocalStorage(home: home))
            return try #require(SharingKey(request, ticket: ticket))
        }

        let original = try key(app, peer: ContainerID())
        try #require(try key(app, peer: ContainerID()) == original)
        try #require(try key(ContainerID(), peer: ContainerID()) != original)
        saved = ProjectMetadata()
        try #require(try key(app, peer: ContainerID()) != original)
        try trial.finish(.passed)
    }

    @Test func fullProjectClaimsConflictOnPortsAcrossProjects() {
        let port = PublishedPort(published: 8231, target: 80, transport: .tcp)
        let project = Resource.project("demo", ports: [port.endpoint])
        let claim = Resource.services(
            "other",
            ServiceAccess(
                kind: .execution,
                targets: ["web"],
                dependencies: [],
                ports: [port.endpoint]
            )
        )
        #expect(project.conflicts(with: claim))
        #expect(claim.conflicts(with: project))
        #expect(project.conflicts(with: .project("other", ports: [port.endpoint])))
        #expect(!project.conflicts(with: .project("other")))
    }
}
