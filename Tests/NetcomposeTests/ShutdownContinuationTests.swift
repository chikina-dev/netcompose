import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test func mixedUpVerifiesOnlyTheDisksItPublished() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/mixedUp"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let old = try await setup(runtime, clock: clock)
        let service = Spec(image: image, command: ["run"], restart: .always)
        try #require(await old.handle(request(.project(.up, ["app": service], []))).code == 0)
        try await old.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        for _ in 0..<3 { try handoff.beginAutomaticRecovery() }
        let next = try await setup(runtime, clock: clock)
        let up = await next.handle(request(.project(.up, ["app": service, "db": service], [])))
        try #require(up.code == 0, "\(up.stderr)")
        let id = try #require(up.operationID)
        let progress = try #require(try LocalStorage(home: home).progress(id))
        let expected = try ["app", "db"].map { name in
            let files = try ContainerFiles(home: home, project: "demo", service: name)
            return try #require(try files.load()?.id)
        }
        try #require(progress.terminalCode == 0 && progress.achieved == Set(expected))
        for _ in 0..<3 {
            for key in await next.discoverWork(.durable) { _ = await next.review(key) }
            try await next.waitForHostIdle()
        }
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 3)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func explicitRecoveryDoesNotRestoreUnselectedPolicyOwners() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/explicitSubset"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let seeded = await old.handle(request(.project(.up, ["app": spec, "db": spec], [])))
        try #require(seeded.code == 0)
        try await old.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.guests)
        for _ in 0..<3 { try handoff.beginAutomaticRecovery() }
        let original = try #require(try handoff.current())
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        let first = await next.handle(request(.project(.start, nil, ["app"])))
        try #require(first.code == 0, "\(first.stderr)")
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try await next.waitForHostIdle()
        try #require(try handoff.current() == original)
        try #require(await runtime.launchRequests == 3)
        try #require(await runtime.launchOwners.last == owner)
        let second = await next.handle(request(.project(.start, nil, ["db"])))
        try #require(second.code == 0, "\(second.stderr)")
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try await next.waitForHostIdle()
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 4)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    enum VerificationOwner: String, CaseIterable { case explicit, lastAttempt, replaced }

    @Test(arguments: [false, true], VerificationOwner.allCases)
    func exhaustedShutdownAcceptsRetirementOfVacantProject(
        delayed: Bool,
        source: VerificationOwner
    ) async throws {
        let name =
            source == .explicit
            ? (delayed ? "emptyShutdownDelayed" : "emptyShutdown")
            : "emptyShutdown/\(source.rawValue)/\(delayed)"
        let trial = try Evidence.Trial(["boundary/executed/continuity/\(name)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SettlementNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = ProjectSpec(name: owner.project, services: ["app": offline], unattachedNetworks: [lan])
        let up = await first.handle(request(.up(spec, selected: [], build: false)))
        try #require(up.code == 0)
        let partial = await first.handle(request(.project(.down, nil, ["app"])))
        try #require(partial.code == 0)
        let file = try ContainerFiles(home: home, project: owner.project, service: "app")
        let project = try #require(try file.projectIdentity())
        try await first.shutdown()

        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<(source == .lastAttempt ? 2 : 3) { try journal.beginAutomaticRecovery() }
        if source == .lastAttempt {
            try file.db.update {
                try $0.execute(
                    """
                    CREATE TRIGGER fail_confirmation BEFORE INSERT ON records
                    WHEN NEW.namespace='daemon' AND NEW.key='shutdown'
                         AND json_extract(CAST(NEW.value AS TEXT),'$.verified')=1
                    BEGIN SELECT RAISE(ABORT,'interrupted verification'); END
                    """
                )
            }
        }
        let clock = ManualClock(deliverAlarms: false)
        var next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        if source == .lastAttempt {
            try #require(await next.startupAuthority?.attempt == 3)
            try file.db.update { try $0.execute("DROP TRIGGER fail_confirmation") }
        }
        try #require(try journal.current()?.target.identities?[owner.project] == project)
        if delayed { await peer.loseRelease() }
        let down = await next.handle(request(.project(.down, nil, [])))
        let id = try #require(down.operationID)
        let store = LocalStorage(home: home)
        if source == .replaced {
            next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
            let inventory = try StartupCleanup.run(in: home)
            try #require((inventory[owner.project] != nil) == delayed)
            try await next.restore(inventory)
            try #require(await next.isolation[owner.project] == nil)
            let marker = try #require(try journal.current())
            try #require(marker.target.retiredOwner(of: owner.project) == project)
            try #require(marker.target.attempt == 3)
        }
        if delayed {
            try #require(down.code == 2)
            try #require(try store.pendingRequest(id)?.targets.isEmpty == true)
            try #require(try journal.current() != nil)
            let release = try #require(try file.pendingRelease())
            clock.advance(by: .seconds(2))
            _ = await next.review(.retiredNetwork(owner.project, release))
        } else {
            try #require(down.code == 0, "\(down.stderr)")
        }
        try #require(try store.result(id)?.code == 0)
        try #require(try file.projectIdentity() == nil)
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        if source != .explicit {
            for key in await next.discoverWork(.memory) { _ = await next.review(key) }
        }
        try await next.waitForHostIdle()
        try #require(try journal.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    enum Departure: String, CaseIterable, Sendable {
        case crash, firstShutdown, repeatedShutdown, exhaustedAfterRemoval
    }

    @Test(arguments: Departure.allCases)
    func retiredDeclarationNeverQuarantinesAVacantName(_ departure: Departure) async throws {
        let rule = "boundary/executed/continuity/retiredName/\(departure.rawValue)"
        let trial = try Evidence.Trial([rule])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SettlementNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = ProjectSpec(name: owner.project, services: ["app": offline], unattachedNetworks: [lan])
        let up = await first.handle(request(.up(spec, selected: [], build: false)))
        try #require(up.code == 0)
        let partial = await first.handle(request(.project(.down, nil, ["app"])))
        try #require(partial.code == 0)
        let file = try ContainerFiles(home: home, project: owner.project, service: "app")
        let project = try #require(try file.projectIdentity())
        try await first.shutdown()
        let journal = ShutdownHandoff(home: home)
        if departure == .repeatedShutdown {
            try journal.record(.network)
            for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        }
        let clock = ManualClock(deliverAlarms: false)
        let catalog = await first.catalog
        let current = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await current.restore(StartupCleanup.run(in: home))
        await peer.loseRelease()
        let down = await current.handle(request(.project(.down, nil, [])))
        try #require(down.code == 2)
        let id = try #require(down.operationID)
        let release = try #require(try file.pendingRelease())
        try #require(release.owner == project)
        if departure != .crash { try journal.record(.network) }
        if departure == .exhaustedAfterRemoval {
            for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        }
        if departure == .repeatedShutdown || departure == .exhaustedAfterRemoval {
            let entry = try #require(try journal.current())
            try #require(entry.target.retiredOwner(of: owner.project) == project)
            try #require(entry.target.attempt == 3)
        }
        clock.advance(by: .seconds(2))
        await peer.loseRelease()
        let next = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        let key = ReconciliationTarget.retiredNetwork(owner.project, release)
        _ = await next.review(key)
        try #require(try file.pendingRelease() == release)
        try #require(try LocalStorage(home: home).result(id)?.code == 2)
        try #require(await next.isolated[owner.project] == nil)
        clock.advance(by: .seconds(3))
        _ = await next.review(key)
        for scope in [InventoryScan.durable, .memory] {
            for target in await next.discoverWork(scope) { _ = await next.review(target) }
        }
        try await next.waitForHostIdle()
        try #require(try LocalStorage(home: home).result(id)?.code == 0)
        try #require(try file.pendingRelease() == nil)
        try #require(try journal.current() == nil)
        try #require(await next.isolated[owner.project] == nil)
        try #require(await runtime.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.start, .restart])
    func explicitCommandChecksTheCurrentGenerationAfterRetirement(_ action: Action) async throws {
        let rule = "boundary/executed/continuity/newGeneration/\(action.rawValue)"
        let trial = try Evidence.Trial([rule])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let first = try await setup(runtime, clock: clock)
        let catalog = await first.catalog
        for name in ["demo", "other"] {
            let input = Request(project: name, service: "", command: .project(.up, ["app": spec], []))
            try #require(await first.handle(input).code == 0)
        }
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let original = try #require(try file.projectIdentity())
        try await first.shutdown()
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }

        let old = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await old.restore(StartupCleanup.run(in: home))
        try #require(await old.handle(request(.project(.down, nil, []))).code == 0)
        try #require(await old.handle(request(.project(.up, ["app": spec], []))).code == 0)
        let replacement = try #require(try file.projectIdentity())
        try #require(replacement != original)
        try await old.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        let before = await runtime.launchRequests
        let result = await next.handle(request(.project(action, nil, ["app"])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await runtime.launchRequests == before + 1)
        let pending = try #require(try journal.current())
        try #require(pending.target.retiredOwner(of: "demo") == original)
        try #require(pending.target.outstanding == ["other"] && pending.target.attempt == 3)
        try #require(try file.projectIdentity() == replacement)
        let other = Request(project: "other", service: "", command: .project(.start, nil, ["app"]))
        try #require(await next.handle(other).code == 0)
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try await next.waitForHostIdle()
        try #require(try journal.current() == nil)
        try #require(await runtime.launchRequests == before + 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func exhaustedShutdownAllowsTargetedStart(lostResult: Bool) async throws {
        let route = lostResult ? "delayedShutdownResult" : "exhaustedShutdownStart"
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/\(route)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        let up = await first.handle(request(.project(.up, ["app": spec], [])))
        try #require(up.code == 0, "\(up.stderr)")
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let project = try #require(try files.projectIdentity())
        let container = try #require(try files.load()?.id)
        try await first.shutdown()

        // Model three successive process losses after reserving the automatic attempt.
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        let exhausted = try #require(try journal.current())
        try #require(exhausted.target.attempt == 3)
        try #require(exhausted.target.identities == [owner.project: project])
        let resets = await peer.resets
        let clock = ManualClock(deliverAlarms: false)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        let report = await next.handle(request(.health))
        try #require(report.stdout.contains("Pending shutdown"))
        try #require(report.stdout.contains("Automatic retries exhausted"))
        try #require(try journal.current() == exhausted)
        try #require(await runtime.launchOwners == [owner])
        try #require(await peer.resets == resets)

        let rejected = await next.handle(request(.project(.start, nil, ["app", "unknown"])))
        try #require(rejected.code != 0 && rejected.operationID == nil)
        try #require(try journal.current() == exhausted)
        try #require(await runtime.launchOwners == [owner])
        try #require(await peer.resets == resets)

        if lostResult {
            try files.db.update { rows in
                try rows.execute(
                    """
                    CREATE TRIGGER reject_result BEFORE INSERT ON records
                    WHEN NEW.namespace='operation-results' BEGIN SELECT RAISE(ABORT,'unavailable'); END
                    """
                )
            }
        }
        let start = await next.handle(request(.project(.start, nil, ["app"])))
        try #require(start.code == (lostResult ? 2 : 0), "\(start.stderr)")
        let id = try #require(start.operationID)
        if lostResult {
            try #require(try journal.current() == exhausted)
            try files.db.update { try $0.execute("DROP TRIGGER reject_result") }
            for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        }
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .achieved])
        try #require(try files.projectIdentity() == project)
        try #require(try files.load()?.id == container)
        try #require(try await next.workspace(owner.project).existing(owner.service).state == .running)
        let snapshot = try await peer.perform(.inspect)
        let binding = try #require(snapshot.bindings[owner])
        try #require(snapshot.isActive(binding))

        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try await next.waitForHostIdle()
        try #require(try ShutdownHandoff(home: home).current() == nil)
        try #require(await runtime.launchOwners == [owner, owner])
        try #require(await peer.resets == resets + 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


private actor EmptyHomePeer: NetworkService {
    let manager = FakeRuntime().networks
    private(set) var handoffs = 0
    private(set) var blocked = 0
    private var retiring = false
    private var acceptingNotices = true
    private(set) var notices = [PendingAcknowledgement]()

    func acceptNotices(_ accepted: Bool) {
        acceptingNotices = accepted
        notices = []
    }

    private var heldReply: (@Sendable () async throws -> Void)?

    func interceptHandoff(_ intercept: @escaping @Sendable () async throws -> Void) {
        heldReply = intercept
    }

    func allowRetirement() { retiring = true }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .handoff = command {
            handoffs += 1
            let result = try await manager.perform(command)
            let callback = heldReply
            heldReply = nil
            try await callback?()
            return result
        }
        if case .acknowledge(let notice) = command {
            notices.append(notice)
            if !acceptingNotices { throw Problem("Notification unavailable") }
        }
        if case .release = command, !retiring {
            blocked += 1
            throw Problem("Builder retirement unavailable")
        }
        return try await manager.perform(command)
    }
}


extension RecoveryContractTests {
    enum EmptyHomeRequest: String, CaseIterable {
        case standalone, project, compose, foreground, scanned
    }

    private func exhaustedEmptyHome() throws -> ShutdownHandoff {
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        for _ in 0..<3 { try handoff.beginAutomaticRecovery() }
        return handoff
    }

    private func scanHome(_ daemon: Daemon) async throws {
        for kind in [InventoryScan.durable, .memory] {
            for key in await daemon.discoverWork(kind) { _ = await daemon.review(key) }
        }
        try await daemon.waitForHostIdle()
    }

    @Test(arguments: EmptyHomeRequest.allCases)
    func newProjectFollowsEmptyHomeVerification(_ mode: EmptyHomeRequest) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/\(mode.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let service = Spec(image: image, command: ["run"], restart: .always)
        let spec = ProjectSpec(name: owner.project, services: [owner.service: service])
        if mode == .scanned {
            try await scanHome(daemon)
            try await scanHome(daemon)
            try #require(try handoff.current() == nil)
        } else {
            try #require(try handoff.current()?.target.attempt == 3)
        }

        // Observe the order inside the transaction that accepts the command.
        let db = Database(home: home)
        try db.update {
            try $0.execute(
                """
                CREATE TABLE first_registration(unresolved INTEGER);
                CREATE TRIGGER record_first_registration BEFORE INSERT ON requests BEGIN
                  INSERT INTO first_registration SELECT count(*) FROM records
                  WHERE namespace='daemon' AND key='shutdown';
                END
                """
            )
        }

        let input: Request
        switch mode {
        case .standalone, .scanned:
            input = Request(project: owner.project, service: owner.service, command: .lifecycle(.up, service))
        case .project: input = request(.project(.up, spec.services, []))
        case .compose: input = request(.up(spec, selected: [], build: false))
        case .foreground: input = request(.foregroundUp(spec, selected: [], build: false))
        }
        let output: Output
        if mode == .foreground {
            let (response, selection) = await daemon.foregroundLaunch(input)
            let logs = try #require(selection)
            try #require(logs.attached && logs.project == owner.project)
            try #require(logs.services == [owner.service] && logs.operation == response.operationID)
            output = response
        } else {
            output = await daemon.handle(input)
        }
        try #require(output.code == 0 && output.operationID != nil, "\(output.stderr)")
        try #require(try db.read { try $0.select("SELECT unresolved FROM first_registration") } == [["0"]])
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 1)

        try await daemon.shutdown()
        let next = try await setup(runtime, clock: clock)
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func unavailableEmptyHomeFailsBeforeAdmission() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/offline"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let pending = try #require(try handoff.current())
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let input = Request(project: owner.project, service: owner.service, command: .lifecycle(.up, offline))
        await peer.interrupt(.offline)
        let refusal = await daemon.handle(input)
        try #require(refusal.code == 1 && refusal.operationID == nil)
        try #require(try handoff.current() == pending)
        try #require(try LocalStorage(home: home).projects().isEmpty)
        try #require(await runtime.launchRequests == 0)

        await peer.interrupt(nil)
        try await scanHome(daemon)
        try await scanHome(daemon)
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 0)
        try #require(await daemon.handle(input).code == 0)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func builderAdmissionFollowsEmptyHomeVerification() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/builder"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let peer = EmptyHomePeer()
        _ = try await peer.manager.registerBuilder(BuilderID(), link: Attachment(lan))
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let definition = ProjectSpec(name: owner.project, services: [owner.service: connected])
        let build = request(.prepareImages(definition, .build(noCache: false), selected: []))
        let old = try #require(try handoff.current())

        let blocked = await daemon.handle(build)
        try #require(blocked.code == 1 && blocked.operationID == nil)
        try #require(await peer.blocked > 0)
        try #require(try handoff.current() == old)

        await peer.allowRetirement()
        let completed = await daemon.handle(build)
        try #require(completed.code == 0, "\(completed.stderr)")
        try #require(try handoff.current() == nil)
        try #require(try await peer.perform(.inspect).registrations.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func emptyHomeChangesBeforeReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/changed"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let original = try #require(try handoff.current())
        let peer = EmptyHomePeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let input = Request(project: owner.project, service: owner.service, command: .lifecycle(.up, offline))

        await peer.interceptHandoff { try handoff.record(.guests) }
        let result = await daemon.handle(input)
        try #require(await peer.handoffs == 1)
        try #require(result.code == 1 && result.operationID == nil)
        let replacement = try #require(try handoff.current())
        try #require(replacement.target.revision != original.target.revision)
        try #require(replacement.target.attempt == 3 && replacement.target.projects.isEmpty)
        try #require(try LocalStorage(home: home).projects().isEmpty)
        try #require(await runtime.launchRequests == 0)

        try #require(await daemon.handle(input).code == 0)
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func simultaneousFirstProjectsShareOneHomeVerification() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/concurrent"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let peer = EmptyHomePeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let resume = AsyncStream<Void>.makeStream()
        await peer.interceptHandoff { for await _ in resume.stream {} }
        let one = Request(project: owner.project, service: owner.service, command: .lifecycle(.up, offline))
        let two = Request(project: "other", service: "worker", command: .lifecycle(.up, offline))
        let first = Task { await daemon.handle(one) }
        let second: Task<Output, Never>
        do {
            defer { resume.continuation.finish() }
            try await LifecycleRegressionTests().waitFor("initial session") { await peer.handoffs == 1 }
            second = Task { await daemon.handle(two) }
            try await LifecycleRegressionTests().waitFor("both operations") {
                await daemon.submittedProjects.count == 2
            }
            try #require(await runtime.launchRequests == 0)
            try #require(try LocalStorage(home: home).projects().isEmpty)
        }
        let a = await first.value
        let b = await second.value
        try #require(a.code == 0 && b.code == 0, "\(a.stderr) \(b.stderr)")
        try #require(await peer.handoffs == 1)
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func emptyHomeRejectsUnsettledProjectWrites() throws {
        let trial = try Evidence.Trial(["boundary/constructed/continuity/firstUp/storage"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = try exhaustedEmptyHome()
        let previous = try #require(try handoff.current())
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let candidate = NetworkChange(project: "demo", requests: [:])
        let failure = try #require(throws: Problem.self) {
            _ = try files.begin(candidate, deleting: [:], declaration: nil)
        }
        try #require(failure.description.contains("Previous shutdown"))
        try #require(try handoff.current() == previous)
        try #require(try LocalStorage(home: home).projects().isEmpty)
        try trial.finish(.passed)
    }

    @Test func firstUpCompletesAnUnspentHandoffAfterReadLoss() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/firstUp/unspent"])
        defer { try? FileManager.default.removeItem(at: home) }
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        await peer.interrupt(.offline)
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        try #require(try handoff.current()?.target.attempt == 0)
        await peer.interrupt(nil)
        let result = await daemon.handle(request(.project(.up, ["app": offline], [])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    enum FinalNotice: String, CaseIterable {
        case scan, beforeUp, replaced, unknown
    }

    @Test(arguments: FinalNotice.allCases)
    func emptyHomeSettlesOnlyIdentifiedNotices(_ mode: FinalNotice) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/finalNotice/\(mode.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let original = EmptyHomePeer()
        let clock = ManualClock(deliverAlarms: false)
        let first = try await setup(FakeRuntime(networkService: original), clock: clock)
        try #require(await first.handle(request(.project(.up, ["app": connected], []))).code == 0)
        await original.acceptNotices(false)
        let down = await first.handle(request(.project(.down, nil, [])))
        try #require(down.code == 0)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let notice = try #require(try files.pendingAcknowledgements().first)
        try #require(try await original.perform(.inspect).receipts[notice.transaction]?.decision == .commit)
        try await first.shutdown()

        let handoff = try exhaustedEmptyHome()
        let prior = try #require(try handoff.current())
        try #require(prior.projects.isEmpty)
        let peer = mode == .replaced ? EmptyHomePeer() : original
        await peer.acceptNotices(mode != .beforeUp)
        if mode == .unknown {
            try files.db.update {
                try $0.execute("DELETE FROM records WHERE namespace='network-acknowledgements'")
            }
        }
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: clock)
        let input = Request(project: "demo", service: "app", command: .lifecycle(.up, offline))
        let baseline = await peer.handoffs
        switch mode {
        case .unknown:
            let blocked = await daemon.handle(input)
            try #require(blocked.code == 1 && blocked.operationID == nil)
            try #require(try handoff.current() == prior)
            try #require(await peer.handoffs == baseline)
            try #require(await peer.notices.isEmpty)
            try #require(try await peer.perform(.inspect).receipts[notice.transaction] != nil)
            try #require(await runtime.launchRequests == 0)
            try await daemon.shutdown()
            try trial.finish(.passed)
            return
        case .beforeUp:
            let blocked = await daemon.handle(input)
            try #require(blocked.code == 1 && blocked.operationID == nil)
            try #require(try handoff.current() == prior)
            try #require(try files.hasPendingAcknowledgement(notice))
            try #require(await runtime.launchRequests == 0)
            await peer.acceptNotices(true)
        case .scan, .replaced:
            for _ in 0..<3 { try await scanHome(daemon) }
            try #require(try handoff.current() == nil)
            try #require(await runtime.launchRequests == 0)
        }

        let result = await daemon.handle(input)
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await peer.notices.filter { $0 == notice }.count == (mode == .replaced ? 0 : 1))
        try #require(try await peer.perform(.inspect).receipts[notice.transaction] == nil)
        try #require(try !files.hasPendingAcknowledgement(notice))
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func emptyLegacyFoldersCannotQuarantineTheHome() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/emptyLayout"])
        defer { try? FileManager.default.removeItem(at: home) }
        let empty = home.appendingPathComponent("projects/old/containers")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let handoff = try exhaustedEmptyHome()
        try #require(try handoff.current()?.projects.isEmpty == true)
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        try #require(await daemon.isolated.isEmpty)
        let result = await daemon.handle(request(.project(.up, ["app": offline], [])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try handoff.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try #require(FileManager.default.fileExists(atPath: empty.path))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func emptyShutdownVerifiesOnlyTheManagementSession() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/emptyHome"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = EmptyHomePeer()
        _ = try await peer.manager.registerBuilder(BuilderID(), link: Attachment(lan))
        let runtime = FakeRuntime(networkService: peer)
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        let pending = try #require(try journal.current())
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))

        func scan() async {
            for kind in [InventoryScan.durable, .memory] {
                for key in await daemon.discoverWork(kind) { _ = await daemon.review(key) }
            }
        }
        try #require(pending.projects.isEmpty && pending.target.attempt == 3)
        await scan()
        try #require(await peer.blocked > 0)
        try #require(try journal.current() == pending)
        try #require(await daemon.startupAuthority == nil)
        await peer.allowRetirement()
        for _ in 0..<3 { await scan() }
        try await daemon.waitForHostIdle()
        try #require(try journal.current() == nil)
        let network = try await peer.perform(.inspect)
        try #require(network.registrations.isEmpty && network.bindings.isEmpty && network.leases.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func vacantHandoffRequiresBothInventories() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/emptyHomeInventory"])
        let files = FileManager.default
        defer { try? files.removeItem(at: home) }
        let peer = EmptyHomePeer()
        let runtime = FakeRuntime(networkService: peer)
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        let pending = try #require(try journal.current())
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let stage = file.root.appendingPathComponent(".creating-\(ContainerID())")
        let key = ReconciliationTarget.shutdownReview(pending.target.revision, pending.target.attempt)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        _ = await daemon.review(key)
        try #require(try journal.current() == pending)
        try #require(await peer.handoffs == 0)
        try files.removeItem(at: stage)
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        _ = try await peer.perform(.prepare(change))
        _ = await daemon.review(key)
        try #require(try journal.current() == pending)
        try #require(await peer.handoffs == 0)
        try #require(try await peer.perform(.inspect).transactions[change.id] == "demo")
        try #require(await runtime.launchRequests == 0)
        try? await daemon.shutdown()
        try trial.finish(.passed)
    }
}
