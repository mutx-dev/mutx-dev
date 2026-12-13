import Foundation
import Security

/// Requests to the resident indexer for what shared memory doesn't hold. Payloads are property lists.
@objc package protocol ResidentRequests {
    /// The writer's state as a JSON object.
    func status(reply: @escaping (Data) -> Void)
    /// A coverage report from the warm index and rule territories (`ResidentCoverage`), or why not.
    func coverage(reply: @escaping (Data?, String?) -> Void)
    /// The latest process census (`ResidentCensus`), at most a minute old.
    func census(reply: @escaping (Data?) -> Void)
    /// Saves the index now.
    func checkpoint(reply: @escaping (Bool) -> Void)
    /// Waits until every change made before the call is published; replies with that generation, 0 on timeout.
    func synchronize(reply: @escaping (UInt64) -> Void)
}

/// The Mach service the resident LaunchAgent declares: the bundle identifier plus `.resident`.
package enum ResidentService {
    package static var name: String { (Bundle.main.bundleIdentifier ?? "dev.mutx.desktop.debug") + ".resident" }

    /// Only the same app may connect: its bundle identifier, and in a Developer ID build its team. An ad hoc
    /// development build has no team to pin, so it is pinned to the identifier alone.
    package static var requirement: String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let info = information as? [String: Any],
            let identifier = info[kSecCodeInfoIdentifier as String] as? String
        else { return nil }
        if let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
            return
                "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        return "identifier \"\(identifier)\""
    }
}

/// The resident's side: accepts connections from the same app and answers with the handlers it was given.
package final class ResidentListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    package struct Handlers: Sendable {
        package var status: @Sendable () -> [String: Any]
        package var coverage: @Sendable () async -> Result<CoverageReport, any Error>
        package var census: @Sendable () async -> Liveness?
        package var checkpoint: @Sendable () -> Bool
        package var synchronize: @Sendable () -> UInt64?

        package init(
            status: @escaping @Sendable () -> [String: Any],
            coverage: @escaping @Sendable () async -> Result<CoverageReport, any Error>,
            census: @escaping @Sendable () async -> Liveness?, checkpoint: @escaping @Sendable () -> Bool,
            synchronize: @escaping @Sendable () -> UInt64?
        ) {
            self.status = status
            self.coverage = coverage
            self.census = census
            self.checkpoint = checkpoint
            self.synchronize = synchronize
        }
    }

    private let listener: NSXPCListener
    private let handlers: Handlers

    package init(name: String = ResidentService.name, handlers: Handlers) {
        listener = NSXPCListener(machServiceName: name)
        self.handlers = handlers
        super.init()
        if let requirement = ResidentService.requirement {
            listener.setConnectionCodeSigningRequirement(requirement)
        }
        listener.delegate = self
    }

    package func resume() { listener.resume() }
    package func invalidate() { listener.invalidate() }

    package func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
        -> Bool
    {
        connection.exportedInterface = NSXPCInterface(with: ResidentRequests.self)
        connection.exportedObject = Exported(handlers)
        connection.resume()
        return true
    }

    private final class Exported: NSObject, ResidentRequests, @unchecked Sendable {
        let handlers: Handlers

        init(_ handlers: Handlers) { self.handlers = handlers }

        func status(reply: @escaping (Data) -> Void) {
            reply(
                (try? JSONSerialization.data(withJSONObject: handlers.status(), options: [.sortedKeys]))
                    ?? Data())
        }

        func coverage(reply: @escaping (Data?, String?) -> Void) {
            let handlers = handlers
            nonisolated(unsafe) let reply = reply
            Task.detached(priority: .utility) {
                switch await handlers.coverage() {
                case .success(let report): reply(try? ResidentCoverage(report).encoded(), nil)
                case .failure(let error): reply(nil, error.localizedDescription)
                }
            }
        }

        func census(reply: @escaping (Data?) -> Void) {
            let handlers = handlers
            nonisolated(unsafe) let reply = reply
            Task.detached(priority: .utility) {
                reply(await handlers.census().flatMap { try? ResidentCensus($0).encoded() })
            }
        }

        func checkpoint(reply: @escaping (Bool) -> Void) { reply(handlers.checkpoint()) }

        func synchronize(reply: @escaping (UInt64) -> Void) { reply(handlers.synchronize() ?? 0) }
    }
}

/// The client's side. Every call gives up after its timeout and returns nil, and then the caller does the work
/// itself as it did before there was a resident indexer.
package enum ResidentClient {
    /// Whether a resident indexer publishes in `directory`. Checked before connecting, so a Mac without one never
    /// waits on launchd.
    package static func running(in directory: URL) -> Bool {
        SharedPointer.read(directory.appending(path: SharedIndex.pointerName))?.alive == true
    }

    private static func call<T: Sendable>(
        timeout: TimeInterval, _ body: @escaping (ResidentRequests, @escaping @Sendable (T?) -> Void) -> Void
    ) async -> T? {
        let connection = NSXPCConnection(machServiceName: ResidentService.name, options: [])
        connection.remoteObjectInterface = NSXPCInterface(with: ResidentRequests.self)
        if let requirement = ResidentService.requirement { connection.setCodeSigningRequirement(requirement) }
        connection.resume()
        defer { connection.invalidate() }
        let once = Once<T?>()
        return await withCheckedContinuation { continuation in
            once.set { continuation.resume(returning: $0) }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in once.finish(nil) }
            guard let requests = proxy as? ResidentRequests else {
                once.finish(nil)
                return
            }
            body(requests) { once.finish($0) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { once.finish(nil) }
        }
    }

    package static func coverage(timeout: TimeInterval = 60) async -> CoverageReport? {
        let data: Data? = await call(timeout: timeout) { requests, done in
            requests.coverage { data, _ in done(data) }
        }
        return data.flatMap { try? ResidentCoverage.decoded($0).report }
    }

    package static func census(timeout: TimeInterval = 5) async -> Liveness? {
        let data: Data? = await call(timeout: timeout) { requests, done in requests.census { done($0) } }
        return data.flatMap { try? ResidentCensus.decoded($0).liveness }
    }

    package static func checkpoint(timeout: TimeInterval = 30) async -> Bool {
        await call(timeout: timeout) { requests, done in requests.checkpoint { done($0) } } ?? false
    }

    package static func synchronize(timeout: TimeInterval = 15) async -> UInt64? {
        let generation: UInt64? = await call(timeout: timeout) { requests, done in
            requests.synchronize { done($0) }
        }
        return generation.flatMap { $0 > 0 ? $0 : nil }
    }

    package static func status(timeout: TimeInterval = 5) async -> [String: Any]? {
        let data: Data? = await call(timeout: timeout) { requests, done in requests.status { done($0) } }
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

/// Resumes a continuation exactly once, whichever of reply, error and timeout comes first.
private final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var resume: ((T) -> Void)?

    func set(_ resume: @escaping (T) -> Void) { lock.withLock { self.resume = resume } }

    func finish(_ value: T) {
        let resume = lock.withLock { () -> ((T) -> Void)? in
            defer { self.resume = nil }
            return self.resume
        }
        resume?(value)
    }
}

/// A coverage report as it crosses to another process.
struct ResidentCoverage: Codable {
    struct Area: Codable {
        let path: String
        let bytes: Int64
        let explained: Int64
        let project: Int64
        let rules: [String]
    }

    let date: Date
    let used: Int64
    let free: Int64
    let measured: Int64
    let explained: Int64
    let project: Int64
    let areas: [Area]
    let unexplained: [Area]
    let unreadable: [String]
    let unreadableOmitted: Int
    let systemProtected: [String]
    let fullDiskAccess: Bool
    let complete: Bool

    init(_ report: CoverageReport) {
        func area(_ area: CoverageReport.Area) -> Area {
            Area(
                path: area.path, bytes: area.bytes, explained: area.explained, project: area.project,
                rules: area.rules)
        }
        date = report.date
        used = report.used
        free = report.free
        measured = report.measured
        explained = report.explained
        project = report.project
        areas = report.areas.map(area)
        unexplained = report.unexplained.map(area)
        unreadable = report.unreadable
        unreadableOmitted = report.unreadableOmitted
        systemProtected = report.systemProtected
        fullDiskAccess = report.fullDiskAccess
        complete = report.complete
    }

    var report: CoverageReport {
        func area(_ area: Area) -> CoverageReport.Area {
            CoverageReport.Area(
                path: area.path, bytes: area.bytes, explained: area.explained, project: area.project,
                rules: area.rules)
        }
        return CoverageReport(
            date: date, used: used, free: free, measured: measured, explained: explained, project: project,
            areas: areas.map(area), unexplained: unexplained.map(area), unreadable: unreadable,
            unreadableOmitted: unreadableOmitted, systemProtected: systemProtected,
            fullDiskAccess: fullDiskAccess,
            complete: complete)
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decoded(_ data: Data) throws -> Self { try PropertyListDecoder().decode(Self.self, from: data) }
}

/// A process census as it crosses to another process. Paths and process names, as `Liveness` holds them.
struct ResidentCensus: Codable {
    struct Holder: Codable {
        let pid: Int32
        let name: String
        let path: String
    }

    let captured: Date
    let holders: [Holder]
    let programs: [String]
    let complete: Bool
    let bollard: Bool
    let bollardProblem: String?
    let hidden: Int

    init(_ liveness: Liveness, captured: Date = Date()) {
        self.captured = captured
        holders = liveness.holders.map { Holder(pid: $0.pid, name: $0.name, path: $0.path) }
        programs = liveness.programs.sorted()
        complete = liveness.summary.complete
        bollard = liveness.summary.bollard
        bollardProblem = liveness.summary.bollardProblem
        hidden = liveness.summary.hidden
    }

    var liveness: Liveness {
        Liveness(
            holders: holders.map { Liveness.Holder(pid: $0.pid, name: $0.name, path: $0.path) },
            programs: Set(programs), complete: complete, bollard: bollard, bollardProblem: bollardProblem,
            hidden: hidden)
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decoded(_ data: Data) throws -> Self { try PropertyListDecoder().decode(Self.self, from: data) }
}
