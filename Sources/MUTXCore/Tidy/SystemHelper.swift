import Foundation
import MUTXSystem
import ServiceManagement

/// MUTX's optional root helper, as the engine sees it. Tests replace it with a fake.
package protocol SystemHelping: Sendable {
    /// True once the person turned the helper on and approved it in Login Items.
    var available: Bool { get }
    func measure() async throws -> [SystemMeasurement]
    func candidates() async throws -> [SystemCandidate]
    func hold(_ request: SystemHoldRequest) async throws -> SystemHeldItem
    func restore(_ id: String) async throws
    func purge(_ id: String, graceHours: Int) async throws
    func held() async throws -> [SystemHeldItem]
    func purgePageCache() async throws
}

/// The helper over XPC. Each call opens a connection that checks the helper's signature, compares interface
/// versions and closes when the reply arrives.
package struct SystemHelperClient: SystemHelping {
    package static let live = SystemHelperClient()
    /// The daemon `SMAppService` registers from `Contents/Library/LaunchDaemons`.
    package static var service: SMAppService { .daemon(plistName: SystemNames.helperPlist) }

    package var available: Bool { Self.service.status == .enabled }

    package func measure() async throws -> [SystemMeasurement] {
        try decode(try await data { $0.measure(reply: $1) })
    }

    package func candidates() async throws -> [SystemCandidate] {
        try decode(try await data { $0.candidates(reply: $1) })
    }

    package func hold(_ request: SystemHoldRequest) async throws -> SystemHeldItem {
        let payload = try JSONEncoder().encode(request)
        return try decode(try await data { $0.hold(payload, reply: $1) })
    }

    package func restore(_ id: String) async throws { try await done { $0.restore(id, reply: $1) } }

    package func purge(_ id: String, graceHours: Int) async throws {
        try await done { $0.purge(id, graceHours: graceHours, reply: $1) }
    }

    package func held() async throws -> [SystemHeldItem] { try decode(try await data { $0.held(reply: $1) }) }

    package func purgePageCache() async throws { try await done { $0.purgePageCache(reply: $1) } }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    private func data(
        _ call: @escaping @Sendable (any SystemHelperXPC, @escaping @Sendable (Data?, String?) -> Void) -> Void
    ) async throws -> Data {
        try await connect { proxy, finish in
            call(proxy) { data, problem in
                if let data {
                    finish(.success(data))
                } else {
                    finish(.failure(SystemRefusal(problem ?? "No answer.")))
                }
            }
        }
    }

    private func done(
        _ call: @escaping @Sendable (any SystemHelperXPC, @escaping @Sendable (String?) -> Void) -> Void
    ) async throws {
        _ = try await connect { proxy, finish in
            call(proxy) { problem in
                finish(problem.map { .failure(SystemRefusal($0)) } ?? .success(Data()))
            }
        }
    }

    private func connect(
        _ call:
            @escaping @Sendable (any SystemHelperXPC, @escaping @Sendable (Result<Data, any Error>) -> Void) ->
            Void
    ) async throws -> Data {
        guard available else {
            throw SystemRefusal("The system helper is off. Turn on Measure and tidy system areas in Settings.")
        }
        let app = TidyJournal.identifier
        let connection = NSXPCConnection(machServiceName: SystemNames.helper(of: app), options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: SystemHelperXPC.self)
        connection.setCodeSigningRequirement(SystemNames.helperRequirement(app: app))
        connection.resume()
        defer { connection.invalidate() }
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { once.finish(.failure($0)) }
            // An XPC proxy may be used from any thread.
            guard let typed = proxy as? any SystemHelperXPC else {
                once.finish(.failure(SystemRefusal("The system helper didn’t answer.")))
                return
            }
            nonisolated(unsafe) let helper = typed
            helper.version { version in
                guard version == SystemHelperVersion.current else {
                    once.finish(
                        .failure(
                            SystemRefusal("The system helper is from another MUTX version. Turn it off and on.")
                        ))
                    return
                }
                call(helper) { once.finish($0) }
            }
        }
    }
}

/// Resumes a continuation exactly once, whichever of the reply and the connection's error handler comes first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?

    func set(_ continuation: CheckedContinuation<Data, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func finish(_ result: Result<Data, any Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}

extension TidyEntry {
    /// True for an item the system helper holds, rather than one in Trash. Undo and purge go through the helper.
    package var held: Bool { trashed?.hasPrefix(SystemRoots.heldFolder + "/") == true }
}
