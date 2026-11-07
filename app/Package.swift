// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "VibeJump",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "VibeJump", path: "Sources/VibeJump")
    ]
)
