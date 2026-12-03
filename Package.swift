// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "Alder",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(name: "CZlib"),
        .executableTarget(name: "Alder", dependencies: ["CZlib"]),
        .testTarget(name: "AlderTests", dependencies: ["Alder"])
    ]
)
