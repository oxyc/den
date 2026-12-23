// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DenKit",
    platforms: [
        .macOS(.v15),
        .tvOS(.v18),
        .iOS(.v18),
    ],
    products: [
        .library(name: "DenKit", targets: ["DenKit"]),
        .library(name: "DenLibraryClient", targets: ["DenLibraryClient"]),
    ],
    dependencies: [
        .package(path: "Vendor/DenCore"),
        // libsodium, for pairing's ristretto255 (den-spec pairing-v1): CryptoKit has neither ristretto nor
        // hash-to-curve.
        .package(url: "https://github.com/jedisct1/swift-sodium.git", from: "0.11.0"),
    ],
    targets: [
        .target(
            name: "DenKit",
            dependencies: [.product(name: "Clibsodium", package: "swift-sodium"),
                           .product(name: "DenCore", package: "DenCore")],
            // No resources: the ~48 MB of derived labels and int8 vectors DenKit used to carry are gone.
            // The corpus is asked of den-atlas over HTTP (`AtlasIndex`), which answers over all of it rather
            // than the ~37 k subset a device could hold.
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "DenLibraryClient",
            dependencies: ["DenKit"],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "DenKitTests",
            dependencies: ["DenKit"],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "DenLibraryClientTests",
            dependencies: ["DenLibraryClient", "DenKit"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
