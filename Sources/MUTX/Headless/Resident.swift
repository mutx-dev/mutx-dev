import Darwin
import Foundation
import MUTXCore
import ServiceManagement

/// The resident indexer's LaunchAgent: `MUTX --resident`, kept alive by launchd, separate from the hourly tidy
/// agent because one runs for minutes an hour and the other never exits. Same executable, so the bundle carries
/// one signed binary and both agents inherit the app's Full Disk Access.
enum ResidentAgent {
    static let plistName = "dev.mutx.desktop.resident.plist"
    static let label = "dev.mutx.desktop.resident"

    static var service: SMAppService { .agent(plistName: plistName) }

    /// Adaptive process type: launchd keeps it at low priority and boosts it while it answers an XPC request.
    /// Not Background with low-priority I/O: that throttled its disk reads so hard on a busy Mac that the first
    /// replay took minutes. The Mach service is the XPC channel for requests shared memory doesn't answer.
    static func plist(label: String = label) -> [String: Any] {
        [
            "Label": label,
            "BundleProgram": "Contents/MacOS/MUTX",
            "ProgramArguments": ["MUTX", "--resident"],
            "KeepAlive": true,
            "RunAtLoad": true,
            "ProcessType": "Adaptive",
            "Nice": 10,
            "ThrottleInterval": 60,
            "MachServices": [label: true],
        ]
    }

    static func render(label: String = label) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist(label: label), format: .xml, options: 0)
    }
}

/// `MUTX --resident`: runs the indexer until launchd or a signal stops it, or for `seconds` when measuring.
enum ResidentMode {
    static func run(seconds: Double?) async -> Int32 {
        // Utility-class disk I/O: yields to interactive work without stalling behind every other process.
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_UTILITY)
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        let access = CoverageReport.hasFullDiskAccess(home: home)
        let scope = DiskIndexScope(
            home: home, temporary: StorageLocation.physical(FileManager.default.temporaryDirectory),
            shared: URL(filePath: "/private/tmp"), fullDiskAccess: access)
        let directory = DiskIndex.directory(default: TidyJournal.directory)
        let resident = ResidentIndexer(scope: scope, directory: directory)
        do {
            try await onThread { try resident.start() }
        } catch {
            FileHandle.standardError.write(Data("MUTX resident: \(error.localizedDescription)\n".utf8))
            // Another instance holds the folder: exit cleanly so launchd's throttle, not a crash loop, applies.
            return error is ResidentIndexer.StartFailure ? HeadlessReport.refused : HeadlessReport.error
        }
        let warm = WarmState(resident: resident)
        let listener = ResidentListener(handlers: warm.handlers)
        listener.resume()
        warm.start()

        let stop = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            let once = Resumer(continuation)
            for code in [SIGTERM, SIGINT, SIGHUP] {
                signal(code, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: code, queue: .global(qos: .utility))
                source.setEventHandler { once.resume(HeadlessReport.done) }
                source.resume()
                once.keep(source)
            }
            if let seconds {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
                    once.resume(HeadlessReport.done)
                }
            }
            // A change of Full Disk Access changes what the index may open: start over with the new scope.
            let watch = DispatchSource.makeTimerSource(queue: .global(qos: .background))
            watch.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(10))
            watch.setEventHandler {
                if CoverageReport.hasFullDiskAccess(home: home) != access { once.resume(HeadlessReport.done) }
            }
            watch.resume()
            once.keep(watch)
        }
        warm.cancel()
        listener.invalidate()
        await onThread { resident.shutdown() }
        return stop
    }

    /// Registers or removes the LaunchAgent. macOS may ask the person to allow it in Login Items.
    static func toggle(_ enable: Bool) async -> HeadlessReport {
        let service = ResidentAgent.service
        do {
            if enable {
                if service.status != .enabled { try service.register() }
            } else if service.status != .notRegistered {
                try await service.unregister()
            }
        } catch {
            return .failure("Couldn’t change the resident indexer. \(error.localizedDescription)")
        }
        let state = TidySchedule.describe(service.status)
        return HeadlessReport(
            code: HeadlessReport.done, object: ["resident": state], text: "Resident indexer: \(state)")
    }

    private static func onThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try body() }) }
            thread.qualityOfService = .background
            thread.start()
        }
    }

    private static func onThread(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            Thread {
                body()
                continuation.resume()
            }.start()
        }
    }
}

/// Resumes once from whichever signal, timer or watch fires first, keeping their sources alive until then.
private final class Resumer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, Never>?
    private var sources: [any DispatchSourceProtocol] = []

    init(_ continuation: CheckedContinuation<Int32, Never>) { self.continuation = continuation }

    func keep(_ source: any DispatchSourceProtocol) { lock.withLock { sources.append(source) } }

    func resume(_ code: Int32) {
        let pending = lock.withLock { () -> CheckedContinuation<Int32, Never>? in
            defer { continuation = nil }
            for source in sources { source.cancel() }
            return continuation
        }
        pending?.resume(returning: code)
    }
}

/// What the resident keeps warm besides the index: the process census, the rules' territories and the last coverage
/// report. Each is computed when asked and kept for a while; only while someone asked in the last hour does a
/// minute timer refresh them ahead of the next request, so an unused resident spends nothing on them. Acting always
/// takes a census of its own.
private final class WarmState: @unchecked Sendable {
    let resident: ResidentIndexer
    private let lock = NSLock()
    private var census: (Liveness, Date)?
    private var territories: (rules: [any TidyRule], date: Date, shape: Int)?
    private var coverage: (CoverageReport, Date)?
    private var asked = Date.distantPast
    private var task: Task<Void, Never>?

    /// How old a kept census or coverage report may be when it answers.
    static let censusAge: TimeInterval = 75
    static let coverageAge: TimeInterval = 90

    init(resident: ResidentIndexer) { self.resident = resident }

    func start() {
        task = Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(10))
                guard let self, Date().timeIntervalSince(self.lock.withLock({ self.asked })) < 3600 else {
                    continue
                }
                await self.refreshCensus()
                if self.lock.withLock({ self.coverage != nil }) { _ = try? await self.measureCoverage() }
            }
        }
    }

    func cancel() { task?.cancel() }

    private func note() { lock.withLock { asked = Date() } }

    private func refreshCensus() async {
        let settings = HeadlessEnvironment.settings()
        let liveness = await Liveness.capture(bollard: settings.bollard)
        lock.withLock { census = (liveness, Date()) }
    }

    /// The census, captured now if the kept one is too old.
    func liveness() async -> Liveness {
        if let (kept, date) = lock.withLock({ census }), Date().timeIntervalSince(date) < Self.censusAge {
            return kept
        }
        await refreshCensus()
        return lock.withLock { census!.0 }
    }

    func context() async -> TidyContext { HeadlessEnvironment.context(liveness: await liveness()) }

    /// Every rule, answering `territory` from the last time it was asked while that is fresh: up to 15 minutes, or
    /// two once folders came or went.
    func rules() async -> [any TidyRule] {
        let shape = resident.structuralChanges
        if let kept = lock.withLock({ territories }) {
            let age = Date().timeIntervalSince(kept.date)
            if age < 900 && (kept.shape == shape || age < 120) { return kept.rules }
        }
        let context = await context()
        let rules = TidyEngine.rules.map { CachedTerritory(base: $0, territory: $0.territory(in: context)) }
        lock.withLock { territories = (rules, Date(), shape) }
        return rules
    }

    private func measureCoverage() async throws -> CoverageReport {
        let context = await context()
        let rules = await rules()
        let report = try await resident.reading { index in
            try await DiskIndex.$resident.withValue(index) {
                try await CoverageReport.measure(context, rules: rules)
            }
        }
        lock.withLock { coverage = (report, Date()) }
        return report
    }

    var handlers: ResidentListener.Handlers {
        ResidentListener.Handlers(
            status: { [resident] in
                ["generation": resident.generation, "directory": resident.directory.path, "pid": Int(getpid())]
            },
            coverage: { [self] in
                note()
                if let (kept, date) = lock.withLock({ coverage }),
                    Date().timeIntervalSince(date) < Self.coverageAge
                {
                    return .success(kept)
                }
                do { return .success(try await measureCoverage()) } catch { return .failure(error) }
            },
            census: { [self] in
                note()
                return await liveness()
            },
            checkpoint: { [resident] in resident.checkpoint() },
            synchronize: { [resident] in resident.synchronize() })
    }
}

/// A rule whose territory was measured once, so coverage doesn't search for checkouts and object stores on every
/// request. Territory only attributes bytes in reports; finding and acting use the rule itself.
private struct CachedTerritory: TidyRule {
    let base: any TidyRule
    let territory: [URL]

    var id: String { base.id }
    var title: String { base.title }
    var summary: String { base.summary }
    var group: TidyGroup { base.group }
    var safety: TidySafety { base.safety }
    var defaultMode: TidyMode { base.defaultMode }
    var defaultHours: Int { base.defaultHours }

    func territory(in context: TidyContext) -> [URL] { territory }
    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await base.findings(in: context)
    }
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        try await base.revalidate(finding, in: context)
    }
}
