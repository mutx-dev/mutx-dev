import Foundation
import MUTXCore

/// Reports read from the resident indexer's shared snapshot: its state, folder sizes and what changed, and its
/// benchmark. They read memory only; without a resident they fall back to opening the disk index.
extension Tidier {
    static func describe(_ stats: SharedIndex.Stats) -> [String: Any] {
        let milliseconds = { (seconds: Double) in (seconds * 1000 * 10).rounded() / 10 }
        let uptime = max(1, Date().timeIntervalSince(stats.started))
        return [
            "pid": Int(stats.pid), "generation": stats.generation, "directories": stats.directories,
            "started": stamp(stats.started), "heartbeat": stamp(stats.heartbeat), "eventID": stats.cursor,
            "publishes": stats.publishes, "partialPublishes": stats.incrementalPublishes,
            "applies": stats.applies,
            "rebuilds": stats.rebuilds, "uncertain": stats.uncertain, "rereads": stats.rereads,
            "rescans": stats.rescans, "droppedEvents": stats.dropped,
            "lastApplyMilliseconds": milliseconds(stats.lastApplySeconds),
            "lastPublishMilliseconds": milliseconds(stats.lastPublishSeconds),
            "loadMilliseconds": milliseconds(stats.loadSeconds),
            "replayMilliseconds": milliseconds(stats.replaySeconds),
            "buildMilliseconds": milliseconds(stats.buildSeconds), "openWriters": stats.openWriters,
            "openWriterScanMilliseconds": milliseconds(stats.writerScanSeconds),
            "cpuSeconds": (stats.cpuSeconds * 1000).rounded() / 1000,
            "cpuSecondsPerHour": (stats.cpuSeconds / uptime * 3600 * 10).rounded() / 10,
            "residentBytes": stats.residentBytes, "footprintBytes": stats.footprintBytes,
            "peakFootprintBytes": stats.peakFootprintBytes, "sharedBytes": stats.sharedBytes,
            "saved": stamp(stats.saved),
        ]
    }

    /// The resident indexer's state, without loading anything.
    func resident(_ shared: SharedIndex) -> HeadlessReport {
        let stats = shared.stats
        let uptime = max(1, Date().timeIntervalSince(stats.started))
        let lines = [
            "Resident\tpid \(stats.pid) · up \(Int(uptime)) s · generation \(stats.generation)"
                + (stats.uncertain ? " · walking again after lost events" : ""),
            "Directories\t\(stats.directories.formatted()) · \(Self.size(shared.folder(shared.roots.first ?? "/")?.bytes ?? 0)) in home",
            "Started\t"
                + (stats.buildSeconds > 0
                    ? "walked from scratch in \(Int(stats.buildSeconds * 1000)) ms"
                    : "loaded in \(Int(stats.loadSeconds * 1000)) ms")
                + ", history applied \(Int(stats.replaySeconds * 1000)) ms after the stream opened",
            "Changes\t\(stats.applies) applies, \(stats.publishes) publishes (\(stats.incrementalPublishes) partial)"
                + ", last apply \(Int(stats.lastApplySeconds * 1000)) ms, last publish "
                + "\(Int(stats.lastPublishSeconds * 1000)) ms · \(stats.rereads) folders read again, "
                + "\(stats.rescans) subtrees walked again after \(stats.dropped) dropped events",
            "Open writers\t\(stats.openWriters) files · scan \(Int(stats.writerScanSeconds * 1000)) ms",
            "Cost\t\(String(format: "%.2f", stats.cpuSeconds)) s CPU (\(String(format: "%.1f", stats.cpuSeconds / uptime * 3600)) s an hour) · "
                + "resident \(Self.size(stats.residentBytes)) · footprint \(Self.size(stats.footprintBytes)) "
                + "(peak \(Self.size(stats.peakFootprintBytes))) · shared \(Self.size(stats.sharedBytes))",
            "Saved\t\(Self.stamp(stats.saved))",
        ]
        return HeadlessReport(
            code: HeadlessReport.done, object: Self.describe(stats), text: lines.joined(separator: "\n"))
    }

    /// Lookups per second from the shared snapshot, and how long a change takes to show there.
    func benchmark() async -> HeadlessReport {
        guard let shared = environment.sharedIndex() else {
            return .failure("No resident indexer is running. Start one with mutx --resident.")
        }
        let lookups = ResidentBenchmark.lookups(shared)
        let latency = ResidentBenchmark.latency(
            root: FileManager.default.temporaryDirectory, directory: environment.indexFolder)
        func median(_ values: [Double]) -> Any {
            values.isEmpty ? NSNull() : (values.sorted()[values.count / 2] * 1000 * 10).rounded() / 10
        }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        let object: [String: Any] = [
            "lookups": lookups.lookups, "folders": lookups.folders, "misses": lookups.misses,
            "meanNanoseconds": (lookups.meanNanoseconds * 10).rounded() / 10,
            "p50Nanoseconds": (lookups.p50Nanoseconds * 10).rounded() / 10,
            "p99Nanoseconds": (lookups.p99Nanoseconds * 10).rounded() / 10, "batch": lookups.batch,
            "createdMilliseconds": median(latency.created), "closedMilliseconds": median(latency.closed),
            "openWriterMilliseconds": median(latency.open), "trials": latency.created.count,
            "loadAverage": load.map { ($0 * 100).rounded() / 100 }, "resident": Self.describe(shared.stats),
        ]
        let text = [
            "Lookups\t\(lookups.lookups.formatted()) of \(lookups.folders.formatted()) folders · mean "
                + String(format: "%.1f", lookups.meanNanoseconds) + " ns · p50 "
                + String(format: "%.1f", lookups.p50Nanoseconds) + " ns · p99 "
                + String(format: "%.1f", lookups.p99Nanoseconds) + " ns (batches of \(lookups.batch))",
            "Visible after\tnew folder \(median(latency.created)) ms · closed file \(median(latency.closed)) ms · "
                + "open file \(median(latency.open)) ms (medians of \(latency.created.count))",
            "Load\t" + load.map { String(format: "%.1f", $0) }.joined(separator: " "),
        ]
        return HeadlessReport(code: HeadlessReport.done, object: object, text: text.joined(separator: "\n"))
    }

    /// A folder's subtree size, its largest subfolders and, with `since`, what changed after that generation.
    func size(_ argument: String, since: UInt64?) async -> HeadlessReport {
        guard let path = Self.physical(argument) else { return .failure("Give an absolute or relative path.") }
        func describe(_ folder: SharedIndex.Folder, path: String) -> [String: Any] {
            [
                "path": path, "bytes": folder.bytes, "files": folder.files, "folders": folder.folders,
                "complete": folder.complete && folder.measurable, "changedGeneration": folder.changed,
            ]
        }
        if let shared = environment.sharedIndex() {
            guard let folder = shared.folder(path) else {
                return .failure("The disk index doesn’t record \(path).", code: HeadlessReport.nothing)
            }
            let children = Array((shared.children(of: path) ?? []).prefix(20))
            var object = describe(folder, path: path)
            // Roots inside it, such as /private/tmp in /private, are recorded on their own: add them.
            let nested = DiskIndexScope.nested(in: path, roots: shared.roots).compactMap { root in
                shared.folder(root).map { (root, $0) }
            }
            let bytes = folder.bytes + nested.reduce(0) { $0 + $1.1.bytes }
            let files = folder.files + nested.reduce(0) { $0 + $1.1.files }
            let folders = folder.folders + nested.reduce(0) { $0 + $1.1.folders }
            object["bytes"] = bytes
            object["files"] = files
            object["folders"] = folders
            object["complete"] =
                nested.allSatisfy { $0.1.complete && $0.1.measurable } && object["complete"] as? Bool == true
            object["generation"] = shared.generation
            object["children"] = children.map { describe($0, path: path + "/" + $0.name) }
            object["separatelyIndexed"] = nested.map { describe($0.1, path: $0.0) }
            var lines = [
                "\(Self.size(bytes))\t\(path) · \(files.formatted()) files · \(folders.formatted()) folders · "
                    + "generation \(shared.generation)"
            ]
            lines += nested.map { "  \(Self.size($0.1.bytes))\t\($0.0) (indexed on its own)" }
            lines += children.map { "  \(Self.size($0.bytes))\t\($0.name)" }
            if let since {
                let changes = shared.changes(since: since, below: path, limit: 50) ?? []
                object["changes"] = changes.map { change -> [String: Any] in
                    var entry = describe(change.folder, path: change.path)
                    entry["delta"] = change.delta.map { $0 as Any } ?? NSNull()
                    return entry
                }
                lines.append("Changed since generation \(since)")
                lines += changes.prefix(20).map { change in
                    let delta = change.delta.map { ($0 >= 0 ? "+" : "−") + Self.size(abs($0)) } ?? "?"
                    return "  \(delta)\t\(change.path)"
                }
            }
            return HeadlessReport(
                code: HeadlessReport.done, object: object, text: lines.joined(separator: "\n"))
        }
        if since != nil {
            return .failure("Changes since a generation need the resident indexer: mutx --resident.")
        }
        // Without a resident: the disk index as every other command opens it.
        let context = await environment.context()
        let scope = DiskIndexScope(
            home: context.home, temporary: context.temporary, shared: URL(filePath: "/private/tmp"),
            fullDiskAccess: CoverageReport.hasFullDiskAccess(home: context.home))
        guard let (index, _) = try? await DiskIndex.open(scope, in: environment.indexFolder),
            let walk = index.subtree(path)
        else { return .failure("The disk index doesn’t record \(path).", code: HeadlessReport.nothing) }
        let object: [String: Any] = [
            "path": path, "bytes": walk.bytes, "files": walk.files, "complete": walk.complete,
            "generation": NSNull(), "children": [],
        ]
        return HeadlessReport(
            code: HeadlessReport.done, object: object,
            text: "\(Self.size(walk.bytes))\t\(path) · \(walk.files.formatted()) files")
    }
}
