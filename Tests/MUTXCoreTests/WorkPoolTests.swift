import Foundation
import Testing

@testable import MUTXCore

@Suite struct WorkPoolTests {
    /// macOS holds open() while it waits for a permission answer; the pool must write that worker off and finish.
    @Test func aStalledOpenIsWrittenOffAndTheRestFinishes() throws {
        let pool = WorkPool<Int>(workers: 2)
        pool.stallLimit = 0.2
        let release = DispatchSemaphore(value: 0)
        let done = Counter()
        let late = Counter()
        for job in 0..<20 { pool.add(job) }
        let started = Date()
        try pool.run(
            { job in
                if job == 7 {
                    let result = pool.open("/held/by/a/prompt") {
                        release.wait()
                        return -1
                    }
                    if result == nil { late.increment() }
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
                done.increment()
            }, tick: {})
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(done.value == 19)
        #expect(pool.stalled == ["/held/by/a/prompt"])
        release.signal()
        let deadline = Date(timeIntervalSinceNow: 2)
        while late.value == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        #expect(late.value == 1)
    }

    @Test func anOpenThatReturnsInTimeKeepsItsResult() throws {
        let pool = WorkPool<Int>(workers: 1)
        let seen = Counter()
        pool.add(1)
        try pool.run(
            { _ in
                if let (fd, _) = pool.open("/", { open("/", O_RDONLY | O_DIRECTORY) }), fd >= 0 {
                    close(fd)
                    seen.increment()
                }
            }, tick: {})
        #expect(seen.value == 1)
        #expect(pool.stalled.isEmpty)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
