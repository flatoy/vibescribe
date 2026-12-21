// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "VibeScribe",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.0"),
    ],
    targets: [
        .binaryTarget(
            name: "llama-cpp",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b12977/llama-b12977-xcframework.zip",
            checksum: "d67f2446d7ba353cd7145f4fc5ff36f1b92698334ee1fefed81de4bacfbad322"
        ),
        .target(
            name: "VibeScribeAudioTrap",
            publicHeadersPath: "include"
        ),
        .target(
            name: "VibeScribeCore",
            dependencies: [
                "VibeScribeAudioTrap",
                "llama-cpp",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ]
        ),
        .executableTarget(
            name: "VibeScribe",
            dependencies: ["VibeScribeCore"],
            exclude: ["Resources"]
        ),
        .executableTarget(
            name: "VibeScribeScreenshots",
            dependencies: ["VibeScribeCore"],
            path: "Tools/VibeScribeScreenshots"
        ),
        .executableTarget(
            name: "VibeScribeVideoFrames",
            dependencies: ["VibeScribeCore"],
            path: "Tools/VibeScribeVideoFrames"
        ),
        .executableTarget(
            name: "VibeScribeTests",
            dependencies: [
                "VibeScribeCore",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            path: "Tests/VibeScribeTests"
        ),
    ]
)
