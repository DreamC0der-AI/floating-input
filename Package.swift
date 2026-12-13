// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "FloatingInput",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "FloatingInput", path: "Sources/FloatingInput")
    ]
)
