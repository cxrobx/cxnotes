// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CaptureCore",
    platforms: [.macOS(.v13)],
    products: [.library(name: "CaptureCore", targets: ["CaptureCore"])],
    targets: [
        .target(name: "CaptureCore", path: "Core"),
        .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"], path: "Tests")
    ]
)
