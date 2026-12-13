import Darwin
import Foundation

/// Surveys and storage scans are for someone looking at MUTX. Each runs when the app comes forward, then once per
/// monitoring interval while it stays there.
enum Schedule {
    /// The first time each session, then once per interval of at least five minutes. Zero means only the first.
    static func due(since last: Date?, minutes: Int, now: Date) -> Bool {
        guard let last else { return true }
        return minutes > 0 && now.timeIntervalSince(last) >= Double(max(5, minutes) * 60)
    }
}

/// A survey or a storage scan frees most of what it allocated, but malloc keeps the freed pages and the app's
/// footprint stays near the peak until macOS needs the memory. Handing them back keeps the resting footprint small.
func relieveMemory() {
    malloc_zone_pressure_relief(nil, 0)
}
