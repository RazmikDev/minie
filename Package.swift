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
        .executable(name: "minie-eval", targets: ["MinieEval"]),
    ],
    targets: [
        .target(name: "MinieCore"),
        .target(name: "MinieModels", dependencies: ["MinieCore"]),
        .target(name: "MinieTools", dependencies: ["MinieCore"]),
        // The actors (chat, thinker, worker, tools selector, extractor), the messages between them and the calls
        // they make. Model-agnostic: they reach the model only through `ModelClient`.
        .target(name: "MinieActors", dependencies: ["MinieCore", "MinieTools"]),
        .executableTarget(
            name: "MinieCLI",
            dependencies: ["MinieCore", "MinieModels", "MinieTools", "MinieActors"]
        ),
        // Golden scenarios run end to end against the real model, and recorded for the promo. It drives the built
        // `minie` binary as a person would, so it depends on no Minie module.
        .executableTarget(name: "MinieEval"),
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
        .testTarget(name: "MinieModelsTests", dependencies: ["MinieModels", "MinieCore"], swiftSettings: testSettings),
        .testTarget(
            name: "MinieCLITests",
            dependencies: ["MinieCLI", "MinieCore", "MinieActors"],
            swiftSettings: testSettings
        ),
        .testTarget(
            name: "MinieToolsTests",
            dependencies: ["MinieCore", "MinieTools", "MinieActors", "MinieTesting"],
            swiftSettings: testSettings
        ),
    ]
)
