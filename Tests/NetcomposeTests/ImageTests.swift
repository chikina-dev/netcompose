import ComposeSpec
import Domain
import Foundation
import Images
import Testing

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

    _ = try await ImageCoordinator.execute(
        [.pull("first", fallback: recipe), .pull("second", fallback: recipe)],
        using: tx
    )

    #expect(await tx.built == 1)
    #expect(await tx.published == ["first": "result", "second": "result"])
}


@Test func builderAlwaysDropsItsOwnTemporaryTag() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let dockerfile = temp.appendingPathComponent("Dockerfile")
    try Data("FROM scratch".utf8).write(to: dockerfile)
    let input = BuildRecipe(
        context: temp.path,
        dockerfile: dockerfile.path,
        args: ["MSG": "a b"],
        target: "release"
    )

    let runner = FakeTool()
    let builder = AppleBuilder(tool: runner)

    await #expect(throws: Problem.self) {
        try await builder.export(input, noCache: true, to: temp.appendingPathComponent("export.tar"))
    }

    let calls = await runner.calls
    #expect(calls.count == 3)

    let first = try #require(calls.first)
    let tagIndex = try #require(first.firstIndex(of: "--tag"))
    let tag = first[tagIndex + 1]

    #expect(first.contains("--no-cache"))
    #expect(first.contains("MSG=a b"))
    #expect(first.contains("release"))
    #expect(tag.hasPrefix("netcompose-tmp-"))
    #expect(calls.last == ["image", "delete", "--force", tag])
}


private actor FakeTool: ContainerTool {
    var calls = [[String]]()

    func run(_ args: [String]) throws {
        calls.append(args)
        if args.starts(with: ["image", "save"]) { throw Problem("forced failure") }
    }
}


@Test func missingInitArchiveDoesNotTriggerAnUnrelatedRegistryPull() async throws {
    struct EmptyExport: ContainerTool {
        func run(_ args: [String]) throws {
            #expect(args.starts(with: ["image", "save"]))
            #expect(args.last == ImageCatalog.initImage)
        }
    }

    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let catalog = try ImageCatalog(path: home)

    do {
        try await catalog.bootstrap(layout: nil, container: EmptyExport())
        Issue.record("An empty export must not be accepted")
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
