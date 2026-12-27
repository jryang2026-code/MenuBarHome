// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Optimized whole-module test builds compile 60,000 lines of tests on one core. CI sets this to compile
// the test files in parallel; the app and MijiaCore keep whole-module optimization, as shipped.
// It is opt-in because the Swift Build engine (the default since Swift 6.4) rejects the flag.
let releaseTestSettings: [SwiftSetting] = ProcessInfo.processInfo.environment["PARALLEL_RELEASE_TESTS"] == "1"
    ? [.unsafeFlags(["-no-whole-module-optimization"], .when(configuration: .release))]
    : []

let package = Package(
    name: "MenuBarMijia",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MijiaCore", targets: ["MijiaCore"]),
        .executable(name: "MenuBarMijiaApp", targets: ["MenuBarMijiaApp"])
    ],
    targets: [
        .target(name: "KeychainTestGuard", path: "Tests/KeychainTestGuard"),
        .target(name: "StateTestSupport", path: "Tests/StateTestSupport"),
        .target(name: "PreferencesTestSupport", path: "Tests/PreferencesTestSupport"),
        .target(name: "KeychainTestSupport", dependencies: ["MijiaCore", "KeychainTestGuard"], path: "Tests/KeychainTestSupport"),
        .target(
            name: "MijiaCore",
            // Translation tables (#52): `Resources/Localizations/<language>.json`, copied into
            // `MenuBarMijia_MijiaCore.bundle/Contents/Resources/Localizations`. A new language is a
            // new file here — no Swift change, and `L10n.availableLanguages` picks it up.
            resources: [
                .copy("Resources/Localizations"),
                .copy("Resources/fallbackSpecs.json"),
                .copy("Resources/deviceProfiles.json"),
                .copy("Resources/deviceLabels.json"),
                .copy("Resources/deviceClaims.json"),
                .copy("Resources/specPatches.json"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "MenuBarMijiaApp",
            dependencies: ["MijiaCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MijiaCoreTests",
            dependencies: ["MijiaCore", "KeychainTestSupport", "PreferencesTestSupport", "StateTestSupport"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ] + releaseTestSettings
        ),
        // SwiftPM 6 lets a test target import the executable target, so the app's views can be
        // rendered without moving 7,700 lines of SwiftUI into a library (#46).
        .testTarget(
            name: "MenuBarMijiaAppTests",
            dependencies: [
                "MenuBarMijiaApp",
                "MijiaCore",
                "KeychainTestSupport",
                "PreferencesTestSupport",
                "StateTestSupport",
            ],
            // Baselines are read through `#filePath` (SnapshotAssertion), never as bundle resources.
            exclude: ["__Snapshots__"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ] + releaseTestSettings
        )
    ]
)

// CI compiles and runs the tests on two machines: `core` is MijiaCoreTests and `app` is every other test
// target, so a new target always runs somewhere. Unset, as in local builds, keeps all of them.
switch ProcessInfo.processInfo.environment["TEST_SHARD"] {
case nil: break
case "core":
    // Without the app target, which `swift build` would compile even though no core test uses it.
    package.targets.removeAll { ($0.type == .test && $0.name != "MijiaCoreTests") || $0.type == .executable }
    package.products.removeAll { $0.name == "MenuBarMijiaApp" }
case "app": package.targets.removeAll { $0.type == .test && $0.name == "MijiaCoreTests" }
case let shard?: fatalError("unknown TEST_SHARD: \(shard)")
}
