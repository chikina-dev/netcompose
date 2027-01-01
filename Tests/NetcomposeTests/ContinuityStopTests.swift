import Domain
import Foundation
import LocalAPI
import Session
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension Controller {
    /// Hold the actor so the foreground survey cannot finish reading this
    /// member. The timeout is a failure bound, never the scheduling signal.
    fileprivate func holdSurvey(
        entered: AsyncStream<Void>.Continuation,
        until released: DispatchSemaphore
    ) throws {
        entered.finish()
        guard released.wait(timeout: .now() + 15) == .success else {
            throw Problem("Foreground survey was never released")
        }
    }
}

extension LifecycleRegressionTests {
    @Test func foregroundStopRetainsTheOtherOriginalCommand() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/foregroundStop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let spec = ProjectSpec(name: "demo", services: ["app": fixture.offline, "z": fixture.offline])
        let (output, selection) = await daemon.foregroundLaunch(
            fixture.request(.foregroundUp(spec, selected: [], build: false))
        )
        let workspace = try #require(selection?.workspace)
        let identities = try #require(output.identities)
        let owners = await workspace.attachedTargets(identities)
        try #require(Set(owners.keys) == ["app", "z"])
        let last = try await workspace.existing("z")
        let z = try ContainerFiles(home: home, project: "demo", service: "z")
        let firstGuest = try #require(await runtime.guests[fixture.owner])
        let lastGuest = try #require(await runtime.guests[last.owner])

        func head(_ files: ContainerFiles) throws -> CommandHead {
            try #require(try files.db.read { try $0.get(files.index)?.head })
        }
        let original = try head(app)
        let surviving = try head(z)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocker = Task(executorPreference: DispatchSerialQueue(label: "test.foreground.sibling")) {
            try await last.holdSurvey(entered: entered.continuation, until: release)
        }
        for await _ in entered.stream {}
        let disconnect = Task { try await daemon.stopRemainingOwners(in: workspace, original: owners) }
        try await waitFor("foreground stop registered for both owners") {
            let admission = await daemon.admission
            return admission.blocksRetry(fixture.owner) && admission.blocksRetry(last.owner)
        }

        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let committed = try head(app)
        try #require(committed.revision == original.revision + 1)
        try #require(await firstGuest.code == 0)
        try #require(await lastGuest.code == nil)
        try #require(try head(z) == surviving)
        release.signal()
        try await blocker.value
        try await disconnect.value

        try #require(try head(app) == committed)
        try #require(try head(z).revision == surviving.revision + 1)
        try #require(await lastGuest.code == 0)
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try z.load()?.manuallyStopped == true)
        try #require(try app.interruptedStops().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func mixedStopReportsTheMigratedUnfinishedDiskAsFailed() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/partialStop"])
        let migration = MigrationCleanupTests()
        let root = migration.home
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let existing = try migration.prepare()
        let staged = try ContainerFiles(home: root, project: "demo", service: "staged")
        let old = staged.parent.appendingPathComponent("staged")
        try manager.copyItem(at: existing.parent.appendingPathComponent("app"), to: old)
        let config = old.appendingPathComponent("config.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: config))
        var draft = try #require(json as? [String: Any])
        draft["version"] = 2
        draft["service"] = "staged"
        draft["pendingCreation"] = true
        try JSONSerialization.data(withJSONObject: draft).write(to: config)

        let runtime = FakeRuntime()
        let catalog = try await fixture.makeCatalog(in: root)
        let daemon = Daemon(home: root, runtime: runtime, catalog: catalog, clock: ManualClock())
        try await daemon.restore(StartupCleanup.run(in: root))
        let unfinished = try #require(try staged.load())
        try #require(unfinished.pendingCreation == true)
        let directory = try staged.directory
        let prior = try StorageIdentity(in: directory)
        try await send(.project(.start, nil, ["app"]), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        try #require(await guest.code == nil)
        try #require(try existing.load()?.manuallyStopped == false)

        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app", "staged"])))
        let id = try #require(stop.operationID)
        try #require(stop.code == 1)
        let message = stop.stderr + stop.stdout
        try #require(message.contains("staged") && message.contains("down"))
        try #require(await guest.code == 0)
        try #require(await runtime.launchRequests == 1)
        try #require(try existing.load()?.manuallyStopped == true)
        try #require(try StorageIdentity(in: directory) == prior)
        try #require(try staged.load() == unfinished)
        let store = LocalStorage(home: root)
        let result = try #require(try store.result(id))
        try #require(result.code == 1 && result.outcomes == ["app": .achieved, "staged": .failed])
        try #require(try store.pendingRequest(id) == nil)

        try await send(.project(.down, nil, ["staged"]), to: daemon)
        try #require(try staged.load() == nil)
        _ = await daemon.review(.operation(id))
        try #require(try store.result(id) == result)
        try #require(try store.unfinishedRequests().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func repeatedStandaloneDownConfirmsOnlyItsVacantName() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/standaloneDown"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        let other = try ContainerFiles(home: home, project: "demo", service: "b")
        let saved = try #require(try other.load())
        let down = Request(project: "demo", service: "app", command: .lifecycle(.down, nil))
        let first = await daemon.handle(down)
        try #require(first.code == 0)
        for input in [down, fixture.request(.project(.down, nil, ["app"]))] {
            let result = await daemon.handle(input)
            try #require(result.code == 0, "\(result.stderr)")
            let id = try #require(result.operationID)
            try #require(id != first.operationID)
            try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .achieved])
            try #require(try app.load() == nil && other.load() == saved)
        }
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func shutdownDetachesTheWaiterButRetainsTheAcceptedStop() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/stopWaiter"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let held = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        await guest.pauseBeforeStop {
            held.continuation.finish()
            for await _ in release.stream {}
        }
        let registrations = AsyncStream<UUID>.makeStream()
        let replied = Mutex(false)
        let stop = Task {
            let output = await daemon.handle(
                fixture.request(.project(.stop, nil, ["app"])),
                registrations: registrations.continuation
            )
            replied.withLock { $0 = true }
            return output
        }
        let id: UUID
        do {
            defer { release.continuation.finish() }
            for await _ in held.stream {}
            var ids = registrations.stream.makeAsyncIterator()
            id = try #require(await ids.next())
            await daemon.beginShutdown()
            try await waitFor("accepted stop reply") { replied.withLock { $0 } }
            let response = await stop.value
            try #require(response.operationID == id && response.code == 2)
            try #require(await guest.code == nil)
            try #require(try LocalStorage(home: home).pendingRequest(id)?.action == .stop)
        }
        try await daemon.shutdown()
        try #require(try app.load()?.manuallyStopped == true)
        try #require(await guest.code == 0)
        try trial.finish(.passed)
    }

    @Test func shutdownReturnsTheAcceptedInterruptIDBeforeItsSlotIsFree() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/acceptedInterrupt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let other = try ContainerFiles(home: home, project: "demo", service: "b")
        let firstID = try #require(try app.load()?.id)
        let secondID = try #require(try other.load()?.id)
        let held = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await guest.pauseBeforeStop {
            held.continuation.finish()
            for await _ in release.stream {}
        }
        await runtime.pauseNextLaunch()
        let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["b"]))) }
        try await runtime.waitForLaunch()
        let single = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        for await _ in held.stream {}

        let notices = AsyncStream<UUID>.makeStream()
        let stop = Task {
            defer { notices.continuation.finish() }
            return await daemon.handle(
                fixture.request(.project(.stop, nil, ["app", "b"])),
                registrations: notices.continuation
            )
        }
        let id: UUID
        let response: Output
        do {
            var ids = notices.stream.makeAsyncIterator()
            id = try #require(await ids.next())
            let pending = try #require(try LocalStorage(home: home).pendingRequest(id))
            try #require(pending.action == .stop && pending.targets == ["app": firstID, "b": secondID])
            try #require(await guest.code == nil)
            await daemon.beginShutdown()
            response = await stop.value
            try #require(await ids.next() == nil)
        } catch {
            release.continuation.finish()
            await runtime.resumeLaunch()
            throw error
        }
        release.continuation.finish()
        await runtime.resumeLaunch()
        _ = await single.value
        _ = await restart.value
        try await daemon.shutdown()
        try #require(response.operationID == id)
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try other.load()?.manuallyStopped == true)

        let fresh = FakeRuntime()
        let next = Daemon(home: home, runtime: fresh, catalog: await daemon.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await fresh.launchRequests == 0)
        let final = try #require(try LocalStorage(home: home).result(id))
        try #require(final.outcomes == ["app": .achieved, "b": .achieved])
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
