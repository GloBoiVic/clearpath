// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClearpathNative",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Clearpath", targets: ["Clearpath"])
    ],
    targets: [
        .target(name: "ClearpathCore"),
        .target(name: "ClearpathBrowser", dependencies: ["ClearpathCore"]),
        .executableTarget(name: "Clearpath", dependencies: ["ClearpathBrowser", "ClearpathCore"]),
        .testTarget(name: "ClearpathCoreTests", dependencies: ["ClearpathCore"]),
        .testTarget(name: "ClearpathBrowserTests", dependencies: ["ClearpathBrowser", "ClearpathCore"]),
        .testTarget(name: "ClearpathTests", dependencies: ["Clearpath", "ClearpathBrowser", "ClearpathCore"])
    ]
)
