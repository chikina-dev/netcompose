import Domain
import Foundation
import Images
import Testing

extension Integration {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_REGISTRY"] == "1"))
    func downloadAndReuseInitImage() async throws {
        actor EmptyLocalStore: ContainerTool {
            var calls = [[String]]()

            func run(_ args: [String]) throws {
                calls.append(args)
                throw Problem("No local vminit image")
            }
        }

        let vm = try Sandbox()
        let path = vm.home.appendingPathComponent("images")
        let local = EmptyLocalStore()

        let catalog = try ImageCatalog(path: path)
        try await catalog.bootstrap(layout: nil, container: local)
        #expect(try await catalog.store.getOrNil(reference: ImageCatalog.initImage) != nil)
        #expect(try await catalog.list().isEmpty)

        let reopened = try ImageCatalog(path: path)
        try await reopened.bootstrap(layout: nil, container: local)
        let calls = await local.calls
        #expect(calls.count == 1)
        #expect(calls.first?.last == ImageCatalog.initImage)

        try vm.start()
        #expect(try vm.cli("images").split(separator: "\n").count == 1)
    }


    @Test func offlineImport() throws {
        let vm = try Sandbox()
        try vm.start()
        try """
        name: offline
        services:
          app:
            image: alpine:3.22
            pull_policy: never
            command: [sleep, "3600"]
            network_mode: none
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        #expect(try vm.reject("up", "-d").contains("pull_policy: never"))
        #expect(!FileManager.default.fileExists(atPath: vm.home.path + "/projects/offline/containers/app"))

        try vm.cli("image", "load", vm.alpineArchive().path)
        try vm.cli("up", "-d")
        #expect(try vm.cli("exec", "app", "cat", "/etc/alpine-release").hasPrefix("3.22."))

        let cached = try vm.cli("images")
        try Data("invalid".utf8).write(to: vm.home.appendingPathComponent("bad.tar"))
        try vm.reject("image", "load", "bad.tar")
        #expect(try vm.cli("images") == cached)

        try vm.cli("down")
        try vm.stop()
        try vm.start()
        try vm.cli("up", "-d")
        try vm.cli("down", "--rmi", "all")
        #expect(try vm.cli("images").split(separator: "\n").count == 1)
    }


    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_REGISTRY"] == "1"))
    func registryAndBuild() throws {
        let vm = try Sandbox()
        try vm.start()
        let context = vm.home.appendingPathComponent("image test")
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: false)
        let dockerfile = context.appendingPathComponent("Containerfile")
        let recipe = """
            FROM alpine:3.22 AS runtime
            ARG VERSION
            RUN echo "$VERSION" > /release
            FROM scratch
            """
        try recipe.write(to: dockerfile, atomically: true, encoding: .utf8)
        let yaml = """
            name: demo
            services:
              base:
                image: alpine:3.22
                command: [sleep, "3600"]
                network_mode: none
              app:
                build:
                  context: image test
                  dockerfile: Containerfile
                  args: {VERSION: "${VERSION:-v1}"}
                  target: runtime
                command: [sleep, "3600"]
                network_mode: none
            """
        try yaml.write(to: vm.file, atomically: true, encoding: .utf8)
        #expect(try vm.cli("up", "-d", "base").contains("Pulled " + Self.alpine))
        #expect(try vm.cli("pull", "base").contains("Pulled " + Self.alpine))
        try vm.cli("up", "--build", "-d", "app")
        let previous = try vm.cli("images")

        try "INVALIDCOMMAND fail".write(to: dockerfile, atomically: true, encoding: .utf8)
        #expect(try vm.reject("up", "--build", "-d", "app").contains("container build exited"))
        #expect(try vm.cli("images") == previous)
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v1")

        try recipe.write(to: dockerfile, atomically: true, encoding: .utf8)
        vm.environment["VERSION"] = "v2"
        try vm.cli("build", "--no-cache", "app")
        #expect(try vm.reject("up", "-d", "app").contains("image digest"))
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v1")
        try vm.cli("down", "app")
        try vm.cli("up", "-d", "app")
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v2")

        try vm.cli("down", "--rmi", "local")
        #expect(try vm.cli("images").contains(Self.alpine))
        #expect(try !vm.cli("images").contains("demo-app:latest"))

        try vm.cli("-p", "peer", "up", "-d", "base")
        try vm.cli("-p", "peer", "stop", "base")
        try vm.cli("up", "-d", "base")
        #expect(try vm.cli("down", "--rmi", "all").contains("Kept " + Self.alpine))
        #expect(try vm.cli("-p", "peer", "down", "--rmi", "all").contains("Removed " + Self.alpine))

        let fallback = yaml.replacingOccurrences(
            of: "  app:\n",
            with: "  app:\n    image: alpine:netcompose-missing-test-tag\n"
        )
        try fallback.write(to: vm.file, atomically: true, encoding: .utf8)
        #expect(
            try vm.cli("up", "-d", "app").contains(
                "Built docker.io/library/alpine:netcompose-missing-test-tag"
            )
        )
        try vm.cli("down", "--rmi", "all")
    }
}
