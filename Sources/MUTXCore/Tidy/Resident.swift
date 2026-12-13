import CoreServices
import Darwin
import Foundation

/// Keeps the disk index in memory, up to date and published, for as long as it runs: the resident LaunchAgent's
/// work (`MUTX --resident`).
///
/// At start it loads the saved index, or walks the disk when that can't be used, then opens one FSEvents stream from
/// the index's event id. The stream first replays history (whole chunks, so nothing near an unclean stop is
/// skipped), which is applied in one go, then delivers live file events about every half second. Every change goes
/// through `DiskIndex.apply`. A busy disk is coalesced: the next apply waits about nine times as long as the last
/// one took, up to ten seconds. Every few seconds the folders of files that are open for writing and grew are read
/// again too. After each change the index is published to `SharedIndex` readers; it is saved every ten minutes and
/// when the process stops. Lost history, a replaced root or a rescan at a root walks the disk again, at most every
/// five minutes, and the index is walked again once a day as on every other path.
///
/// Runs on utility-priority queues: low enough to yield to interactive work, high enough that its disk reads aren't
/// throttled behind everything else on a busy Mac.
package final class ResidentIndexer: @unchecked Sendable {
    package struct Options: Sendable {
        package var latency: TimeInterval = 0.5
        /// Open writers, heartbeat and the process's own numbers.
        package var tick: TimeInterval = 3
        package var persistInterval: TimeInterval = 600
        package var rebuildInterval: TimeInterval = 300
        /// Folders coming or going are applied at most this often: each such apply rewrites every array and
        /// republishes the whole snapshot, and the rest of the volume makes and removes folders all the time.
        package var structuralInterval: TimeInterval = 30
        package var watchesOpenWriters = true

        package init() {}
    }

    package let scope: DiskIndexScope
    package let directory: URL
    let options: Options
    // Utility, not background: background threads have their disk reads throttled behind every other process,
    // and on a busy Mac that held the first replay for minutes before anything was published.
    private let queue = DispatchQueue(label: "dev.mutx.resident", qos: .utility)
    private let events = DispatchQueue(label: "dev.mutx.resident.events", qos: .utility)
    private let gate = ReadWriteGate()
    private let collector = Collector()
    private var writer: SharedIndexWriter
    private var index: DiskIndex?
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private var lockFile: Int32 = -1
    private let stop = StopFlag()
    private var started = Date()
    private var lastRebuild = Date.distantPast
    private var rebuildPending = false
    private var uncertain = false
    private var unsaved = false
    private var saved = Date()
    private var nextFlush = Date.distantPast
    /// Changes held back until the next structural apply, and the newest event id seen, which becomes the
    /// cursor once nothing is held back.
    private var deferred = DiskChanges.Found()
    private var deferredFlush = false
    private var lastStructural = Date.distantPast
    private var latest: UInt64 = 0
    private var urgent = false
    private var holding: Bool { !deferred.reportedFolders.isEmpty || !deferred.reportedScans.isEmpty }
    private var writers = [OpenWriterKey: OpenWriter]()
    private var writerProcesses = [pid_t: OpenWriters.Process]()
    private var writerScans = 0
    private var structureChanges = 0
    private var applies = 0
    private var rebuilds = 0
    private var rereads = 0
    private var rescans = 0
    private var numbers = [SharedLayout.Stat: UInt64]()
    private var finished: (@Sendable () -> Void)?

    package init(scope: DiskIndexScope, directory: URL, options: Options = Options()) {
        self.scope = scope
        self.directory = directory
        self.options = options
        writer = SharedIndexWriter(directory: directory, scope: scope)
    }

    package var file: URL { directory.appending(path: DiskIndex.fileName(for: scope)) }

    /// How many times folders came or went, for warm caches that depend on the tree's shape.
    package var structuralChanges: Int { queue.sync { structureChanges } }

    package var generation: UInt64 { queue.sync { writer.generation } }

    // MARK: Starting and stopping

    package enum StartFailure: Error, LocalizedError {
        case running
        case unreadable(String)

        package var errorDescription: String? {
            switch self {
            case .running: "Another resident indexer is already running for this folder."
            case .unreadable(let why): why
            }
        }
    }

    /// Loads or builds the index and starts following changes. Returns once the stream is running; the first
    /// snapshot is published when the history replay has been applied. Blocking.
    package func start() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lockFile = Darwin.open(
            directory.appending(path: "resident.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFile >= 0, flock(lockFile, LOCK_EX | LOCK_NB) == 0 else { throw StartFailure.running }
        started = Date()
        try queue.sync {
            try load()
            try follow()
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + options.tick, repeating: options.tick,
            leeway: .milliseconds(Int(options.tick * 250)))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    /// Stops following changes, saves the index and retires the snapshot. Changes not applied yet stay after the
    /// saved event id, so the next start replays them. Blocking.
    package func shutdown() {
        stop.set()
        timer?.cancel()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        queue.sync {
            persist(force: false)
            writer.retire()
        }
        if lockFile >= 0 {
            flock(lockFile, LOCK_UN)
            close(lockFile)
            lockFile = -1
        }
    }

    private func load() throws {
        var info = stat()
        let volume = scope.roots.first.flatMap {
            lstat($0.path, &info) == 0 ? DiskChanges.volume(info.st_dev) : nil
        }
        let now = Date()
        let clock = Date()
        if case .success(let saved) = DiskIndex.load(from: file, scope: scope), let volume,
            saved.volume == volume,
            saved.cursor <= FSEventsGetCurrentEventId(), saved.created <= now,
            now.timeIntervalSince(saved.created) < DiskIndex.lifetime
        {
            index = saved
            numbers[.load] = nanoseconds(Date().timeIntervalSince(clock))
            return
        }
        try build(volume: volume ?? "")
    }

    private func build(volume: String) throws {
        let clock = Date()
        let cursor = FSEventsGetCurrentEventId()
        let built = try DiskIndex.build(
            scope, volume: volume, cursor: cursor, created: Date(), stopped: { [stop] in stop.isSet })
        gate.write { index = built }
        lastRebuild = Date()
        rebuilds += 1
        unsaved = true
        numbers[.build] = nanoseconds(Date().timeIntervalSince(clock))
    }

    /// One stream from the index's event id: history first, then live file events.
    private func follow() throws {
        guard let index else { throw StartFailure.unreadable("The disk index couldn’t be opened.") }
        collector.reset(replaying: true, start: Date())
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let resident = Unmanaged<ResidentIndexer>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self)
            var batch = [(String, FSEventStreamEventFlags, FSEventStreamEventId)]()
            batch.reserveCapacity(count)
            for position in 0..<count {
                guard let path = names[position] as? String else { continue }
                batch.append((path, flags[position], ids[position]))
            }
            resident.receive(batch)
        }
        let flags =
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagFullHistory
        guard
            let stream = FSEventStreamCreate(
                nil, callback, &context, scope.roots.map(\.path) as CFArray, index.cursor, options.latency,
                FSEventStreamCreateFlags(flags))
        else { throw StartFailure.unreadable("FSEvents couldn’t follow the disk.") }
        FSEventStreamSetDispatchQueue(stream, events)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw StartFailure.unreadable("FSEvents couldn’t follow the disk.")
        }
        self.stream = stream
        // History normally ends within a second or two; a replay that never ends shouldn't keep readers waiting.
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.collector.replaying else { return }
            self.collector.finishReplay()
            self.flush()
        }
    }

    // MARK: Changes

    /// On the events queue: folds a batch into what the next apply will read.
    private func receive(_ batch: [(String, FSEventStreamEventFlags, FSEventStreamEventId)]) {
        let lost = FSEventStreamEventFlags(
            kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
        // Dropped events name the folder whose subtree to scan again. On a loaded Mac they come every few minutes,
        // and a walk of that subtree costs far less than a walk of the whole volume.
        let whole = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMount
                | kFSEventStreamEventFlagUnmount)
        let drops = FSEventStreamEventFlags(
            kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        let done = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        var found = DiskChanges.Found()
        var newest: UInt64 = 0
        var replayed = false
        var probes = [String]()
        var structural = Set<String>()
        var dropped = 0
        let folder = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        let shape = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed)
        for (path, flags, id) in batch {
            if flags & done != 0 {
                replayed = true
                continue
            }
            newest = max(newest, id)
            if flags & lost != 0 { found.everything = true }
            if flags & whole != 0 {
                found.reportedScans.insert(path)
                if flags & drops != 0 { dropped += 1 }
            } else {
                // A file event changes its folder's listing; so does a folder made, removed or renamed. Rereading
                // the parent picks up the entry's new numbers and walks or drops subfolders.
                let parent = Self.parent(of: path)
                found.reportedFolders.insert(parent)
                if parent.hasSuffix(Self.markerName) { probes.append(SurveyCache.fold(path)) }
                if flags & folder != 0 && flags & shape != 0 { structural.insert(parent) }
            }
        }
        let replaying = collector.add(
            found, newest: newest, historyDone: replayed, probes: probes, structural: structural,
            dropped: dropped)
        if replaying && !replayed { return }
        schedule()
    }

    static func parent(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return path }
        if slash == path.utf8.startIndex { return "/" }
        return String(path[..<slash])
    }

    private func schedule() {
        guard collector.claimFlush() else { return }
        let delay = max(0, nextFlush.timeIntervalSinceNow)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flush() }
    }

    /// On the queue: applies everything collected, publishes and arms the next flush.
    private func flush() {
        guard !stop.isSet, let index else {
            collector.releaseFlush()
            return
        }
        var (changes, newest, first, structural) = collector.take()
        let clock = Date()
        latest = max(latest, newest)
        if urgent || first != nil || changes.everything
            || clock.timeIntervalSince(lastStructural) >= options.structuralInterval
        {
            changes.reportedFolders.formUnion(deferred.reportedFolders)
            changes.reportedScans.formUnion(deferred.reportedScans)
            deferred = DiskChanges.Found()
            urgent = false
        } else {
            // Hold back what makes or removes folders: subtrees to scan, folders whose subfolders came or went, and
            // folders the index doesn't record yet. Size changes in recorded folders still apply now.
            deferred.reportedScans.formUnion(changes.reportedScans)
            changes.reportedScans = []
            let held = changes.reportedFolders.filter { folder in
                guard !structural.contains(folder), case .exact = index.locate(folder) else { return true }
                return false
            }
            deferred.reportedFolders.formUnion(held)
            changes.reportedFolders.subtract(held)
            if holding { scheduleDeferred() }
        }
        if first == nil && changes.reportedFolders.isEmpty && changes.reportedScans.isEmpty
            && !changes.everything
        {
            if writer.generation == 0 { publish(index, touched: nil) }
            return
        }
        var applied = DiskIndex.Applied()
        do {
            try gate.write { applied = try index.apply(changes, stopped: { [stop] in stop.isSet }) }
        } catch {
            return
        }
        if let first { numbers[.replay] = nanoseconds(Date().timeIntervalSince(first)) }
        applies += 1
        rereads += applied.reread
        rescans += applied.rescanned
        if let reason = applied.rebuild {
            rebuild(reason)
            return
        }
        if !holding { index.cursor = max(index.cursor, latest) }
        numbers[.lastApply] = nanoseconds(Date().timeIntervalSince(clock))
        if applied.structural {
            structureChanges += 1
            lastStructural = Date()
        }
        if applied.changed || writer.generation == 0 {
            unsaved = true
            publish(index, touched: applied.structural ? nil : applied.touched)
        }
        let cost = Date().timeIntervalSince(clock)
        nextFlush = Date().addingTimeInterval(cost > 0.05 ? min(10, cost * 9) : 0)
    }

    /// Arms one flush for when held-back changes may apply.
    private func scheduleDeferred() {
        guard !deferredFlush else { return }
        deferredFlush = true
        let delay = max(0.1, options.structuralInterval - Date().timeIntervalSince(lastStructural))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.deferredFlush = false
            if self.holding && self.collector.claimFlush() { self.flush() }
        }
    }

    /// Applies held-back changes now, on the queue.
    private func applyHeld() {
        guard holding else { return }
        urgent = true
        if collector.claimFlush() { flush() }
    }

    private func publish(_ index: DiskIndex, touched: Set<Int32>?) {
        let clock = Date()
        _ = try? writer.publish(index, touched: touched, cursor: index.cursor, uncertain: uncertain)
        numbers[.lastPublish] = nanoseconds(Date().timeIntervalSince(clock))
        report()
    }

    /// Walks the disk again, unless it did so within `rebuildInterval`; then the snapshot is marked uncertain until
    /// the delayed walk.
    private func rebuild(_ reason: String) {
        let wait = options.rebuildInterval - Date().timeIntervalSince(lastRebuild)
        if wait > 0 {
            uncertain = true
            report()
            guard !rebuildPending else { return }
            rebuildPending = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.rebuildPending = false
                self?.rebuild(reason)
            }
            return
        }
        do {
            try build(volume: index?.volume ?? "")
            uncertain = false
            structureChanges += 1
            if let index { publish(index, touched: nil) }
        } catch {
            // Stopped part way: the old index stays.
        }
    }

    // MARK: Ticks

    private func tick() {
        guard !stop.isSet, let index else { return }
        writer.beat()
        if options.watchesOpenWriters { scanWriters() }
        if Date().timeIntervalSince(index.created) >= DiskIndex.lifetime {
            rebuild("it is more than a day old")
        }
        if Date().timeIntervalSince(saved) >= options.persistInterval { persist(force: false) }
        report()
    }

    private struct OpenWriterKey: Hashable {
        let device: Int32
        let inode: UInt64
    }

    private struct OpenWriter {
        let bytes: Int64
        let watched: Bool
    }

    /// Queues the folders of open files that grew or shrank since the last tick, and every one on the first. Only
    /// those files' paths are read; the rest keep what the last tick learned. Processes that wrote nothing are
    /// skipped, except on every tenth tick, which also catches writes through mappings.
    private func scanWriters() {
        let clock = Date()
        let known = writers
        let (files, processes) = OpenWriters.list(previous: writerScans % 10 == 0 ? nil : writerProcesses) {
            known[OpenWriterKey(device: $0.device, inode: $0.inode)]?.bytes != $0.bytes
        }
        writerProcesses = processes
        writerScans += 1
        var seen = [OpenWriterKey: OpenWriter]()
        var found = DiskChanges.Found()
        let roots = scope.roots.map { $0.path + "/" }
        for file in files {
            let key = OpenWriterKey(device: file.device, inode: file.inode)
            if let path = file.path {
                let watched = roots.contains(where: path.hasPrefix)
                seen[key] = OpenWriter(bytes: file.bytes, watched: watched)
                if watched { found.reportedFolders.insert(Self.parent(of: path)) }
            } else if let old = known[key] {
                seen[key] = old
            }
        }
        writers = seen
        numbers[.openWriters] = UInt64(seen.values.count { $0.watched })
        numbers[.writerScan] = nanoseconds(Date().timeIntervalSince(clock))
        guard !found.reportedFolders.isEmpty else { return }
        if collector.add(found, newest: 0, historyDone: false) { return }
        schedule()
    }

    private func persist(force: Bool) {
        // The saved event id must not pass changes still held back.
        applyHeld()
        guard let index, unsaved || force else { return }
        gate.write { index.compactIfNeeded() }
        gate.read {
            if (try? index.save(to: file)) != nil {
                unsaved = false
                saved = Date()
            }
        }
        report()
    }

    private func report() {
        numbers[.started] = nanoseconds(started.timeIntervalSince1970)
        numbers[.cursor] = index?.cursor ?? 0
        numbers[.directories] = UInt64(index?.records.count ?? 0)
        numbers[.publishes] = writer.generation
        numbers[.incrementalPublishes] = UInt64(writer.incrementalPublishes)
        numbers[.applies] = UInt64(applies)
        numbers[.rebuilds] = UInt64(rebuilds)
        numbers[.rereads] = UInt64(rereads)
        numbers[.rescans] = UInt64(rescans)
        numbers[.dropped] = UInt64(collector.dropped)
        numbers[.saved] = nanoseconds(saved.timeIntervalSince1970)
        numbers[.uncertain] = uncertain ? 1 : 0
        let usage = ProcessUsage.current()
        numbers[.cpu] = nanoseconds(usage.cpuSeconds)
        numbers[.resident] = UInt64(max(0, usage.residentBytes))
        numbers[.footprint] = UInt64(max(0, usage.footprintBytes))
        numbers[.peakFootprint] = UInt64(max(0, usage.peakFootprintBytes))
        writer.report(numbers)
    }

    private func nanoseconds(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds * 1e9)) }

    /// Folders another source saw change, applied like FSEvents' own. The hook for the Endpoint Security
    /// client's per-minute spool of changed folders (`MUTXSystem`), which isn't wired yet.
    package func changed(folders: [String]) {
        var found = DiskChanges.Found()
        found.reportedFolders = Set(folders.filter { $0.hasPrefix("/") })
        guard !found.reportedFolders.isEmpty, !collector.add(found, newest: 0, historyDone: false)
        else { return }
        schedule()
    }

    // MARK: Requests

    /// Runs `body` with the in-memory index while no change is being applied. Readers may overlap each other.
    package func reading<T>(_ body: (DiskIndex) async throws -> T) async throws -> T {
        gate.beginRead()
        defer { gate.endRead() }
        // Replaced only under the write side of the gate.
        guard let index else { throw StartFailure.unreadable("The disk index isn’t ready yet.") }
        return try await body(index)
    }

    /// Saves the index now, so another process can load it with almost nothing to replay.
    package func checkpoint() -> Bool {
        queue.sync {
            persist(force: true)
            return !unsaved
        }
    }

    /// Waits until every change made before the call is published, by making a change of its own and waiting
    /// for it to appear. Returns the generation that includes it. The data folder must be inside a root, as it is in
    /// use.
    package func synchronize(timeout: TimeInterval = 10) -> UInt64? {
        let marker = directory.appending(path: Self.markerName, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        let probe = marker.appending(path: UUID().uuidString)
        let token = SurveyCache.fold(probe.path)
        collector.expect(token)
        defer { collector.forget(token) }
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else { return nil }
        unlink(probe.path)
        // FSEventsGetCurrentEventId can lag behind events already delivered, so wait for the probe itself. The
        // queue runs flushes, so once the probe was seen and nothing is waiting, it has been published.
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let (seen, generation, idle) = queue.sync {
                // Held-back changes apply now rather than at the next structural interval.
                if collector.saw(token) { applyHeld() }
                return (collector.saw(token), writer.generation, !collector.busy && !holding)
            }
            if seen && idle { return generation }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    static let markerName = "resident.marker"
}

/// Changes waiting for the next apply, filled from the events queue and drained on the resident's queue.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var found = DiskChanges.Found()
    private var newest: UInt64 = 0
    private var flushing = false
    private var replayStart: Date?
    private(set) var replaying = false
    /// Probes `synchronize` waits for, and whether each was seen.
    private var probes = [String: Bool]()
    /// Folders whose subfolders FSEvents said came or went.
    private var structural = Set<String>()
    private var droppedEvents = 0
    var dropped: Int { lock.withLock { droppedEvents } }

    func reset(replaying: Bool, start: Date) {
        lock.withLock {
            found = DiskChanges.Found()
            self.replaying = replaying
            replayStart = replaying ? start : nil
        }
    }

    /// Returns whether the history replay is still running, so nothing should be applied yet.
    func add(
        _ more: DiskChanges.Found, newest id: UInt64, historyDone: Bool, probes seen: [String] = [],
        structural folders: Set<String> = [], dropped: Int = 0
    ) -> Bool {
        lock.withLock {
            structural.formUnion(folders)
            droppedEvents += dropped
            for probe in seen where probes[probe] != nil { probes[probe] = true }
            if more.everything { found.everything = true }
            found.reportedFolders.formUnion(more.reportedFolders)
            found.reportedScans.formUnion(more.reportedScans)
            newest = max(newest, id)
            if historyDone { replaying = false }
            return replaying
        }
    }

    func expect(_ probe: String) { lock.withLock { probes[probe] = false } }
    func saw(_ probe: String) -> Bool { lock.withLock { probes[probe] == true } }
    func forget(_ probe: String) { lock.withLock { probes[probe] = nil } }

    func finishReplay() { lock.withLock { replaying = false } }

    var busy: Bool {
        lock.withLock {
            flushing || replaying || !found.reportedFolders.isEmpty || !found.reportedScans.isEmpty
        }
    }

    func claimFlush() -> Bool {
        lock.withLock {
            guard !flushing else { return false }
            flushing = true
            return true
        }
    }

    func releaseFlush() { lock.withLock { flushing = false } }

    /// Everything collected, the newest event id in it, and when the replay began if this is its apply.
    func take() -> (DiskChanges.Found, UInt64, Date?, Set<String>) {
        lock.withLock {
            defer {
                found = DiskChanges.Found()
                structural = []
                flushing = false
                replayStart = nil
            }
            return (found, newest, replayStart, structural)
        }
    }
}

/// Many readers or one writer, released from any thread: requests hold it across suspension points.
final class ReadWriteGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var readers = 0
    private var writing = false

    func beginRead() {
        condition.lock()
        while writing { condition.wait() }
        readers += 1
        condition.unlock()
    }

    func endRead() {
        condition.lock()
        readers -= 1
        if readers == 0 { condition.broadcast() }
        condition.unlock()
    }

    func read<T>(_ body: () throws -> T) rethrows -> T {
        beginRead()
        defer { endRead() }
        return try body()
    }

    func write<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        while writing || readers > 0 { condition.wait() }
        writing = true
        condition.unlock()
        defer {
            condition.lock()
            writing = false
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }
}

/// The process's own CPU time and memory, for measuring what the resident indexer costs.
package struct ProcessUsage: Sendable {
    package var cpuSeconds = 0.0
    package var residentBytes: Int64 = 0
    package var footprintBytes: Int64 = 0
    package var peakFootprintBytes: Int64 = 0

    package static func current() -> ProcessUsage {
        var usage = ProcessUsage()
        var resources = rusage()
        if getrusage(RUSAGE_SELF, &resources) == 0 {
            func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
            usage.cpuSeconds = seconds(resources.ru_utime) + seconds(resources.ru_stime)
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            usage.residentBytes = Int64(info.resident_size)
            usage.footprintBytes = Int64(info.phys_footprint)
            usage.peakFootprintBytes = Int64(info.ledger_phys_footprint_peak)
        }
        return usage
    }
}
