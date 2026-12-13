import Darwin
import Foundation
import MUTXSystem
import os

/// Whether this process has Full Disk Access, read from files only that permission opens. Opening them fails with
/// EPERM and never shows a prompt, and the answer changes as soon as the person flips the switch in System Settings.
package enum DiskAccess: Equatable, Sendable {
    case granted, denied, unknown

    /// The per-user `TCC.db` is not a probe: recent macOS versions keep no such file, so it can't tell granted from
    /// denied. Other apps' containers are avoided too, because touching those shows an "access data" prompt.
    package static func probes(home: URL) -> [String] {
        [
            home.appending(path: "Library/Safari/Bookmarks.plist").path,
            home.appending(path: "Library/Messages/chat.db").path,
            home.appending(path: "Library/Mail").path,
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
    }

    /// The first probe that exists decides. A missing probe says nothing, so the next one is tried.
    package static func check(_ paths: [String]) -> Self {
        for path in paths {
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 {
                close(fd)
                return .granted
            }
            if errno == EPERM || errno == EACCES { return .denied }
        }
        return .unknown
    }

    package static func current(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self {
        check(probes(home: home))
    }
}

/// macOS 26 counts another app's folder in `~/Library/Application Support` as that app's data. Reading inside one
/// without Full Disk Access asks to "access data from other apps", or posts "Data Access Blocked" for a process
/// that can't ask, on every attempt, and an answer doesn't persist. So without Full Disk Access MUTX never opens
/// one: walks record it as skipped and rules see nothing there. Its own folders stay open.
package enum AppData {
    private static let support: [String] = {
        let home = StorageLocation.physical(FileManager.default.homeDirectoryForCurrentUser).path
        return [
            home + "/Library/Application Support/",
            "/System/Volumes/Data" + home + "/Library/Application Support/",
        ]
    }()
    private static let access = OSAllocatedUnfairLock<(checked: Date, granted: Bool)?>(initialState: nil)

    /// `path` is another app's folder in this account's Application Support, or inside one.
    package static func belongsToOtherApp(_ path: String) -> Bool {
        guard let base = support.first(where: path.hasPrefix) else { return false }
        let app = path.dropFirst(base.count).prefix { $0 != "/" }
        return !app.isEmpty && app.lowercased() != "mutx" && !app.hasPrefix("dev.mutx.")
    }

    /// True when opening `path` would touch another app's data without Full Disk Access.
    package static func closed(_ path: String) -> Bool {
        belongsToOtherApp(path) && !fullDiskAccess
    }

    /// Checked again after a few seconds, so turning the switch on in System Settings counts right away.
    private static var fullDiskAccess: Bool {
        access.withLock { state in
            if let state, state.checked.timeIntervalSinceNow > -5 { return state.granted }
            let granted = DiskAccess.current() == .granted
            state = (Date(), granted)
            return granted
        }
    }
}

/// How much of the disk MUTX can account for, and how that adds up to what macOS reports as used. Owner: scanner.
///
/// Every measured byte falls in exactly one category, in this order: explained by a rule, known project work, the
/// person's own files, apps and system data, or unexplained. "Coverage" is the first four together.
package struct CoverageReport: Sendable {
    package struct Area: Sendable, Identifiable, Hashable {
        package let path: String
        package let bytes: Int64
        /// Bytes of this area inside a rule's territory or a storage location.
        package let explained: Int64
        /// Bytes of this area inside a Git checkout or repository that no rule explains: known project work.
        package let project: Int64
        /// The person's own files: Music, Movies, Pictures, Documents and the like, and media libraries.
        package let personal: Int64
        /// Apps and system data: applications, `/Library`, `~/Library`, Homebrew and other users' files.
        package let system: Int64
        /// Rules whose territory contains this area or lies inside it. A rule listed here may explain none of
        /// its bytes, and storage locations explain bytes without a rule; `explained` says how much is covered.
        package let rules: [String]
        package var id: String { path }
        package init(
            path: String, bytes: Int64, explained: Int64 = 0, project: Int64 = 0, personal: Int64 = 0,
            system: Int64 = 0, rules: [String]
        ) {
            self.path = path
            self.bytes = bytes
            self.explained = explained
            self.project = project
            self.personal = personal
            self.system = system
            self.rules = rules
        }
        /// Bytes no category accounts for.
        package var unexplained: Int64 { bytes - explained - project - personal - system }
    }
    package let date: Date
    /// Bytes used in the data volume's APFS container (statfs), what Finder and `df` report.
    package let used: Int64
    package let free: Int64
    /// Bytes measured on the data volume: home, the temporary folders and every other folder of the volume.
    package let measured: Int64
    /// Bytes inside some rule's territory or a storage location.
    package let explained: Int64
    /// Bytes inside Git checkouts and repositories that no rule explains. MUTX understands them as a person's
    /// project work but has no rule for them, so they count apart from `explained`.
    package let project: Int64
    /// The person's own files, recognised by place and folder type. Their contents are never read.
    package let personal: Int64
    /// Apps and system data.
    package let system: Int64
    /// Largest areas, explained or not, most bytes first.
    package let areas: [Area]
    /// Areas with the most bytes no category accounts for, most unexplained bytes first.
    package let unexplained: [Area]
    /// Folders that could not be read, cut to area depth, shallowest first, so the report never overstates
    /// coverage. Without Full Disk Access this includes the folders MUTX skips because reading them would ask for
    /// permission, such as Desktop, Documents and other apps' containers.
    package let unreadable: [String]
    /// Unreadable folders left out of `unreadable` by its limit of 50.
    package let unreadableOmitted: Int
    /// The part of `unreadable` that macOS denies to every app, such as `$TMPDIR/TemporaryItems`. Granting access
    /// can't change these.
    package let systemProtected: [String]
    /// Whether the walk could read folders that need Full Disk Access.
    package let fullDiskAccess: Bool
    /// False when folders deeper than 256 levels were skipped.
    package let complete: Bool
    /// Every folder the walk couldn't open, in full, for a privileged helper to measure. At most 2,000.
    package let rootOnly: [String]
    /// Bytes of hard-linked files found again through another link. `measured` counts each file once.
    package let sharedLinks: Int64
    /// What MUTX's root helper measured, outermost areas only. Nil when the helper is off or didn't answer.
    package let privileged: [SystemMeasurement]?
    /// Bytes the helper found beyond what the walk measured in the same places. Nil without the helper.
    package let privilegedBytes: Int64?
    /// How the categories add up to `used`. Nil when macOS's volume figures couldn't be read.
    package let reconciliation: Reconciliation?

    package init(
        date: Date, used: Int64, free: Int64, measured: Int64, explained: Int64, project: Int64 = 0,
        personal: Int64 = 0, system: Int64 = 0, areas: [Area], unexplained: [Area] = [], unreadable: [String],
        unreadableOmitted: Int = 0, systemProtected: [String] = [], fullDiskAccess: Bool = true,
        complete: Bool = true, rootOnly: [String] = [], sharedLinks: Int64 = 0,
        privileged: [SystemMeasurement]? = nil, privilegedBytes: Int64? = nil,
        reconciliation: Reconciliation? = nil
    ) {
        self.date = date
        self.used = used
        self.free = free
        self.measured = measured
        self.explained = explained
        self.project = project
        self.personal = personal
        self.system = system
        self.areas = areas
        self.unexplained = unexplained
        self.unreadable = unreadable
        self.unreadableOmitted = unreadableOmitted
        self.systemProtected = systemProtected
        self.fullDiskAccess = fullDiskAccess
        self.complete = complete
        self.rootOnly = rootOnly
        self.sharedLinks = sharedLinks
        self.privileged = privileged
        self.privilegedBytes = privilegedBytes
        self.reconciliation = reconciliation
    }

    /// Measured bytes no category accounts for.
    package var unexplainedBytes: Int64 { measured - explained - project - personal - system }
    package var ratio: Double { share(explained) }
    /// Share of the measured bytes that is known project work.
    package var projectRatio: Double { share(project) }
    package var personalRatio: Double { share(personal) }
    package var systemRatio: Double { share(system) }
    /// Share of the measured bytes some category accounts for.
    package var coverage: Double { share(explained + project + personal + system) }
    private func share(_ bytes: Int64) -> Double { measured > 0 ? Double(bytes) / Double(measured) : 0 }

    /// Measure the whole data volume (one file system, no symlinks), then attribute areas to rule territories and
    /// categories, and reconcile the totals with macOS's own figures. Without Full Disk Access, folders whose reading
    /// would show a privacy prompt are skipped and listed as unreadable, so a scan never prompts. When the root
    /// helper is on, its sizes of root-only areas fill in what the walk couldn't read.
    package static func measure(
        _ context: TidyContext, rules: [any TidyRule], helper: (any SystemHelping)? = SystemHelperClient.live
    ) async throws -> CoverageReport {
        try await measure(
            context, rules: rules, shared: URL(filePath: "/private/tmp"),
            fullDiskAccess: hasFullDiskAccess(home: context.home), system: nil, helper: helper,
            volumes: { await APFSUsage.current(for: $0) })
    }

    /// Unknown counts as not granted, so a walk never risks a prompt.
    package static func hasFullDiskAccess(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        DiskAccess.current(home: home) == .granted
    }

    /// Reading these asks for permission (Files and Folders, iCloud, File Provider, App Data, Contacts, Calendars,
    /// Media & Apple Music) unless the app has Full Disk Access. Mail, Messages, Safari and the like fail with EPERM
    /// without asking and stay in the walk. Photos, Music and TV libraries, wherever they are, are skipped by their
    /// extension. A process with no window can't show the request, so its open() waits on it indefinitely: the
    /// resident indexer sat in the TV folder for minutes. The TV app's cache asks for Media & Apple Music too.
    static let promptingFolders = [
        "Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage",
        "Library/Containers", "Library/Group Containers", "Library/Application Support/AddressBook",
        "Library/Calendars", "Library/Reminders", "Library/Caches/com.apple.TV", "Movies/TV", "Music/Music",
    ]
    static let promptingExtensions = [".photoslibrary", ".musiclibrary", ".tvlibrary"]

    /// The person's own folders in home. Everything inside counts as their files unless a rule or a checkout
    /// accounts for it first.
    static let personalFolders = [
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public",
        "Library/Mobile Documents", "Library/CloudStorage",
    ]
    /// Folder types that hold the person's media wherever they are in home: Photos, Music, TV, iMovie, Final Cut,
    /// Logic, GarageBand, Aperture and Lightroom libraries, and disk image bundles.
    static let personalExtensions = [
        ".photoslibrary", ".photolibrary", ".musiclibrary", ".tvlibrary", ".imovielibrary", ".fcpbundle",
        ".logicx",
        ".band", ".aplibrary", ".lrdata", ".sparsebundle",
    ]
    /// Folders right in home whose names start with these hold the person's archives and backups.
    static let personalPrefixes = ["archive", "backup"]
    /// Apps' data in home: installed apps and everything apps keep in `~/Library`.
    static let systemFolders = ["Applications", "Library"]

    static func measure(
        _ context: TidyContext, rules: [any TidyRule], shared: URL, fullDiskAccess: Bool,
        system: [String]? = [],
        helper: (any SystemHelping)? = nil, volumes: (@Sendable (URL) async -> APFSUsage?)? = nil
    ) async throws -> CoverageReport {
        let before = VolumeSpace.current(at: context.home)
        // The helper walks its areas as root while the index comes up to date.
        async let helped = measurements(from: helper)
        // The index comes up to date on its own thread while the rules name their territories.
        let scope = DiskIndexScope(
            home: context.home, temporary: context.temporary, shared: shared, fullDiskAccess: fullDiskAccess,
            system: system)
        async let opened = DiskIndex.open(scope, in: context.caches)
        let territories = rules.flatMap { rule in
            rule.territory(in: context).map { (rule: rule.id, path: StorageLocation.physical($0).path) }
        }
        var known = Set(territories.map(\.path))
        var patterns = [String: [String]]()
        // The temporary locations are catch-alls; counting them would explain everything in them by definition.
        for location in StorageLocation.locations(
            for: Set(StorageGroup.allCases).subtracting([.temporary]), home: context.home,
            temporary: context.temporary, shared: shared)
        {
            switch location.root.scope {
            case .recursive: known.insert(location.root.url.path)
            case .shallow(let names): patterns[location.root.url.path, default: []] += names
            }
        }
        guard let (index, _) = try await opened else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        let home = StorageLocation.physical(context.home).path
        // Areas reach four levels under home, down to single checkouts such as ~/Developer/Code/Repos/Y, and three
        // under the rest of the volume, such as /private/var/db/x.
        let found = CoverageCount(
            index: index, areaDepths: index.scope.roots.indices.map { [4, 1, 1][safe: $0] ?? 3 }, known: known,
            patterns: patterns, protectedRoot: StorageLocation.physical(context.temporary).path,
            personal: Set(personalFolders.map { home + "/" + $0 }),
            system: Set(systemFolders.map { home + "/" + $0 })
        ).run()
        // Rules are named only for the areas the report lists.
        func area(_ area: CoverageResult.Totals) -> Area {
            Area(
                path: area.path, bytes: area.bytes, explained: area.explained, project: area.project,
                personal: area.personal, system: area.system,
                rules: Set(
                    territories.filter { contains($0.path, area.path) || contains(area.path, $0.path) }.map(
                        \.rule)
                ).sorted())
        }
        let all = found.areas()
        let unexplained = all.filter { $0.unexplained > 0 }
            .sorted { $0.unexplained == $1.unexplained ? $0.path < $1.path : $0.unexplained > $1.unexplained }
            .prefix(20).map(area)
        // Shallowest first, so a denied ~/Library/Mail outranks one more container; nested paths fold into a kept ancestor.
        let unreadable = shallowest(found.unreadable)
        let rootOnly = shallowest(found.refused)
        let systemProtected = Array(found.systemProtected.sorted().prefix(100))

        let privileged = await helped.map(outermost)
        let privilegedBytes = privileged.map { beyond($0, index: index) }
        try Task.checkCancellation()
        let usage = await volumes?(context.home)
        let after = VolumeSpace.current(at: context.home)
        let totals = found.total
        let reconciliation = usage.flatMap { usage in
            after.map { after in
                Reconciliation(
                    usage: usage, used: after.used, purgeable: after.purgeable,
                    drift: before.map { abs($0.free - after.free) } ?? 0,
                    measured: .init(
                        explained: totals.explained, project: totals.project, personal: totals.personal,
                        system: totals.system, unexplained: totals.unexplained),
                    privileged: privilegedBytes, unreadable: rootOnly.count)
            }
        }
        return CoverageReport(
            date: context.now, used: after?.used ?? 0, free: after?.free ?? 0, measured: totals.bytes,
            explained: totals.explained, project: totals.project, personal: totals.personal,
            system: totals.system,
            areas: all.prefix(60).map(area), unexplained: Array(unexplained),
            unreadable: Array(unreadable.prefix(50)), unreadableOmitted: max(0, unreadable.count - 50),
            systemProtected: systemProtected, fullDiskAccess: fullDiskAccess, complete: !found.deep,
            rootOnly: Array(rootOnly.prefix(2_000)), sharedLinks: found.sharedLinks, privileged: privileged,
            privilegedBytes: privilegedBytes, reconciliation: reconciliation)
    }

    private static func measurements(from helper: (any SystemHelping)?) async -> [SystemMeasurement]? {
        guard let helper, helper.available else { return nil }
        return try? await helper.measure()
    }

    /// The areas no other measured area contains, so each byte is counted once.
    static func outermost(_ measurements: [SystemMeasurement]) -> [SystemMeasurement] {
        let areas = Set(measurements.map(\.area))
        return measurements.filter { $0.parent.map { !areas.contains($0) } ?? true }
    }

    /// Bytes the helper measured beyond the walk: in each area, its total less what the walk read there. Other
    /// accounts' temporary folders are wholly beyond it, and the walk's own temporary folder sits in the same parent.
    static func beyond(_ measurements: [SystemMeasurement], index: DiskIndex) -> Int64 {
        measurements.reduce(0) { total, area in
            let walked = area.area == "other-accounts-temporary" ? 0 : index.measuredBytes(under: area.path)
            return total &+ max(0, area.bytes - walked)
        }
    }

    /// Paths shallowest first, each dropped when a kept path holds it.
    private static func shallowest(_ paths: Set<String>) -> [String] {
        var kept = Set<String>()
        var result = [String]()
        let depth = { (path: String) in path.utf8.count { $0 == 47 } }
        for path in paths.sorted(by: { (depth($0), $0) < (depth($1), $1) }) {
            var ancestor = path
            var covered = false
            while !covered, ancestor.count > 1 {
                covered = kept.contains(ancestor)
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            guard !covered else { continue }
            kept.insert(path)
            result.append(path)
        }
        return result
    }

    /// The rules that look after `path`: those whose territory is `path` or lies inside it, or else those whose
    /// territory holds it most closely. A catch-all such as all of `$TMPDIR` only answers when nothing more specific
    /// does. Territory only says a rule understands the place; whether it acts also depends on its evidence, idle
    /// time, protection and liveness. Display order is kept.
    package static func rules(covering path: String, in context: TidyContext, rules: [any TidyRule])
        -> [any TidyRule]
    {
        let path = StorageLocation.physical(URL(filePath: path)).path
        let matches = rules.compactMap { rule -> (rule: any TidyRule, inside: Bool, closest: Int)? in
            let territories = rule.territory(in: context).map { StorageLocation.physical($0).path }
            if territories.contains(where: { contains(path, $0) }) { return (rule, true, 0) }
            return territories.filter { contains($0, path) }.map(\.utf8.count).max().map { (rule, false, $0) }
        }
        let specific = matches.filter(\.inside)
        guard specific.isEmpty else { return specific.map(\.rule) }
        let closest = matches.map(\.closest).max()
        return matches.filter { $0.closest == closest }.map(\.rule)
    }

    /// Component-bounded: `/a/b` contains `/a/b` and `/a/b/c`, not `/a/bc`.
    package static func contains(_ outer: String, _ inner: String) -> Bool {
        inner == outer || inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

extension DiskIndex {
    /// True when the index holds no bytes for `path`: it lies outside every root, or in or under a folder the walk
    /// never opened.
    /// Bytes the walk recorded at and under `path`, each hard-linked file once. Zero when no record is there.
    func measuredBytes(under path: String) -> Int64 {
        guard case .exact(let record) = locate(path) else { return 0 }
        let start = Int(record)
        var total: Int64 = 0
        var seen = Set<UInt64>()
        for record in records[start..<start + Int(records[start].size)] {
            total &+= record.ownedBytes &+ record.foreignBytes
            for link in links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)]
            where seen.insert(link.inode).inserted {
                total &+= link.bytes
            }
        }
        return total
    }
}

private final class AreaTally {
    var bytes: Int64 = 0
    var explained: Int64 = 0
    var project: Int64 = 0
    var personal: Int64 = 0
    var system: Int64 = 0

    func add(_ other: AreaTally) {
        bytes += other.bytes
        explained += other.explained
        project += other.project
        personal += other.personal
        system += other.system
    }

    /// Adds `bytes`, of which `covered` a rule explains; the rest goes to the first category that holds it.
    func add(
        _ bytes: Int64, covered: Int64, project inProject: Bool, personal inPersonal: Bool,
        system inSystem: Bool
    ) {
        self.bytes += bytes
        explained += covered
        let rest = bytes - covered
        if inProject {
            project += rest
        } else if inPersonal {
            personal += rest
        } else if inSystem {
            system += rest
        }
    }
}

/// Totals by area: every folder at most `depth` levels below its root, holding the bytes of its subtree
/// that no deeper area claims.
private struct CoverageResult {
    struct Totals {
        let path: String
        let bytes: Int64
        let explained: Int64
        let project: Int64
        let personal: Int64
        let system: Int64
        var unexplained: Int64 { bytes - explained - project - personal - system }

        init(_ path: String, _ tally: AreaTally) {
            self.path = path
            bytes = tally.bytes
            explained = tally.explained
            project = tally.project
            personal = tally.personal
            system = tally.system
        }
    }

    var direct: [String: AreaTally] = [:]
    var roots: [String] = []
    /// Denied folders, each cut to its root's area depth.
    var unreadable: Set<String> = []
    /// Every folder the walk couldn't open, whole.
    var refused: Set<String> = []
    /// Denied folders that macOS protects from every app, whole.
    var systemProtected: Set<String> = []
    var tally = AreaTally()
    var total: Totals { Totals("", tally) }
    /// Bytes of hard-linked files met again through another link.
    var sharedLinks: Int64 = 0
    /// Some folder was deeper than the walk follows.
    var deep = false

    /// Splits every area holding at least 1 % of the bytes into its sub-areas, largest first.
    func areas() -> [Totals] {
        var subtree = [String: AreaTally]()
        var children = [String: Set<String>]()
        func add(_ tally: AreaTally, to path: String) {
            if let found = subtree[path] {
                found.add(tally)
            } else {
                let created = AreaTally()
                created.add(tally)
                subtree[path] = created
            }
        }
        let tops = Set(roots)
        for (path, tally) in direct {
            add(tally, to: path)
            var current = path
            while !tops.contains(current) {
                guard let slash = current.lastIndex(of: "/"), slash != current.startIndex else { break }
                let parent = String(current[..<slash])
                children[parent, default: []].insert(current)
                add(tally, to: parent)
                current = parent
            }
        }
        // A split area keeps its own files as a remainder that can't split again. Every area of at least 1 % splits,
        // so the order they split in doesn't matter.
        var areas = [(path: String, tally: AreaTally, splittable: Bool)]()
        var pending = roots.map { (path: $0, tally: subtree[$0] ?? AreaTally(), splittable: true) }
        while let area = pending.popLast() {
            guard area.splittable, let below = children[area.path], area.tally.bytes * 100 >= tally.bytes else {
                areas.append(area)
                continue
            }
            pending += below.map { ($0, subtree[$0] ?? AreaTally(), true) }
            if let own = direct[area.path], own.bytes > 0 { areas.append((area.path, own, false)) }
        }
        return areas.filter { $0.tally.bytes > 0 }
            .sorted { $0.tally.bytes == $1.tally.bytes ? $0.path < $1.path : $0.tally.bytes > $1.tally.bytes }
            .map { Totals($0.path, $0.tally) }
    }
}

/// Totals by area from the disk index, as a walk of the same roots would find them: one device, no symlinks, no
/// mount points or cloud-only folders, hard links once, and in temporary roots only the person's own folders opened.
/// Other users' files directly in a temporary root count as system data.
private struct CoverageCount {
    let index: DiskIndex
    /// Levels below each root that make areas of their own.
    let areaDepths: [Int]
    let known: Set<String>
    let patterns: [String: [String]]
    /// The root where `StorageLocation.systemProtected` names are recognized, at any depth.
    let protectedRoot: String
    /// The person's own folders, and apps' folders, in home.
    let personal: Set<String>
    let system: Set<String>

    private struct Frame {
        let end: Int
        let record: Int32
        /// Empty below area depth, where paths are built only when needed.
        let path: String
        let depth: Int
        let area: Int
        let explained: Bool
        let project: Bool
        let personal: Bool
        let system: Bool
    }

    func run() -> CoverageResult {
        typealias Flag = DiskIndex.Flag
        var result = CoverageResult()
        var seen = Set<UInt64>()
        func exact(_ path: String) -> Int32? {
            if case .exact(let record) = index.locate(path) { return record }
            return nil
        }
        let knownRecords = Set(known.compactMap(exact))
        let parentRecords = Set(known.compactMap { exact(($0 as NSString).deletingLastPathComponent) })
        let personalRecords = Set(personal.compactMap(exact))
        let systemRecords = Set(system.compactMap(exact))
        let extensions = CoverageReport.personalExtensions.map { Array($0.utf8) }
        let prefixes = CoverageReport.personalPrefixes.map { Array($0.utf8) }
        // The index keeps a folder's file totals, not names, so folders where a rule names single files are listed
        // again: shallow storage locations and the folders of known paths that aren't recorded folders.
        var named = [Int32: [String]]()
        for (path, names) in patterns { if let record = exact(path) { named[record, default: []] += names } }
        for path in known where exact(path) == nil {
            if let record = exact((path as NSString).deletingLastPathComponent) {
                named[record, default: []] += []
            }
        }
        let records = index.records
        let links = index.links
        let names = index.names
        var listed = [Bool](repeating: false, count: records.count)
        for record in named.keys { listed[Int(record)] = true }
        var looked = [Bool](repeating: false, count: records.count)
        for record in parentRecords { looked[Int(record)] = true }
        let owner = geteuid()
        // Folder names are compared as bytes, lowercased, so no string is built for most folders.
        func personalName(_ record: DiskIndex.Record, top: Bool) -> Bool {
            let start = Int(record.nameStart)
            let name = names[start..<start + Int(record.nameLength)].lazy.map {
                $0 >= 65 && $0 <= 90 ? $0 + 32 : $0
            }
            if extensions.contains(where: { name.count > $0.count && name.suffix($0.count).elementsEqual($0) })
            {
                return true
            }
            return top && prefixes.contains { name.starts(with: $0) }
        }
        for (position, top) in index.rootRecords.enumerated() {
            guard let top else { continue }
            let root = index.scope.roots[position]
            let areaDepth = areaDepths[position]
            let rootDepth = root.path.utf8.count { $0 == 47 }
            let device = index.rootKeys[position]?.device ?? 0
            // Home's own folders are classified; everything else outside home and the temporary folders is system.
            let isHome = position == 0
            let systemRoot = position >= 3
            func denied(_ path: String) {
                result.refused.insert(path)
                // Kept whole: one protected folder inside a daemon's temporary folder doesn't make all of it unreadable.
                if root.path == protectedRoot,
                    StorageLocation.systemProtected.contains((path as NSString).lastPathComponent)
                {
                    result.unreadable.insert(path)
                    result.systemProtected.insert(path)
                    return
                }
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                result.unreadable.insert(parts.prefix(rootDepth + 1 + areaDepth).joined(separator: "/"))
            }
            func refused(_ record: DiskIndex.Record) -> Bool {
                Int32(record.error) == EACCES || Int32(record.error) == EPERM
            }
            let first = records[Int(top)]
            if first.has(Flag.refused) {
                if refused(first) {
                    result.unreadable.insert(root.path)
                    result.refused.insert(root.path)
                }
                continue
            }
            result.roots.append(root.path)
            var paths = [String]()
            var tallies = [AreaTally]()
            func tally(_ path: String) -> Int {
                paths.append(path)
                tallies.append(AreaTally())
                return tallies.count - 1
            }
            var stack = [Frame]()
            for position in Int(top)..<Int(top) + Int(first.size) {
                while let last = stack.last, position >= last.end { stack.removeLast() }
                let item = Int32(position)
                let record = records[position]
                let parent = stack.last
                func path() -> String {
                    guard let parent, !parent.path.isEmpty else { return index.path(item) }
                    return parent.path + "/" + index.name(item)
                }
                if parent != nil && record.flags & (Flag.unopened | Flag.refused) != 0 {
                    if record.has(Flag.failedEntry | Flag.refused) {
                        if refused(record) { denied(path()) }
                    } else if record.has(Flag.skipped) {
                        denied(path())
                    } else if record.has(Flag.deep) {
                        result.deep = true
                    } else if record.has(Flag.unwalked) {
                        // Another user's folder in a temporary root: only a privileged helper can measure it.
                        result.refused.insert(path())
                    }
                    continue
                }
                let depth = parent.map { $0.depth + 1 } ?? 0
                let full = depth <= areaDepth ? path() : ""
                let area = depth <= areaDepth ? tally(full) : parent!.area
                let explained =
                    parent.map { $0.explained || (looked[Int($0.record)] && knownRecords.contains(item)) }
                    ?? known.contains(root.path)
                var project = parent?.project ?? false
                // A walk root is never a checkout of its own: a dotfiles repository in home isn't all of home.
                if !project, depth > 0,
                    record.has(Flag.markerGit)
                        || record.flags & (Flag.markerHead | Flag.markerObjects | Flag.markerRefs)
                            == Flag.markerHead | Flag.markerObjects | Flag.markerRefs
                {
                    project = true
                }
                let personal =
                    parent?.personal == true
                    || ((isHome || systemRoot) && depth > 0
                        && (personalRecords.contains(item) || personalName(record, top: isHome && depth == 1)))
                let system = parent?.system ?? systemRoot || systemRecords.contains(item)
                var bytes: Int64 = 0
                var covered: Int64 = 0
                var foreign: Int64 = 0
                if listed[position], let names = named[item],
                    let found = list(
                        full.isEmpty ? path() : full, device: device, ownedOnly: root.ownedOnly, owner: owner,
                        explained: explained, patterns: names, seen: &seen)
                {
                    (bytes, covered, foreign) = found
                } else {
                    bytes = record.ownedBytes
                    if root.ownedOnly { foreign = record.foreignBytes } else { bytes &+= record.foreignBytes }
                    if record.linkCount > 0 {
                        for link in links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)] {
                            guard seen.insert(link.inode).inserted else {
                                result.sharedLinks &+= link.bytes
                                continue
                            }
                            if !root.ownedOnly || link.owned != 0 {
                                bytes &+= link.bytes
                            } else {
                                foreign &+= link.bytes
                            }
                        }
                    }
                    covered = explained ? bytes : 0
                }
                let tally = tallies[area]
                tally.add(bytes, covered: covered, project: project, personal: personal, system: system)
                // Other users' files in a temporary root are theirs, not the person's: system data.
                tally.add(foreign, covered: 0, project: false, personal: false, system: true)
                if record.has(Flag.unreadable) && refused(record) { denied(path()) }
                if record.size > 1 {
                    stack.append(
                        Frame(
                            end: position + Int(record.size), record: item, path: full, depth: depth,
                            area: area, explained: explained, project: project, personal: personal,
                            system: system))
                }
            }
            for (path, found) in zip(paths, tallies) {
                if let existing = result.direct[path] {
                    existing.add(found)
                } else {
                    result.direct[path] = found
                }
                result.tally.add(found)
            }
        }
        return result
    }

    /// Bytes of the regular files directly in `path`, the part a rule explains and other users' bytes in a temporary
    /// root, from a fresh listing, or nil when it can't be listed and the index's totals stand.
    private func list(
        _ path: String, device: dev_t, ownedOnly: Bool, owner: uid_t, explained: Bool, patterns: [String],
        seen: inout Set<UInt64>
    ) -> (Int64, Int64, Int64)? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes: Int64 = 0
        var covered: Int64 = 0
        var foreign: Int64 = 0
        var linked = Set<UInt64>()
        let failure = DirectoryReader().read(fd) { entry in
            guard let name = entry.name, entry.error == 0, entry.type == S_IFREG, !entry.isDataless else {
                return
            }
            let info = entry.info
            guard info.st_dev == device else { return }
            if info.st_nlink > 1 && (seen.contains(info.st_ino) || !linked.insert(info.st_ino).inserted) {
                return
            }
            let size = Int64(info.st_blocks) * 512
            guard !ownedOnly || info.st_uid == owner else {
                foreign += size
                return
            }
            bytes += size
            if explained || patterns.contains(where: { fnmatch($0, name, 0) == 0 })
                || known.contains(path + "/" + name)
            {
                covered += size
            }
        }
        guard failure == 0 else { return nil }
        seen.formUnion(linked)
        return (bytes, covered, foreign)
    }
}
