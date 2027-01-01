import ComposeSpec
import Containerization
import Domain
import Foundation
import SpecRules
import Testing

import struct ContainerizationOCI.Descriptor
import struct ContainerizationOCI.MediaTypes

@_spi(DaemonHost) @testable import Images

@Test func buildInputUsesProjectRootAndRoundTrips() throws {
    let spec = try Compose.parse(
        """
        name: demo
        services:
          one:
            build: ./app
          two:
            image: custom:v1
            pull_policy: build
            build:
              context: app/../app
              dockerfile: Dockerfile
              args: ["KEY=${KEY:-default}", PROVIDED]
              target: dev
        """,
        environment: ["PROVIDED": "hello"],
        base: URL(fileURLWithPath: "/tmp/sample", isDirectory: true)
    )

    #expect(spec.services["one"]?.image == "docker.io/library/demo-one:latest")

    let two = try #require(spec.sources["two"]?.build)
    #expect(two.context == "/tmp/sample/app")
    #expect(two.dockerfile == "/tmp/sample/app/Dockerfile")
    #expect(two.args == ["KEY": "default", "PROVIDED": "hello"])

    #expect(try Compose.parse(Compose.render(spec)) == spec)
}


@Test func rejectsCompetingBuildersBeforeStarting() {
    #expect(throws: Problem.self) {
        try Compose.parse(
            """
            services:
              a: {image: app:v1, build: ./a}
              b: {image: docker.io/library/app:v1, build: ./b}
            """
        )
    }
}


private let target = "docker.io/library/tool:v1"
private let recipe = BuildRecipe(context: "/app", dockerfile: "/app/Dockerfile")

@Test func fourServicesShareOneBuildAndMultipleTags() throws {
    var services = [String: Spec]()
    var sources = [String: ImageSource]()

    for name in ["proxy", "one", "two", "client"] {
        services[name] = Spec(image: name == "client" ? "local/app:two" : target, command: [])
        sources[name] = ImageSource(build: recipe)
    }

    let project = ProjectSpec(name: "test", services: services, sources: sources)
    let jobs = try ImagePlan.jobs(project, intent: .up(build: true), cached: [])

    #expect(jobs == [.build(recipe, [target, "local/app:two"], noCache: false)])
    #expect(
        try ImagePlan.jobs(project, intent: .build(noCache: true), selected: ["client"], cached: []) == [
            .build(recipe, ["local/app:two"], noCache: true)
        ]
    )
}


@Test func pullPolicyIsIndependentOfServiceOrdering() throws {
    func plan(
        _ policy: PullPolicy?,
        cached: Bool = true,
        image: String = target,
        build: BuildRecipe? = nil
    ) throws -> [ImageJob] {
        let spec = ProjectSpec(
            name: "test",
            services: ["app": Spec(image: image, command: [])],
            sources: ["app": ImageSource(build: build, policy: policy)]
        )
        return try ImagePlan.jobs(spec, intent: .up(build: false), cached: cached ? [image] : [])
    }

    #expect(try plan(nil).isEmpty)
    #expect(try plan(.missing, cached: false) == [.pull(target, fallback: nil)])
    #expect(try plan(.always) == [.pull(target, fallback: nil)])

    #expect(try plan(.never).isEmpty)
    #expect(throws: Problem.self) { try plan(.never, cached: false) }

    #expect(try plan(.missing, image: "tool:latest") == [.pull("tool:latest", fallback: nil)])
    #expect(try plan(nil, cached: false, build: recipe) == [.pull(target, fallback: recipe)])
    #expect(try plan(.build, build: recipe) == [.build(recipe, [target], noCache: false)])
}


private actor StubTransaction: ImageTransaction {
    var built = 0
    var published = ["previous": "v1"]

    func fetch(_ tag: String) throws -> String? {
        if tag == "offline" || tag == "unauthorized" { throw Problem(tag) }
        return tag == "ok" ? "remote" : nil
    }

    func build(_ recipe: BuildRecipe, noCache: Bool) throws -> String {
        built += 1
        if recipe.target == "fail" { throw Problem("bad stage") }
        return "result"
    }

    func publish(_ images: [String: String]) { published = images }
}


@Test func networkAndAuthErrorsNeverTriggerBuildFallback() async throws {
    for tag in ["offline", "unauthorized"] {
        let tx = StubTransaction()

        await #expect(throws: Problem.self) {
            try await ImageCoordinator.execute([.pull(tag, fallback: recipe)], using: tx)
        }

        #expect(await tx.built == 0)
        #expect(await tx.published == ["previous": "v1"])
    }
}


@Test func failedBatchKeepsPreviousTags() async throws {
    let tx = StubTransaction()
    let failure = BuildRecipe(context: "/app", dockerfile: "/app/Dockerfile", target: "fail")

    await #expect(throws: Problem.self) {
        try await ImageCoordinator.execute(
            [
                .pull("ok", fallback: nil), .build(recipe, ["previous"], noCache: false),
                .build(failure, ["broken"], noCache: false),
            ],
            using: tx
        )
    }

    #expect(await tx.published == ["previous": "v1"])
}


@Test func notFoundBuildsOnceForAllMissingTags() async throws {
    let tx = StubTransaction()

    let report = try await ImageCoordinator.execute(
        [.pull("first", fallback: recipe), .pull("second", fallback: recipe)],
        using: tx
    )

    #expect(report == ["Built first, second"])
    #expect(await tx.built == 1)
    #expect(await tx.published == ["first": "result", "second": "result"])
}


@Test func missingBootstrapLayoutFailsBeforeFetching() async throws {
    struct UnusedBuilder: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Bootstrapping must not run a build")
        }
    }

    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let catalog = try ImageCatalog(path: home, builder: UnusedBuilder())

    do {
        try await catalog.bootstrap(layout: home.appendingPathComponent("missing.tar"))
        Issue.record("A missing layout must not be accepted")
    } catch {
        #expect(String(describing: error).contains("OCI input does not exist"))
    }

    #expect(try await catalog.store.getOrNil(reference: ImageCatalog.initImage) == nil)
    let entries = try FileManager.default.contentsOfDirectory(atPath: home.path)
    #expect(!entries.contains { $0.hasPrefix(".staging-") })
}


@Test func implicitLocalBuildNeverUsesRegistry() throws {
    let plan = try Compose.parse("name: lab\nservices:\n  web:\n    build: .")
    let build = try #require(plan.sources["web"]?.build)
    let image = try #require(plan.services["web"]?.image)

    #expect(
        try ImagePlan.jobs(plan, intent: .up(build: false), cached: []) == [
            .build(build, [image], noCache: false)
        ]
    )
    #expect(try ImagePlan.jobs(plan, intent: .up(build: false), cached: [image]).isEmpty)
    #expect(try ImagePlan.jobs(plan, intent: .pull, cached: []).isEmpty)
}


@Test func implicitNeverRequiresCacheUnlessBuildRequested() throws {
    let project = try Compose.parse("name: lab\nservices:\n  app: {build: ., pull_policy: never}")
    let image = try #require(project.services["app"]?.image)
    let recipe = try #require(project.sources["app"]?.build)

    #expect(throws: Problem.self) { try ImagePlan.jobs(project, intent: .up(build: false), cached: []) }
    #expect(try ImagePlan.jobs(project, intent: .up(build: false), cached: [image]).isEmpty)
    for intent: ImageIntent in [.up(build: true), .build(noCache: false)] {
        #expect(
            try ImagePlan.jobs(project, intent: intent, cached: []) == [
                .build(recipe, [image], noCache: false)
            ]
        )
    }
}


@Test func registryNamesAndDigests() throws {
    let digest = "sha256:" + String(repeating: "a", count: 64)

    #expect(try ImageName.normalize("alpine") == "docker.io/library/alpine:latest")
    #expect(try ImageName.normalize("registry-1.docker.io/alpine:3.22") == "docker.io/library/alpine:3.22")
    #expect(try ImageName.normalize("team/tool") == "docker.io/team/tool:latest")
    #expect(try ImageName.normalize("alpine@" + digest) == "docker.io/library/alpine@" + digest)
    #expect(try ImageName.normalize("localhost:5000/tool:dev") == "localhost:5000/tool:dev")
}


@Test(arguments: [
    "image: alpine, pull_policy: daily",
    "image: alpine, pull_policy: build",
    "build: {context: ., ssh: default}",
    "build: {context: ., args: ['=no']}",
    "build: https://example.org/example.git",
    "build: {dockerfile_inline: 'FROM scratch'}",
    "build: ., pull_policy: always",
])
func rejectsUnsupportedAcquisitionOptions(_ fields: String) {
    #expect(throws: (any Error).self) {
        try Compose.parse("services:\n  app: {\(fields)}")
    }
}


@Test func bootIdentityDistinguishesManifestFromIndex() {
    let spec = Spec(image: "demo", command: ["app"])
    func boot(_ index: String, _ manifest: String?, command: String = "app") -> BootConfig {
        BootConfig(spec: spec, digest: index, manifestDigest: manifest, arguments: [command])
    }

    let current = boot("index1", "v1")
    #expect(current.canReuse(boot("index2", "v1")))
    #expect(!current.canReuse(boot("index2", "v2")))
    #expect(!current.canReuse(boot("index2", "v1", command: "other")))
    #expect(current != boot("index2", "v1"))
    #expect(boot("index1", nil).canReuse(current))
    #expect(!boot("index2", nil).canReuse(current))
}


@Test func interruptedTagUpdateRestoresTheWholeBatch() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try ImageStore(path: home)
    let publication = TagPublication(store: store)

    let old = Descriptor(
        mediaType: MediaTypes.index,
        digest: "sha256:" + String(repeating: "a", count: 64),
        size: 42
    )
    let new = Descriptor(
        mediaType: MediaTypes.index,
        digest: "sha256:" + String(repeating: "b", count: 64),
        size: 54
    )
    let previous = [
        TagPublication.Entry(tag: "one", descriptor: old),
        TagPublication.Entry(tag: "two", descriptor: old),
        TagPublication.Entry(tag: "three", descriptor: nil),
    ]
    try await publication.commit(previous)

    // Simulate termination after only part of a batch reached the live store.
    try JSONEncoder().encode(previous).write(to: publication.journal, options: .atomic)
    try await store.create(description: .init(reference: "one", descriptor: new))
    try await store.create(description: .init(reference: "three", descriptor: new))
    try await store.delete(reference: "two")

    let reopened = try ImageStore(path: home)
    let recovery = TagPublication(store: reopened)
    try await recovery.recover()
    try await recovery.recover()
    let restored = try await reopened.list()
    #expect(Set(restored.map(\.reference)) == ["one", "two"])
    #expect(restored.allSatisfy { $0.digest == old.digest })
    #expect(!FileManager.default.fileExists(atPath: recovery.journal.path))
}


@Test func processInputsUseExactBytes() throws {
    let first = "\u{e9}"
    let second = "e\u{301}"
    let recipes = [first, second].map {
        BuildRecipe(
            context: "/src",
            dockerfile: "/src/Dockerfile",
            args: ["KEY": $0]
        )
    }
    #expect(Set(recipes).count == 2)
    let a = Spec(image: "a", command: ["run"])
    let b = Spec(image: "b", command: ["run"])
    let project = ProjectSpec(
        name: "p",
        services: ["a": a, "b": b],
        sources: ["a": ImageSource(build: recipes[0]), "b": ImageSource(build: recipes[1])]
    )
    #expect(try ImagePlan.jobs(project, intent: .build(noCache: false), cached: []).count == 2)
    func boot(_ args: [String], _ env: [String]) -> BootConfig {
        BootConfig(spec: a, digest: "image", arguments: args, environment: env)
    }
    #expect(!boot([first], []).canReuse(boot([second], [])))
    #expect(!boot([], ["K=" + first]).canReuse(boot([], ["K=" + second])))
}


@Test func implicitTagsAreOwnedByProjectAndService() throws {
    let owner = try Compose.parse("name: a-b\nservices:\n  c: {build: .}")
    let peer = try Compose.parse("name: a\nservices:\n  b-c: {build: .}")
    let tag = try #require(owner.services["c"]?.image)
    #expect(peer.services["b-c"]?.image == tag)
    func owners(
        _ project: ProjectSpec,
        intent: ImageIntent = .up(build: false),
        cached: [String: Descriptor]
    ) throws -> GeneratedTags {
        let plan = try ImagePlan(project, intent: intent, selected: [], cached: Set(cached.keys))
        return try GeneratedTags(plan: plan, cached: cached)
    }
    let tags = try owners(owner, cached: [:])
    let raw = Descriptor(
        mediaType: MediaTypes.index,
        digest: "sha256:" + String(repeating: "1", count: 64),
        size: 100
    )
    let owned = tags.recordingOwner(of: tag, on: raw)
    let cached = [tag: owned]
    _ = try owners(owner, intent: .up(build: false), cached: cached)
    #expect(throws: Problem.self) {
        try owners(peer, intent: .up(build: false), cached: cached)
    }
    #expect(throws: Problem.self) {
        try owners(peer, intent: .build(noCache: false), cached: cached)
    }
    let explicit = try Compose.parse("name: a\nservices:\n  b-c: {image: a-b-c:latest}")
    _ = try owners(explicit, intent: .up(build: false), cached: cached)
    let republished = GeneratedTags().recordingOwner(of: tag, on: owned)
    #expect(republished.digest == raw.digest)
    #expect(republished.annotations?[GeneratedTags.ownerKey] == nil)
    #expect(!GeneratedTags.isLegacy(republished))
    #expect(tags.recordingOwner(of: tag, on: republished) == owned)
}


@Test func explicitPeerSharesTheGeneratedImageEvenWhenSelectedAlone() throws {
    let yaml = """
        name: demo
        services:
          app: {build: .}
          peer: {image: demo-app:latest}
        """
    let project = try Compose.parse(yaml)
    let recipe = try #require(project.sources["app"]?.build)
    let name = try #require(project.services["peer"]?.image)

    for selected: [String] in [[], ["app"], ["peer"]] {
        let plan = try ImagePlan(project, intent: .up(build: false), selected: selected, cached: [])
        #expect(plan.jobs == [.build(recipe, [name], noCache: false)])
        #expect(plan.generatedOwners[name] == "demo/app")
        #expect(try ImagePlan.jobs(project, intent: .pull, selected: selected, cached: []).isEmpty)
        #expect(
            try ImagePlan.jobs(project, intent: .up(build: false), selected: selected, cached: [name]).isEmpty
        )
    }

    let forced = try Compose.parse(
        yaml.replacingOccurrences(
            of: "image: demo-app:latest",
            with: "image: demo-app:latest, pull_policy: build"
        )
    )
    #expect(
        try ImagePlan.jobs(forced, intent: .up(build: false), selected: ["peer"], cached: [name]) == [
            .build(recipe, [name], noCache: false)
        ]
    )
    let conflict = yaml.replacingOccurrences(
        of: "image: demo-app:latest",
        with: "image: demo-app:latest, pull_policy: always"
    )
    #expect(throws: Problem.self) { try Compose.parse(conflict) }
}


@Test func localRemovalChecksLiveOwnerAndLegacyDigest() async throws {
    struct NoBuild: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Unexpected build")
        }
    }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let catalog = try ImageCatalog(path: path, builder: NoBuild())
    let tag = "docker.io/library/p-app:latest"
    let spec = Spec(image: tag, command: ["run"], generatedTag: true)
    let old = Descriptor(
        mediaType: MediaTypes.index,
        digest: "sha256:" + String(repeating: "1", count: 64),
        size: 100
    )
    let new = Descriptor(
        mediaType: MediaTypes.index,
        digest: "sha256:" + String(repeating: "2", count: 64),
        size: 100
    )
    let use = ImageUse(
        project: "p",
        service: "app",
        boot: BootConfig(spec: spec, digest: old.digest, arguments: ["run"])
    )

    let peer = ImageUse(
        project: "p",
        service: "peer",
        boot: BootConfig(spec: Spec(image: tag, command: ["run"]), digest: old.digest, arguments: ["run"])
    )
    let other = ImageUse(
        project: "other",
        service: "app",
        boot: BootConfig(spec: spec, digest: old.digest, arguments: ["run"])
    )

    try await catalog.store.create(description: .init(reference: tag, descriptor: old))
    try await catalog.adoptLegacyTags([use, peer, other])
    let ambiguous = try await catalog.store.get(reference: tag)
    #expect(ambiguous.descriptor.annotations?[GeneratedTags.ownerKey] == nil)
    #expect(peer.matches(old))

    let foreignPeer = ImageUse(
        project: "other",
        service: "peer",
        boot: BootConfig(spec: Spec(image: tag, command: ["run"]), digest: old.digest, arguments: ["run"])
    )
    try await catalog.adoptLegacyTags([use, foreignPeer])
    let unclaimed = try await catalog.store.get(reference: tag)
    #expect(unclaimed.descriptor.annotations?[GeneratedTags.ownerKey] == nil)

    try await catalog.adoptLegacyTags([use, peer])
    let adopted = try await catalog.store.get(reference: tag)
    #expect(adopted.descriptor.annotations?[GeneratedTags.ownerKey] == "p/app")

    try await catalog.store.create(description: .init(reference: tag, descriptor: new))
    try await catalog.adoptLegacyTags([use])
    #expect(try await catalog.remove([use], protecting: []) == ["Kept \(tag) (ownership changed)"])
    #expect(try await catalog.remove([peer], protecting: []) == ["Kept \(tag) (digest changed)"])
    #expect(try await catalog.store.get(reference: tag).digest == new.digest)
}


@Test func catalogAdoptionSharesPublicationWithReopenedHandles() async throws {
    struct UnusedBuilder: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Unexpected build")
        }
    }
    let trial = try Evidence.Trial(["boundary/executed/catalog/overlap"])
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let catalog = try ImageCatalog(path: path, builder: UnusedBuilder())
    let reopened = try ImageCatalog(path: path, builder: UnusedBuilder())
    let writer = TagPublication(store: catalog.store)
    let tags = (0..<64).map { "localhost/test:review-\($0)" }
    func entries(_ byte: String) -> [TagPublication.Entry] {
        let descriptor = Descriptor(
            mediaType: MediaTypes.index,
            digest: "sha256:" + String(repeating: byte, count: 64),
            size: 54
        )
        return tags.map { TagPublication.Entry(tag: $0, descriptor: descriptor) }
    }
    try await writer.commit(entries("a"))
    let updated = entries("b")
    let expected = try #require(updated.first?.descriptor?.digest)
    async let publication: Void = writer.commit(updated)
    let deadline = ContinuousClock.now + .seconds(5)
    while try await catalog.store.get(reference: tags[0]).digest != expected {
        try #require(ContinuousClock.now < deadline)
        await Task.yield()
    }
    try await reopened.adoptLegacyTags([])
    let observed = try await reopened.list()
    try await publication
    try #require(observed.count == tags.count)
    try #require(observed.allSatisfy { $0.hasSuffix(expected) })
    try #require(!FileManager.default.fileExists(atPath: writer.journal.path))
    try trial.finish(.passed)
}
