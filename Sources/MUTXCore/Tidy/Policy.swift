import Darwin
import Foundation
import MUTXSystem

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
    /// Moves items that rebuild themselves to Trash like everything else. Off by default: those are deleted for good
    /// at once, so the space comes back without emptying Trash.
    package var keepInTrash = false
    /// Rules a person has seen and accepted as automatic. A rule that is automatic only by default runs as review in
    /// unattended runs until it is listed here, so a rule added in an update never acts on its own unannounced.
    package var consented: [String] = []
    /// What the person corrected, by rule id: items they put back after the rule removed them and items the rule
    /// found that they protected. Corrections only ever make a rule ask first; see `held(_:)`.
    package private(set) var corrections: [String: [Correction]] = [:]
    /// Modes this build doesn't know, kept as written so saving never drops a newer version's choice.
    private var unknownModes: [String: String] = [:]
    /// The home folder the built-in protections refer to. Not stored.
    package var home = NSHomeDirectory()
    /// `.mutx-keep` lookups, shared by copies of this policy. Not stored; `fresh()` starts a new one.
    private var markers = Markers()

    /// One-time reviews can add protections or adjust waits without changing the saved file.
    /// Keep its identity across those copies. A policy supplied entirely in memory has no revision.
    private(set) var revision: Revision?

    enum Revision: Equatable, Sendable {
        case missing, unreadable, file(String)

        init(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                self = errno == ENOENT ? .missing : .unreadable
                return
            }
            self = info.st_mode & S_IFMT == S_IFREG ? .file(SystemFingerprint.of(info)) : .unreadable
        }
    }

    package static let hourRange = 1...(24 * 365)
    package static let graceRange = 0...(24 * 30)
    static let defaultGraceHours = 72

    private enum CodingKeys: String, CodingKey {
        case automatic, modes, hours, protected, graceHours, keepInTrash, consented, corrections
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
        keepInTrash = try values.decodeIfPresent(Bool.self, forKey: .keepInTrash) ?? false
        consented = Array(Set(try values.decodeIfPresent([String].self, forKey: .consented) ?? [])).sorted()
        // Dropping a correction can only let a rule act alone again where its mode already allows, so an entry this
        // build can't read is skipped instead of failing the file and with it every protection.
        let corrections = (try? values.decodeIfPresent([String: [Lenient]].self, forKey: .corrections)) ?? nil
        self.corrections = (corrections ?? [:]).mapValues { $0.compactMap(\.correction) }.filter {
            !$0.value.isEmpty
        }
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
        if keepInTrash { try values.encode(true, forKey: .keepInTrash) }
        if !consented.isEmpty { try values.encode(Array(Set(consented)).sorted(), forKey: .consented) }
        if !corrections.isEmpty { try values.encode(corrections, forKey: .corrections) }
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.automatic == b.automatic && a.modes == b.modes && a.hours == b.hours && a.protected == b.protected
            && a.graceHours == b.graceHours && a.keepInTrash == b.keepInTrash
            && Set(a.consented) == Set(b.consented)
            && a.corrections == b.corrections && a.unknownModes == b.unknownModes && a.home == b.home
    }

    package func mode(for rule: some TidyRule) -> TidyMode {
        // A mode this build can't read never widens what the rule may do.
        let chosen = modes[rule.id] ?? (unknownModes[rule.id] == nil ? rule.defaultMode : .review)
        return chosen == .automatic && !rule.permitsAutomatic ? .review : chosen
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
        // An existing keep below this folder prevents trashing the parent as a unit, but does not
        // protect siblings. A pin on the parent needs to cover all of them.
        guard let path = Self.resolved(url.path) else { return }
        let folded = path.lowercased()
        guard
            !protected.contains(where: {
                let existing = $0.lowercased()
                return folded == existing || folded.hasPrefix(existing + "/")
            })
        else { return }
        protected.append(path)
        protected.sort()
    }

    /// True when `url` is protected by the policy, a `.mutx-keep` marker, or a built-in rule.
    ///
    /// A listed or built-in location also protects every folder that contains it, so trashing `~/Library` can never
    /// take `~/Library/Keychains` with it. A `.mutx-keep` file protects the folder it is in and everything below.
    /// Research holdouts are folders whose name starts with `UNREAD`, in capitals.
    package func protects(_ url: URL) -> Bool { protects(url, checkingMarkers: true) }

    /// Without `checkingMarkers`, only the listed and built-in locations count. For root-owned folders the user can't
    /// look into, where the system helper checks markers as root instead.
    package func protects(_ url: URL, checkingMarkers: Bool) -> Bool {
        guard let path = Self.normalized(url.path) else { return true }
        let folded = path.lowercased()
        let (home, locations) = markers.locations(home: home, protected: protected) {
            let home = (Self.normalized(home) ?? "/").lowercased()
            return (
                home, protected.map { $0.lowercased() } + Self.builtIn.map { home + "/" + $0 } + Self.system
            )
        }
        if folded == "/" || folded == home || home.hasPrefix(folded + "/") { return true }
        if locations.contains(where: { Self.overlaps(folded, $0) }) { return true }
        if path.split(separator: "/").contains(where: { Self.keeps(String($0)) }) { return true }
        return checkingMarkers && markers.kept(path)
    }

    /// Markers, research holdouts, credentials, personal files and backups protect whatever contains them.
    /// `TreeStats` reports these below a target without reading file contents.
    package static func keeps(_ name: String) -> Bool { SystemKeep.keeps(name) }

    /// Storage's manual review has no tidy context. Read the current protections before offering or moving an item.
    static func permitsReview(of url: URL) -> Bool {
        let current = read()
        return current.problem == nil && !current.policy.protects(url)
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
        let revision = Revision(url)
        switch decode(url) {
        case .success(let policy):
            var result = policy ?? TidyPolicy()
            result.revision = (policy == nil) == (revision == .missing) ? revision : .unreadable
            return (result, nil)
        case .failure(let error):
            var result = TidyPolicy()
            result.revision = .unreadable
            return (
                result,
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
            policy.revision = Revision(url)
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

// MARK: Corrections

extension TidyPolicy {
    /// A person undoing a rule's work: putting back what it removed, or protecting what it found.
    package struct Correction: Codable, Sendable, Hashable {
        package enum Kind: String, Codable, Sendable {
            /// Put back from Trash after the rule removed it.
            case restored
            /// Protected after the rule found it.
            case protected
        }
        package let kind: Kind
        /// The item the rule removed or found, as the rule named it.
        package let path: String
        /// Where corrections add up: the item's folder, or a worktree's repository (its common Git directory).
        package let scope: String
        package let date: Date

        private enum CodingKeys: String, CodingKey {
            case kind, path, scope, date
        }

        package init(kind: Kind, path: String, scope: String, date: Date) {
            self.kind = kind
            self.path = path
            self.scope = scope
            self.date = date
        }

        /// The date is ISO 8601 text, so the policy file stays readable whatever encoder writes it.
        package init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            kind = try values.decode(Kind.self, forKey: .kind)
            path = try values.decode(String.self, forKey: .path)
            scope = try values.decode(String.self, forKey: .scope)
            guard path.hasPrefix("/"), scope.hasPrefix("/"),
                let date = try? Date(values.decode(String.self, forKey: .date), strategy: .iso8601)
            else {
                throw DecodingError.dataCorruptedError(
                    forKey: .date, in: values, debugDescription: "Not an absolute path and an ISO 8601 date.")
            }
            self.date = date
        }

        package func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(kind, forKey: .kind)
            try values.encode(path, forKey: .path)
            try values.encode(scope, forKey: .scope)
            try values.encode(date.formatted(.iso8601), forKey: .date)
        }

        /// "You restored this on 12 Dec 2026."
        package var evidence: String {
            "You \(kind == .restored ? "restored" : "protected") this on "
                + "\(date.formatted(date: .abbreviated, time: .omitted))."
        }
    }

    /// A rule that asks first inside one scope because the person corrected it there `demotion` times or more.
    package struct Demotion: Sendable, Hashable {
        package let rule: String
        package let scope: String
        /// Distinct items corrected in the scope.
        package let corrections: Int

        /// "You corrected this rule 2 times in ~/x, so it asks first there."
        package var reason: String {
            "You corrected this rule \(corrections) times in \(TidyPolicy.place(scope)), so it asks first there."
        }
    }

    /// Corrected items in one scope that make a rule ask first there.
    package static let demotion = 2

    /// Where corrections of `finding` add up: the repository for worktree removals and prunes, whose first argument
    /// is the common Git directory, otherwise the item's folder. Nil without a path.
    package static func scope(of finding: TidyFinding) -> String? {
        let repository = [.removeWorktree, .pruneWorktrees].contains(finding.action.kind)
        return scope(of: finding.path, repository: repository ? finding.action.arguments.first : nil)
    }

    /// The repository's common Git directory when there is one, otherwise the folder holding `path`.
    package static func scope(of path: String?, repository: String?) -> String? {
        if let repository { return normalized(repository) }
        return path.flatMap(normalized).map { ($0 as NSString).deletingLastPathComponent }
    }

    /// A scope as people know it: a repository by its checkout rather than its `.git` folder, home as `~`.
    package static func place(_ scope: String) -> String {
        let folder =
            (scope as NSString).lastPathComponent == ".git"
            ? (scope as NSString).deletingLastPathComponent : scope
        return (folder as NSString).abbreviatingWithTildeInPath
    }

    /// Records that a person corrected `rule` at `path`. One correction per rule, item and kind; the latest wins.
    package mutating func correct(
        _ rule: String, _ kind: Correction.Kind, path: String, scope: String, date: Date
    ) {
        guard !rule.isEmpty, let path = Self.normalized(path), let scope = Self.normalized(scope) else {
            return
        }
        var list = corrections[rule, default: []].filter {
            !($0.kind == kind && $0.path.lowercased() == path.lowercased())
        }
        list.append(Correction(kind: kind, path: path, scope: scope, date: date))
        corrections[rule] = list.sorted { ($0.path, $0.kind.rawValue) < ($1.path, $1.kind.rawValue) }
    }

    /// Records protecting `path` as a correction of each rule with a finding at, inside or around it.
    package mutating func correct(protecting path: String, findings: [TidyFinding], date: Date) {
        guard let folded = Self.normalized(path)?.lowercased() else { return }
        for finding in findings where finding.action.kind != .report {
            guard let target = finding.path, let found = Self.normalized(target)?.lowercased(),
                Self.overlaps(found, folded), let scope = Self.scope(of: finding)
            else { continue }
            correct(finding.rule, .protected, path: target, scope: scope, date: date)
        }
    }

    /// Withdraws a put-back correction when the person moves the same item to Trash again with Redo.
    package mutating func withdraw(restoring path: String, rule: String) {
        guard let path = Self.normalized(path)?.lowercased(), let list = corrections[rule] else { return }
        let kept = list.filter { !($0.kind == .restored && $0.path.lowercased() == path) }
        corrections[rule] = kept.isEmpty ? nil : kept
    }

    /// Forgets the corrections of `rule`, or of every rule. Returns how many were forgotten.
    @discardableResult
    package mutating func forgetCorrections(of rule: String? = nil) -> Int {
        guard let rule else {
            defer { corrections = [:] }
            return corrections.values.reduce(0) { $0 + $1.count }
        }
        return corrections.removeValue(forKey: rule)?.count ?? 0
    }

    /// Every scope where a rule asks first, by rule and scope.
    package var demotions: [Demotion] {
        corrections.flatMap { rule, list in
            Dictionary(grouping: list) { $0.scope.lowercased() }.values.compactMap { group -> Demotion? in
                let count = Set(group.map { $0.path.lowercased() }).count
                return count >= Self.demotion
                    ? Demotion(rule: rule, scope: group[0].scope, corrections: count) : nil
            }
        }
        .sorted { ($0.rule, $0.scope) < ($1.rule, $1.scope) }
    }

    /// Why `finding` needs a person even where its rule may act alone, or nil. A rule never acts alone again on an
    /// item the person put back, and asks first in a scope where the person corrected it `demotion` times.
    package func held(_ finding: TidyFinding) -> String? {
        guard let list = corrections[finding.rule] else { return nil }
        if let path = finding.path.flatMap(Self.normalized)?.lowercased(),
            let restored = list.filter({ $0.kind == .restored && $0.path.lowercased() == path })
                .max(by: { $0.date < $1.date })
        {
            return restored.evidence
        }
        guard let scope = Self.scope(of: finding) else { return nil }
        let count = Set(
            list.filter { $0.scope.lowercased() == scope.lowercased() }.map { $0.path.lowercased() }
        )
        .count
        guard count >= Self.demotion else { return nil }
        return Demotion(rule: finding.rule, scope: scope, corrections: count).reason
    }

    /// Corrections of items at, inside or around `path`, and of items in a scope that holds it.
    package func corrections(near path: String) -> [(rule: String, correction: Correction)] {
        guard let folded = Self.normalized(path)?.lowercased() else { return [] }
        return corrections.keys.sorted().flatMap { rule in
            corrections[rule, default: []].filter { correction in
                let scope = correction.scope.lowercased()
                return Self.overlaps(correction.path.lowercased(), folded) || folded.hasPrefix(scope + "/")
            }.map { (rule, $0) }
        }
    }
}

/// One correction, or nil when this build can't read it.
private struct Lenient: Decodable {
    let correction: TidyPolicy.Correction?

    init(from decoder: any Decoder) throws {
        correction = try? TidyPolicy.Correction(from: decoder)
    }
}

/// Remembers which folders hold a `.mutx-keep` marker, so one survey checks each folder once.
private final class Markers: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: Bool] = [:]
    private var last: (home: String, protected: [String], locations: (String, [String]))?

    /// The folded home and protected locations. Every check needs them and they rarely change, so the last are kept.
    func locations(home: String, protected: [String], _ make: () -> (String, [String])) -> (String, [String]) {
        if let last = lock.withLock({ last }), last.home == home, last.protected == protected {
            return last.locations
        }
        let locations = make()
        lock.withLock { last = (home, protected, locations) }
        return locations
    }

    /// True when `path` or any ancestor contains `.mutx-keep`. A marker of any type counts, even a symbolic link.
    func kept(_ path: String) -> Bool {
        var folder = path
        while true {
            // A bridged path hashes and compares through Objective-C, character by character, under the lock.
            folder.makeContiguousUTF8()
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
