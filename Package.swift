// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Oha",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7")
    ],
    targets: [
        .executableTarget(
            name: "Oha",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio"), "llama"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // llama.cpp, prebuilt by its own project, runs the small language model that writes spoken summaries.
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13304/llama-b13304-xcframework.zip",
            checksum: "3ebaf0c09aef6263a23a902cc6c4101692b62cb74fcde3f06d42db7d6059321d"
        ),
        .executableTarget(
            name: "OhaBench",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
