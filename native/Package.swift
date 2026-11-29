// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClearpathNative",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "ClearpathCore", targets: ["ClearpathCore"]),
        .executable(name: "clearpath-filter", targets: ["ClearpathFilter"]),
        .executable(name: "clearpath-service", targets: ["ClearpathServiceTool"]),
        .executable(name: "clearpath-browser-poc", targets: ["ClearpathBrowserPOC"])
    ],
    targets: [
        .target(name: "ClearpathCore"),
        .target(name: "ClearpathNetwork", dependencies: ["ClearpathCore"]),
        .executableTarget(name: "ClearpathFilter", dependencies: ["ClearpathCore", "ClearpathNetwork", "ClearpathService"]),
        .target(name: "ClearpathService", dependencies: ["ClearpathCore", "ClearpathNetwork"]),
        .executableTarget(name: "ClearpathServiceTool", dependencies: ["ClearpathService"]),
        .target(name: "ClearpathBrowser", dependencies: ["ClearpathCore"]),
        .executableTarget(name: "ClearpathBrowserPOC", dependencies: ["ClearpathBrowser", "ClearpathCore"]),
        .testTarget(name: "ClearpathBrowserTests", dependencies: ["ClearpathBrowser", "ClearpathCore"]),
        .testTarget(name: "ClearpathCoreTests", dependencies: ["ClearpathCore", "ClearpathNetwork", "ClearpathService"]),
        .testTarget(name: "ClearpathServiceTests", dependencies: ["ClearpathService"])
    ]
)
