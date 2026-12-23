import Foundation

extension TidyEngine {
    /// Where the running rule keeps what it has found, so a rule that runs out of time still reports it.
    @TaskLocal static var found: FoundSoFar?
}

/// Findings of one rule, kept as they are checked.
final class FoundSoFar: @unchecked Sendable {
    private let lock = NSLock()
    private var findings = [TidyFinding]()

    func add(_ finding: TidyFinding) { lock.withLock { findings.append(finding) } }
    var all: [TidyFinding] { lock.withLock { findings } }
}

/// Checks under way across every rule of every survey. They read folders on the cooperative pool's threads, so half
/// the cores stay free for the Git, process and timer work other rules wait on.
private actor SearchSlots {
    static let shared = SearchSlots(max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    private var free: Int
    private var waiting = [CheckedContinuation<Void, Never>]()

    init(_ count: Int) { free = count }

    func take() async {
        if free > 0 {
            free -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    func give() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

extension TidyRule {
    /// Checks each candidate, several at once, and returns the findings in the candidates' order. A candidate whose
    /// check throws or returns nil isn't a finding.
    func search<Candidate: Sendable>(
        _ candidates: [Candidate], _ check: @escaping @Sendable (Candidate) async throws -> TidyFinding?
    ) async throws -> [TidyFinding] {
        var results = [TidyFinding?](repeating: nil, count: candidates.count)
        await withTaskGroup(of: (Int, TidyFinding?).self) { group in
            var next = 0
            func start() {
                guard next < candidates.count, !Task.isCancelled else { return }
                let index = next
                next += 1
                group.addTask {
                    await SearchSlots.shared.take()
                    var finding: TidyFinding?
                    if !Task.isCancelled { finding = try? await check(candidates[index]) }
                    await SearchSlots.shared.give()
                    if let finding { TidyEngine.found?.add(finding) }
                    return (index, finding)
                }
            }
            for _ in 0..<TidyEngine.concurrentRules { start() }
            while let (index, finding) = await group.next() {
                results[index] = finding
                start()
            }
        }
        try Task.checkCancellation()
        return results.compactMap { $0 }
    }
}
