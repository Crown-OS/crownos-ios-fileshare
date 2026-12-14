// swift-tools-version:5.9
// CrownLinkKit: the llts runtime of CrownOS for the CrownLink app (clipboard, camera, microphone).
// Build Frameworks/LLTS.xcframework first with scripts/build-llts-xcframework.sh.
import PackageDescription

let package = Package(
    name: "CrownLinkKit",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "CrownLinkKit", targets: ["CrownLinkKit"]),
    ],
    targets: [
        .binaryTarget(name: "CLLTS", path: "Frameworks/LLTS.xcframework"),
        .target(name: "CrownLinkKit", dependencies: ["CLLTS"]),
    ]
)
