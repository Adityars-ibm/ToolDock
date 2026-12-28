// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ToolDock",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "ToolDockCore",
            targets: ["ToolDockCore"]
        ),
        .executable(
            name: "tooldockd",
            targets: ["tooldockd"]
        )
    ],
    targets: [
        .target(
            name: "ToolDockCore",
            path: "Sources/ToolDockCore"
        ),
        .executableTarget(
            name: "tooldockd",
            dependencies: ["ToolDockCore"],
            path: "Sources/tooldockd"
        ),
        .testTarget(
            name: "ToolDockCoreTests",
            dependencies: ["ToolDockCore"],
            path: "Tests/ToolDockCoreTests"
        ),
        .testTarget(
            name: "tooldockdTests",
            dependencies: ["tooldockd", "ToolDockCore"],
            path: "Tests/tooldockdTests"
        )
    ]
)
