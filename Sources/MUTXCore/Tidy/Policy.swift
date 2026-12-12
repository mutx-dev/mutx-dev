import Foundation

/// The user's standing decisions. Stored as JSON so agents and people can read it.
/// Owner: engine. Skeleton until the full policy lands.
package struct TidyPolicy: Codable, Sendable, Equatable {
    /// Master switch for unattended runs. Off until the user turns it on.
    package var automatic = false
    /// Per-rule mode overrides. Missing means the rule's default, capped by its safety class.
    package var modes: [String: TidyMode] = [:]
    /// Per-rule idle-time overrides in hours.
    package var hours: [String: Int] = [:]
    /// Absolute paths never touched, nor anything inside them.
    package var protected: [String] = []
    /// Hours an automatically trashed item stays in Trash before MUTX empties it. 0 leaves Trash alone.
    package var graceHours = 72

    package init() {}

    package func mode(for rule: some TidyRule) -> TidyMode {
        let chosen = modes[rule.id] ?? rule.defaultMode
        return chosen == .automatic && rule.safety.ceiling != .automatic ? .review : chosen
    }

    /// True when `url` is protected by the policy, a `.mutx-keep` marker, or a built-in rule.
    package func protects(_ url: URL) -> Bool {
        let path = url.path
        return protected.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    package static var file: URL {
        URL.applicationSupportDirectory.appending(path: "MUTX/policy.json")
    }
    package static func load(from url: URL = file) -> TidyPolicy {
        (try? JSONDecoder().decode(TidyPolicy.self, from: Data(contentsOf: url))) ?? TidyPolicy()
    }
    package func save(to url: URL = file) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
