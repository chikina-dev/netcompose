import Darwin
import Domain
import Foundation
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct InterruptedTransfer: MigrationTransfers {
    let home: URL
    let crash: MigrationCrash

    private func perform(_ action: MigrationCrash.Action, _ operation: () throws -> Void) throws {
        func interrupt(_ timing: RecoveryScenario.Timing) throws {
            if crash.action == action, crash.timing == timing {
                try terminateWriter(at: crash.id, witness: home.appendingPathComponent("writer"))
            }
        }
        try interrupt(.before)
        try operation()
        try interrupt(.after)
    }

    func copyItem(at source: URL, to target: URL) throws {
        let action: MigrationCrash.Action
        switch source.lastPathComponent {
        case "rootfs.ext4": action = .copyDisk
        case "stdout.log": action = .copyOutput
        case "stderr.log": action = .copyError
        default: throw Problem("Unmapped migration copy")
        }
        try perform(action) { try FileManager.default.copyItem(at: source, to: target) }
    }

    func moveItem(at source: URL, to target: URL) throws {
        try perform(.publish) { try FileManager.default.moveItem(at: source, to: target) }
    }

    func removeItem(at url: URL) throws {
        let action: MigrationCrash.Action
        switch url.lastPathComponent {
        case "config.json": action = .removeConfig
        case "rootfs.ext4": action = .removeDisk
        case "stdout.log": action = .removeOutput
        case "stderr.log": action = .removeError
        default: throw Problem("Unmapped migration removal")
        }
        try perform(action) { try FileManager.default.removeItem(at: url) }
    }
}

extension RecoveryContractTests {
    @Test(.serialized, arguments: MigrationCrash.required)
    func interruptedFileTransfers(_ scenario: MigrationCrash) async throws {
        try await RecordedScenario.migrationCrash(scenario).verify()
    }

    func runMigrationCrash(_ input: MigrationCrash, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let old = files.parent.appendingPathComponent("app")
        try manager.createDirectory(at: old, withIntermediateDirectories: true)
        let boot = BootConfig(spec: connected, digest: "sha", arguments: ["run"])
        let legacy: [String: Any] = [
            "project": "demo", "service": "app", "manuallyStopped": true, "version": 2,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
        ]
        let config = old.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: legacy).write(to: config)
        let contents = ["rootfs.ext4", "stdout.log", "stderr.log"]
        for name in contents { try Data(name.utf8).write(to: old.appendingPathComponent(name)) }
        let reservations = NetworkReservations(["app": connected])

        trace.mark("writer")
        let location = home
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, input = input as MigrationCrash] in
            let transfers = InterruptedTransfer(home: location, crash: input)
            try Migration(home: location, project: "demo", transfers: transfers).run(automatic: true)
        }
        let witness = try String(contentsOf: home.appendingPathComponent("writer"), encoding: .utf8)
        trace.check("reached", expected: true, actual: witness == input.id)
        let switched = input.action.switched
        trace.check("index", expected: switched, actual: try ContainerFiles.existing(in: home).count == 1)
        let trusted = try switched ? files.directory : old
        for name in contents {
            let bytes = try Data(contentsOf: trusted.appendingPathComponent(name))
            trace.check(name, expected: true, actual: bytes == Data(name.utf8))
        }

        if let fault = input.second {
            trace.mark("retry")
            let trigger = try WriteInterruption(in: home, cut: fault)
            var observed = false
            do { try Migration(home: home, project: "demo").run(automatic: true) } catch {
                observed = trigger.observed(String(describing: error))
            }
            try trigger.remove()
            trace.check("injected", expected: true, actual: observed)
        }

        var identity: ContainerID?
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let projects = try StartupCleanup.run(in: home)
            let members = try #require(try projects["demo"]?.get())
            trace.check("members", expected: 1, actual: members.count)
            let record = try #require(try files.load())
            identity = identity ?? record.id
            trace.check("identity", expected: true, actual: identity == record.id)
            trace.check("boot", expected: true, actual: record.boot == boot && record.manuallyStopped)
            trace.check("reservations", expected: true, actual: try files.reservations() == reservations)
            trace.check("legacy files", expected: false, actual: manager.fileExists(atPath: old.path))
            let folders = try manager.contentsOfDirectory(atPath: files.root.path)
            trace.check("folders", expected: 1, actual: folders.count)
            for name in contents {
                let bytes = try Data(contentsOf: files.directory.appendingPathComponent(name))
                trace.check(name, expected: true, actual: bytes == Data(name.utf8))
            }
        }
    }
}
