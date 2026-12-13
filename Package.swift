// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MUTX",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MUTX", targets: ["MUTX"])],
    targets: [
        // Atomics and shm_open for the shared disk index (SharedIndex.swift).
        .target(name: "MUTXShared"),
        .target(name: "MUTXCore", dependencies: ["MUTXShared"]),
        .executableTarget(name: "MUTX", dependencies: ["MUTXCore"]),
        .testTarget(name: "MUTXCoreTests", dependencies: ["MUTXCore", "MUTX"]),
    ]
)
