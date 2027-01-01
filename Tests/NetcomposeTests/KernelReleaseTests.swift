import ContainerizationArchive
import CryptoKit
import Domain
import Foundation
import Testing

@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

struct KernelReleaseTests {
    @Test func reusesVerifiedKernelAndReplacesDamagedCache() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let release = try fixture.release()

        let first = try await release.prepare(in: fixture.home, download: fixture.download)
        #expect(try Data(contentsOf: first) == fixture.kernel)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporary.path))

        let cached = try await release.prepare(in: fixture.home) { _ in
            throw Problem("Unexpected download")
        }
        #expect(cached == first)

        try Data("damaged".utf8).write(to: first)
        let repaired = try await release.prepare(in: fixture.home, download: fixture.download)
        #expect(repaired == first)
        #expect(try Data(contentsOf: repaired) == fixture.kernel)
    }


    enum Fault: CaseIterable { case archiveChecksum, missingMember, kernelChecksum }

    @Test(arguments: Fault.allCases)
    func refusesInvalidDownloadWithoutPublishing(_ fault: Fault) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let release = try fixture.release(fault: fault)

        await #expect(throws: (any Error).self) {
            try await release.prepare(in: fixture.home, download: fixture.download)
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.home.path)
        #expect(files == ["fixture.tar"])
    }


    private struct Fixture: Sendable {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let kernel = Data("ARM64 test payload".utf8)
        let member = "boot/kernel"

        var archive: URL { home.appendingPathComponent("fixture.tar") }
        var temporary: URL { home.appendingPathComponent("download") }

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archive)
            let entry = WriteEntry(writer)
            entry.path = member
            entry.fileType = .regular
            entry.size = Int64(kernel.count)
            try writer.writeEntry(entry: entry, data: kernel)
            try writer.finishEncoding()
        }

        func remove() { try? FileManager.default.removeItem(at: home) }

        func download(_ source: URL) throws -> URL {
            try FileManager.default.copyItem(at: source, to: temporary)
            return temporary
        }

        func release(fault: Fault? = nil) throws -> KernelRelease {
            func checksum(_ data: Data) -> String {
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }

            return KernelRelease(
                archive: archive,
                archiveDigest: fault == .archiveChecksum
                    ? "incorrect" : checksum(try Data(contentsOf: archive)),
                member: fault == .missingMember ? "missing" : member,
                kernelDigest: fault == .kernelChecksum ? "incorrect" : checksum(kernel)
            )
        }
    }
}


@Test func startupRemovesOnlyAbandonedWorkspaceEntries() throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: home) }
    let staging = home.appendingPathComponent("images/.staging-\(UUID())")
    let disk = home.appendingPathComponent("builder/.creating-\(UUID()).ext4")
    let working = home.appendingPathComponent("builder/.working-\(UUID()).ext4")
    let initDisk = home.appendingPathComponent(".init-\(UUID()).ext4")
    let cached = home.appendingPathComponent("builder/buildkit-cached.ext4")
    let unknown = home.appendingPathComponent("images/.staging-user")
    let link = home.appendingPathComponent("images/.staging-\(UUID())")

    try manager.createDirectory(at: staging, withIntermediateDirectories: true)
    try manager.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
    try manager.createSymbolicLink(at: link, withDestinationURL: home)
    for item in [staging.appendingPathComponent("context.tar"), disk, working, initDisk, cached, unknown] {
        try Data("payload".utf8).write(to: item)
    }

    let pending = [
        "images/content/ingest/\(UUID())",
        "builder/images/content/ingest/\(UUID())",
        "projects/demo/containers/.creating-\(UUID())",
    ].map { home.appendingPathComponent($0) }
    for path in pending { try manager.createDirectory(at: path, withIntermediateDirectories: true) }
    let outside = home.appendingPathComponent("outside")
    let unrelated = outside.appendingPathComponent("containers/.creating-\(UUID())")
    try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
    try manager.createSymbolicLink(
        at: home.appendingPathComponent("projects/linked"),
        withDestinationURL: outside
    )

    try StartupCleanup.run(in: home)
    try StartupCleanup.run(in: home)
    for path in pending { #expect(!manager.fileExists(atPath: path.path)) }
    #expect(manager.fileExists(atPath: unrelated.path))
    for item in [staging, disk, working, initDisk] { #expect(!manager.fileExists(atPath: item.path)) }
    for item in [cached, unknown, link] { #expect(manager.fileExists(atPath: item.path)) }
}
