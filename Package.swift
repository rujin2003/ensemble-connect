// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ensemble",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "EnsembleCore"),
        .executableTarget(name: "Ensemble", dependencies: ["EnsembleCore"]),
        .testTarget(name: "EnsembleCoreTests", dependencies: ["EnsembleCore"]),
    ],
    swiftLanguageModes: [.v5]
)
