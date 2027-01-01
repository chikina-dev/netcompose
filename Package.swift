// swift-tools-version: 6.2
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "netcompose",
    platforms: [.macOS("26.0")],

    products: [
        .executable(name: "netcompose", targets: ["Netcompose"]),
        .executable(name: "netcomposed", targets: ["NetcomposeDaemon"]),
        .executable(name: "netcompose-networkd", targets: ["NetworkDaemon"]),
    ],

    traits: [
        .trait(name: "VMIntegration", description: "Enable integration tests that start local VMs")
    ],

    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        .package(url: "https://github.com/apple/containerization.git", exact: "0.53.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.4.1"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", exact: "2.4.4"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", exact: "2.13.3"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", exact: "2.5.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.44.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
    ],

    targets: [
        .macro(
            name: "CaseKindMacros",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ]
        ),
        .target(name: "CaseKinds", dependencies: ["CaseKindMacros"]),

        .target(name: "Domain", dependencies: ["CaseKinds"]),
        .target(name: "Session"),
        .target(name: "NetworkAPI", dependencies: ["Domain", "CaseKinds"]),
        .target(name: "NetworkIPC", dependencies: ["Domain", "NetworkAPI"]),
        .target(name: "ServiceManager", dependencies: ["Domain", "LocalAPI", "NetworkIPC"]),
        .target(name: "Persistence", dependencies: ["Domain", "NetworkAPI", "Lifecycle", "SpecRules"]),
        .target(
            name: "SpecRules",
            dependencies: [
                "Domain",
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
            ]
        ),

        .target(
            name: "Images",
            dependencies: [
                "Domain", "SpecRules",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
            ]
        ),

        .target(
            name: "ComposeSpec",
            dependencies: ["Domain", "SpecRules", .product(name: "Yams", package: "Yams")]
        ),

        .target(
            name: "Networking",
            dependencies: [
                "Domain", "SpecRules", "NetworkAPI",
                .product(name: "ContainerizationExtras", package: "containerization"),
            ]
        ),

        .target(
            name: "Lifecycle",
            dependencies: ["CaseKinds", "Domain", "Session", "NetworkAPI"]
        ),
        .target(
            name: "Orchestrator",
            dependencies: ["Lifecycle", "CaseKinds", "Domain", "Session", "NetworkAPI"]
        ),
        .target(
            name: "Application",
            dependencies: ["Domain", "Session", "NetworkAPI", "LocalAPI", "Orchestrator"]
        ),
        .target(name: "LocalAPI", dependencies: ["CaseKinds", "Domain", "Session"]),

        .target(
            name: "BuildKit",
            dependencies: [
                "Domain", "Images",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "ContainerizationArchive", package: "containerization"),
            ],
            exclude: ["wire.proto"]
        ),

        .target(
            name: "AppleRuntime",
            dependencies: [
                "Domain", "Session", "Lifecycle", "NetworkIPC", "NetworkAPI", "Images",
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
            ]
        ),


        .executableTarget(
            name: "Netcompose",
            dependencies: [
                "Domain", "LocalAPI", "ServiceManager", "ComposeSpec", "SpecRules",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        .executableTarget(
            name: "NetcomposeDaemon",
            dependencies: [
                "Application", "CaseKinds", "Domain", "LocalAPI", "Lifecycle", "Orchestrator",
                "ServiceManager",
                "Persistence",
                "NetworkAPI", "NetworkIPC", "AppleRuntime", "Images", "BuildKit",
                .product(name: "ContainerizationArchive", package: "containerization"),
            ]
        ),


        .executableTarget(
            name: "NetworkDaemon",
            dependencies: [
                "Domain", "Networking", "NetworkIPC", "NetworkAPI",
                .product(name: "ContainerizationExtras", package: "containerization"),
            ]
        ),

        .target(name: "TestModel", path: "Tests/TestModel"),
        .target(name: "TestSupport", path: "Tests/TestSupport"),
        .testTarget(
            name: "NetcomposeTests",
            dependencies: [
                "Application", "TestModel", "TestSupport", "CaseKinds",
                "Domain", "Session", "SpecRules", "ServiceManager", "Persistence", "NetworkAPI", "NetworkIPC",
                "Lifecycle", "Orchestrator", "LocalAPI", "Networking", "ComposeSpec", "Images", "Netcompose",
                "AppleRuntime", "BuildKit", "NetcomposeDaemon",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
            ]
        ),
    ]
)
