import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {

    @Test(arguments: [false, true])
    func openIsNotAnAbort(withdraw: Bool) async throws {
        let trial = try Evidence.Trial([
            withdraw ? "boundary/constructed/inventory/withdrawing" : "boundary/executed/inventory/open"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        await runtime.pauseNextLaunch()
        let up = Task { await daemon.handle(fixture.request(.project(.up, ["app": fixture.offline], []))) }
        try await runtime.waitForLaunch()
        let files = try app
        let id = try #require(try files.pendingOperation()?.change.id)
        if withdraw { try files.beginWithdrawal(id) }
        let before = try files.candidate(id).decision
        let report = await daemon.handle(fixture.request(.health))
        await runtime.resumeLaunch()
        let result = await up.value
        if withdraw {
            try #require(result.code != 0)
            try #require(before == .withdrawing)
            try #require(report.stdout.contains("abort \(id)"), "\(report.stdout)")
            try #require(!report.stdout.contains("open \(id)"))
        } else {
            try #require(result.code == 0)
            try #require(before == .open)
            try #require(report.stdout.contains("open \(id)"), "\(report.stdout)")
            try #require(!report.stdout.contains("abort \(id)"))
        }
        try #require(try files.pendingOperation() == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true], [false, true])
    func dependencyWaitEndsWithItsRequest(stop: Bool, cacheRunning: Bool) async throws {
        let scope = cacheRunning ? "dependencyWithCache" : "dependency"
        let trial = try Evidence.Trial(["boundary/executed/inventory/\(scope)/\(stop)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let dependencies = cacheRunning ? ["cache", "db"] : ["db"]
        let client = Spec(image: fixture.image, command: ["run"], dependsOn: dependencies)
        var services = ["db": fixture.offline, "app": client]
        if cacheRunning { services["cache"] = fixture.offline }
        try await send(.project(.up, services, []), to: daemon)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let database = try await daemon.workspace("demo").existing("db")
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.pauseBeforeStop {
            await db.exit(0)
            try await self.waitFor("dependency exit") { await database.state == .exited }
        }
        let reply = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(reply.code == 2, "\(reply)")
        let id = try #require(reply.operationID)
        let waiting = try #require(await daemon.hostRetries.entries[fixture.owner])
        #expect(waiting.waitingFor == [database.owner])
        let report = try await send(.health, to: daemon)
        #expect(report.stdout.contains(id.uuidString))
        #expect(report.stdout.contains("app: Waiting for db"), "\(report.stdout)")
        #expect(!report.stdout.contains("app: network retry"))
        if stop {
            try await send(.project(.stop, nil, ["app"]), to: daemon)
        } else {
            try await send(.project(.start, nil, ["db"]), to: daemon)
            _ = await daemon.review(.home)
            try await waitFor("dependent resumed") { await daemon.observeResult(id).code == 0 }
        }
        let terminal = await daemon.observeResult(id)
        try #require(terminal.code == (stop ? 1 : 0))
        #expect(
            !terminal.stderr.contains("pending") && !terminal.stderr.contains("Waiting for db"),
            "\(terminal)"
        )
        try #require(await runtime.launchRequests == services.count + (stop ? 0 : 2))
        try await daemon.shutdown()
        let reopened = try await fixture.setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
        let result = await reopened.observeResult(id)
        try #require(result.code == terminal.code && result.stderr == terminal.stderr)
        try #require(result.stdout == terminal.stdout)
        try await reopened.shutdown()
        try trial.finish(.passed)
    }
}

private actor RetiringWorker: BuilderGuest {
    let generation = UUID()
    let socket = URL(fileURLWithPath: "/unused")
    private(set) var isStopped = false
    let network: any NetworkService
    let fail: Bool
    private var lease: Lease?
    private let exit = AsyncStream<Void>.makeStream()

    init(network: any NetworkService, fail: Bool) {
        self.network = network
        self.fail = fail
    }

    func startAndCheckWorker() async throws {
        lease = try await network.registerBuilder(
            BuilderID(generation),
            link: Attachment(NetworkConfig(name: "builder", subnet: "10.72.2.0/24"))
        )
        if fail { throw Problem("worker unavailable") }
    }
    func wait() async throws -> Int32 {
        for await _ in exit.stream {}
        return 0
    }
    func stop(saveCache: Bool) async throws {
        isStopped = true
        exit.continuation.finish()
        if let lease { try await network.perform(.release(lease)) }
        if fail { throw Problem("unregister unavailable") }
        try await network.unregisterBuilder(BuilderID(generation))
    }
}

extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func stoppedBuilderRegistrationIsRediscovered(scan: Bool) async throws {
        let trial = try Evidence.Trial([
            scan ? "boundary/executed/inventory/builder" : "boundary/executed/inventory/nextWorker"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = RetiringWorker(network: runtime.networks, fail: true)
        let next = RetiringWorker(network: runtime.networks, fail: false)
        let builder = BuilderVM(networks: runtime.networks) { await first.isStopped ? next : first }
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: try await makeCatalog(in: home),
            builder: builder,
            clock: ManualClock(deliverAlarms: false)
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        try await #require(throws: Problem.self) { try await builder.withConnection { _ in } }
        let prior = try await runtime.networks.perform(.inspect)
        let id = BuilderID(first.generation)
        try #require(prior.registrations[.builder]?.identity == .builder(id))
        try #require(prior.leases[.builder] == nil)
        let report = await daemon.handle(request(.health))
        #expect(report.stdout.contains(id.description), "\(report.stdout)")
        #expect(report.stdout.contains("pending operations 1,"))
        try #require(try await runtime.networks.perform(.inspect).registrations[.builder] != nil)
        if scan {
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
            let cleaned = try await runtime.networks.perform(.inspect)
            try #require(cleaned.session == prior.session)
            try #require(cleaned.registrations[.builder] == nil)
        }
        try await builder.withConnection { _ in
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
            let active = try await runtime.networks.perform(.inspect)
            try #require(active.session == prior.session)
            try #require(active.registrations[.builder]?.identity == .builder(BuilderID(next.generation)))
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func sameIDKeepsReleaseAndNoticeIndependent() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/disjoint"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let files = try app
        try NetworkReservationStore(files).save(
            NetworkReservations([:], unattached: [fixture.lan])
        )
        try NetworkReservationStore.clear(in: home, project: files.project)
        let release = try #require(try files.pendingRelease())
        let instance = try await runtime.networks.perform(.inspect).instance
        try files.db.update { try $0.queueAcknowledgement(release.id, peer: instance) }
        let both = try await send(.health, to: daemon)
        try #require(both.stdout.contains("pending operations 2,"), "\(both.stdout)")
        try #require(both.stdout.contains("release subnets \(release.id)"))
        try #require(both.stdout.contains("acknowledgement pending: \(instance)/\(release.id)"))

        let reservations = NetworkReservationStore(files)
        try files.db.update { try $0.write(reservations.key, Data("invalid".utf8)) }
        let partial = try await send(.health, to: daemon)
        #expect(partial.stdout.contains("release subnets \(release.id)"), "\(partial.stdout)")
        #expect(partial.stdout.contains("acknowledgement pending: \(instance)/\(release.id)"))
        let discovered = await daemon.discoverWork(.durable)
        try files.db.update { try $0.write(reservations.key, nil) }
        try #require(discovered.contains(.retiredNetwork("demo", release)))
        for case .networkNotice(let notice) in discovered { _ = await daemon.review(.networkNotice(notice)) }
        try #require(try ServiceHome(home).hasPendingWork())
        let remaining = try await send(.health, to: daemon)
        try #require(remaining.stdout.contains("pending operations 1,"))
        try #require(!remaining.stdout.contains("acknowledgement pending"))
        _ = await daemon.review(.retiredNetwork("demo", release))
        try #require(try files.pendingRelease() == nil)
        try #require(try !ServiceHome(home).hasPendingWork())
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func partialInventoryKeepsConfirmedWork() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/incomplete"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let files = try app
        let id = TransactionID()
        let instance = try await runtime.networks.perform(.inspect).instance
        try files.db.update { try $0.queueAcknowledgement(id, peer: instance) }
        let folder = home.appendingPathComponent("containers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains("pending operations unknown (confirmed 1)"), "\(report.stdout)")
        try #require(
            report.stdout.contains("unindexed storage") && report.stdout.contains(id.description)
        )
        for case .networkNotice(let notice) in await daemon.discoverWork(.durable) {
            _ = await daemon.review(.networkNotice(notice))
        }
        try #require(try files.acknowledgementInventory().pending.isEmpty)
        try #require(try ServiceHome(home).hasPendingWork())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try #require(try !ServiceHome(home).hasPendingWork())
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func lateBuilderReviewCannotReleaseASuccessor() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/builderGeneration"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = FakeRuntime().networks
        let link = Attachment(NetworkConfig(name: "builder", subnet: "10.72.2.0/24"))
        let old = BuilderID()
        let lease = try await peer.registerBuilder(old, link: link)
        let observed = try #require(try await BuilderNetwork(peer.readOnlySnapshot()))
        try await peer.perform(.release(lease))
        try await peer.unregisterBuilder(old)
        let current = try await peer.registerBuilder(BuilderID(), link: link)
        try await peer.retireBuilder(observed)
        try #require(try await peer.perform(.inspect).leases[.builder] == current)
        try trial.finish(.passed)
    }
}

@Test func inventoryCarriesObservationsOnly() throws {
    let trial = try Evidence.Trial(["compiler/durableInventory"])
    let header = """
        import Domain
        import NetworkAPI
        import Lifecycle
        @testable import Orchestrator
        func report(_ snapshot: DurableWork, _ peer: any NetworkObservation, _ builder: BuilderNetwork) async throws {
        """
    try checkCompilation(
        header + """

                _ = snapshot.hasPendingWork
                _ = snapshot.operations.ids
                _ = builder.description
                _ = try await peer.readOnlySnapshot()
            }
            """
    )
    try checkCompilation(
        header + """

                _ = snapshot.store
                _ = snapshot.operations.capture
                _ = snapshot.images.authorized
                _ = snapshot.network.reserveDecision
                _ = builder.retire
                _ = peer.retireBuilder
                snapshot.operations.pending.removeAll()
            }
            """,
        rejecting: [
            "has no member 'store'", "has no member 'capture'", "has no member 'authorized'",
            "has no member 'reserveDecision'", "has no member 'retire'", "has no member 'retireBuilder'",
            "'operations' is a 'let' constant",
        ]
    )
    try trial.finish(.passed)
}


@Test func imageReceiptRequiresCatalogDelivery() throws {
    let trial = try Evidence.Trial(["compiler/imageDelivery"])
    let header = """
        import Foundation
        import Domain
        @_spi(Orchestration) import Lifecycle
        @testable import Orchestrator
        func deliver(_ store: any LifecycleStorage, _ id: UUID, _ owner: ImageCompletion,
                     _ job: consuming PendingImageRemoval, _ delivery: ImageDelivery,
                     _ home: PreparedHome, _ catalog: any ImageService, _ launches: LaunchScope,
                     _ issuer: RemovalIssuer) async throws {
            guard let request = try store.pendingRequest(id) else { return }
        """
    try checkCompilation(
        header + """

                _ = try store.imageRemovals(project: request.project)
                _ = delivery.completion(for: id, issuer: issuer)
                _ = try await owner.remove(for: id)
            }
            """
    )
    try checkCompilation(
        header + """

                let journal = try store.imageRemovals(project: request.project)
                _ = try journal.authorized(by: request)
                _ = ImageRemovalAdmission(request)
                _ = try ImageRemovalConfirmation(request, removed: [])
                _ = ImageDelivery(home: home, catalog: catalog, launches: launches)
                _ = ImageCompletion(delivery: delivery, request: id, issuer: issuer)
                _ = job.acknowledge
                try job.finish()
            }
            """,
        rejecting: [
            "expected argument type 'ImageRemovalAdmission'",
            "'ImageDelivery' initializer is inaccessible",
            "'ImageCompletion' initializer is inaccessible",
            "'ImageRemovalAdmission' initializer is inaccessible",
            "'ImageRemovalConfirmation' initializer is inaccessible",
            "'acknowledge' is inaccessible",
            "has no member 'finish'",
        ]
    )
    try trial.finish(.passed)
}


extension LifecycleRegressionTests {
    @Test func retiredTicketCannotAdvertiseARestart() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/retiredTicket"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let disk = try #require(await member.containerID)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await waitFor("policy reservation") { await member.restartDeadline != nil }
        clock.advance(by: .seconds(1))
        let ticket = try #require(await member.reviewDeadlines(for: disk))
        try #require(await member.status.restartPending)
        try #require(await member.pendingWork.policyExit != nil)
        await member.retireRetry(ticket)
        try #require(await !member.status.restartPending)
        #expect(await member.pendingWork.policyExit == nil)
        let report = try await send(.health, to: daemon)
        #expect(!report.stdout.contains("restarting (exit"), "\(report.stdout)")
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [1, 2])
    func logRecoveryUsesTheOriginalOwnerOnlyOnce(_ count: Int) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/logs/\(count)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let names = Array(["app", "worker"].prefix(count))
        let specs = Dictionary(uniqueKeysWithValues: names.map { ($0, fixture.offline) })
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
        try await send(.project(.up, specs, []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let files = try names.map { try ContainerFiles(home: home, project: "demo", service: $0) }
        for file in files {
            let record = try #require(try file.load())
            try file.checkpointLogs(record)
        }
        let status = try await send(.health, to: daemon)
        #expect(status.stdout.contains("pending operations \(count),"), "\(status.stdout)")
        for file in files {
            let id = try #require(try file.load()?.id)
            #expect(status.stdout.contains(id.description))
        }
        try #require(try ServiceHome(home).hasPendingWork())
        let first = try #require(files.first)
        let key = try LogCheckpoint.key(#require(try first.load()?.id))
        let original = try first.db.update { rows in
            let data = try #require(try rows.data(key))
            try rows.write(key, nil)
            return data
        }
        let damaged = try await send(.health, to: daemon)
        #expect(damaged.stdout.contains("pending operations \(count),"), "\(damaged.stdout)")
        #expect(damaged.stdout.contains(key.name))
        #expect(damaged.stdout.contains("Unverified log"))
        #expect(try ServiceHome(home).hasPendingWork())
        try first.db.update { try $0.write(key, original) }
        for file in files { try file.resumeLogRollback() }
        let complete = try await send(.health, to: daemon)
        try #require(complete.stdout.contains("pending operations 0,"), "\(complete.stdout)")
        try #require(try !ServiceHome(home).hasPendingWork())
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func mixedFailureUsesCurrentTargetOutcomes(supersede: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/inventory/mixed/\(supersede)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let client = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["db": fixture.offline, "app": client, "b": fixture.offline]
        try await send(.project(.up, specs, []), to: daemon)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let database = try await daemon.workspace("demo").existing("db")
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.pauseBeforeStop {
            await db.exit(0)
            try await self.waitFor("db exit") { await database.state == .exited }
        }
        await runtime.pauseNextLaunch(service: "b")
        let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app", "b"]))) }
        do {
            try await runtime.waitForLaunch()
            try await waitFor("app released before b") {
                let wait = await daemon.hostRetries.entries[fixture.owner]?.waitingFor
                let busy = await daemon.isBusy(.observing(fixture.owner))
                return !busy && wait == [database.owner]
            }
            if supersede { try await send(.project(.stop, nil, ["app"]), to: daemon) }
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.rejectLaunch(true)
        await runtime.resumeLaunch()
        let result = await restart.value
        let id = try #require(result.operationID)
        let store = LocalStorage(home: home)
        let saved = try #require(try store.result(id))
        try #require(saved.outcomes["app"] == (supersede ? .superseded : .pending))
        try #require(saved.outcomes["b"] == .failed)
        #expect(result.code == 1)
        #expect(result.stderr.contains("app pending:") == !supersede, "\(result)")
        #expect(result.stderr.contains("Injected start failure"), "\(result)")
        if !supersede { try await send(.project(.stop, nil, ["app"]), to: daemon) }
        let terminal = await daemon.observeResult(id)
        #expect(!terminal.stderr.contains("Waiting for db"), "\(terminal)")
        #expect(terminal.stderr.contains("Injected start failure"), "\(terminal)")
        #expect(terminal.code == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func onlyTheSupersededWaitIsRemoved() async throws {
        let trial = try Evidence.Trial(["boundary/executed/inventory/partialSupersession"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let client = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["db": fixture.offline, "app": client, "worker": client]
        try await send(.project(.up, specs, []), to: daemon)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let database = try await daemon.workspace("demo").existing("db")
        for service in ["app", "worker"] {
            let guest = try #require(await runtime.guests[Owner(project: "demo", service: service)])
            await guest.pauseBeforeStop {
                await db.exit(0)
                try await self.waitFor("database exit") { await database.state == .exited }
            }
        }
        let reply = await daemon.handle(fixture.request(.project(.restart, nil, ["app", "worker"])))
        let id = try #require(reply.operationID)
        try #require(
            reply.code == 2 && reply.stderr.contains("app pending:")
                && reply.stderr.contains("worker pending:"),
            "\(reply)"
        )
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let partial = await daemon.observeResult(id)
        #expect(!partial.stderr.contains("app pending:"))
        #expect(partial.stderr.contains("worker pending: Waiting for db"), "\(partial)")
        try #require(
            try LocalStorage(home: home).result(id)?.outcomes == ["app": .superseded, "worker": .pending]
        )
        try await send(.project(.stop, nil, ["worker"]), to: daemon)
        let complete = await daemon.observeResult(id)
        try #require(complete.code == 1 && !complete.stderr.contains("Waiting for db"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
