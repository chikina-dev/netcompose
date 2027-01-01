import Containerization
import ContainerizationOCI
import Foundation
import Images
import Testing

extension Integration.Core {
    @Test func offlineImport() async throws {
        let vm = try Sandbox()
        let archive = try await vm.alpineArchive()
        // Seed only the init image. The application image must stay absent
        // until the CLI imports it, even when the fixture contains both.
        let fixture = try ImageStore(path: vm.home.appendingPathComponent("bootstrap-store"))
        _ = try await fixture.load(from: archive)
        if try await fixture.getOrNil(reference: ImageCatalog.initImage) != nil {
            let bootstrap = vm.home.appendingPathComponent("bootstrap")
            try await fixture.save(references: [ImageCatalog.initImage], out: bootstrap, platform: .current)
            try vm.start(bootstrap)
        } else {
            try vm.start()
        }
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

        try vm.cli("image", "load", archive.path)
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
}


extension Integration.Registry {
    @Test func downloadAndReuseInitImage() async throws {
        let vm = try Sandbox()
        try vm.start()
        #expect(try vm.cli("images").split(separator: "\n").count == 1)
        try vm.stop()

        let store = try ImageStore(path: vm.home.appendingPathComponent("images"))
        #expect(try await store.getOrNil(reference: ImageCatalog.initImage) != nil)

        let disk = vm.home.appendingPathComponent("vminit-\(ImageCatalog.initVersion).ext4")
        let before = try disk.resourceValues(forKeys: [.creationDateKey])
        try vm.start(offline: true)
        let after = try disk.resourceValues(forKeys: [.creationDateKey])
        #expect(before.creationDate == after.creationDate)
        #expect(try vm.cli("images").split(separator: "\n").count == 1)
    }


    @Test func importPinsAndInterruptedPublication() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        let store = try ImageStore(path: vm.home.appendingPathComponent("images"))
        let layout = vm.home.appendingPathComponent("batch")
        try await store.save(references: [Sandbox.alpine], out: layout, platform: .current)
        let file = layout.appendingPathComponent("index.json")
        let image = try await store.get(reference: Sandbox.alpine)
        let manifest = try await image.descriptor(for: .current)

        func write(_ references: [String]) throws {
            let descriptors = references.map { reference in
                var entry = manifest
                entry.annotations = [AnnotationKeys.containerizationImageName: reference]
                return entry
            }
            try JSONEncoder().encode(ContainerizationOCI.Index(manifests: descriptors))
                .write(to: file, options: .atomic)
        }

        let wrongPin = try await image.manifest(for: .current).config.digest
        try write(["localhost/test@\(wrongPin)"])
        #expect(try vm.reject("image", "load", layout.path).contains("digest mismatch"))
        try write(["localhost/test@\(manifest.digest)"])
        try vm.cli("image", "load", layout.path)
        let expected = try vm.cli("images")

        let names = (0..<256).map { "localhost/test:release-\($0)" }
        try write(names)
        let request = vm.command("netcompose", ["image", "load", layout.path])
        request.standardOutput = FileHandle.nullDevice
        request.standardError = FileHandle.nullDevice
        try request.run()

        // Observe a real partially applied batch, without fabricating an undo record.
        let deadline = ContinuousClock.now + .seconds(60)
        while try await store.getOrNil(reference: names[0]) == nil {
            try #require(request.isRunning && ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        try vm.stop(crash: true)
        try waitForExit(request)
        #expect(request.terminationStatus != 0)
        let journal = store.path.appendingPathComponent(".tag-rollback.json")
        try #require(FileManager.default.fileExists(atPath: journal.path))

        try vm.start(offline: true)
        // Check before issuing any command that would independently call recover().
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try await store.getOrNil(reference: names[0]) == nil)
        #expect(try vm.cli("images") == expected)
    }


    @Test func registryAndBuild() throws {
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
        #expect(try vm.cli("up", "-d", "base").contains("Pulled " + Sandbox.alpine))
        #expect(try vm.cli("pull", "base").contains("Pulled " + Sandbox.alpine))
        try vm.cli("up", "--build", "-d", "app")
        let previous = try vm.cli("images")
        let boot = try vm.cli("exec", "app", "cat", "/proc/sys/kernel/random/boot_id")
        try vm.cli("up", "--build", "-d", "app")
        #expect(try vm.cli("exec", "app", "cat", "/proc/sys/kernel/random/boot_id") == boot)
        #expect(try vm.cli("images") == previous)

        try "INVALIDCOMMAND fail".write(to: dockerfile, atomically: true, encoding: .utf8)
        let failure = try vm.reject("up", "--build", "-d", "app")
        #expect(failure.lowercased().contains("invalidcommand"))
        #expect(try vm.cli("images") == previous)
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v1")

        try recipe.write(to: dockerfile, atomically: true, encoding: .utf8)
        vm.environment["VERSION"] = "v2"
        try vm.cli("build", "--no-cache", "app")
        #expect(try vm.reject("up", "-d", "app").contains("image digest"))
        let rejected = try vm.capture(["up", "--build", "app"])
        #expect(rejected.code != 0)
        #expect(rejected.text.contains("Built docker.io/library/demo-app:latest"))
        #expect(rejected.diagnostic.contains("image digest"))
        #expect(rejected.diagnostic.contains("Prepared images were kept"))
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v1")
        try vm.cli("down", "app")
        try vm.cli("up", "-d", "app")
        #expect(try vm.cli("exec", "app", "cat", "/release") == "v2")

        try vm.cli("down", "--rmi", "local")
        #expect(try vm.cli("images").contains(Sandbox.alpine))
        #expect(try !vm.cli("images").contains("demo-app:latest"))

        try vm.cli("-p", "peer", "up", "-d", "base")
        try vm.cli("-p", "peer", "stop", "base")
        try vm.cli("up", "-d", "base")
        #expect(try vm.cli("down", "--rmi", "all").contains("Kept " + Sandbox.alpine))
        #expect(try vm.cli("-p", "peer", "down", "--rmi", "all").contains("Removed " + Sandbox.alpine))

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


extension Integration.BuildKit {
    @Test func directBuildKit() throws {
        let vm = try Sandbox()
        let context = vm.home.appendingPathComponent("input")
        let source = context.appendingPathComponent("version")
        let definition = vm.home.appendingPathComponent("External")
        let manager = FileManager.default

        try manager.createDirectory(at: context, withIntermediateDirectories: false)
        try Data("v1".utf8).write(to: source)
        try Data("private".utf8).write(to: context.appendingPathComponent("secret"))
        try Data("version".utf8).write(to: context.appendingPathComponent(".dockerignore"))
        try Data("*\n!version\n".utf8).write(to: definition.appendingPathExtension("dockerignore"))
        try """
        FROM alpine:3.22
        COPY . /data
        RUN test ! -e /data/secret && test ! -e /data/External && cat /proc/sys/kernel/random/uuid > /stamp
        RUN ip -4 route get 1.1.1.1 > /builder-route
        """.write(to: definition, atomically: true, encoding: .utf8)
        try """
        name: direct
        services:
          app:
            build: {context: input, dockerfile: ../External}
            network_mode: none
            command: [sleep, "3600"]
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        var builderAddress: String?
        func build(_ version: String, noCache: Bool = false) throws -> String {
            if noCache {
                try vm.cli("build", "--no-cache")
                try vm.cli("up", "-d")
            } else {
                try vm.cli("up", "--build", "-d")
            }
            #expect(try vm.cli("exec", "app", "cat", "/data/version") == version)
            if noCache {
                let route = try vm.cli("exec", "app", "cat", "/builder-route")
                builderAddress = route.firstMatch(of: /src ([0-9.]+)/).map { String($0.1) }
            }
            let stamp = try vm.cli("exec", "app", "cat", "/stamp")
            try vm.cli("down")
            return stamp
        }

        try vm.start()
        #expect(!manager.fileExists(atPath: vm.home.path + "/builder"))
        let initial = try build("v1")
        #expect(try build("v1") == initial)
        try vm.stop()

        try vm.start()
        #expect(try build("v1") == initial)
        try Data("v2".utf8).write(to: source)
        let changed = try build("v2")
        #expect(changed != initial)
        #expect(try build("v2", noCache: true) != changed)

        let original = try Data(contentsOf: definition)
        let address = try #require(builderAddress)
        let token = UUID().uuidString
        let builder = vm.home.appendingPathComponent("builder")
        let disks = try manager.contentsOfDirectory(at: builder, includingPropertiesForKeys: nil)
        let working = try #require(disks.first { $0.lastPathComponent.hasPrefix(".working-") })
        let cache = try #require(disks.first { $0.lastPathComponent.hasPrefix("buildkit-") })
        let checkpoint = try #require(
            manager.attributesOfItem(atPath: cache.path)[.systemFileNumber] as? NSNumber
        )

        // Only the running step can answer the probe on this private builder VM.
        try """
        FROM alpine:3.22
        COPY . /data
        RUN echo \(token) | nc -l -p 41853 && sleep 90
        """.write(to: definition, atomically: true, encoding: .utf8)
        let request = vm.command("netcompose", ["build", "--no-cache"])
        request.standardError = FileHandle.nullDevice
        try request.run()
        let store = vm.home.appendingPathComponent("images")
        func pending() throws -> [URL] {
            try manager.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".staging-") }
        }
        try eventually(timeout: 40) {
            try #require(request.isRunning)
            let result = try vm.capture(["-G", "1", "-w", "1", address, "41853"], executable: "/usr/bin/nc")
            return result.text == token
        }
        try vm.stop(crash: true)
        try waitForExit(request)
        #expect(request.terminationStatus != 0)
        #expect(try !pending().isEmpty)

        try original.write(to: definition)
        try vm.start()
        #expect(try pending().isEmpty)
        #expect(!manager.fileExists(atPath: working.path))
        #expect(
            try manager.attributesOfItem(atPath: cache.path)[.systemFileNumber] as? NSNumber == checkpoint
        )
        try Data("v1".utf8).write(to: source)
        #expect(try build("v1") == initial)
        try vm.stop()
    }
}
