// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TinyASRCLI",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "tinyasr", targets: ["TinyASRCLI"])],
    targets: [
        .systemLibrary(name: "CTinyASR"),
        .executableTarget(name: "TinyASRCLI", dependencies: ["CTinyASR"]),
        .testTarget(name: "TinyASRTests", dependencies: ["TinyASRCLI"])
    ]
)
