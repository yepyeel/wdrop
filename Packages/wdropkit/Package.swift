// swift-tools-version: 6.2

import PackageDescription

// 各模块仅按下方 target 依赖声明的方向单向依赖。

// 与 App target 的「Approachable Concurrency」设置保持一致
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "wdropkit",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(
            name: "wdropkit",
            targets: ["Core", "Storage", "Capture", "Extraction", "Search", "Classification", "Agent"]
        ),
        .library(name: "AgentProtocol", targets: ["AgentProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.11.1")
    ],
    targets: [
        .target(
            name: "Core",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swiftSettings
        ),
        .target(name: "Storage", dependencies: ["Core"], swiftSettings: swiftSettings),
        .target(name: "Capture", dependencies: ["Core", "Storage"], swiftSettings: swiftSettings),
        .target(name: "Extraction", dependencies: ["Core", "Storage"], swiftSettings: swiftSettings),
        .target(
            name: "Search",
            dependencies: ["Core", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swiftSettings
        ),
        .target(name: "Classification", dependencies: ["Core", "Extraction"], swiftSettings: swiftSettings),
        .target(name: "AgentProtocol", swiftSettings: swiftSettings),
        .target(
            name: "Agent",
            dependencies: [
                "AgentProtocol", "Core", "Storage", "Search", "Capture",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: swiftSettings
        ),

        .testTarget(name: "CoreTests", dependencies: ["Core"], swiftSettings: swiftSettings),
        .testTarget(name: "AgentProtocolTests", dependencies: ["AgentProtocol"], swiftSettings: swiftSettings),
        .testTarget(name: "AgentTests", dependencies: ["Agent", "AgentProtocol"], swiftSettings: swiftSettings),
        .testTarget(name: "CaptureTests", dependencies: ["Capture"], swiftSettings: swiftSettings),
        .testTarget(
            name: "StorageTests",
            dependencies: ["Storage", "Core", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swiftSettings),
        .testTarget(
            name: "ClassificationTests", dependencies: ["Classification", "Core"], swiftSettings: swiftSettings),
        .testTarget(
            name: "ExtractionTests", dependencies: ["Extraction", "Storage", "Core"], swiftSettings: swiftSettings),
        .testTarget(
            name: "SearchTests",
            dependencies: ["Search", "Core", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swiftSettings
        ),
    ]
)
