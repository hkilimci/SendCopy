// swift-tools-version: 6.0
import PackageDescription

// `Domain`, `Session` and `Presentation` have no iOS APIs, so Linux can test them. `test.sh` does it.
// `Platform` and `Screens` are empty there. On a Mac the core is the framework that `build-core.sh` builds.
#if os(Linux)
let core: Target = .systemLibrary(name: "CSendCopyCore", path: "Sources/CoreLibrary")
let crypto: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1")]
let cryptoProduct: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
#else
let core: Target = .binaryTarget(name: "CSendCopyCore", path: "build/SendCopyCore.xcframework")
let crypto: [Package.Dependency] = []
let cryptoProduct: [Target.Dependency] = []
#endif

let package = Package(
    name: "SendCopyKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "SendCopyKit", targets: ["Domain", "Session", "Presentation", "Handover", "Platform", "Screens"]),
        // The share extension gets no more than it needs, because iOS gives it little memory.
        .library(name: "ShareKit", targets: ["Sharing"]),
        .library(name: "SessionTesting", targets: ["SessionTesting"]),
    ],
    dependencies: crypto,
    targets: [
        core,
        .target(name: "Domain"),
        .target(name: "Session", dependencies: ["Domain", "CSendCopyCore"] + cryptoProduct),
        .target(name: "Presentation", dependencies: ["Session"]),
        .target(name: "Handover", dependencies: ["Domain"]),
        .target(name: "Sharing", dependencies: ["Handover"]),
        .target(name: "Platform", dependencies: ["Presentation", "Sharing"]),
        .target(name: "Screens", dependencies: ["Platform"], resources: [.process("Media.xcassets")]),
        .target(name: "SessionTesting", dependencies: ["Session"]),
        .testTarget(name: "DomainTests", dependencies: ["Domain"]),
        .testTarget(name: "SessionTests", dependencies: ["SessionTesting"]),
        .testTarget(name: "HandoverTests", dependencies: ["Handover", "SessionTesting"]),
        .testTarget(name: "PresentationTests", dependencies: ["Presentation", "SessionTesting"]),
    ]
)
