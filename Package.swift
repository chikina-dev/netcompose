// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "netcompose",
    platforms: [.macOS("26.0")],

    products: [
        .executable(name: "netcompose", targets: ["Netcompose"]),
        .executable(name: "netcomposed", targets: ["NetcomposeDaemon"]),
    ],

    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.53.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.4.1"),
    ],

    targets: [
        .target(name: "Domain"),

        .target(
            name: "Images",
            dependencies: [
                "Domain",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
            ]
        ),

        .target(
            name: "ComposeSpec",
            dependencies: ["Domain", "Networking", "Images", .product(name: "Yams", package: "Yams")]
        ),

        .target(
            name: "Networking",
            dependencies: ["Domain", .product(name: "ContainerizationExtras", package: "containerization")]
        ),

        .target(name: "Orchestrator", dependencies: ["Domain", "Networking"]),
        .target(name: "LocalAPI", dependencies: ["Domain"]),

        .target(
            name: "AppleRuntime",
            dependencies: [
                "Domain", "Orchestrator", "Networking", "Images",
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
            ]
        ),


        .executableTarget(
            name: "Netcompose",
            dependencies: [
                "Domain", "LocalAPI", "ComposeSpec",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        .executableTarget(
            name: "NetcomposeDaemon",
            dependencies: [
                "Domain", "LocalAPI", "Orchestrator", "Networking", "AppleRuntime", "Images",
            ]
        ),


        .testTarget(
            name: "NetcomposeTests",
            dependencies: [
                "Domain", "Orchestrator", "LocalAPI", "Networking", "ComposeSpec", "Images", "Netcompose",
            ]
        ),
    ]
)
