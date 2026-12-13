import Foundation

/// Names the app, the root helper and the Endpoint Security extension agree on.
package enum SystemNames {
    package static let team = "95MRXX25LF"
    package static let releaseApp = "dev.mutx.desktop"
    package static let debugApp = "dev.mutx.desktop.debug"
    /// The daemon's plist in `Contents/Library/LaunchDaemons`. Debug builds use the same file with other labels.
    package static let helperPlist = "dev.mutx.desktop.helper.plist"

    /// The app this build of the helper serves. Debug builds of the helper serve only the debug app.
    package static var app: String {
        #if DEBUG
            debugApp
        #else
            releaseApp
        #endif
    }
    /// The helper's launchd label and Mach service for `app`.
    package static func helper(of app: String) -> String { app + ".helper" }
    /// The system extension's bundle id for `app`. macOS requires it to start with the app's.
    package static func endpoint(of app: String) -> String { app + ".endpoint" }

    /// What a client must be: the shipping app signed with Developer ID by MUTX's team. Debug builds accept the
    /// ad hoc signed debug app, which anyone could imitate, so they exist only for development.
    package static func clientRequirement(app: String = app, debug: Bool = isDebug) -> String {
        debug ? "identifier \"\(app)\"" : signed(app)
    }

    /// What the app requires of the helper it talks to, so a look-alike service can't answer in its place.
    package static func helperRequirement(app: String, debug: Bool = isDebug) -> String {
        debug ? "identifier \"\(helper(of: app))\"" : signed(helper(of: app))
    }

    private static func signed(_ identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }

    package static var isDebug: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }
}

/// The helper's whole XPC surface. Payloads are JSON so the Objective-C interface stays this small; the helper
/// decodes and re-checks every one. There is no call that runs a command or deletes a path the client names.
@objc package protocol SystemHelperXPC {
    /// `SystemHelperVersion.current`, so an app and a helper from different builds refuse each other.
    func version(reply: @escaping @Sendable (Int) -> Void)
    /// `[SystemMeasurement]`: sizes of root-only areas, never their contents.
    func measure(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// `[SystemCandidate]`: root-owned items that pass every allowlist check right now.
    func candidates(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// `SystemHoldRequest` in, `SystemHeldItem` out. Moves one allowlisted item into the holding folder.
    func hold(_ request: Data, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Puts a held item back, by the id the helper recorded when it held it.
    func restore(_ id: String, reply: @escaping @Sendable (String?) -> Void)
    /// Deletes a held item once it has been held for at least `graceHours` (and never less than a day).
    func purge(_ id: String, graceHours: Int, reply: @escaping @Sendable (String?) -> Void)
    /// `[SystemHeldItem]` currently in the holding folder.
    func held(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Runs `/usr/sbin/purge` so a benchmark can start with a cold page cache. At most once every five seconds.
    func purgePageCache(reply: @escaping @Sendable (String?) -> Void)
}

package enum SystemHelperVersion {
    package static let current = 1
}

/// Why the helper refused. Nothing was changed.
package struct SystemRefusal: LocalizedError, Sendable, Equatable {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

/// The size of one root-only area.
package struct SystemMeasurement: Codable, Sendable, Hashable {
    package let area: String
    package let title: String
    package let path: String
    /// Allocated bytes, hard links counted once.
    package let bytes: Int64
    /// False when part of the area couldn't be read or the walk ran out of time.
    package let complete: Bool
    /// The area that contains this one, so totals aren't counted twice.
    package let parent: String?
    /// Folders behind a total, such as other users' temporary folders. Nil when not meaningful.
    package let count: Int?

    package init(
        area: String, title: String, path: String, bytes: Int64, complete: Bool, parent: String? = nil,
        count: Int? = nil
    ) {
        self.area = area
        self.title = title
        self.path = path
        self.bytes = bytes
        self.complete = complete
        self.parent = parent
        self.count = count
    }
}

/// A root-owned item that qualifies for one allowlisted cleanup.
package struct SystemCandidate: Codable, Sendable, Hashable {
    package let cleanup: SystemCleanup
    package let path: String
    package let bytes: Int64
    package let newest: Date
    /// "dev:ino:mtime_ns:ctime_ns", the same form as MUTX's other findings.
    package let fingerprint: String
    /// One sentence of evidence.
    package let detail: String

    package init(
        cleanup: SystemCleanup, path: String, bytes: Int64, newest: Date, fingerprint: String, detail: String
    ) {
        self.cleanup = cleanup
        self.path = path
        self.bytes = bytes
        self.newest = newest
        self.fingerprint = fingerprint
        self.detail = detail
    }
}

/// What the app asks the helper to hold. Ids are UUIDs from the app's journal, so Undo can name the item later.
package struct SystemHoldRequest: Codable, Sendable, Hashable {
    package let id: String
    package let run: String
    package let cleanup: SystemCleanup
    package let path: String
    package let fingerprint: String
    /// The rule's idle time after policy. The helper never uses less than the cleanup's own minimum.
    package let hours: Int

    package init(id: String, run: String, cleanup: SystemCleanup, path: String, fingerprint: String, hours: Int)
    {
        self.id = id
        self.run = run
        self.cleanup = cleanup
        self.path = path
        self.fingerprint = fingerprint
        self.hours = hours
    }
}

/// One item in the holding folder, as the helper's own manifest records it.
package struct SystemHeldItem: Codable, Sendable, Hashable {
    package enum State: String, Codable, Sendable {
        /// Written before the move, so a crash leaves a record of where the item went.
        case holding
        case held, restored, purged, failed
    }
    package let id: String
    package let run: String
    package let cleanup: SystemCleanup
    package let original: String
    package let held: String
    package let bytes: Int64
    package let date: Date
    package var state: State
    package let device: Int64
    package let inode: UInt64
    package let parentDevice: Int64
    package let parentInode: UInt64

    package init(
        id: String, run: String, cleanup: SystemCleanup, original: String, held: String, bytes: Int64,
        date: Date,
        state: State, device: Int64, inode: UInt64, parentDevice: Int64, parentInode: UInt64
    ) {
        self.id = id
        self.run = run
        self.cleanup = cleanup
        self.original = original
        self.held = held
        self.bytes = bytes
        self.date = date
        self.state = state
        self.device = device
        self.inode = inode
        self.parentDevice = parentDevice
        self.parentInode = parentInode
    }
}
