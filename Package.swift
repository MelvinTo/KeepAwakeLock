// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KeepAwakeLock",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "KeepAwakeLock", targets: ["KeepAwakeLock"])],
    targets: [.executableTarget(name: "KeepAwakeLock")]
)
