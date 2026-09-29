// swift-tools-version: 6.4
import Foundation
import PackageDescription

// Workaround: with only the Command Line Tools selected and a macOS 27 deployment target, SwiftPM omits the
// swift-testing macro plugin path. Add it for test targets only, and only when CLT is the active developer dir.
let cltRoot = "/Library/Developer/CommandLineTools"
let cltTestingPlugins = cltRoot + "/usr/lib/swift/host/plugins/testing"
let cltSelected = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")) == cltRoot
let testSettings: [SwiftSetting] = cltSelected && FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])]
    : []

let package = Package(
    name: "Minie",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "MinieCore", targets: ["MinieCore"]),
        .executable(name: "minie", targets: ["MinieCLI"]),
    ],
    targets: [
        .target(
            name: "MinieCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "MinieModels", dependencies: ["MinieCore"]),
        .target(name: "MinieTools", dependencies: ["MinieCore"]),
        // Task handlers and prompt templates. Model-agnostic: they reach the model only through `ModelClient`.
        .target(name: "MinieWorkflows", dependencies: ["MinieCore", "MinieTools"]),
        .executableTarget(
            name: "MinieCLI",
            dependencies: ["MinieCore", "MinieModels", "MinieTools", "MinieWorkflows"]
        ),
        .target(
            name: "MinieTesting",
            dependencies: ["MinieCore"],
            path: "Sources/MinieTesting"
        ),
        .testTarget(
            name: "MinieCoreTests",
            dependencies: ["MinieCore", "MinieTesting"],
            swiftSettings: testSettings
        ),
        .testTarget(
            name: "MinieCLITests",
            dependencies: ["MinieCLI", "MinieCore", "MinieWorkflows"],
            swiftSettings: testSettings
        ),
        .testTarget(
            name: "MinieToolsTests",
            dependencies: ["MinieCore", "MinieTools", "MinieWorkflows", "MinieTesting"],
            swiftSettings: testSettings
        ),
    ]
)
