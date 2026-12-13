import Darwin
import Foundation

/// Measurements of the resident indexer, for `mutx --index --bench` and the opt-in benchmark test.
package enum ResidentBenchmark {
    package struct Lookups: Sendable {
        package var lookups = 0
        package var folders = 0
        package var misses = 0
        package var meanNanoseconds = 0.0
        /// Over batches of `batch` lookups each: the clock ticks every 41.7 ns, too coarse for one lookup.
        package var p50Nanoseconds = 0.0
        package var p99Nanoseconds = 0.0
        package var batch = 0
    }

    /// Times `count` lookups of the subtree bytes of random recorded folders, from at most `folders` distinct
    /// paths. Each lookup hashes the path, probes the table and reads the totals under the sequence check.
    package static func lookups(_ index: SharedIndex, count: Int = 10_000_000, folders: Int = 100_000)
        -> Lookups
    {
        var paths = index.paths()
        var generator = SystemRandomNumberGenerator()
        paths.shuffle(using: &generator)
        paths = Array(paths.prefix(folders))
        var result = Lookups()
        guard !paths.isEmpty else { return result }
        let batch = 100
        let batches = max(1, count / batch)
        var perLookup = [Double]()
        perLookup.reserveCapacity(batches)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var sink: Int64 = 0
        var misses = 0
        let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        for _ in 0..<batches {
            let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            for _ in 0..<batch {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let path = paths[Int((state >> 33) % UInt64(paths.count))]
                if let bytes = index.bytes(path) { sink &+= bytes } else { misses += 1 }
            }
            perLookup.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) / Double(batch))
        }
        let total = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started)
        withExtendedLifetime(sink) {}
        perLookup.sort()
        result.lookups = batches * batch
        result.folders = paths.count
        result.misses = misses
        result.batch = batch
        result.meanNanoseconds = total / Double(result.lookups)
        result.p50Nanoseconds = perLookup[perLookup.count / 2]
        result.p99Nanoseconds = perLookup[min(perLookup.count - 1, perLookup.count * 99 / 100)]
        return result
    }

    package struct Latency: Sendable {
        /// Seconds from making a folder until the snapshot records it.
        package var created: [Double] = []
        /// From closing a written file until its folder's total includes it.
        package var closed: [Double] = []
        /// From writing to a file that stays open until the total includes it, through the open-writer scan.
        package var open: [Double] = []
    }

    /// Writes into a scratch folder under `root`, a folder the resident indexes, and times how long each change
    /// takes to show in the shared snapshot. Removes the folder afterwards. Nil for a step that timed out.
    package static func latency(
        root: URL, directory: URL, trials: Int = 5, bytes: Int = 1 << 20, timeout: TimeInterval = 30
    ) -> Latency {
        var result = Latency()
        var index = SharedIndex.open(in: directory)
        func current() -> SharedIndex? {
            if index?.live != true { index = SharedIndex.open(in: directory) }
            return index
        }
        func wait(_ condition: (SharedIndex) -> Bool) -> Double? {
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                if let index = current(), condition(index) { return Date().timeIntervalSince(start) }
                usleep(1_000)
            }
            return nil
        }
        let data = Data(repeating: 7, count: bytes)
        for _ in 0..<trials {
            let folder = StorageLocation.physical(root).appending(path: "mutx-latency-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            guard
                (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false))
                    != nil
            else { continue }
            let path = folder.path
            if let seconds = wait({ $0.folder(path) != nil }) { result.created.append(seconds) }
            guard FileManager.default.createFile(atPath: folder.appending(path: "closed").path, contents: data)
            else { continue }
            if let seconds = wait({ ($0.folder(path)?.bytes ?? 0) >= Int64(bytes) }) {
                result.closed.append(seconds)
            }
            let open = folder.appending(path: "open")
            guard FileManager.default.createFile(atPath: open.path, contents: nil),
                let handle = try? FileHandle(forWritingTo: open)
            else { continue }
            // Seen after the open-writer scan picks it up, or its close.
            try? handle.write(contentsOf: data)
            if let seconds = wait({ ($0.folder(path)?.bytes ?? 0) >= Int64(2 * bytes) }) {
                result.open.append(seconds)
            }
            try? handle.close()
        }
        return result
    }
}
