import Containerization
import Domain
import Foundation

enum HostMounts {
    static func prepare(_ mounts: [BindMount]) throws -> [Mount] {
        var modes = [String: Bool]()
        var result = [Mount]()

        for mount in mounts {
            let source = try resolve(mount)

            // VirtioFS shares a file's parent. A single share cannot have two access modes.
            let path = source.hasDirectoryPath ? source.path : source.deletingLastPathComponent().path
            if let readOnly = modes[path], readOnly != mount.readOnly {
                throw Problem("Conflicting read-only modes for VirtioFS share: \(path)")
            }

            modes[path] = mount.readOnly
            result.append(
                .share(
                    source: source.path,
                    destination: mount.target,
                    options: mount.readOnly ? ["ro"] : []
                )
            )
        }

        return result
    }

    private static func resolve(_ mount: BindMount) throws -> URL {
        let manager = FileManager.default
        let url = URL(fileURLWithPath: mount.source)
        if !manager.fileExists(atPath: url.path) {
            guard mount.createHostPath else { throw Problem("Missing bind source: \(url.path)") }
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let source = url.resolvingSymlinksInPath()
        let type = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        guard type.isDirectory == true || type.isRegularFile == true else {
            throw Problem("Expected a directory or regular file: \(source.path)")
        }

        return URL(fileURLWithPath: source.path, isDirectory: type.isDirectory == true)
    }
}
