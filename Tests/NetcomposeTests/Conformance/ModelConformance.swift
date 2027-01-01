import Foundation
import Testing

/// Plain swift test has no TLC input. make check supplies a verified set of graphs.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["NETCOMPOSE_MODELS"] != nil))
struct ModelConformance {
    var directory: URL {
        get throws {
            let path = try #require(ProcessInfo.processInfo.environment["NETCOMPOSE_MODELS"])
            try #require(!path.isEmpty)
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }
}


extension ModelGraph where N: Specification {
    static func load(from directory: URL) throws -> Self {
        let graph = try read(from: directory)
        let file = directory.appendingPathComponent("\(N.model).normalized.json")
        try graph.canonical().write(to: file, options: .atomic)
        return graph
    }
}
