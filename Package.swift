// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MUTX",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MUTX", targets: ["MUTX"])],
    targets: [
        .target(name: "MUTXCore"),
        .executableTarget(name: "MUTX", dependencies: ["MUTXCore"]),
        .testTarget(name: "MUTXCoreTests", dependencies: ["MUTXCore", "MUTX"]),
    ]
)
