import ContainerizationArchive
import Domain
import Foundation
import Testing

@testable import BuildKit

struct BuildKitTests {
    @Test(arguments: [false, true])
    func buildRequestMapsFrontendOptions(noCache: Bool) throws {
        let recipe = BuildRecipe(
            context: "/src",
            dockerfile: "/outside/Containerfile",
            args: ["A": "1=2"],
            target: "app"
        )
        let request = BKSolve(recipe, noCache: noCache, inputID: "input")
        #expect(request.frontend == "dockerfile.v0")
        #expect(request.frontendAttrs["context"] == "http://buildkit-session/input")
        #expect(request.frontendAttrs["dockerfilekey"] == "dockerfile")
        #expect(request.frontendAttrs["filename"] == "Containerfile")
        #expect(request.frontendAttrs["build-arg:A"] == "1=2")
        #expect(request.frontendAttrs["target"] == "app")
        #expect(request.frontendAttrs["platform"] == "linux/arm64")
        #expect(request.frontendAttrs["no-cache"] == (noCache ? "" : nil))
        #expect(request.ref != request.session)
        #expect(request.exporters.count == 1)
        #expect(request.exporters.first?.type == "oci")
        #expect(request.exporters.first?.attrs["tar"] == "true")
    }


    @Test func dockerIgnoreFollowsRuleOrderAndRejectsUnsupportedPatterns() throws {
        let rules = try DockerIgnore("\u{feff}**/*.key\r\n# comment\n/dir/\n!dir/safe?\ndir/safe2\n")
        #expect(rules.selection(for: "private.key") == .skip)
        #expect(rules.selection(for: "a/b/c/private.key") == .skip)
        #expect(rules.selection(for: "dir/sub/file") == .skip)
        #expect(rules.selection(for: "dir/safe1") == .include)
        #expect(rules.selection(for: "dir/safe2") == .skip)
        #expect(rules.selection(for: "sub/dir/file") == .include)
        for pattern in ["!", "../escape", "a**b", "[abc]", "x\\y"] {
            #expect(throws: Problem.self) { try DockerIgnore(pattern) }
        }
    }


    @Test func buildContextRespectsOverridesAndSymlinks() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let context = root.appendingPathComponent("build context")
        let definition = root.appendingPathComponent("Containerfile")

        try manager.createDirectory(
            at: context.appendingPathComponent("dir/empty"),
            withIntermediateDirectories: true
        )
        try "FROM scratch".write(to: definition, atomically: true, encoding: .utf8)
        try "dir/tool".write(
            to: context.appendingPathComponent(".dockerignore"),
            atomically: true,
            encoding: .utf8
        )
        try "**/*\n!dir/tool\n!dir/link\n!dir/empty\n".write(
            to: definition.appendingPathExtension("dockerignore"),
            atomically: true,
            encoding: .utf8
        )

        let tool = context.appendingPathComponent("dir/tool")
        let payload = Data(repeating: 0x52, count: 512 * 1024 + 5)
        try payload.write(to: tool)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try manager.setAttributes([.modificationDate: modified], ofItemAtPath: tool.path)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        try Data("secret".utf8).write(to: context.appendingPathComponent("dir/private"))
        try manager.createSymbolicLink(
            atPath: context.path + "/dir/link",
            withDestinationPath: "../../Containerfile"
        )

        let recipe = BuildRecipe(context: context.path, dockerfile: definition.path)
        let input = try ContextArchive(recipe)
        let file = root.appendingPathComponent("context.tar")
        try input.write(to: file)
        let archive = try ArchiveReader(file: file)
        let entries = Dictionary(uniqueKeysWithValues: archive.map { ($0.0.path ?? "", $0) })

        #expect(entries["dir/tool"]?.1 == payload)
        #expect(entries["dir/tool"]?.0.modificationDate == modified)
        #expect(entries["dir/tool"]?.0.permissions == 0o755)
        #expect(entries["dir/link"]?.0.symlinkTarget == "../../Containerfile")
        #expect(entries["dir/empty/"]?.0.fileType == .directory)
        #expect(entries["dir/private"] == nil)
        #expect(entries["Containerfile"] == nil)
        #expect(throws: Problem.self) { try input.write(to: context.appendingPathComponent("recursive.tar")) }
    }


    @Test func rejectsSpecialFilesAndLinkedDefinitions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent("Dockerfile")
        let recipe = BuildRecipe(context: folder.path, dockerfile: link.path)

        try Data("secret".utf8).write(to: root.appendingPathComponent("outside"))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../outside")
        #expect(throws: Problem.self) { try ContextArchive(recipe) }

        let parent = folder.appendingPathComponent("parent")
        try FileManager.default.createSymbolicLink(atPath: parent.path, withDestinationPath: "..")
        let indirect = BuildRecipe(context: folder.path, dockerfile: parent.path + "/outside")
        #expect(throws: Problem.self) { try ContextArchive(indirect) }

        try FileManager.default.removeItem(at: link)
        try Data("FROM scratch".utf8).write(to: link)
        try #require(mkfifo(folder.path + "/pipe", 0o600) == 0)
        #expect(throws: Problem.self) {
            try ContextArchive(recipe).write(to: root.appendingPathComponent("out.tar"))
        }
    }


    @Test func buildDiagnosticsAreBoundedAndRedactArguments() {
        let diagnostics = BuildDiagnostics(arguments: ["KEY": "secret-value"])
        diagnostics.append(.with { $0.logs = [.with { $0.msg = Data(repeating: 65, count: 20000) }] })
        diagnostics.append(.with { $0.logs = [.with { $0.msg = Data("secret-value".utf8) }] })
        let error = diagnostics.failure(Problem("failed: secret-value"))
        #expect(!error.description.contains("secret-value"))
        #expect(error.description.utf8.count < 8300)
    }


    @Test func onlyDescendForRelevantLaterExceptions() throws {
        let rules = try DockerIgnore("*\n!app/**\n!README.md\n!tmp/public/*\nprivate\n")
        #expect(rules.selection(for: "app") == .traverse)
        #expect(rules.selection(for: "app/file") == .include)
        #expect(rules.selection(for: "private") == .skip)
        #expect(rules.selection(for: "tmp") == .traverse)
        #expect(rules.selection(for: "tmp/internal") == .skip)
        #expect(rules.selection(for: "tmp/public/file") == .include)
        #expect(try DockerIgnore("!folder/ok\nfolder").selection(for: "folder") == .skip)
        #expect(try DockerIgnore("app/**").selection(for: "app") == .include)
    }

    @Test(arguments: [true, false])
    func masksValuesAcrossChunkAndTailBoundaries(split: Bool) {
        let diagnostics = BuildDiagnostics(arguments: ["KEY": "secret-value"])
        let padding = String(repeating: "A", count: 8184)
        for text in (split ? ["secret-", "value" + padding] : ["secret-value" + padding]) {
            diagnostics.append(.with { $0.logs = [.with { $0.msg = Data(text.utf8) }] })
        }
        let message = diagnostics.failure(Problem("failed")).description
        #expect(!message.contains("value"))
        #expect(message.hasSuffix(padding))
    }


    @Test func snapshotUsesCurrentRulesAndFreezesDockerfile() async throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("src")
        let dockerfile = source.appendingPathComponent("Dockerfile")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        let original = Data("FROM scratch".utf8)
        try original.write(to: dockerfile)
        let context = try ContextArchive(BuildRecipe(context: source.path, dockerfile: dockerfile.path))

        try Data("*\n!app/**\n!public\n".utf8).write(to: source.appendingPathComponent(".dockerignore"))
        for file in ["app", "public", "secret"] {
            try Data("payload".utf8).write(to: source.appendingPathComponent(file))
        }
        let snapshot = try context.snapshot(in: root, output: root.appendingPathComponent("result.tar"))
        try Data("FROM another".utf8).write(to: dockerfile)

        let staged = try ContextArchive.openFile(snapshot.dockerfile)
        #expect(try staged.readToEnd() == original)
        let url = try #require(await snapshot.takeInput("/" + snapshot.inputID))
        let entries = try ArchiveReader(file: url).compactMap { $0.0.path }
        #expect(entries.contains("public"))
        #expect(!entries.contains("secret"))
        #expect(!entries.contains("app"))
    }

    @Test func masksBothUnicodeEncodings() {
        let composed = "acaf\u{e9}"
        let decomposed = "acafe\u{301}"
        let diagnostics = BuildDiagnostics(arguments: ["A": composed, "B": decomposed])
        let bytes = Data((composed + " " + decomposed).utf8)
        diagnostics.append(.with { $0.logs = [.with { $0.msg = bytes }] })
        let message = diagnostics.failure(Problem("failed")).description
        #expect(!message.contains("acaf"))
    }
}
