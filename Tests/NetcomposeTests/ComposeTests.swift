import ComposeSpec
import Domain
import Foundation
import Testing

@Test func equivalentComposeSyntax() throws {
    let short = """
        name: demo
        services:
          app:
            image: alpine:3.22
            command: sleep '30'
            depends_on: [db]
            networks: [z, a]
            environment: [FOO=bar]
            dns: 10.0.0.2
          db: {image: alpine:3.22}
        networks: {a: {}, z: {}}
        """

    let long = """
        x-defaults: &base
          image: docker.io/library/alpine:3.22
        name: demo
        networks: {z: {}, a: {}}
        services:
          db: *base
          app:
            <<: *base
            environment: {FOO: "${FOO:-bar}"}
            depends_on: {db: {condition: service_started}}
            command: [sleep, "30"]
            networks: {a: {}, z: {}}
            dns: [10.0.0.2]
        """

    let project = try Compose.parse(short)

    #expect(try Compose.parse(long) == project)
    #expect(try project.order() == ["db", "app"])
    #expect(try Compose.parse(Compose.render(project)) == project)
}


@Test(arguments: [
    "a: {image: alpine, ports: [80]}",
    "a: {image: alpine, depends_on: [b]}",
    "a: {image: alpine, depends_on: [b]}\n  b: {image: alpine, depends_on: [a]}",
    "a: {image: alpine, networks: [unknown]}",
    "a: {image: alpine, depends_on: {b: {condition: service_healthy}}}",
    "a: {image: alpine, image: other}",
    "a: {image: alpine, command: ['${MUST:?required}']}",
    "a: {image: alpine, dns: [10.0.0.999]}",
])
func malformedComposeIsNotSilentlyAccepted(service: String) {
    #expect(throws: (any Error).self) { try Compose.parse("services:\n  " + service) }
}


@Test func variableExpansionIsScalarOnlyAndProcessEnvironmentWins() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    try "IMAGE=alpine\nTAG=old\nEMPTY=\n".write(
        to: dir.appendingPathComponent(".env"),
        atomically: true,
        encoding: .utf8
    )

    let file = dir.appendingPathComponent("compose.yaml")
    try """
    name: test
    services:
      app:
        image: ${IMAGE}:${TAG}
        command: ["sh", "-c", "echo $$FOO"]
        environment:
          FOO: ${EMPTY:-${VALUE}}
          BLANK: ${EMPTY-not-empty}
    """.write(to: file, atomically: true, encoding: .utf8)

    let project = try Compose.load(
        file: file,
        project: "override",
        environment: ["VALUE": "a: b", "TAG": "3.22"]
    )

    #expect(project.name == "override")
    #expect(project.services["app"]?.image == "docker.io/library/alpine:3.22")
    #expect(project.services["app"]?.environment == ["FOO": "a: b", "BLANK": ""])
    #expect(project.services["app"]?.command.last == "echo $FOO")
}


@Test func canonicalOutputPreservesLiteralDollarsAndEscapedArguments() throws {
    let source = #"""
        name: check
        services:
          run:
            image: alpine
            command: ["sh", "-ec", "echo $$VALUE"]
            environment: { VALUE: "$$literal" }
        """#

    let config = try Compose.parse(source)
    #expect(try Compose.parse(Compose.render(config)) == config)
}


@Test func errorsContainSourcePositionAndUnsupportedKey() throws {
    do {
        _ = try Compose.parse("services:\n  server:\n    image: alpine\n    unknown_field: [80]")
        Issue.record("unsupported key accepted")
    } catch {
        let reason = String(describing: error)

        #expect(reason.contains("4:5"))
        #expect(reason.contains("services.server.unknown_field"))
    }
}


@Test(arguments: ["two-node", "development"])
func exampleConfigurationsRoundTrip(_ example: String) throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = root.appendingPathComponent("Examples/\(example)/compose.yml")
    let project = try Compose.load(file: file, environment: [:])

    #expect(try project.order().last == "client")
    #expect(try Compose.parse(Compose.render(project)) == project)
}


@Test func mergedFieldsPreferExplicitThenFirstSource() throws {
    let project = try Compose.parse(
        """
        x-unused: "${UNUSED:?required}"
        x-first: &first {image: first, restart: always}
        x-second: &second {image: second, restart: unless-stopped}
        services:
          app:
            <<: [*first, *second]
            restart: "no"
            environment: {x-custom: literal, BLANK: "", MISSING: null}
        """
    )

    let app = try #require(project.services["app"])
    #expect(app.image == "docker.io/library/first:latest")
    #expect(app.restart == .no)
    #expect(app.environment == ["BLANK": "", "x-custom": "literal"])
    #expect(app.unset == ["MISSING"])
}


@Test func commandOmissionAndClearingSurviveConfig() throws {
    let project = try Compose.parse(
        """
        services:
          inherit: {image: alpine, command: null, entrypoint: null}
          clear: {image: alpine, command: [], entrypoint: [], network_mode: none}
        """
    )

    let inherited = try #require(project.services["inherit"])
    let cleared = try #require(project.services["clear"])
    #expect(!inherited.clearCommand)
    #expect(inherited.entrypoint == nil)
    #expect(cleared.clearCommand)
    #expect(cleared.entrypoint == [])
    #expect(cleared.networks.isEmpty)
    #expect(try Compose.parse(Compose.render(project)) == project)
}


@Test(arguments: [
    ("build: {context: ., typo: true}", "build.typo"),
    ("networks: {default: {ipv4: 10.0.0.2}}", "networks.default.ipv4"),
    ("depends_on: {db: {restart: true}}", "depends_on.db.restart"),
])
func nestedUnsupportedFieldsIncludeFullPath(_ input: String, path: String) {
    do {
        _ = try Compose.parse("services:\n  app:\n    image: alpine\n    " + input)
        Issue.record("Unknown field was accepted")
    } catch {
        #expect(String(describing: error).contains("services.app." + path))
    }
}


@Test func explicitUnattachedSubnetSurvivesRenderingAndIPC() throws {
    let project = try Compose.parse(
        """
        services:
          app: {image: alpine}
        networks:
          later:
            internal: true
            ipam: {config: [{subnet: 192.168.128.0/24}]}
        """
    )
    #expect(project.unattachedNetworks?.first?.subnet == "192.168.128.0/24")
    #expect(try Compose.parse(Compose.render(project)) == project)
    #expect(try JSONDecoder().decode(ProjectSpec.self, from: JSONEncoder().encode(project)) == project)
}
