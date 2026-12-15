import Foundation
import os

final class Scratch: Sendable {
    private static let active: OSAllocatedUnfairLock<Set<URL>> = {
        // Main-thread releases enqueue cleanup. A process can exit before
        // the utility queue drains, including at the end of a test run.
        atexit { Scratch.removeRemaining() }
        return OSAllocatedUnfairLock(initialState: [])
    }()
    private static let cleanup = DispatchQueue(label: "dev.mutx.cleanup", qos: .utility)
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MUTX-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        Self.active.withLock { _ = $0.insert(url) }
    }

    deinit {
        let path = url
        let remove: @Sendable () -> Void = {
            try? FileManager.default.removeItem(at: path)
            Self.active.withLock { _ = $0.remove(path) }
        }
        if Thread.isMainThread { Self.cleanup.async(execute: remove) } else { remove() }
    }

    private static func removeRemaining() {
        cleanup.sync {
            for path in active.withLock({ $0 }) { try? FileManager.default.removeItem(at: path) }
        }
    }
}
