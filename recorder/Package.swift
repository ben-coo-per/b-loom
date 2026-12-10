// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Bloom",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Bloom", path: "Sources", swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
