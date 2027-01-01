import ComposeSpec
import Domain
import Foundation
import Testing

@testable import AppleRuntime

@Test(arguments: [Int32.min, -1, 0, 1])
func invalidExecLeadersNeverProduceASignalTarget(_ pid: Int32) {
    #expect(ExecGroupID(leader: pid, inode: 42) == nil)
}


@Test func execSignalRequiresTheOriginalGroupLeader() throws {
    #expect(ExecGroupID(leader: 43, inode: 0) == nil)
    let group = try #require(ExecGroupID(leader: 43, inode: 9001))
    #expect(group.signalTarget(currentInode: 9001) == -43)
    #expect(group.signalTarget(currentInode: 9002) == nil)
}


@Test func developmentOptionsNormalizeAndRoundTrip() throws {
    let short = """
        services:
          app:
            image: alpine
            volumes: ["./data:/data", "../config:/config:ro"]
            ports: ["127.0.0.1:8080:80", "5353:53/udp"]
        """
    let long = """
        services:
          app:
            image: alpine
            volumes:
              - {type: bind, source: /labs/demo/data, target: /data}
              - {type: bind, source: /labs/config, target: /config, read_only: true}
            ports:
              - {host_ip: 127.0.0.1, published: 8080, target: 80, protocol: tcp}
              - {published: "5353", target: 53, protocol: udp}
        """

    let base = URL(fileURLWithPath: "/labs/demo", isDirectory: true)
    let project = try Compose.parse(short, base: base)
    #expect(try Compose.parse(long) == project)
    #expect(try Compose.parse(Compose.render(project)) == project)

    let previous = try Compose.parse("services: {app: {image: alpine}}")
    let old = try #require(previous.services["app"])
    let app = try #require(project.services["app"])
    #expect(Set(app.differences(from: old)) == ["ports", "volumes"])
    #expect(try JSONDecoder().decode(Spec.self, from: JSONEncoder().encode(app)) == app)
}


@Test(arguments: [
    "ports: ['0.0.0.0:8000:80']", "ports: ['5000:0']", "ports: ['65536:53']",
    "ports: ['-1:80']", "ports: ['8000:80/sctp']", "ports: ['8000:80', '8000:81/tcp']",
    "ports: ['8000:80'], network_mode: none", "ports: [{target: 80, published: '80', mode: host}]",
    "volumes: ['data:/data']", "volumes: ['./a:relative']", "volumes: ['./a:/a:unknown']",
    "volumes: ['./a:/etc/hosts']", "volumes: ['./a:/data', './b:/data/']",
    "volumes: [{type: volume, source: foo, target: /bar}]", "volumes: ['./a:/']",
])
func rejectsUnsupportedDevelopmentOptions(_ options: String) {
    #expect(throws: Problem.self) {
        try Compose.parse("services: {app: {image: alpine, \(options)}}")
    }
}


@Test func publishedPortsMustBeUniqueAcrossServices() throws {
    let yaml = """
        services:
          web: {image: alpine, ports: ["8080:80"]}
          api: {image: alpine, ports: ["127.0.0.1:8080:8000/tcp"]}
        """
    #expect(throws: Problem.self) { try Compose.parse(yaml) }
    _ = try Compose.parse(yaml.replacingOccurrences(of: "/tcp", with: "/udp"))
}


@Test func legacySpecsDoNotAcquireHostResources() throws {
    let spec = Spec(image: "alpine", command: ["sleep", "100"])
    let encoded = try JSONEncoder().encode(spec)
    var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    fields.removeValue(forKey: "ports")
    fields.removeValue(forKey: "mounts")

    let legacy = try JSONSerialization.data(withJSONObject: fields)
    #expect(try JSONDecoder().decode(Spec.self, from: legacy) == spec)
}


@Test func configDoesNotCreateBindSources() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    let document = """
        services:
          app:
            image: alpine
            volumes:
              - ./created:/data
              - type: bind
                source: ./missing
                target: /config
                bind: {create_host_path: false}
        """

    let project = try Compose.parse(document, base: base)
    let mounts = try #require(project.services["app"]).mounts
    #expect(mounts.filter(\.createHostPath).map(\.target) == ["/data"])
    #expect(try Compose.parse(Compose.render(project)) == project)
    #expect(!FileManager.default.fileExists(atPath: base.path))
}


@Test(arguments: [true, false])
func bindMountChangesCompareTheActualPathBytes(changeSource: Bool) throws {
    func config(_ name: String) -> BootConfig {
        let source = changeSource ? "/tmp/\(name)" : "/tmp/input"
        let target = changeSource ? "/input" : "/\(name)"
        let mount = BindMount(source: source, target: target, readOnly: false, createHostPath: false)
        let spec = Spec(image: "test", command: ["run"], mounts: [mount])
        return BootConfig(spec: spec, digest: "same", arguments: ["run"])
    }

    let old = config("caf\u{00e9}")
    let new = config("cafe\u{0301}")
    #expect(!old.canReuse(new))
    #expect(new.spec.differences(from: old.spec) == ["volumes"])
}
