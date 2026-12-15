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

/// A storage scan and a survey often finish together. Merge requests while a pass is queued or running.
@MainActor private let memoryRelief: any DispatchSourceUserDataOr = {
    let queue = DispatchQueue(label: "dev.mutx.memory-relief", qos: .background)
    let source = DispatchSource.makeUserDataOrSource(queue: queue)
    source.setEventHandler { @Sendable in
        malloc_zone_pressure_relief(nil, 0)
    }
    source.activate()
    return source
}()

/// Return freed pages to macOS without walking malloc zones on the main thread.
@MainActor
func relieveMemory() {
    memoryRelief.or(data: 1)
}
