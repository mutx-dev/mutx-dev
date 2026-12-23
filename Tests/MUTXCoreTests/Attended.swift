import Testing

@testable import MUTXCore

/// Runs each test as work a person is waiting for. Tests start at the default priority, which MUTX treats as unattended:
/// on a busy Mac its Git processes then starve until they time out.
struct AttendedTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await withoutActuallyEscaping(function) { function in
            try await Task(priority: .attended) { try await function() }.value
        }
    }
}

extension Trait where Self == AttendedTrait {
    static var attended: Self { Self() }
}
