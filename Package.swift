// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WindowCollector",
    platforms: [.macOS(.v13)],
    targets: [
        // 不依赖界面的逻辑，便于单元测试。
        .target(name: "WindowCollectorCore"),
        .executableTarget(name: "WindowCollector", dependencies: ["WindowCollectorCore"]),
        .testTarget(name: "WindowCollectorCoreTests", dependencies: ["WindowCollectorCore"])
    ]
)
