// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VoxInfrastructure",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "VoxKitBridge",
            targets: ["VoxKitBridge"]
        ),
        .library(
            name: "Persistence",
            targets: ["Persistence"]
        ),
        .library(
            name: "PlatformAdapters",
            targets: ["PlatformAdapters"]
        ),
        .library(
            name: "Preferences",
            targets: ["Preferences"]
        ),
        .library(
            name: "KeyboardIPC",
            targets: ["KeyboardIPC"]
        ),
    ],
    dependencies: [
        .package(path: "../VoxDomain"),
        .package(url: "https://github.com/LeePepe/VoxKit.git", exact: "0.2.0"),
        // LokiKit from the immutable shared-telemetry v0.2.0 release; tag integrity is checked by scripts/ci/fetch-external-deps.sh.
        .package(url: "https://github.com/LeePepe/shared-telemetry.git", exact: "0.2.0"),
    ],
    targets: [
        .target(
            name: "VoxKitBridge",
            dependencies: [
                .product(name: "VoxCore", package: "VoxKit"),
                .product(name: "VoxSpeech", package: "VoxKit"),
                .product(name: "VoxSpeechWhisperKit", package: "VoxKit"),
                .product(name: "VoxWorkflow", package: "VoxKit"),
                .product(name: "VoxWorkflowWhisperKit", package: "VoxKit"),
                .product(name: "VoxLLM", package: "VoxKit"),
                .product(name: "VoxRefine", package: "VoxKit"),
                .product(name: "LokiKit", package: "shared-telemetry"),
                "Preferences",
                "Persistence",
            ]
        ),
        .target(
            name: "Persistence",
            dependencies: [
                .product(name: "CoreModels", package: "VoxDomain"),
                .product(name: "TextHistory", package: "VoxDomain"),
            ]
        ),
        .target(
            name: "PlatformAdapters",
            dependencies: [
                .product(name: "CoreModels", package: "VoxDomain"),
                .product(name: "LokiKit", package: "shared-telemetry"),
            ]
        ),
        .target(
            name: "Preferences",
            dependencies: []
        ),
        .target(
            name: "KeyboardIPC",
            dependencies: []
        ),
        .testTarget(
            name: "PrivateTranscriptionBenchmarkTests",
            dependencies: [
                "Preferences",
                .product(name: "VoxCore", package: "VoxKit"),
                .product(name: "VoxSpeech", package: "VoxKit"),
                .product(name: "VoxSpeechWhisperKit", package: "VoxKit"),
                .product(name: "VoxLLM", package: "VoxKit"),
                .product(name: "VoxRefine", package: "VoxKit"),
                .product(name: "VoxWorkflow", package: "VoxKit"),
                .product(name: "VoxWorkflowWhisperKit", package: "VoxKit"),
                .product(name: "LokiKit", package: "shared-telemetry"),
            ],
            exclude: ["README.md"]
        ),
        .testTarget(
            name: "VoxKitBridgeTests",
            dependencies: [
                "VoxKitBridge",
                .product(name: "VoxLLM", package: "VoxKit"),
                .product(name: "VoxRefine", package: "VoxKit"),
                .product(name: "VoxCore", package: "VoxKit"),
                .product(name: "VoxSpeech", package: "VoxKit"),
                .product(name: "VoxSpeechWhisperKit", package: "VoxKit"),
                .product(name: "VoxWorkflow", package: "VoxKit"),
                .product(name: "VoxWorkflowWhisperKit", package: "VoxKit"),
                .product(name: "LokiKit", package: "shared-telemetry"),
            ]
        ),
        .testTarget(
            name: "PersistenceTests",
            dependencies: ["Persistence", "PlatformAdapters", "Preferences"]
        ),
        .testTarget(
            name: "PreferencesTests",
            dependencies: ["Preferences"]
        ),
        .testTarget(
            name: "KeyboardIPCTests",
            dependencies: ["KeyboardIPC"]
        ),
    ]
)
