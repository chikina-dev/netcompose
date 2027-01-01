import Foundation
import Testing

@Test func lifecyclePhasesRequireEvidenceAndSingleConsumption() throws {
    let trial = try Evidence.Trial(
        Evidence.Contract.allCases.map { "compiler/\($0)" } + ["compiler/admission"]
    )

    func compile(_ operation: String, rejecting diagnostics: [String] = []) throws {
        let code = """
            import Foundation
            import Domain
            import NetworkAPI
            @_spi(Orchestration) @testable import Lifecycle
            @testable import Orchestrator

            func verify<Manifest: RetirementManifest>(
                _ batch: BatchPublication, _ change: consuming CommittedChange,
                _ observer: any NetworkObservation,
                _ networks: any NetworkService, _ link: NetworkAttachment.Attached,
                _ binding: NetworkBinding, _ deletion: consuming DeletionDecision, _ root: URL,
                _ recovery: consuming RecoveryPlan, _ network: NetworkSnapshot,
                _ lifecycle: consuming ControllerLifecycle, _ dispatch: consuming VMDispatch,
                _ retry: consuming RestartPermit, _ ticket: RestartTicket,
                _ disk: consuming PreparedDisk, _ files: any DiskStore, _ saved: Record,
                _ closed: consuming ClosedAdmission, _ launches: LaunchScope,
                _ scope: OperationScope, _ reader: any ProjectLookup, _ clock: any LifecycleClock,
                _ manifest: Manifest, _ membership: ProjectMembership
            ) async throws {
                var state = State.stopped
                let id = UUID()
                let ready = try Lifecycle.reserveLaunch(from: &state, id: id)
                \(operation)
            }
            """
        try checkCompilation(
            code,
            sources: [
                "Sources/Networking/NetworkAttachment.swift", "Sources/Networking/ServiceNames.swift",
                "Sources/Persistence/DiskRetirement.swift",
            ],
            rejecting: diagnostics
        )
    }

    try compile(
        """
        _ = try await observer.readOnlySnapshot()
        _ = Controller.LaunchDispatch.retry(retry)
        _ = disk.take()
        try ready.dispatch().confirm(id, in: &state)
        try await BatchPublication.publishCommitted(change.complete(using: networks), among: [], networks: networks)
        let _: NetworkAttachment.Active = try link.activate(binding)
        let _: RemovedDisk = try deletion.retire(in: root).purge(matching: manifest)
        var controller = consume lifecycle
        let vm = try controller.beginStop()
        let receipt = try await vm.retire()
        try controller.retire(receipt)
        let applied = recovery.applied(failures: [])
        let _: VerifiedRecovery = try applied.verify(in: network, expected: [], additionalFailures: [])
        try await closed.drain().verifyOwner(launches)
        let authority = try scope.prepare(in: reader, clock: clock)
        try authority.check(at: clock.now)
        try scope.admit(in: reader, resources: [], clock: clock).dispatch(binding.lease.owner, in: membership, reserving: {})
        """
    )

    try compile(
        """
        try ready.confirm(id, in: &state)
        try await BatchPublication.publishCommitted(change, among: [], networks: networks)
        try batch.publishIndependent(change)
        let _: NetworkAttachment.Active = link
        _ = try deletion.purge()
        _ = try await observer.perform(.release(binding.lease))
        _ = NetworkSession.Ready(network)
        _ = MutationPermit()
        _ = PreparationPermit(scope: scope)
        _ = CommandPermit(scope: scope)
        try scope.prepare(in: reader, clock: clock).dispatch(binding.lease.owner, in: membership, reserving: {})
        _ = StopRequest(saved)
        _ = LaunchAdmission(owner: binding.lease.owner, project: membership.id, bindings: [:])
        _ = ActivationCommit(project: "demo", id: TransactionID())
        _ = NetworkResolution(owner: binding.lease.owner, target: saved.id, pending: NetworkRelease(binding.lease, binding: binding), restored: false, accepted: nil)
        _ = StopCompletion(owner: binding.lease.owner, id: saved.id, group: TransactionID())
        _ = RestartPermit(ticket)
        _ = Controller.LaunchDispatch.retry(ticket)
        _ = VMDispatch(record: saved, attempt: id)
        _ = StoppedVM(VMGeneration(container: saved.id, attempt: id))
        _ = try PreparedDisk(saved)
        _ = try files.recordStops([saved])
        _ = try recovery.verify(in: network, expected: [], additionalFailures: [])
        try closed.verifyOwner(launches)
        var controller = consume lifecycle
        try controller.retire(controller.beginStop())
        _ = StoppedTarget(allocation: nil, owner: binding.lease.owner, id: ContainerID(), transaction: TransactionID())
        """,
        rejecting: [
            "requires the types", "expected argument type 'ConfirmedCommit'",
            "expected argument type 'ActivationEvidence'",
            "has no member 'perform'", "'NetworkSession.Ready' initializer is inaccessible",
            "'PreparationPermit' initializer is inaccessible", "'CommandPermit' initializer is inaccessible",
            "'PreparationPermit' has no member 'dispatch'",
            "'MutationPermit' initializer is inaccessible", "'StopRequest' initializer is inaccessible",
            "'StopCompletion' initializer is inaccessible",
            "'LaunchAdmission' initializer is inaccessible", "'ActivationCommit' initializer is inaccessible",
            "'NetworkResolution' initializer is inaccessible",
            "'RestartPermit' initializer is inaccessible", "expected argument type 'RestartPermit'",
            "'VMDispatch' initializer is inaccessible",
            "'StoppedVM' initializer is inaccessible",
            "'PreparedDisk' initializer is inaccessible", "has no member 'recordStops'",
            "specified type 'NetworkAttachment.Active'", "has no member 'purge'",
            "has no member 'verify'", "has no member 'verifyOwner'",
            "'StoppedTarget' initializer is inaccessible",
            "expected argument type 'StoppedVM'",
        ]
    )

    try compile("_ = consume retry; _ = consume retry", rejecting: ["consumed more than once"])
    try compile(
        "var owner = consume lifecycle; _ = try owner.dispatch(ready)",
        rejecting: ["missing argument for parameter 'with'"]
    )
    try compile("_ = consume dispatch; _ = consume dispatch", rejecting: ["consumed more than once"])
    try compile("_ = disk.take(); _ = disk.take()", rejecting: ["consumed more than once"])
    try compile("_ = ready.dispatch(); _ = ready.dispatch()", rejecting: ["consumed more than once"])
    try compile("_ = LaunchPermit<AwaitingGuest>(id)", rejecting: ["inaccessible"])
    try trial.finish(.passed)
}


func checkCompilation(
    _ code: String,
    sources: [String] = [],
    plugins: [String] = [],
    rejecting diagnostics: [String] = []
) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #if DEBUG
        let configuration = "debug"
    #else
        let configuration = "release"
    #endif
    let modules = root.appendingPathComponent(".build/\(configuration)")
    let source = directory.appendingPathComponent("Check.swift")
    let errors = directory.appendingPathComponent("diagnostics")

    try code.write(to: source, atomically: true, encoding: .utf8)
    try Data().write(to: errors)
    let output = try FileHandle(forWritingTo: errors)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    var arguments = [
        "swiftc", "-swift-version", "6", "-package-name", root.lastPathComponent.lowercased(),
        "-target", "arm64-apple-macos26.0", "-I", modules.path,
        "-whole-module-optimization", "-emit-sil", "-o", "/dev/null",
    ]
    if code.contains("import Persistence") {
        arguments += try dependencyImports(in: root.appendingPathComponent(".build"))
    }
    for plugin in plugins {
        arguments += ["-load-plugin-executable", "\(modules.path)/\(plugin)#\(plugin)"]
    }
    compiler.arguments = arguments + sources.map { root.appendingPathComponent($0).path } + [source.path]
    compiler.standardError = output
    try compiler.run()
    compiler.waitUntilExit()
    try output.close()
    let message = try String(contentsOf: errors, encoding: .utf8)
    if !diagnostics.isEmpty {
        try #require(compiler.terminationStatus != 0)
        for diagnostic in diagnostics { try #require(message.contains(diagnostic), "\(message)") }
    } else {
        try #require(compiler.terminationStatus == 0, "\(message)")
    }
}


/// Standalone swiftc also needs the Clang imports of SwiftPM's transitive dependencies.
private func dependencyImports(in build: URL) throws -> [String] {
    let manager = FileManager.default
    func children(_ directory: URL) throws -> [URL] {
        try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    var flags = [String]()
    for checkout in try children(build.appendingPathComponent("checkouts")) {
        let sources = checkout.appendingPathComponent("Sources")
        guard manager.fileExists(atPath: sources.path) else { continue }
        for target in try children(sources) {
            let include = target.appendingPathComponent("include")
            if manager.fileExists(atPath: include.appendingPathComponent("module.modulemap").path) {
                flags += ["-I", include.path]
            }
        }
    }

    let generated = build.appendingPathComponent("out/Intermediates.noindex/GeneratedModuleMaps")
    for file in try children(generated) where file.pathExtension == "modulemap" {
        let header = file.deletingPathExtension().path + "-Swift.h"
        if !manager.fileExists(atPath: header) {
            flags += ["-Xcc", "-fmodule-map-file=\(file.path)"]
        }
    }
    return flags
}


@Test func packageClientsCannotOpenPersistenceOrLaunchWithoutAuthority() throws {
    let trial = try Evidence.Trial(["compiler/packageAccess", "compiler/completionEvidence"])
    func compile(_ operation: String, rejecting diagnostics: [String] = []) throws {
        let code = """
            import Foundation
            import Domain
            import NetworkAPI
            import Lifecycle
            import Orchestrator
            import Persistence
            import Application
            import LocalAPI

            func check(
                _ daemon: Daemon, _ home: PreparedHome, _ request: Request,
                _ store: any LifecycleStorage, _ journal: any ProjectJournal,
                _ target: ShutdownTarget, _ id: TransactionID, _ proof: consuming ShutdownCompletion,
                _ guest: any GuestFactory, _ launch: consuming GuestLaunch,
                _ record: Record, _ url: URL, _ binding: NetworkBinding, _ publication: LaunchPublication,
                _ managed: any ManagedStorage, _ proposal: consuming RestartSubmission
            ) async throws {
                \(operation)
            }
            """
        try checkCompilation(code, rejecting: diagnostics)
    }

    try compile(
        """
        _ = try proposal.acceptServices([])
        _ = try ServiceHome(url).prepare()
        _ = RequestHandling.delivery()
        _ = await daemon.handle(request)
        try store.complete(proof)
        _ = try await guest.launch(launch)
        """
    )

    try compile(
        """
        let db = Database(home: url)
        let key = Key<String>("projects", "demo")
        try db.update { try $0.put(key, "replacement") }
        _ = Records.self
        _ = ContainerFiles.self
        _ = LocalStorage.self
        _ = Workspace.self
        _ = Controller.self
        _ = ProjectAdmission.self
        _ = ProjectResources.self
        _ = OperationInbox.self
        _ = ActivationRollback.self
        _ = ProjectTransaction.self
        _ = ProjectRunner.self
        _ = ServiceOperation.self
        _ = RestorationBatch.self
        _ = SingleServiceExecution.self
        _ = try (store as any HomeInspection).files(project: "demo", service: "app")
        _ = try (store as any HomeInspection).retirements()
        _ = home.storage
        _ = await daemon.store
        _ = await daemon.runtime
        _ = await daemon.workspace("demo")
        _ = try await guest.launch(record.boot)
        _ = GuestLaunch(record.boot, directory: url, binding: binding, publication: publication)
        _ = ShutdownCompletion(target, recovered: [])
        _ = OperationCompletion(project: "demo", id: id, committed: false)
        _ = try JSONDecoder().decode(ShutdownCompletion.self, from: Data())
        try store.complete(target)
        _ = try journal.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: target)
        _ = ProjectDecision()
        _ = PublicationProof()
        try journal.decide(id, activating: [record], leases: [:], declaration: nil)
        try journal.finish(id)
        try journal.finishAbort(id)
        _ = try store.update { _ in }
        _ = try journal.acknowledge(PendingAcknowledgement(instance: InstanceID(), transaction: id))
        try managed.finishRelease(id)
        """,
        rejecting: [
            "has no member 'acceptRestart'",
            "cannot find 'Database'", "cannot find 'Key'", "cannot find 'Records'",
            "cannot find 'ContainerFiles'", "cannot find 'LocalStorage'",
            "cannot find 'ProjectResources'", "cannot find 'OperationInbox'",
            "cannot find 'ActivationRollback'", "cannot find 'ProjectTransaction'",
            "cannot find 'ProjectRunner'",
            "cannot find 'ServiceOperation'", "cannot find 'RestorationBatch'",
            "cannot find 'SingleServiceExecution'",
            "cannot find 'Workspace'", "cannot find 'Controller'", "cannot find 'ProjectAdmission'",
            "has no member 'files'", "has no member 'retirements'",
            "'storage' is inaccessible", "'store' is inaccessible",
            "'runtime' is inaccessible", "'workspace' is inaccessible",
            "expected argument type 'GuestLaunch'", "'GuestLaunch' initializer is inaccessible",
            "'ShutdownCompletion' initializer is inaccessible",
            "'OperationCompletion' initializer is inaccessible",
            "'ProjectDecision' initializer is inaccessible",
            "'PublicationProof' initializer is inaccessible",
            "expected argument type 'ProjectDecision'",
            "'ShutdownCompletion' conform to 'Decodable'", "expected argument type 'ShutdownCompletion'",
            "expected argument type 'OperationCompletion'", "expected argument type 'AbortCompletion'",
            "expected argument type 'ReleaseCompletion'", "expected argument type 'DeliveredNotice'",
            "has no member 'update'",
        ]
    )

    try compile(
        "_ = try proposal.acceptServices([]); _ = try proposal.acceptServices([])",
        rejecting: ["consumed more than once"]
    )
    try compile(
        "try store.complete(proof); try store.complete(proof)",
        rejecting: ["consumed more than once"]
    )
    try compile(
        "_ = try await guest.launch(launch); _ = try await guest.launch(launch)",
        rejecting: ["consumed more than once"]
    )
    try trial.finish(.passed)
}
