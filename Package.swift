// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Vaani",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Vaani", path: "Sources/Vaani"),
        .testTarget(name: "VaaniTests", dependencies: ["Vaani"], path: "Tests/VaaniTests"),
    ]
)
