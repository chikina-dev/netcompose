import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: [
        "deadline", "incarnation", "project", "action", "receipt", "attempt", "generationProject",
        "generationReason", "generationSource",
    ])
    func terminalResultRequiresTheOriginalIdentity(_ field: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/terminal/\(field)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let output = await daemon.handle(request(.project(.up, ["app": offline], [])))
        let id = try #require(output.operationID)
        try #require(output.code == 0)
        try #require(await daemon.observeResult(id).code == 0)

        try Database(home: home).update { rows in
            let sql: String
            switch field {
            case "receipt":
                // Even an older schema accepting the wrong kind must fail on read.
                try rows.execute("PRAGMA ignore_check_constraints=ON")
                sql = "UPDATE request_receipts SET kind='released',attempt=NULL WHERE request=?"
            case "generationProject", "generationReason", "generationSource":
                let mutation: String
                switch field {
                case "generationProject": mutation = "project_id='changed'"
                case "generationReason": mutation = "reason='policy'"
                default: mutation = "source='changed'"
                }
                sql = """
                    UPDATE launch_deliveries SET \(mutation) WHERE attempt IN
                    (SELECT attempt FROM request_receipts WHERE request=?)
                    """
            case "attempt": sql = "UPDATE request_receipts SET attempt='different' WHERE request=?"
            case "deadline": sql = "UPDATE requests SET deadline=deadline+1 WHERE id=?"
            case "project", "action", "incarnation": sql = "UPDATE requests SET \(field)='changed' WHERE id=?"
            default: throw Problem("Unknown mutation")
            }
            try #require(try rows.change(sql, [id.uuidString]) == 1)
        }
        try #require(await daemon.observeResult(id).code == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func unfinishedResultOutlivesTheLastParticipant() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/emptyPending"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
        let database = Database(home: home)
        try database.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_result BEFORE INSERT ON records
                WHEN NEW.namespace='operation-results' BEGIN SELECT RAISE(ABORT,'unavailable'); END
                """
            )
        }

        let output = await daemon.handle(request(.project(.stop, nil, ["absent"])))
        let id = try #require(output.operationID)
        try #require(output.code == 2)
        let health = await daemon.handle(request(.health))
        try #require(health.stdout.contains(id.uuidString))
        try #require(health.stdout.contains("pending operations 1,"))
        try #require(try ServiceHome(home).hasPendingWork())

        try database.update { try $0.execute("DROP TRIGGER reject_result") }
        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        try #require(await daemon.observeResult(id).code == 0)
        try #require(try !ServiceHome(home).hasPendingWork())
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func projectedOutcomeCannotPromoteALegacyReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/unverifiedReceipt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
        let database = Database(home: home)
        try database.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER stale_receipt AFTER INSERT ON request_receipts
                WHEN NEW.kind='published' BEGIN
                    UPDATE request_receipts SET kind='legacy',attempt=NULL
                    WHERE request=NEW.request AND service=NEW.service;
                END
                """
            )
        }
        let output = await daemon.handle(request(.project(.up, ["app": offline], [])))
        let id = try #require(output.operationID)
        try #require(output.code != 0)
        try #require(await daemon.observeResult(id).code != 0)
        try database.read { rows in
            try #require(
                try rows.select("SELECT terminal FROM requests WHERE id=?", [id.uuidString]) == [["0"]]
            )
        }
        try? await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func failedDependentRetainsItsProvider() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/reverseStopFailure"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let web = Spec(image: image, command: ["run"], dependsOn: ["db"])
        let specs = ["db": offline, "web": web, "b": offline]
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: specs, selected: [])
        let guests = await runtime.guests
        let dependent = try #require(guests[Owner(project: "demo", service: "web")])
        let provider = try #require(guests[Owner(project: "demo", service: "db")])
        await dependent.rejectStop(true)

        let result = await daemon.handle(request(.project(.restart, nil, [])))
        try #require(result.code == 1)
        try #require(await provider.code == nil)
        try #require(await runtime.launchOwners.dropFirst(3).map(\.service) == ["b"])
        let id = try #require(result.operationID)
        let outcome = try #require(try LocalStorage(home: home).result(id))
        try #require(outcome.outcomes == ["web": .failed, "db": .failed, "b": .achieved])
        await dependent.rejectStop(false)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.start, .restart])
    func finishedPeerReleasesOnlyItsOwnDependencies(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/peerDependency/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        let dependent = Spec(image: image, command: ["run"], dependsOn: ["x"])
        _ = try await project.run(.up, specs: ["a": dependent, "b": offline, "x": offline], selected: [])
        _ = try await project.run(.stop, selected: action == .start ? ["a", "b"] : ["b"])
        let files = try ContainerFiles(home: home, project: "demo", service: "b")
        let disk = try FileHandle(forUpdating: files.directory.appendingPathComponent("rootfs.ext4"))
        defer { try? disk.close() }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        let held = fcntl(disk.fileDescriptor, F_OFD_SETLK, &lock)
        try #require(held == 0)

        let command = request(.project(action, nil, ["a", "b"]))
        let pending = Task { await daemon.handle(command) }
        try await LifecycleRegressionTests().waitFor("a published") {
            let gates = await runtime.gates
            return gates.count == 4 && gates[3].isPublished
        }
        let removed = await daemon.handle(request(.project(.down, nil, ["x"])))
        try #require(removed.code == 0)
        try #require(await runtime.launchRequests == 4)
        try disk.close()
        let result = await pending.value
        try #require(result.code == 0)
        try #require(await runtime.launchOwners.dropFirst(3).map(\.service) == ["a", "b"])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func retiredWorkRemainsVisibleWithoutParticipants() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/retiredWork"])
        let fixture = RetirementJournalTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let catalog = try await makeCatalog(in: fixture.home)
        let daemon = Daemon(home: fixture.home, runtime: runtime, catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: fixture.home))
        let db = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let service = ServiceHome(fixture.home)
        let notice = TransactionID()
        let peer = try await runtime.networks.perform(.inspect).instance
        try db.db.update { try $0.queueAcknowledgement(notice, peer: peer) }

        func verify(_ id: String) async throws {
            let report = await daemon.handle(request(.health))
            try #require(report.stdout.contains(id))
            try #require(report.stdout.contains("pending operations 1,"))
            try #require(try service.hasPendingWork())
        }
        try await verify(notice.description)
        for key in await daemon.discoverWork(.durable) {
            if case .networkNotice = key { _ = await daemon.review(key) }
        }
        try #require(try !service.hasPendingWork())
        let retired = try await fixture.retire(db, using: runtime)
        try await verify(retired.id.description)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func independentUpWaitsOnlyAtPublication() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/concurrentUp"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        await runtime.pauseNextLaunch(service: "a")
        let launch = Task { await daemon.handle(request(.project(.up, ["a": offline, "b": offline], []))) }
        do {
            try await runtime.waitForLaunch()
            let b = Owner(project: "demo", service: "b")
            try await LifecycleRegressionTests().waitFor("independent VM") { await runtime.guests[b] != nil }
            let gates = await runtime.gates
            try #require(gates.count == 2 && gates.allSatisfy { !$0.isPublished })
            try #require(gates[0].batch === gates[1].batch)
        } catch {
            await runtime.resumeLaunch()
            _ = await launch.value
            throw error
        }
        await runtime.resumeLaunch()
        try #require(await launch.value.code == 0)
        try #require(await runtime.launchOwners.map(\.service).sorted() == ["a", "b"])
        try #require(await runtime.gates.allSatisfy(\.isPublished))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: ["missingDeadline", "missingAttempt", "changedAttempt"])
    func lostHostDeadlineDoesNotPermitAnotherAcquisition(_ damage: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/allocation/\(damage)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let old = try await setup(runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()

        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        await peer.denyReservations(true)
        let first = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await first.restore(StartupCleanup.run(in: home))
        await first.beginShutdown()
        let count = await peer.allocations
        try #require(count == 1)
        try file.db.update { rows in
            var record = try #require(try rows.get(file.index))
            try #require(record.allocationAttempts?.started == 1)
            try #require(record.allocationAttempts?.retryAt == clock.wallNow.addingTimeInterval(90))
            if damage != "missingDeadline" {
                let sql =
                    damage == "missingAttempt"
                    ? "DELETE FROM host_attempts WHERE container_id=?"
                    : "UPDATE host_attempts SET attempt='replaced' WHERE container_id=?"
                try #require(try rows.change(sql, [record.id.description]) == 1)
                return
            }
            record.allocationAttempts?.retryAt = nil
            try #require(throws: Problem.self) { try rows.put(file.index, record) }
            try rows.write(file.index, JSONEncoder().encode(record))
        }

        await peer.denyReservations(false)
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try #require(await peer.allocations == count)
        try #require(await runtime.launchRequests == 1)
        try #require(throws: Problem.self) { try file.load() }
        try await next.shutdown()
        try trial.finish(.passed)
    }
}

extension RetirementJournalTests {
    @Test func missingLogManifestPreservesUnownedFile() async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/missingLogManifest"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await retire(files, using: FakeRuntime())
        let trash = files.root.appendingPathComponent(".deleting-\(receipt.id)")
        let extra = trash.appendingPathComponent("stdout.log")
        let note = Data("another writer".utf8)
        try note.write(to: extra, options: .atomic)
        let ledger = RetirementJournal(home: home)
        try #require(try ledger.observe(receipt) == .conflict)
        try files.db.update { rows in
            let bytes = try #require(try rows.data(receipt.key))
            var value = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            try #require(value.removeValue(forKey: "logs") != nil)
            try rows.write(receipt.key, JSONSerialization.data(withJSONObject: value))
        }
        try #require(throws: (any Error).self) { try ledger.reclaim(receipt.resourceKey, automatic: true) }
        try #require(try Data(contentsOf: extra) == note)
        try #require(try !ledger.inventory().damaged.isEmpty)
        try trial.finish(.passed)
    }
}

private actor AbandonedPrepare: NetworkService {
    private let network = FakeRuntime().networks
    private(set) var attempts = 0
    private var available = false

    private var cut: String?
    func interruptClaim(_ timing: String) { cut = timing }
    func repair() { available = true }
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .claimAbort = command, let cut {
            self.cut = nil
            if cut == "after" { _ = try await network.perform(command) }
            throw Problem("Claim interrupted")
        }
        if case .abort = command {
            attempts += 1
            if !available { throw Problem("abort unavailable") }
        }
        return try await network.perform(command)
    }
}

extension RecoveryContractTests {
    @Test(arguments: ["before", "after"])
    func abandonedClaimResumesWithoutReset(_ cut: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/claimAbort/\(cut)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AbandonedPrepare()
        let clock = ManualClock(deliverAlarms: false)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        _ = try await peer.perform(.prepare(change))
        await peer.interruptClaim(cut)
        await peer.repair()

        func review() async throws {
            try await Reconciler.reconcile(
                project: "demo",
                snapshot: peer.perform(.inspect),
                storage: files,
                networks: peer,
                automatic: true,
                clock: clock
            )
        }

        await #expect(throws: (any Error).self) { try await review() }
        let claim = try #require(try files.remoteAbort(change.id))
        let state = try await peer.perform(.inspect)
        try #require(state.preparations[change.id]?.claim == (cut == "after" ? claim.claim : nil))
        await #expect(throws: NetworkRetryDeferred.self) { try await review() }
        try #require(await peer.attempts == 0)
        clock.advance(by: .seconds(1))
        try await review()
        try #require(await peer.attempts == 1)
        try #require(try files.pendingAbort() == nil)
        try #require(try files.acknowledgementInventory().pending.map(\.transaction) == [change.id])
        try trial.finish(.passed)
    }

    @Test func abandonedPrepareRequiresPersistentReservation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/abandonedPrepare"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = AbandonedPrepare()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime, clock: clock)
        let request = NetworkChange(project: "demo", requests: [owner: connected.networks])
        _ = try await peer.perform(.prepare(request))
        await first.beginShutdown()

        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let target = ReconciliationTarget.transaction("demo", request.id)
        for cycle in 1...5 {
            let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
            try await next.restore(StartupCleanup.run(in: home))
            try #require(try file.pendingAbort() == request.id)
            try #require(await next.discoverWork(.durable).contains(target))
            _ = await next.review(target)
            try #require(await peer.attempts == 1)
            if cycle < 5 {
                await next.beginShutdown()
            } else {
                await peer.repair()
                clock.advance(by: .seconds(1))
                _ = await next.review(target)
                try #require(await peer.attempts == 2)
                try #require(try file.pendingAbort() == nil)
                try #require(try await peer.perform(.inspect).transactions.isEmpty)
                for key in await next.discoverWork(.durable) {
                    if case .networkNotice = key { _ = await next.review(key) }
                }
                try #require(try await peer.perform(.inspect).receipts[request.id] == nil)
                try await next.shutdown()
            }
        }
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func missingCleanupWindowNeverStartsANewBudget(exhausted: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/lostWindow/\(exhausted)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try NetworkReservationStore(files).save(NetworkReservations([:], unattached: [lan]))
        try NetworkReservationStore.clear(in: home, project: "demo")
        let release = try #require(try files.pendingRelease())
        let subnet = try #require(lan.subnet)
        _ = try await runtime.networks.perform(.declare("demo", [subnet]))
        try files.reserveRelease(release, under: NetworkDispatch(automatic: false, clock: clock))
        if exhausted {
            for delay in [1, 3, 10] {
                clock.advance(by: .seconds(delay))
                try files.reserveRelease(release, under: NetworkDispatch(automatic: true, clock: clock))
            }
            let status = await daemon.handle(request(.health))
            try #require(status.stdout.contains(release.id.description))
            try #require(status.stdout.contains("retries exhausted"))
        }
        try files.db.update { try $0.write(files.cleanupAttempts(.subnets), nil) }
        _ = await daemon.review(.retiredNetwork("demo", release))
        try #require(try files.pendingRelease() == release)
        try #require(await runtime.networks.reservedSubnets() == [subnet])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingAbortWindowRetainsThePeer() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/lostAbortWindow"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let change = NetworkChange(project: "demo", requests: [:], subnets: [try #require(lan.subnet)])
        let proposal = try file.begin(change, deleting: [:], declaration: nil)
        _ = try await runtime.networks.perform(.prepare(proposal))
        try file.deferAbort(change.id)
        try file.reserveDecision(
            DecisionAttempt(
                id: change.id,
                subject: .abort,
                dispatch: NetworkDispatch(automatic: false, clock: clock)
            )
        )
        try file.db.update { try $0.write(file.cleanupAttempts(.abort), nil) }
        try await #require(throws: (any Error).self) {
            _ = try await Reconciler.reconcile(
                project: "demo",
                snapshot: runtime.networks.perform(.inspect),
                storage: file,
                networks: runtime.networks,
                automatic: true,
                clock: clock
            )
        }
        try #require(try await runtime.networks.perform(.inspect).transactions[change.id] == "demo")
        try trial.finish(.passed)
    }

}

struct WriterProbe: CandidateWork {
    var inspect: @Sendable (CandidateWriter) throws -> Void = { _ in }
    private(set) var registration: CandidateWriter?
    private(set) var observed = false

    mutating func register(_ writer: CandidateWriter) { registration = writer }

    func nextProposal() -> ResourceKey? { observed ? nil : registration?.key }

    mutating func apply(_ proposal: ResourceKey) throws {
        guard let registration, registration.key == proposal else { throw Problem("Not registered") }
        observed = try registration.withRegistration { true }
        try inspect(registration)
    }

    func resolve() throws -> CandidateWriter {
        guard let registration, observed else { throw Problem("Missing writer") }
        return registration
    }
}

@Test func writerCannotOutliveItsDelivery() async throws {
    let trial = try Evidence.Trial(["boundary/executed/admission/writerLifetime"])
    let queue = ResourceQueue()
    let tx = TransactionID()
    let key = ResourceKey.network(tx)
    let delivery = CandidateDeliveryPermit(
        assignment: try CandidateAssignment(queue: queue, work: []),
        transaction: tx,
        launches: [:]
    )
    func register() async throws -> CandidateWriter {
        let group = try await queue.submitCandidates(
            [(key, WriterProbe())],
            using: delivery,
            cancellation: CancellationFence()
        )
        let receipt = try #require(group.first)
        return try await receipt.value()
    }
    let first = try await register()
    let second = try await register()
    try #require(first !== second && first.key == second.key)
    for old in [first, second] {
        try #require(throws: Problem.self) { try old.withRegistration { true } }
    }
    try trial.finish(.passed)
}

@Test func clientCannotReachExecutionOrIssueAReservation() throws {
    let trial = try Evidence.Trial(["compiler/actualEndpoint"])
    let header = """
        import Domain
        import Foundation
        @_spi(Orchestration) import Lifecycle
        @testable import Orchestrator
        func inspect(_ client: CommandEndpoint, _ request: any CommandInput, _ id: UUID, _ grant: RetryOverride) async throws {
        """
    try checkCompilation(
        header + """

                _ = await client.submit(request, nil)
                _ = await client.result(id)
            }
            """
    )
    try checkCompilation(
        header + """

                _ = client.runtime
                _ = client.catalog
                _ = client.store
                _ = client.resumeRetirements
                _ = client.launches
                _ = NetworkDispatch(automatic: false, clock: ContinuousClock())
                _ = NetworkDispatch(grant, clock: ContinuousClock())
            }
            """,
        rejecting: [
            "has no member 'runtime'", "has no member 'catalog'", "has no member 'store'",
            "has no member 'resumeRetirements'", "has no member 'launches'",
            "no exact matches in call to initializer",
            "'NetworkDispatch' initializer is inaccessible",
        ]
    )
    try trial.finish(.passed)
}


@Test func networkReviewHasOnlyItsOwnWriter() throws {
    let trial = try Evidence.Trial(["compiler/networkReviewAuthority"])
    let header = """
        import Domain
        import NetworkAPI
        @_spi(Orchestration) import Lifecycle
        @testable import Orchestrator
        func inspect(_ work: DeclarationRelease, _ journal: any NetworkDecisionJournal,
                     _ intake: RequestIntake, _ target: TransactionID) async throws {
        """
    try checkCompilation(
        header + """
                _ = try journal.pendingAbort()
                _ = try journal.committed(target)
                _ = try work.driver.pending()
                _ = intake.command
            }
            """
    )
    try checkCompilation(
        header + """
                _ = journal.publish
                _ = journal.beginWithdrawal
                _ = journal.record
                _ = work.driver.reserveDecision
                _ = work.driver.networks
                _ = work.driver.clock
                _ = work.driver.budget
                _ = NetworkReviewDriver(networks: work.driver.networks, automatic: false, clock: ContinuousClock())
                _ = intake.runtime
                _ = intake.store
            }
            """,
        rejecting: [
            "has no member 'publish'", "has no member 'beginWithdrawal'", "has no member 'record'",
            "has no member 'reserveDecision'", "'networks' is inaccessible", "'clock' is inaccessible",
            "'budget' is inaccessible", "'NetworkReviewDriver' initializer is inaccessible",
            "has no member 'runtime'", "has no member 'store'",
        ]
    )
    try trial.finish(.passed)
}


@Test func candidateDispatchRequiresItsRegisteredWriter() throws {
    let trial = try Evidence.Trial(["compiler/candidateLaunch"])
    let header = """
        import Domain
        import NetworkAPI
        @_spi(Orchestration) import Lifecycle
        func check(_ controller: Controller, _ work: Work, _ writer: CandidateWriter, _ lease: Lease) async throws {
        """
    try checkCompilation(
        header + """

                _ = try await controller.observeAttachment(writer, using: work.permit)
                try await controller.dispatchMember(writer, attachment: lease, using: work.permit)
            }
            """
    )
    try checkCompilation(
        header + """

                try await controller.dispatchMember(work, attachment: lease, using: work.permit)
                _ = try await controller.observeAttachment(work, using: work.permit)
                _ = CandidateLaunch(work)
                _ = CandidateWriter(writer.key, generation: controller.identity)
            }
            """,
        rejecting: [
            "cannot convert value of type 'Work' to expected argument type 'CandidateWriter'",
            "cannot find 'CandidateLaunch' in scope", "'CandidateWriter' initializer is inaccessible",
        ]
    )
    try trial.finish(.passed)
}


extension RecoveryContractTests {
    /// Deliberately admit invalid row combinations to the reader. DDL alone
    /// cannot be the oracle for a database created by a different build.
    @Test func achievementNeedsTheRightActionAndRole() throws {
        let trial = try Evidence.Trial(["boundary/constructed/operation/receiptMatrix"])
        defer { try? FileManager.default.removeItem(at: home) }
        let allowed: [Action: Set<String>] = [
            .up: ["create/published", "launch/published", "preserve/preserved"],
            .start: ["launch/published", "preserve/preserved"],
            .restart: ["launch/published", "replace/published"],
            .down: ["/vacant", "remove/removed", "remove/released"],
            .stop: ["/vacant", "stop/stopped", "withdraw/withdrawn"],
            .exec: [],
        ]
        try #require(Set(allowed.keys) == Set(Action.allCases))
        let roles = [
            "", "create", "launch", "preserve", "replace", "remove", "stop", "withdraw", "unfinished",
        ]
        let kinds = [
            "vacant", "published", "preserved", "removed", "released", "stopped", "withdrawn", "legacy",
        ]
        let request = UUID()
        let db = Database(home: home)
        try db.update { rows in
            try rows.execute("PRAGMA ignore_check_constraints=ON")
            try rows.change(
                """
                INSERT INTO requests(id,project,incarnation,action,deadline) VALUES(?,'demo','project','up',0)
                """,
                [request.uuidString]
            )
            try rows.execute(
                """
                INSERT INTO launch_deliveries(attempt,project_id,service,container_id,revision,candidate,reason,source,state)
                VALUES('attempt','project','app','disk',1,'tx','activation','tx','started');
                INSERT INTO request_members(request,service,outcome) SELECT id,'app','achieved' FROM requests;
                """
            )

            var accepted = 0
            for action in Action.allCases {
                try rows.change("UPDATE requests SET action=?", [action.rawValue])
                try rows.change(
                    "UPDATE launch_deliveries SET reason=?",
                    [action == .restart ? "restart" : "activation"]
                )
                for role in roles {
                    try rows.change(
                        """
                        UPDATE request_members SET demand=nullif(?1,''),
                            candidate=CASE WHEN ?1<>'' THEN 'tx' END,
                            original=CASE WHEN ?1 NOT IN ('','create','unfinished') THEN 'disk' END,
                            disk=CASE WHEN ?1<>'' THEN 'disk' END
                        """,
                        [role]
                    )
                    for kind in kinds {
                        try rows.execute("DELETE FROM request_receipts")
                        try rows.change(
                            """
                            INSERT INTO request_receipts(request,service,original,disk,candidate,demand,kind,attempt)
                            SELECT request,service,original,disk,candidate,demand,?1,
                                CASE WHEN ?1='published' THEN 'attempt' END FROM request_members
                            """,
                            [kind]
                        )
                        let expected = allowed[action]!.contains(role + "/" + kind)
                        let observed = try rows.hasMatchingReceipts(request)
                        try #require(observed == expected, "\(action)/\(role)/\(kind)")
                        if observed { accepted += 1 }
                    }
                }
            }
            try #require(accepted == 13)
        }
        try trial.finish(.passed)
    }
}
