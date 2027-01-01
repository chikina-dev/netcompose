import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor DelayedCleanup: NetworkService {
    let network = InterruptedNetwork()
    private(set) var released = [Lease]()

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        try await network.readOnlySnapshot()
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .release(let lease) = command, lease.owner.project == "demo" {
            released.append(lease)
            if released.count == 1 { throw Problem("Release unavailable") }
        }
        return try await network.perform(command)
    }
}


extension LifecycleRegressionTests {
    /// Three projects owe a release, a disk receipt and a publication at the
    /// same deadline. Losing one wakeup must leave the others independent.
    @Test(arguments: [false, true])
    func sharedLifecycleDeadlines(loseRelease: Bool) async throws {
        let name = loseRelease ? "rediscovery" : "sharedDeadline"
        let trial = try Evidence.Trial(["boundary/executed/integration/\(name)"])
        defer { try? FileManager.default.removeItem(at: home) }

        let peer = DelayedCleanup()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let saved = try app
        let deadline = clock.now + .seconds(1)

        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let id = try #require(try saved.load()?.id)
        let lease = try #require(try await peer.perform(.inspect).leases[fixture.owner])
        let stopped = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(stopped.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        if loseRelease {
            let scheduler = try #require(await daemon.reviews)
            await scheduler.replace(.container(fixture.owner, id), at: nil)
            try await waitFor("dropped release notification") { clock.pending == 0 }
        }

        let disk = try ContainerFiles(home: home, project: "retiring", service: "app")
        let project = await daemon.workspace(disk.project)
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        let old = try #require(try disk.load()?.id)
        let fault = try WriteInterruption(in: home, diskCleanup: .before)
        let down = await daemon.handle(
            Request(project: disk.project, service: "", command: .project(.down, nil, []))
        )
        try fault.remove()
        try #require(down.code == 0 && fault.observed(down.stderr))
        try #require(await daemon.retirementDeadlines[old]?.deadline == deadline)
        try await clock.waitForAlarm(in: .seconds(1))

        await peer.network.interrupt(.commit)
        let publishing = try ContainerFiles(home: home, project: "publishing", service: "app")
        let definition = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "peer"))]
        )
        let up = Request(
            project: publishing.project,
            service: "",
            command: .project(.up, ["app": definition], [])
        )
        let started = await daemon.handle(up)
        try #require(started.code == 2, "\(started.stderr)")
        await peer.network.interrupt(nil)
        let change = try #require(try publishing.pendingOperation()?.change.id)
        try #require(await daemon.confirmations[change]?.deadline == deadline)
        let gate = try #require(await runtime.gates.last)
        try #require(!gate.isPublished)
        await daemon.startReconciliation()
        try await waitFor("one shared sleep") { clock.pending == 1 }

        let journal = RetirementJournal(home: home)
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations([change])
        try await waitFor("disk receipt cleared") { try journal.pending().isEmpty }
        try #require(try publishing.pendingOperations().isEmpty)
        try #require(gate.isPublished)
        if loseRelease {
            try #require(try saved.pendingNetworkRelease(id)?.accepts(lease) == true)
            try #require(await peer.released == [lease])
            clock.advance(by: .seconds(29))
        }
        try await waitFor("original lease released") { try saved.pendingNetworkRelease(id) == nil }
        try #require(await peer.released == [lease, lease])
        try #require(await runtime.launchRequests == 3)
        try #require(try disk.load() == nil)
        let owner = Owner(project: publishing.project, service: "app")
        let final = try await peer.perform(.inspect)
        let binding = try #require(final.bindings[owner])
        try #require(final.isActive(binding))
        try #require(final.leases[fixture.owner] == nil)
        try await daemon.shutdown()
        try #require(clock.pending == 0)
        try trial.finish(.passed)
    }
}
