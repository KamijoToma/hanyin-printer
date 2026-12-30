// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "hanyin-printer",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "hanyin", targets: ["hanyin"]),
        .library(name: "HanyinCore", targets: ["HanyinCore"]),
    ],
    targets: [
        .target(name: "HanyinCore", path: "Sources/HanyinCore"),
        .executableTarget(name: "hanyin", dependencies: ["HanyinCore"], path: "Sources/hanyin"),
        .testTarget(name: "HanyinCoreTests", dependencies: ["HanyinCore"], path: "Tests/HanyinCoreTests"),
    ]
)
