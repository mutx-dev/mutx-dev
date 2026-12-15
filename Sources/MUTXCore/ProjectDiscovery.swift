package enum ProjectDiscovery {
    private static let ignored: Set<String> = [
        "node_modules", "bower_components", "vendor", "Pods", "Carthage", "DerivedData", "Caches",
        "__pycache__", "venv", "build", "dist", "target", "coverage",
    ]

    package static func isIgnoredDirectory(_ name: String) -> Bool {
        name.hasPrefix(".") || ignored.contains(name)
    }
}
