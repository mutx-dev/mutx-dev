import Darwin
import Foundation

/// The user's standing decisions. Stored as JSON so agents and people can read it. Only values that differ from the
/// defaults are written, so a hand-edited file stays short and later defaults reach everyone who never chose.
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
    /// Rules a person has seen and accepted as automatic. A rule that is automatic only by default runs as review in
    /// unattended runs until it is listed here, so a rule added in an update never acts on its own unannounced.
    package var consented: [String] = []
    /// Modes this build doesn't know, kept as written so saving never drops a newer version's choice.
    private var unknownModes: [String: String] = [:]
    /// The home folder the built-in protections refer to. Not stored.
    package var home = NSHomeDirectory()
    /// `.mutx-keep` lookups, shared by copies of this policy. Not stored; `fresh()` starts a new one.
    private var markers = Markers()

    package static let hourRange = 1...(24 * 365)
    package static let graceRange = 0...(24 * 30)
    static let defaultGraceHours = 72

    private enum CodingKeys: String, CodingKey {
        case automatic, modes, hours, protected, graceHours, consented
    }

    package init() {}

    /// Every key is optional. Unknown rule ids and modes are kept, numbers are clamped and relative or `..` paths are
    /// dropped. A key with the wrong type fails the whole file, so a typo can't silently lift a protection.
    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
        let modes = try values.decodeIfPresent([String: String].self, forKey: .modes) ?? [:]
        self.modes = modes.compactMapValues(TidyMode.init(rawValue:))
        unknownModes = modes.filter { TidyMode(rawValue: $0.value) == nil }
        let hours = try values.decodeIfPresent([String: Int].self, forKey: .hours) ?? [:]
        self.hours = hours.mapValues { $0.clamped(to: Self.hourRange) }
        // Keep the path as written and where it leads today, so a later or removed symlink can't unprotect it.
        let protected = try values.decodeIfPresent([String].self, forKey: .protected) ?? []
        self.protected = Array(
            Set(protected.flatMap { [Self.normalized($0), Self.resolved($0)].compactMap { $0 } })
        ).sorted()
        graceHours = (try values.decodeIfPresent(Int.self, forKey: .graceHours) ?? Self.defaultGraceHours)
            .clamped(to: Self.graceRange)
        consented = Array(Set(try values.decodeIfPresent([String].self, forKey: .consented) ?? [])).sorted()
    }

    /// Writes only what differs from the defaults.
    package func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if automatic { try values.encode(true, forKey: .automatic) }
        let modes = unknownModes.merging(self.modes.mapValues(\.rawValue)) { _, known in known }
        if !modes.isEmpty { try values.encode(modes, forKey: .modes) }
        if !hours.isEmpty { try values.encode(hours, forKey: .hours) }
        if !protected.isEmpty { try values.encode(protected, forKey: .protected) }
        if graceHours != Self.defaultGraceHours { try values.encode(graceHours, forKey: .graceHours) }
        if !consented.isEmpty { try values.encode(Array(Set(consented)).sorted(), forKey: .consented) }
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.automatic == b.automatic && a.modes == b.modes && a.hours == b.hours && a.protected == b.protected
            && a.graceHours == b.graceHours && Set(a.consented) == Set(b.consented)
            && a.unknownModes == b.unknownModes && a.home == b.home
    }

    package func mode(for rule: some TidyRule) -> TidyMode {
        // A mode this build can't read never widens what the rule may do.
        let chosen = modes[rule.id] ?? (unknownModes[rule.id] == nil ? rule.defaultMode : .review)
        return chosen == .automatic && rule.safety.ceiling != .automatic ? .review : chosen
    }

    /// The mode unattended runs use. A rule that is automatic only by default needs the person's consent first.
    package func unattendedMode(for rule: some TidyRule) -> TidyMode {
        let mode = mode(for: rule)
        guard mode == .automatic, modes[rule.id] == nil, !consented.contains(rule.id) else { return mode }
        return .review
    }

    /// The same policy with no remembered `.mutx-keep` lookups. Acting uses this so a marker added after the survey counts.
    package func fresh() -> TidyPolicy {
        var copy = self
        copy.markers = Markers()
        return copy
    }

    /// Never touch `url`, anything inside it, or anything containing it. Symbolic links in `url` are resolved first,
    /// because MUTX compares physical paths: protecting `~/Documents/Development/x` must protect `~/Developer/x`.
    package mutating func protect(_ url: URL) {
        guard let path = Self.resolved(url.path), !protects(URL(filePath: path)) else { return }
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
        if path.split(separator: "/").contains(where: { Self.keeps(String($0)) }) { return true }
        return markers.kept(path)
    }

    /// True for a file or folder name that protects whatever contains it: a `.mutx-keep` marker, a research holdout
    /// (`UNREAD…`, in capitals), an offline archive or a Time Machine store. `TreeStats` reports these below a target.
    package static func keeps(_ name: String) -> Bool {
        if name == ".mutx-keep" || name.hasPrefix("UNREAD") { return true }
        let folded = name.lowercased()
        return folded == "archives-offline" || folded == "backups.backupdb" || folded.hasSuffix(".backupbundle")
            || folded == ".timemachine"
    }

    /// Relative to home. Synced, secret or personal places that no rule should ever reach.
    private static let builtIn = [
        "desktop", "documents", "library/mobile documents", "library/cloudstorage", ".ssh", ".gnupg",
        "library/keychains", "library/application support/dev.mutx.desktop",
        "library/application support/dev.mutx.desktop.debug",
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

    /// `normalized`, with symbolic links in the longest existing prefix resolved.
    private static func resolved(_ path: String) -> String? {
        guard let path = normalized(path) else { return nil }
        var head = path
        var tail: [String] = []
        while head != "/" {
            if let real = realpath(head, nil) {
                defer { free(real) }
                return normalized(([String(cString: real)] + tail.reversed()).joined(separator: "/"))
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return path
    }

    package static var file: URL {
        TidyJournal.directory.appending(path: "policy.json")
    }

    package static func load(from url: URL = file) -> TidyPolicy { read(from: url).policy }

    /// The saved policy, or the defaults with a reason when the file exists but can't be read. Never rewrites the
    /// file: while it can't be read, `update` and `save` refuse, so the person's protections can't be overwritten.
    package static func read(from url: URL = file) -> (policy: TidyPolicy, problem: String?) {
        switch decode(url) {
        case .success(let policy): (policy ?? TidyPolicy(), nil)
        case .failure(let error):
            (
                TidyPolicy(),
                "\(url.lastPathComponent) couldn’t be read, so MUTX uses the defaults and won’t save changes until "
                    + "you fix the file or reset it. \(error.localizedDescription)"
            )
        }
    }

    /// Nil for a missing file.
    private static func decode(_ url: URL) -> Result<TidyPolicy?, any Error> {
        do {
            let data = try Data(contentsOf: url)
            return .success(try JSONDecoder().decode(TidyPolicy.self, from: data))
        } catch CocoaError.fileReadNoSuchFile {
            return .success(nil)
        } catch let error as DecodingError {
            return .failure(Failure(describe(error)))
        } catch {
            return .failure(error)
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context):
            let key = context.codingPath.map(\.stringValue).joined(separator: ".")
            return key.isEmpty ? "It isn’t a JSON object." : "“\(key)” has the wrong type."
        case .dataCorrupted: return "It isn’t valid JSON."
        @unknown default: return "It isn’t valid JSON."
        }
    }

    /// Replaces the saved policy with this one, under the same lock as `update`.
    package func save(to url: URL = file) throws {
        let policy = self
        try Self.update(at: url) { $0 = policy }
    }

    /// Re-reads the saved policy, applies `change` and saves it while holding `policy.lock`, so edits from the app,
    /// the CLI and MCP never overwrite each other. Refuses while the file exists but can't be read.
    @discardableResult
    package static func update(at url: URL = file, _ change: (inout TidyPolicy) -> Void) throws -> TidyPolicy {
        try locked(url) {
            var policy: TidyPolicy
            switch decode(url) {
            case .success(let saved): policy = saved ?? TidyPolicy()
            case .failure(let error):
                throw Failure(
                    "\(url.lastPathComponent) couldn’t be read, so MUTX won’t change it. Fix it or reset it to the "
                        + "defaults. \(error.localizedDescription)")
            }
            let before = policy
            change(&policy)
            if policy != before {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(policy).write(to: url, options: .atomic)
            }
            return policy
        }
    }

    /// Moves an unreadable policy file aside as `policy.invalid-<yyyyMMdd-HHmmss>.json`, so the defaults apply and
    /// saving works again. Returns where the file went, or nil when there was nothing to reset.
    @discardableResult
    package static func reset(at url: URL = file, now: Date = Date()) throws -> URL? {
        try locked(url) {
            guard case .failure = decode(url) else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stem = url.deletingPathExtension().lastPathComponent + ".invalid-" + formatter.string(from: now)
            let folder = url.deletingLastPathComponent()
            for attempt in 0..<100 {
                let target = folder.appending(path: stem + (attempt == 0 ? "" : "-\(attempt)") + ".json")
                if renamex_np(url.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
                guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            throw Failure("MUTX couldn’t find a free name to keep the old policy under.")
        }
    }

    /// Runs `body` holding `policy.lock` beside `url`. The CLI's `--protect` holds the same lock.
    private static func locked<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(
            folder.appending(path: "policy.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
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
