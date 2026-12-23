import Darwin
import Foundation
import Testing

@testable import MUTXSystem

/// The root helper's decisions, run as the test user against temporary folders that stand in for /Applications,
/// /Library and /Users. The helper's owner check expects the test user here instead of root.
@Suite(.attended) struct SystemHelperTests {
    final class Fixture: Sendable {
        let root: String
        let roots: SystemRoots
        static let host = "26B131"

        init() throws {
            let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(path) }
            root = String(cString: path) + "/system-" + UUID().uuidString
            var roots = SystemRoots()
            roots.applications = root + "/Applications"
            roots.caches = root + "/Library/Caches"
            roots.simulatorCaches = root + "/Library/Developer/CoreSimulator/Caches/dyld"
            roots.runtimes = root + "/Library/Developer/CoreSimulator/Profiles/Runtimes"
            roots.users = root + "/Users"
            roots.held = root + "/Library/Application Support/MUTX/Held"
            roots.selections = [root + "/select/developer_dir"]
            roots.temporaryFolders = root + "/folders"
            roots.areas = []
            roots.owner = getuid()
            roots.hostBuild = Self.host
            roots.system = [27, 2]
            self.roots = roots
            for folder in [
                roots.applications, roots.caches, roots.simulatorCaches, roots.runtimes, roots.users,
                root + "/select",
            ] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        @discardableResult
        func file(_ path: String, bytes: Int = 4096) throws -> String {
            let full = path.hasPrefix("/") ? path : root + "/" + path
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 7, count: bytes).write(to: URL(filePath: full))
            return full
        }

        func plist(_ path: String, _ values: [String: Any]) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            try file(path, bytes: 0)
            try data.write(to: URL(filePath: path.hasPrefix("/") ? path : root + "/" + path))
        }

        func xcode(_ name: String, version: String) throws {
            try plist("Applications/\(name)/Contents/version.plist", ["CFBundleShortVersionString": version])
        }

        /// Everything here is fresh, so idle checks look from 40 days ahead.
        func gate(days: Double = 40) -> SystemGate {
            SystemGate(roots: roots, now: Date().addingTimeInterval(days * 86400))
        }

        func service(administrator: Bool = true, days: Double = 40) -> SystemHelperService {
            let service = SystemHelperService(roots: roots, client: getuid(), administrator: administrator)
            service.census = { SystemCensus(paths: [], complete: true) }
            service.clock = { Date().addingTimeInterval(days * 86400) }
            return service
        }
    }

    static let idle = SystemCensus(paths: [], complete: true)

    // MARK: Names and evidence

    @Test func installerNamesMapToReleasesAndOnlyOlderOnesQualify() {
        #expect(SystemGate.installerRelease("Install macOS Sonoma.app") == "Sonoma")
        #expect(SystemGate.installerRelease("Install OS X El Capitan.app") == "El Capitan")
        #expect(SystemGate.installerRelease("Install macOS Sequoia beta.app") == "Sequoia")
        #expect(SystemGate.installerRelease("Install Xcode.app") == nil)
        #expect(SystemGate.installerRelease("Install macOS Sonoma.app.zip") == nil)
        #expect(SystemGate.older([10, 15], than: [11]))
        #expect(SystemGate.older([26], than: [27]))
        #expect(!SystemGate.older([27], than: [27]))
        #expect(SystemGate.numbers("15.4 15F31d") == [15, 4])
    }

    @Test func requirementsPinTheAppAndTeamExceptInDebug() {
        let release = SystemNames.clientRequirement(app: "dev.mutx.desktop", debug: false)
        #expect(release.contains("anchor apple generic"))
        #expect(release.contains("identifier \"dev.mutx.desktop\""))
        #expect(release.contains("certificate leaf[subject.OU] = \"95MRXX25LF\""))
        #expect(
            SystemNames.clientRequirement(app: "dev.mutx.desktop.debug", debug: true)
                == "identifier \"dev.mutx.desktop.debug\"")
        #expect(
            SystemNames.helperRequirement(app: "dev.mutx.desktop", debug: false)
                .contains("identifier \"dev.mutx.desktop.helper\""))
        #expect(SystemNames.helper(of: "dev.mutx.desktop.debug") == "dev.mutx.desktop.debug.helper")
        #expect(SystemNames.endpoint(of: "dev.mutx.desktop") == "dev.mutx.desktop.endpoint")
    }

    @Test func theDaemonPlistIsWhereSMAppServiceLooksAndNamesTheHelper() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(
            contentsOf: repository.appending(path: "Resources/LaunchDaemons/\(SystemNames.helperPlist)"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let label = SystemNames.helper(of: SystemNames.releaseApp)
        #expect(plist["Label"] as? String == label)
        #expect(plist["BundleProgram"] as? String == "Contents/MacOS/MUTXHelper")
        #expect(plist["MachServices"] as? [String: Bool] == [label: true])
        #expect(plist["AssociatedBundleIdentifiers"] as? [String] == [SystemNames.releaseApp])
        #expect(plist["RunAtLoad"] == nil && plist["KeepAlive"] == nil && plist["ProgramArguments"] == nil)
    }

    // MARK: Candidates

    @Test func candidatesFollowEachCleanupsOwnEvidence() throws {
        let f = try Fixture()
        try f.file("Applications/Install macOS Sonoma.app/Contents/SharedSupport/a", bytes: 50_000)
        try f.file("Applications/Install macOS Tahoe.app/Contents/b")
        try f.file("Applications/Install macOS Unnamed.app/Contents/c")
        try f.xcode("Xcode.app", version: "26.1")
        try f.xcode("Xcode-15.4.app", version: "15.4")
        try f.xcode("Xcode-beta.app", version: "27.0")
        try FileManager.default.createSymbolicLink(
            atPath: f.roots.selections[0],
            withDestinationPath: f.roots.applications + "/Xcode.app/Contents/Developer")
        try f.file("Library/Developer/CoreSimulator/Caches/dyld/25A354/runtime/cache")
        try f.file("Library/Developer/CoreSimulator/Caches/dyld/\(Fixture.host)/runtime/cache")
        let used = "com.apple.CoreSimulator.SimRuntime.iOS-17-0"
        try f.plist(
            "Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 17.simruntime/Contents/Info.plist",
            [
                "CFBundleIdentifier": used
            ])
        try f.plist(
            "Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 16.simruntime/Contents/Info.plist",
            [
                "CFBundleIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-16-0"
            ])
        try f.plist(
            "Users/alice/Library/Developer/CoreSimulator/Devices/\(UUID().uuidString)/device.plist",
            [
                "runtime": used
            ])
        try f.file("Library/Caches/org.example.cache/blob")
        try f.file("Library/Caches/com.apple.something/blob")
        try f.file("Library/Caches/kept/.mutx-keep")
        try f.file("Library/Caches/loose-file")

        let found = f.gate().candidates(census: Self.idle, deadline: .distantFuture)
        let names = Set(found.map { "\($0.cleanup.rawValue):\(($0.path as NSString).lastPathComponent)" })
        #expect(
            names == [
                "installer:Install macOS Sonoma.app", "installer:Install macOS Tahoe.app",
                "xcode:Xcode-15.4.app", "simulatorCache:25A354", "simulatorRuntime:iOS 16.simruntime",
                "libraryCache:org.example.cache", "libraryCache:loose-file",
            ])
        let sonoma = try #require(found.first { $0.path.hasSuffix("Sonoma.app") })
        #expect(sonoma.bytes >= 50_000 && sonoma.detail.contains("macOS Sonoma"))
        let xcode = try #require(found.first { $0.cleanup == .xcode })
        #expect(xcode.detail.contains("Xcode 15.4") && xcode.detail.contains("26.1"))

        // Nothing qualifies while it is fresh, or while any process holds it.
        #expect(f.gate(days: 0).candidates(census: Self.idle, deadline: .distantFuture).isEmpty)
        let held = SystemCensus(paths: [f.roots.caches + "/org.example.cache/blob"], complete: true)
        #expect(
            !f.gate().candidates(census: held, deadline: .distantFuture).map(\.path).contains {
                $0.hasSuffix("org.example.cache")
            })
        let unknown = SystemCensus(paths: [], complete: false)
        #expect(f.gate().candidates(census: unknown, deadline: .distantFuture).isEmpty)
    }

    @Test func checksRefuseLinksStrangersOtherFoldersAndUnreadableDevices() throws {
        let f = try Fixture()
        let target = try f.file("elsewhere/precious")
        let link = f.roots.caches + "/link"
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: (target as NSString).deletingLastPathComponent)
        func refusal(_ cleanup: SystemCleanup, _ path: String, gate: SystemGate? = nil) -> String? {
            do {
                _ = try (gate ?? f.gate()).check(
                    cleanup, path: path, hours: 0, census: Self.idle, deadline: .distantFuture)
                return nil
            } catch { return error.localizedDescription }
        }
        #expect(refusal(.libraryCache, link) == "It’s a symbolic link.")
        #expect(refusal(.libraryCache, f.roots.caches + "/../elsewhere") != nil)
        #expect(refusal(.libraryCache, f.root + "/elsewhere") != nil)
        #expect(refusal(.libraryCache, f.roots.caches + "/x/") != nil)
        #expect(refusal(.installer, f.roots.caches + "/Install macOS Sonoma.app") != nil)

        try f.file("Library/Caches/org.example/blob")
        var stranger = f.roots
        stranger.owner = getuid() + 1
        #expect(
            refusal(
                .libraryCache, f.roots.caches + "/org.example",
                gate: SystemGate(roots: stranger, now: .distantFuture)) != nil)
        #expect(refusal(.libraryCache, f.roots.caches + "/org.example") == nil)
        // The folder's own path may not run through a link either.
        try FileManager.default.createSymbolicLink(
            atPath: f.root + "/alias", withDestinationPath: f.roots.caches)
        var aliased = f.roots
        aliased.caches = f.root + "/alias"
        #expect(
            refusal(
                .libraryCache, aliased.caches + "/org.example",
                gate: SystemGate(roots: aliased, now: .distantFuture))
                == "Its path contains a symbolic link.")
        // Files are allowed only in /Library/Caches.
        try f.file("Library/Developer/CoreSimulator/Caches/dyld/25A354")
        #expect(refusal(.simulatorCache, f.roots.simulatorCaches + "/25A354") == "It isn’t a folder.")

        // A device set that exists but can't be read keeps every runtime.
        try f.plist(
            "Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 16.simruntime/Contents/Info.plist",
            [
                "CFBundleIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-16-0"
            ])
        let devices = try f.file(
            "Users/bob/Library/Developer/CoreSimulator/Devices/\(UUID().uuidString)/device.plist")
        try Data("not a plist".utf8).write(to: URL(filePath: devices))
        #expect(refusal(.simulatorRuntime, f.roots.runtimes + "/iOS 16.simruntime") != nil)
    }

    // MARK: Holding, Undo and purge

    @Test func heldItemsGoBackOnlyToTheirOwnPlaceAndPurgeOnlyAfterTheGrace() throws {
        let f = try Fixture()
        try f.file("Library/Caches/org.example/blob", bytes: 8192)
        let path = f.roots.caches + "/org.example"
        let service = f.service()
        let fingerprint = try #require(
            f.gate().candidates(census: Self.idle, deadline: .distantFuture).first { $0.path == path }?
                .fingerprint)
        let run = UUID().uuidString.lowercased()
        let id = UUID().uuidString.lowercased()

        let held = try Self.hold(
            service,
            SystemHoldRequest(
                id: id, run: run, cleanup: .libraryCache, path: path, fingerprint: fingerprint, hours: 720))
        #expect(held.state == .held && held.original == path && held.bytes >= 8192)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(FileManager.default.fileExists(atPath: held.held + "/blob"))
        var info = stat()
        #expect(lstat(f.roots.held, &info) == 0 && info.st_mode & 0o077 == 0)
        #expect(service.store.held().map(\.id) == [id])

        // The same id can't be used twice.
        #expect(throws: SystemRefusal.self) {
            _ = try Self.hold(
                service,
                SystemHoldRequest(
                    id: id, run: run, cleanup: .libraryCache, path: path, fingerprint: fingerprint, hours: 720))
        }

        // Undo never replaces something new at the original place.
        try f.file("Library/Caches/org.example/new")
        #expect(throws: SystemRefusal.self) { try Self.done { service.restore(id, reply: $0) } }
        try FileManager.default.removeItem(atPath: path)
        try Self.done { service.restore(id, reply: $0) }
        #expect(FileManager.default.fileExists(atPath: path + "/blob"))
        #expect(service.store.items()[id]?.state == .restored && service.store.held().isEmpty)

        // Hold again, then purge: refused within a day whatever the client asks, done after the grace.
        let again = UUID().uuidString.lowercased()
        let fresh = try #require(
            f.gate().candidates(census: Self.idle, deadline: .distantFuture).first { $0.path == path }?
                .fingerprint)
        let second = try Self.hold(
            service,
            SystemHoldRequest(
                id: again, run: run, cleanup: .libraryCache, path: path, fingerprint: fresh, hours: 720))
        let store = service.store
        #expect(throws: SystemRefusal.self) {
            _ = try store.purge(again, graceHours: 0, now: second.date.addingTimeInterval(3600))
        }
        let purged = try store.purge(again, graceHours: 1, now: second.date.addingTimeInterval(25 * 3600))
        #expect(purged.state == .purged && !FileManager.default.fileExists(atPath: second.held))
        #expect(throws: SystemRefusal.self) { try Self.done { service.restore(again, reply: $0) } }
    }

    @Test func undoRefusesWhenTheOriginalFolderWasReplaced() throws {
        let f = try Fixture()
        try f.file("Library/Caches/org.example/blob")
        let path = f.roots.caches + "/org.example"
        let service = f.service()
        let fingerprint = try #require(
            f.gate().candidates(census: Self.idle, deadline: .distantFuture).first?.fingerprint)
        let id = UUID().uuidString
        _ = try Self.hold(
            service,
            SystemHoldRequest(
                id: id, run: UUID().uuidString, cleanup: .libraryCache, path: path, fingerprint: fingerprint,
                hours: 0))
        try FileManager.default.moveItem(atPath: f.roots.caches, toPath: f.root + "/old-caches")
        try FileManager.default.createDirectory(atPath: f.roots.caches, withIntermediateDirectories: true)
        #expect(throws: SystemRefusal.self) { try Self.done { service.restore(id, reply: $0) } }
        #expect(service.store.held().count == 1)
    }

    @Test func theServiceTrustsNothingTheClientSays() throws {
        let f = try Fixture()
        try f.file("Library/Caches/org.example/blob")
        let path = f.roots.caches + "/org.example"
        let fingerprint = try #require(
            f.gate().candidates(census: Self.idle, deadline: .distantFuture).first?.fingerprint)
        func request(_ fingerprint: String, id: String = UUID().uuidString, path: String = path)
            -> SystemHoldRequest
        {
            SystemHoldRequest(
                id: id, run: UUID().uuidString, cleanup: .libraryCache, path: path, fingerprint: fingerprint,
                hours: 0)
        }
        // Not an administrator.
        #expect(throws: SystemRefusal.self) {
            _ = try Self.hold(f.service(administrator: false), request(fingerprint))
        }
        #expect(throws: SystemRefusal.self) {
            try Self.done { f.service(administrator: false).purgePageCache(reply: $0) }
        }
        // A changed identity, an id that isn't a UUID, a path outside the cleanup's folder, garbage.
        #expect(throws: SystemRefusal.self) { _ = try Self.hold(f.service(), request("1:2:3:4")) }
        #expect(throws: SystemRefusal.self) {
            _ = try Self.hold(f.service(), request(fingerprint, id: "../../etc"))
        }
        #expect(throws: SystemRefusal.self) {
            _ = try Self.hold(f.service(), request(fingerprint, path: f.root + "/Library/org.example"))
        }
        // Too recent: the client's idle hours never go below the cleanup's month.
        #expect(throws: SystemRefusal.self) { _ = try Self.hold(f.service(days: 2), request(fingerprint)) }
        let service = f.service()
        let reply = Reply()
        service.hold(Data("{}".utf8)) { reply.set($0, $1) }
        #expect(reply.problem != nil && reply.data == nil)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func pageCachePurgeIsRateLimited() throws {
        let f = try Fixture()
        let service = f.service()
        let count = Counter()
        service.purger = {
            count.add()
            return 0
        }
        try Self.done { service.purgePageCache(reply: $0) }
        #expect(throws: SystemRefusal.self) { try Self.done { service.purgePageCache(reply: $0) } }
        #expect(count.value == 1)
    }

    // MARK: Measuring and the census

    @Test func measuringReportsSizesOnlyAndCountsHardLinksOnce() throws {
        let f = try Fixture()
        let blob = try f.file("area/blob", bytes: 64 * 1024)
        try FileManager.default.linkItem(atPath: blob, toPath: f.root + "/area/link")
        try FileManager.default.createSymbolicLink(
            atPath: f.root + "/area/out", withDestinationPath: f.root + "/big")
        try f.file("big/huge", bytes: 1 << 20)
        try f.file("folders/zz/someone/T/scratch", bytes: 16 * 1024)
        try f.file("Applications/Install macOS Sonoma.app/Contents/x", bytes: 4096)
        var roots = f.roots
        roots.areas = [SystemArea(id: "area", title: "Area", path: f.root + "/area")]
        // Every folder here is the test user's, so measuring for another user counts them as other accounts.
        let results = roots.measure(client: getuid() + 1)
        let area = try #require(results.first { $0.area == "area" })
        let single = SystemTree.measure(blob).bytes
        #expect(area.complete && area.bytes >= single && area.bytes < single + 8192)
        #expect(results.contains { $0.area == "installer" && $0.title == "Install macOS Sonoma" })
        let others = try #require(results.first { $0.area == "other-accounts-temporary" })
        #expect(others.count == 1 && others.bytes >= 16 * 1024)
        #expect(roots.measure(client: getuid()).first { $0.area == "other-accounts-temporary" }?.count == 0)

        let kept = try f.file("kept/UNREAD-notes/a")
        #expect(SystemTree.measure(f.root + "/kept").kept && !SystemTree.measure(kept).kept)
    }

    @Test func theCensusSeesOpenFilesAndFailsClosed() throws {
        let f = try Fixture()
        let path = try f.file("Library/Caches/open/file")
        let fd = open(path, O_RDONLY)
        defer { close(fd) }
        let census = SystemCensus.capture(pids: [getpid()])
        #expect(census.complete)
        #expect(census.holds(f.roots.caches + "/open"))
        #expect(census.holds(f.roots.caches.uppercased() + "/OPEN"))
        #expect(!census.holds(f.roots.caches + "/op"))
        #expect(
            SystemCensus(paths: ["/System/Volumes/Data/Applications/X.app/a"], complete: true).holds(
                "/Applications/X.app"))
        #expect(SystemCensus(paths: [], complete: false).holds("/anything"))
    }

    // MARK: Helpers

    final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (Data?, String?) = (nil, nil)
        func set(_ data: Data?, _ problem: String?) { lock.withLock { stored = (data, problem) } }
        var data: Data? { lock.withLock { stored.0 } }
        var problem: String? { lock.withLock { stored.1 } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    static func hold(_ service: SystemHelperService, _ request: SystemHoldRequest) throws -> SystemHeldItem {
        let reply = Reply()
        service.hold(try JSONEncoder().encode(request)) { reply.set($0, $1) }
        guard let data = reply.data else { throw SystemRefusal(reply.problem ?? "No reply.") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SystemHeldItem.self, from: data)
    }

    static func done(_ call: (@escaping @Sendable (String?) -> Void) -> Void) throws {
        let reply = Reply()
        call { reply.set(nil, $0) }
        if let problem = reply.problem { throw SystemRefusal(problem) }
    }
}
