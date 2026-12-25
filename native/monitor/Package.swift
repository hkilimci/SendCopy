// swift-tools-version: 6.0
import PackageDescription

// `MonitorKit` has no macOS APIs, so Linux can test it. `test.sh` does it. The app itself needs a Mac.
var targets: [Target] = [
    .target(name: "MonitorKit"),
    .testTarget(name: "MonitorKitTests", dependencies: ["MonitorKit"]),
]
#if os(macOS)
targets.append(.executableTarget(name: "SendCopyMonitor", dependencies: ["MonitorKit"]))
#endif

let package = Package(name: "SendCopyMonitor", platforms: [.macOS(.v14)], targets: targets)
