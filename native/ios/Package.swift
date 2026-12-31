// swift-tools-version: 6.0
import PackageDescription

// `Domain`, `Session` and `Presentation` have no iOS APIs, so Linux and a Mac can test them without a simulator. `test.sh` does it,
// with the library that cargo builds for that computer. `Platform` and `Screens` are empty there.
// Xcode uses the framework that `build-core.sh` builds.
#if os(Linux)
let isTest = true
let crypto: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1")]
let cryptoProduct: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
#else
let isTest = Context.environment["SENDCOPY_TEST_BACKEND"] != nil
let crypto: [Package.Dependency] = []
let cryptoProduct: [Target.Dependency] = []
#endif
let core: Target = isTest ? .systemLibrary(name: "CSendCopyCore", path: "Sources/CoreLibrary") : .binaryTarget(name: "CSendCopyCore", path: "build/SendCopyCore.xcframework")

let app = ["Domain", "Session", "Presentation", "Handover", "Platform", "Screens"]

let package = Package(
    name: "SendCopyKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SendCopyKit", targets: app),
        // One product, because two would give `ScreenHost` two copies of `Session`, and then it does not recognize the errors of its fake core.
        .library(name: "ScreenHostKit", targets: app + ["SessionTesting"]),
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
