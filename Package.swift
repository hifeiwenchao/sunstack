// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Sunstack",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Sunstack", targets: ["Sunstack"])],
    targets: [
        .target(name: "CEmulatorPreview", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "SunstackCore", dependencies: ["CEmulatorPreview"]),
        .executableTarget(
            name: "Sunstack",
            dependencies: ["SunstackCore"],
            resources: [.copy("Resources/SunstackIcon.png")]
        ),
        .testTarget(name: "SunstackCoreTests", dependencies: ["SunstackCore"]),
        .testTarget(name: "SunstackAppTests", dependencies: ["Sunstack", "SunstackCore"])
    ]
)
