// swift-tools-version:5.9
// FFSPKit: an iOS client for CrownOS's FFSP protocol, wire-compatible with fileshare-linux.
import PackageDescription

let package = Package(
    name: "FFSPKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FFSPKit", targets: ["FFSPKit"]),
    ],
    targets: [
        .target(
            name: "FFSPKit",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
                // Hashing and crypto are pure Swift: unoptimized they are ~10x slower, which made a
                // 1 GB file take minutes to prepare in a Debug build of the app.
                .unsafeFlags(["-O"], .when(configuration: .debug)),
            ]
        ),
        .testTarget(
            name: "FFSPKitTests",
            dependencies: ["FFSPKit"],
            resources: [.copy("Resources/vectors.txt")]
        ),
    ]
)
