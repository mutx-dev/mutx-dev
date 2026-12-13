// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MUTX",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MUTX", targets: ["MUTX"])],
    targets: [
        // Pure logic shared by the app, the root helper and the Endpoint Security extension: allowlists,
        // revalidation, the holding folder, measuring, and event aggregation. Tested without root or ES.
        .target(name: "MUTXSystem"),
        // Atomics and shm_open for the shared disk index (SharedIndex.swift).
        .target(name: "MUTXShared"),
        .target(name: "MUTXCore", dependencies: ["MUTXSystem", "MUTXShared"]),
        .executableTarget(name: "MUTX", dependencies: ["MUTXCore", "MUTXSystem"]),
        // The optional LaunchDaemon. Ships in every build; macOS runs it only after the user approves it.
        .executableTarget(name: "MUTXHelper", dependencies: ["MUTXSystem"]),
        // The Endpoint Security system extension. Always compiled, embedded only when ES_PROFILE is set.
        .executableTarget(
            name: "MUTXEndpoint", dependencies: ["MUTXSystem"],
            linkerSettings: [.linkedLibrary("EndpointSecurity")]),
        .testTarget(name: "MUTXCoreTests", dependencies: ["MUTXCore", "MUTX", "MUTXSystem"]),
    ]
)
