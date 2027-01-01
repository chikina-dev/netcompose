import Domain
import Foundation
import Testing

@testable import Persistence

@Test func unrecognizedDatabaseIsNeverConvertedOrReplaced() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let raw = try Records(home: home)
    try raw.execute(
        """
        CREATE TABLE records(namespace TEXT, key TEXT, value BLOB, PRIMARY KEY(namespace,key));
        INSERT INTO records VALUES('foreign','test',x'1234');
        """
    )
    for _ in 0..<2 {
        #expect(throws: Problem.self) { try Database(home: home).read { try $0.keys("foreign") } }
        #expect(try raw.select("SELECT name FROM sqlite_master WHERE type='table'") == [["records"]])
        #expect(try raw.select("SELECT hex(value) FROM records") == [["1234"]])
    }
}

// Fixed wire data keeps the reader independent of today's encoder.
@Test(arguments: [1, 2])
func releasedProjectSurvivesTwoColdStarts(_ version: Int) throws {
    let trial = try Evidence.Trial(["boundary/constructed/storage/releasedProject/\(version)"])
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let source = home.appendingPathComponent("projects/demo/containers/app")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let ports = version == 1 ? "[]" : #"[{"target":80,"published":8080,"transport":"tcp"}]"#
    let config = """
        {"version":\(version),"project":"demo","service":"app","manuallyStopped":true,
         "boot":{"digest":"original","arguments":["sleep","100"],"environment":[],"directory":"/","user":"0",
         "spec":{"image":"alpine","command":["sleep","100"],"restart":{"unlessStopped":{}},
         "ports":\(ports),"networks":[{"network":{"name":"lan","subnet":"10.2.0.0/24","internalOnly":true},
         "ip":"10.2.0.7"}]}}}
        """
    try Data(config.utf8).write(to: source.appendingPathComponent("config.json"))
    let contents = version == 1 ? ["rootfs.ext4"] : ["rootfs.ext4", "stdout.log", "stderr.log"]
    for name in contents { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
    let files = try ContainerFiles(home: home, project: "demo", service: "app")
    let notes = source.appendingPathComponent("notes")
    try Data("mine".utf8).write(to: notes)
    let neighbor = files.parent.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: true)
    let log = neighbor.appendingPathComponent("stdout.log")
    try Data("other".utf8).write(to: log)
    var identity: ContainerID?
    for _ in 0..<2 {
        _ = try ServiceHome(home).prepare()
        let saved = try #require(try files.load())
        identity = identity ?? saved.id
        try #require(saved.id == identity && saved.manuallyStopped)
        try #require(try files.reservations().services["app"]?["lan"] == "10.2.0.7")
        for name in contents {
            try #require(
                try Data(contentsOf: files.directory.appendingPathComponent(name)) == Data(name.utf8)
            )
        }
        try #require(try FileManager.default.contentsOfDirectory(atPath: source.path) == ["notes"])
        try #require(try Data(contentsOf: notes) == Data("mine".utf8))
        try #require(try Data(contentsOf: log) == Data("other".utf8))
        try #require(try !ServiceHome(home).hasPendingWork())
        try #require(saved.boot.spec.ports.count == (version == 1 ? 0 : 1))
    }
    try trial.finish(.passed)
}

@Test(arguments: ["index", "column", "nonunique", "extra"])
func incompleteLayoutRefusesStartup(_ fault: String) throws {
    let trial = try Evidence.Trial(["boundary/constructed/storage/layout/\(fault)"])
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try Database(home: home).update { rows in
        try rows.execute(
            """
            INSERT INTO launch_deliveries(attempt,project_id,service,container_id,revision,reason,source,state)
            VALUES('a','demo','app','disk','1','policy','source','reserved')
            """
        )
        if fault == "extra" {
            try rows.execute("ALTER TABLE records ADD COLUMN extra TEXT")
        } else if fault == "column" {
            try rows.execute("ALTER TABLE retry_windows DROP COLUMN attempts")
        } else {
            try rows.execute("DROP INDEX launch_reason")
            if fault == "nonunique" {
                try rows.execute(
                    "CREATE INDEX launch_reason ON launch_deliveries(container_id,reason,source)"
                )
            }
        }
    }
    try #require(throws: Problem.self) { try ServiceHome(home).prepare() }
    let raw = try Records(home: home, create: false)
    try #require(
        try raw.select("SELECT attempt FROM launch_deliveries WHERE absence_epoch IS NULL") == [["a"]]
    )
    try trial.finish(.passed)
}

@Test func userTableCannotBeMistakenForSQLiteMetadata() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let raw = try Records(home: home)
    try raw.execute("CREATE TABLE sqliteA (external INTEGER)")
    try #require(throws: Problem.self) { try ServiceHome(home).prepare() }
    try #require(try raw.select("SELECT name FROM sqlite_master") == [["sqliteA"]])
}
