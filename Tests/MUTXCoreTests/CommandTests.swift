import Darwin
import Foundation
import Testing
import os
@testable import MUTXCore

struct CommandTests {
    private let directory = URL(fileURLWithPath: "/private/tmp")

    @Test func launchesDirectlyWithExactEnvironmentAndDirectory() async throws {
        let env = try await Command.run("/usr/bin/env", [], in: directory, environment: ["EXACT": "a=b"])
        #expect(env.out == Data("EXACT=a=b\n".utf8))
        let pwd = try await Command.run("/bin/pwd", [], in: directory, environment: [:])
        #expect(pwd.out == Data("/private/tmp\n".utf8))
        let literal = "$(pwd) * ; $HOME"
        let echo = try await Command.run("/bin/echo", [literal], in: directory, environment: [:])
        #expect(echo.out == Data("\(literal)\n".utf8))
    }

    /// Runs `work` at `level` without awaiting its task, which would raise the task to the test's priority.
    private func at<T: Sendable>(_ level: TaskPriority, _ work: @escaping @Sendable () async throws -> T)
        async throws -> T
    {
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: level) {
                do { continuation.resume(returning: try await work()) } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @Test func childrenRunAtTheCallersPriority() async throws {
        func priority(_ level: TaskPriority) async throws -> Int {
            let result = try await at(level) { [directory] in
                try await Command.run(
                    "/bin/sh", ["-c", "/bin/ps -o pri= -p $$"], in: directory, environment: [:])
            }
            return try #require(
                Int(String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            )
        }
        let background = try await priority(.background)
        let polite = try await priority(.utility)
        let person = try await priority(.attended)
        #expect(background < polite && polite < person)
        // Only a person's work runs above utility.
        #expect(try await priority(.medium) == polite)
    }

    @Test func onlyAttendedWorkKeepsItsUrgency() async throws {
        #expect(try await at(.high) { TaskPriority.caller } == .attended)
        #expect(try await at(.userInitiated) { TaskPriority.caller } == .attended)
        #expect(try await at(.medium) { TaskPriority.caller } == .unattended)
        #expect(try await at(.utility) { TaskPriority.caller } == .unattended)
        #expect(try await at(.background) { TaskPriority.caller } == .background)
        // A person awaiting unattended work raises it, so the commands it starts run attended too.
        let raised = try await at(.attended) {
            await Task.detached(priority: .unattended) { TaskPriority.caller }.value
        }
        #expect(raised == .attended)
    }

    @Test(.attended) func drainsBothStreamsWhileWritingBinaryInput() async throws {
        let bytes = Data(repeating: 0, count: 2 * 1024 * 1024) + Data([0xff, 0, 0x80])
        let script = "/usr/bin/head -c 2097152 /dev/zero >&2; /bin/cat; exit 17"
        let result = try await Command.run(
            "/bin/sh", ["-c", script], in: directory, environment: [:],
            input: bytes, timeout: 5)
        #expect(result.status == 17)
        #expect(result.out == bytes)
        #expect(result.err == Data(repeating: 0, count: 2 * 1024 * 1024))
        #expect(!result.truncated)
    }

    @Test func continuesStreamingBeyondCaptureLimit() async throws {
        let stream = OSAllocatedUnfairLock(initialState: Data())
        let result = try await Command.run(
            "/bin/sh", ["-c", "printf hello; printf world >&2"], in: directory, environment: [:], limit: 3
        ) { chunk in stream.withLock { $0.append(chunk) } }
        #expect(result.truncated)
        #expect(result.out.count + result.err.count == 3)
        #expect(stream.withLock { $0.sorted() } == "helloworld".utf8.sorted())
    }

    @Test func childReceivesSignalsNormally() async throws {
        let result = try await Command.run(
            "/bin/sh", ["-c", "kill -TERM $$"], in: directory, environment: [:])
        #expect(result.status == 128 + SIGTERM)
    }

    @Test func childMayCloseStdinEarly() async throws {
        let result = try await Command.run(
            "/usr/bin/true", [], in: directory, environment: [:],
            input: Data(repeating: 1, count: 1_000_000))
        #expect(result.status == 0)
    }

    @Test(.attended) func inheritedPipesDoNotDelayExit() async throws {
        let result = try await Command.run(
            "/bin/sh", ["-c", "/bin/sleep 2 & printf done"],
            in: directory, environment: [:], timeout: 1)
        #expect(result.out == Data("done".utf8))
    }

    @Test func launchFailureNamesTheExecutable() async {
        do {
            _ = try await Command.run("/missing-executable", [], in: directory, environment: [:])
            Issue.record("Expected a launch error")
        } catch {
            #expect(error.localizedDescription.contains("/missing-executable"))
        }
    }

    @Test func timeoutStopsBlockedInput() async {
        do {
            _ = try await Command.run(
                "/bin/sleep", ["10"], in: directory, environment: [:],
                input: Data(repeating: 0, count: 1_000_000), timeout: 0.1)
            Issue.record("Expected a timeout")
        } catch {
            #expect(error.localizedDescription.contains("timed out"))
        }
    }

    @Test(.attended, arguments: [Int32(0), Int32(17)])
    func returningFromACheckStopsItsBackgroundHelpers(status: Int32) async throws {
        let result = try await Command.run(
            "/bin/sh", ["-c", "/bin/sleep 8 & echo $!; exit \(status)"],
            in: directory, environment: [:], timeout: 3)
        let child = try #require(
            Int32(String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .newlines)))
        #expect(result.status == status)
        try await expectExit(child)
    }

    private func expectExit(_ child: Int32) async throws {
        for _ in 0..<100 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    @Test(.attended) func cancellationStopsTheProcessGroup() async throws {
        let (output, stream) = AsyncStream<Data>.makeStream()
        let task = Task {
            defer { stream.finish() }
            return try await Command.run(
                "/bin/sh", ["-c", "/bin/sleep 10 & echo $!; wait"],
                in: directory, environment: [:], timeout: 3
            ) { stream.yield($0) }
        }
        var chunks = output.makeAsyncIterator()
        let first = try #require(await chunks.next())
        let child = try #require(
            Int32(String(decoding: first, as: UTF8.self).trimmingCharacters(in: .newlines)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await expectExit(child)
    }
}
