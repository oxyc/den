// swift-tools-version: 6.0
// conformance-probe: a headless AetherEngine host for scripts/conformance/run.sh.
//
// It links the SAME AetherEngine checkout the app resolved (run.sh passes its path in
// AETHER_ENGINE_PATH), so the harness grades the engine version Den ships, not a newer one.

import Foundation
import PackageDescription

let enginePath = ProcessInfo.processInfo.environment["AETHER_ENGINE_PATH"]
    ?? "../../../.build/dd/SourcePackages/checkouts/AetherEngine"

let package = Package(
    name: "conformance-probe",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: enginePath),
    ],
    targets: [
        .executableTarget(
            name: "conformance-probe",
            dependencies: [.product(name: "AetherEngine", package: "AetherEngine")]
        ),
    ]
)
