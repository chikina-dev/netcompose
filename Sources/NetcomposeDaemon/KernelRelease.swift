import ContainerizationArchive
import CryptoKit
import Domain
import Foundation

struct KernelRelease: Sendable {
    static let arm64 = KernelRelease(
        archive: URL(
            string:
                "https://github.com/kata-containers/kata-containers/releases/download/4.5.0/kata-static-substrate-4.5.0-arm64.tar.zst"
        )!,
        archiveDigest: "0d4f6e60f176226dc3419d0bfbf5670da596055a85f2009abaad424807f80ef6",
        member: "opt/kata/share/kata-containers/vmlinux-6.18.62-216",
        kernelDigest: "dbe1ff1bbc30e2771676a16a88eb397ad3e9884cba7c5b1db2bd576dc449fe40"
    )

    let archive: URL
    let archiveDigest: String
    let member: String
    let kernelDigest: String


    func prepare(
        in home: URL,
        download: @Sendable (URL) async throws -> URL = Self.download
    ) async throws -> URL {
        let file = home.appendingPathComponent("vmlinux-arm64-\(kernelDigest)")
        if FileManager.default.fileExists(atPath: file.path),
            try Self.digest(file) == kernelDigest
        {
            return file
        }

        let temporary = try await download(archive)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()

        let kernel = try extract(from: temporary)
        try Task.checkCancellation()
        try kernel.write(to: file, options: .atomic)
        return file
    }


    private static func download(_ url: URL) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw Problem("Linux kernel download failed: \(url)")
        }
        return file
    }

    private func extract(from file: URL) throws -> Data {
        guard try Self.digest(file) == archiveDigest else {
            throw Problem("Linux kernel archive checksum mismatch: \(archive)")
        }

        let reader = try ArchiveReader(file: file)
        let (entry, data) = try reader.extractFile(path: member)
        guard entry.fileType == .regular, Self.digest(data) == kernelDigest else {
            throw Problem("Invalid Linux kernel: \(member)")
        }
        return data
    }

    private static func digest(_ file: URL) throws -> String {
        digest(try Data(contentsOf: file, options: .mappedIfSafe))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
