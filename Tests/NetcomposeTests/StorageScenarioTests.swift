import Domain
import Foundation
import Orchestrator
import TestModel
import Testing

@testable import Persistence

@Test(arguments: StorageScenario.required)
func interruptPersistentWork(_ input: StorageScenario) async throws {
    try await RecordedScenario.storage(input).verify()
}

extension RecoveryContractTests {
    func runMigrationWrites(_ input: StorageScenario, trace: inout RecordedTrace) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let source = files.parent.appendingPathComponent("app")
        let disk = source.appendingPathComponent("rootfs.ext4")
        let contents = Data("original".utf8)
        let boot = BootConfig(spec: connected, digest: "sha", arguments: ["run"])
        let config: [String: Any] = [
            "project": "demo", "service": "app", "manuallyStopped": true, "version": 2,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
        ]
        let reservations = NetworkReservations(["app": connected])
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try contents.write(to: disk)
        try JSONSerialization.data(withJSONObject: config).write(
            to: source.appendingPathComponent("config.json")
        )

        let database = Database(home: home)
        let journal = Key<Data>("migration", "demo")
        var publishedID: ContainerID?
        for (index, cut) in input.faults.enumerated() {
            trace.mark("interrupt-\(index + 1)")
            let trigger = try WriteInterruption(in: home, cut: cut)
            var observed = false
            do {
                try Migration(home: home, project: "demo").run()
            } catch {
                observed = trigger.observed(String(describing: error))
            }
            try trigger.remove()
            trace.check("injected", expected: true, actual: observed)

            let published = cut.point == .cleanup
            let projects = try ContainerFiles.projects(in: home)
            let indexed = try ContainerFiles.existing(in: home)
            trace.check("project", expected: published, actual: projects.contains("demo"))
            trace.check("index", expected: published ? 1 : 0, actual: indexed.count)
            let saved = try files.reservations()
            trace.check("addresses", expected: published, actual: saved == reservations)
            trace.check(
                "source",
                expected: !published,
                actual: FileManager.default.fileExists(atPath: disk.path)
            )
            if published {
                let record = try #require(try files.load())
                publishedID = publishedID ?? record.id
                trace.check("same owner", expected: true, actual: publishedID == record.id)
                let target = try files.directory.appendingPathComponent("rootfs.ext4")
                trace.check("copy intact", expected: true, actual: try Data(contentsOf: target) == contents)
            } else {
                trace.check("source intact", expected: true, actual: try Data(contentsOf: disk) == contents)
            }
        }

        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            try Migration(home: home, project: "demo").run()
            let record = try #require(try files.load())
            publishedID = publishedID ?? record.id
            let target = try files.directory.appendingPathComponent("rootfs.ext4")
            let remaining = try database.read { try $0.data(journal) != nil }
            trace.check("journal", expected: false, actual: remaining)
            trace.check("owner", expected: true, actual: publishedID == record.id)
            trace.check(
                "configuration",
                expected: true,
                actual: record.manuallyStopped && record.boot == boot
            )
            trace.check("contents", expected: true, actual: try Data(contentsOf: target) == contents)
            trace.check("addresses", expected: true, actual: try files.reservations() == reservations)
            trace.check("source", expected: false, actual: FileManager.default.fileExists(atPath: disk.path))
        }
    }
}
