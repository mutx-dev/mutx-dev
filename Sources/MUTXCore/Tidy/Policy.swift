import Darwin
import Foundation

/// The user's standing decisions. Stored as JSON so agents and people can read it.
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
    /// The home folder the built-in protections refer to. Not stored.
    package var home = NSHomeDirectory()
    /// `.mutx-keep` lookups, shared by copies of this policy. Not stored; `fresh()` starts a new one.
    private var markers = Markers()

    package static let hourRange = 1...(24 * 365)
    package static let graceRange = 0...(24 * 30)

    private enum CodingKeys: String, CodingKey {
        case automatic, modes, hours, protected, graceHours
    }

    package init() {}

    /// Tolerant decoding: unknown rule ids are kept, invalid modes are dropped and numbers are clamped.
    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        automatic = (try? values.decodeIfPresent(Bool.self, forKey: .automatic)) == true
        let modes = (try? values.decodeIfPresent([String: String].self, forKey: .modes)) ?? [:]
        self.modes = modes.compactMapValues(TidyMode.init(rawValue:))
        let hours = (try? values.decodeIfPresent([String: Int].self, forKey: .hours)) ?? [:]
        self.hours = hours.mapValues { $0.clamped(to: Self.hourRange) }
        let protected = (try? values.decodeIfPresent([String].self, forKey: .protected)) ?? []
        self.protected = protected.compactMap(Self.normalized)
        graceHours = ((try? values.decodeIfPresent(Int.self, forKey: .graceHours)) ?? 72).clamped(
            to: Self.graceRange)
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.automatic == b.automatic && a.modes == b.modes && a.hours == b.hours && a.protected == b.protected
            && a.graceHours == b.graceHours && a.home == b.home
    }

    package func mode(for rule: some TidyRule) -> TidyMode {
        let chosen = modes[rule.id] ?? rule.defaultMode
        return chosen == .automatic && rule.safety.ceiling != .automatic ? .review : chosen
    }

    /// The same policy with no remembered `.mutx-keep` lookups. Acting uses this so a marker added after the survey counts.
    package func fresh() -> TidyPolicy {
        var copy = self
        copy.markers = Markers()
        return copy
    }

    /// Never touch `url`, anything inside it, or anything containing it.
    package mutating func protect(_ url: URL) {
        guard let path = Self.normalized(url.path), !protects(url) else { return }
        protected.append(path)
        protected.sort()
    }

    /// True when `url` is protected by the policy, a `.mutx-keep` marker, or a built-in rule.
    ///
    /// A listed or built-in location also protects every folder that contains it, so trashing `~/Library` can never
    /// take `~/Library/Keychains` with it. A `.mutx-keep` file protects the folder it is in and everything below.
    /// Research holdouts are folders whose name starts with `UNREAD`, in capitals.
    package func protects(_ url: URL) -> Bool {
        guard let path = Self.normalized(url.path) else { return true }
        let folded = path.lowercased()
        let home = (Self.normalized(home) ?? "/").lowercased()
        if folded == "/" || folded == home || home.hasPrefix(folded + "/") { return true }
        let locations = protected.map { $0.lowercased() } + Self.builtIn.map { home + "/" + $0 } + Self.system
        if locations.contains(where: { Self.overlaps(folded, $0) }) { return true }
        if path.split(separator: "/").contains(where: { $0.hasPrefix("UNREAD") }) { return true }
        if folded.split(separator: "/").contains(where: {
            $0 == "archives-offline" || $0 == "backups.backupdb" || $0.hasSuffix(".backupbundle")
                || $0 == ".timemachine"
        }) {
            return true
        }
        return markers.kept(path)
    }

    /// Relative to home. Synced, secret or personal places that no rule should ever reach.
    private static let builtIn = [
        "desktop", "documents", "library/mobile documents", "library/cloudstorage", ".ssh", ".gnupg",
        "library/keychains", "library/application support/mutx",
    ]
    private static let system = [
        "/library/keychains", "/volumes/.timemachine", "/system/volumes/data/.timemachine",
    ]

    private static func overlaps(_ path: String, _ location: String) -> Bool {
        path == location || path.hasPrefix(location + "/") || location.hasPrefix(path + "/")
    }

    /// Absolute, physical, without `.` or `..` components or a trailing slash. Nil for anything else.
    private static func normalized(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/")
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let joined = "/" + parts.joined(separator: "/")
        return StorageLocation.physical(URL(filePath: joined)).path.precomposedStringWithCanonicalMapping
    }

    package static var file: URL {
        URL.applicationSupportDirectory.appending(path: "MUTX/policy.json")
    }

    package static func load(from url: URL = file) -> TidyPolicy { read(from: url).policy }

    /// The saved policy, or the default with a reason when the file exists but can't be read. Never rewrites the file.
    package static func read(from url: URL = file) -> (policy: TidyPolicy, problem: String?) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return (TidyPolicy(), nil)
        } catch {
            return (
                TidyPolicy(),
                "MUTX couldn’t read \(url.path), so it uses the defaults. \(error.localizedDescription)"
            )
        }
        do {
            return (try JSONDecoder().decode(TidyPolicy.self, from: data), nil)
        } catch {
            return (TidyPolicy(), "\(url.path) isn’t valid JSON, so MUTX uses the defaults until it’s fixed.")
        }
    }

    package func save(to url: URL = file) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Remembers which folders hold a `.mutx-keep` marker, so one survey checks each folder once.
private final class Markers: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: Bool] = [:]

    /// True when `path` or any ancestor contains `.mutx-keep`. A marker of any type counts, even a symbolic link.
    func kept(_ path: String) -> Bool {
        var folder = path
        while true {
            if marked(folder) { return true }
            guard folder != "/" else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    private func marked(_ folder: String) -> Bool {
        if let cached = lock.withLock({ known[folder] }) { return cached }
        var info = stat()
        // A folder MUTX can't look into might hold a marker, so it counts as kept.
        let found =
            lstat(folder == "/" ? "/.mutx-keep" : folder + "/.mutx-keep", &info) == 0
            || (errno != ENOENT && errno != ENOTDIR)
        lock.withLock { known[folder] = found }
        return found
    }
}

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
