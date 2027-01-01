import Domain
import Foundation
import Testing

/// Read the evaluated SwiftPM manifest. A forbidden edge matters even if
/// no source file has started using the new dependency yet.
private struct PackageGraph: Decodable {
    struct Target: Decodable {
        let name: String
        let type: String
        let dependencies: [Dependency]
    }

    struct Dependency: Decodable {
        let target: String?

        private enum Kind: String, CodingKey { case byName, target, product }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Kind.self)
            guard let kind = fields.allKeys.first, fields.allKeys.count == 1 else {
                throw Problem("Unknown SwiftPM dependency")
            }
            var values = try fields.nestedUnkeyedContainer(forKey: kind)
            let name = try values.decode(String.self)
            target = kind == .product ? nil : name
        }
    }

    struct Product: Decodable {
        let name: String
        let targets: [String]
    }

    let targets: [Target]
    let products: [Product]

    static func load() throws -> Self {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        task.arguments = [
            "swift", "package", "--package-path", root.path, "--scratch-path", scratch.path,
            "--disable-automatic-resolution", "dump-package",
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Problem("Cannot inspect package dependencies") }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func verifyLayers() throws {
        let direct = Dictionary(
            uniqueKeysWithValues: targets.map { ($0.name, Set($0.dependencies.compactMap(\.target))) }
        )

        func reachable(_ root: String) throws -> Set<String> {
            var pending = [root]
            var visited = Set<String>()
            while let name = pending.popLast() {
                guard let dependencies = direct[name] else { throw Problem("Unknown target: \(name)") }
                guard !dependencies.contains(root) else { throw Problem("Dependency cycle through \(root)") }
                for dependency in dependencies where visited.insert(dependency).inserted {
                    pending.append(dependency)
                }
            }
            return visited
        }

        let support: Set<String> = ["TestModel", "TestSupport"]
        for target in targets where target.type != "test" {
            let dependencies = try reachable(target.name)
            try #require(dependencies.isDisjoint(with: support))
            if support.contains(target.name) { try #require(dependencies.isEmpty) }
        }

        let shared: Set<String> = ["CaseKinds", "CaseKindMacros", "Domain", "Session", "NetworkAPI"]
        try #require(try reachable("Lifecycle").isSubset(of: shared))
        try #require(try reachable("Orchestrator").isSubset(of: shared.union(["Lifecycle"])))
        try #require(direct["Orchestrator"]?.contains("Lifecycle") == true)
        try #require(direct["Application"]?.contains("Orchestrator") == true)
        try #require(direct["Application"]?.contains("Lifecycle") == false)
        try #require(
            try reachable("Application").isSubset(
                of: shared.union(["Lifecycle", "Orchestrator", "LocalAPI"])
            )
        )

        let drivers: Set<String> = ["Persistence", "AppleRuntime"]
        for driver in drivers {
            try #require(direct[driver]?.contains("Lifecycle") == true)
            try #require(try reachable(driver).isDisjoint(with: ["Orchestrator", "Application"]))
        }
        try #require(try reachable("NetcomposeDaemon").isSuperset(of: drivers.union(["Application"])))
        for target in ["Netcompose", "NetworkDaemon"] {
            try #require(
                try reachable(target).isDisjoint(
                    with: drivers.union(["Application", "Orchestrator", "Lifecycle"])
                )
            )
        }
    }

    func verifyProducts() throws {
        let expected = [
            "netcompose": ["Netcompose"], "netcomposed": ["NetcomposeDaemon"],
            "netcompose-networkd": ["NetworkDaemon"],
        ]
        try #require(Dictionary(uniqueKeysWithValues: products.map { ($0.name, $0.targets) }) == expected)
        let executables = targets.filter { $0.type == "executable" }.map(\.name)
        try #require(Set(executables) == Set(expected.values.joined()))
    }
}


@Test func packageBoundaries() throws {
    let graph = try PackageGraph.load()
    let layers = try Evidence.Trial(["structure/targetDependencies"])
    try graph.verifyLayers()
    try layers.finish(.passed)

    let products = try Evidence.Trial(["structure/shippingProducts"])
    try graph.verifyProducts()
    try products.finish(.passed)
}
