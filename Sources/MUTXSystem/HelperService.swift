import Darwin
import Foundation

/// The object the helper exports to one connection. Everything it does is decided here, from the request and what
/// it finds on disk; the connection only says who the client is. Tests call it directly with temporary roots.
package final class SystemHelperService: NSObject, SystemHelperXPC, @unchecked Sendable {
    package let roots: SystemRoots
    package let store: HeldStore
    /// The connecting user, from the kernel's audit token.
    package let client: uid_t
    /// Moving, restoring and purging need an administrator, as installing the helper did.
    package let administrator: Bool
    package var census: @Sendable () -> SystemCensus = { SystemCensus.capture() }
    package var clock: @Sendable () -> Date = { Date() }
    package var purger: @Sendable () -> Int32 = SystemHelperService.purgeCache

    /// One action at a time across every connection, so two holds can't race over the same folder.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var purged = Date.distantPast

    package init(roots: SystemRoots = SystemRoots(), client: uid_t, administrator: Bool) {
        self.roots = roots
        store = HeldStore(root: roots.held, owner: roots.owner)
        self.client = client
        self.administrator = administrator
    }

    package func version(reply: @escaping @Sendable (Int) -> Void) { reply(SystemHelperVersion.current) }

    package func measure(reply: @escaping @Sendable (Data?, String?) -> Void) {
        answer(reply) { roots.measure(client: client) }
    }

    package func candidates(reply: @escaping @Sendable (Data?, String?) -> Void) {
        answer(reply) {
            let gate = SystemGate(roots: roots, now: clock())
            return gate.candidates(census: census(), deadline: Date().addingTimeInterval(600))
        }
    }

    package func hold(_ request: Data, reply: @escaping @Sendable (Data?, String?) -> Void) {
        answer(reply) {
            try requireAdministrator()
            guard request.count < 64 << 10,
                let request = try? JSONDecoder().decode(SystemHoldRequest.self, from: request)
            else { throw SystemRefusal("The request isn’t one the helper understands.") }
            return try Self.lock.withLock {
                let now = clock()
                let checked = try SystemGate(roots: roots, now: now).check(
                    request.cleanup, path: request.path, hours: request.hours, census: census(),
                    deadline: Date().addingTimeInterval(600))
                guard checked.candidate.fingerprint == request.fingerprint else {
                    throw SystemRefusal("It changed after MUTX found it.")
                }
                return try store.hold(checked, request, date: now)
            }
        }
    }

    package func restore(_ id: String, reply: @escaping @Sendable (String?) -> Void) {
        refuse(reply) {
            try requireAdministrator()
            _ = try Self.lock.withLock { try store.restore(id) }
        }
    }

    package func purge(_ id: String, graceHours: Int, reply: @escaping @Sendable (String?) -> Void) {
        refuse(reply) {
            try requireAdministrator()
            _ = try Self.lock.withLock { try store.purge(id, graceHours: graceHours, now: clock()) }
        }
    }

    package func held(reply: @escaping @Sendable (Data?, String?) -> Void) {
        answer(reply) { store.held() }
    }

    package func purgePageCache(reply: @escaping @Sendable (String?) -> Void) {
        refuse(reply) {
            try requireAdministrator()
            try Self.lock.withLock {
                let now = clock()
                guard now.timeIntervalSince(Self.purged) >= 5 else {
                    throw SystemRefusal("The page cache was purged less than five seconds ago.")
                }
                Self.purged = now
                guard purger() == 0 else { throw SystemRefusal("purge didn’t finish.") }
            }
        }
    }

    private func requireAdministrator() throws {
        guard administrator else { throw SystemRefusal("Only an administrator can change system areas.") }
    }

    private func answer<T: Encodable>(_ reply: @Sendable (Data?, String?) -> Void, _ work: () throws -> T) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            reply(try encoder.encode(try work()), nil)
        } catch { reply(nil, error.localizedDescription) }
    }

    private func refuse(_ reply: @Sendable (String?) -> Void, _ work: () throws -> Void) {
        do {
            try work()
            reply(nil)
        } catch { reply(error.localizedDescription) }
    }

    /// `/usr/sbin/purge`, the only program the helper runs, with no arguments.
    package static func purgeCache() -> Int32 {
        var pid: pid_t = 0
        let program = strdup("/usr/sbin/purge")
        defer { free(program) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [program, nil]
        let status = posix_spawn(&pid, "/usr/sbin/purge", nil, nil, &arguments, nil)
        guard status == 0 else { return status }
        var result: Int32 = 0
        while waitpid(pid, &result, 0) < 0 && errno == EINTR {}
        return result
    }
}
