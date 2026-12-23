import Foundation
import Testing

@testable import MUTXCore

/// Off unless `MUTX_PURGE_BENCH` is `purge` or `trash`. Acts on 2,000 items that rebuild themselves, half folders of
/// 50 files and half single files, in a disposable fixture, and prints how long the run took to return and how long
/// until the space was free: emptying the purge folder, or the run's Empty Trash.
@Suite(.attended) struct PurgeBenchmark {
    static let mode = ProcessInfo.processInfo.environment["MUTX_PURGE_BENCH"]

    @Test(.enabled(if: mode != nil), .timeLimit(.minutes(30))) func sweepOfItemsThatRebuildThemselves()
        async throws
    {
        let purge = Self.mode == "purge"
        let fixture = try TidyFixture()
        let manager = FileManager.default
        var urls = [URL]()
        for index in 0..<1000 {
            let folder = try fixture.folder("home/scratch/tmp-\(index)")
            for file in 0..<50 {
                try Data("x".utf8).write(to: folder.appending(path: "f\(file)"))
            }
            urls.append(folder)
            urls.append(try fixture.file("home/scratch/file-\(index).log"))
        }
        let findings = try urls.map { try fixture.finding($0, rule: "scratch") }
        let executor = fixture.executor([StubRule(id: "scratch")], purge: purge)
        let started = ContinuousClock.now
        let run = await executor.apply(
            TidyPlan(findings: findings, created: Date()), trigger: .manual, context: fixture.context())
        let acted = started.duration(to: .now)
        if purge {
            await Purger.shared.drained()
        } else {
            let emptied = await TidyJournal(directory: fixture.support).empty(run: run.id, now: Date())
            #expect(emptied.left == 0)
        }
        let freed = started.duration(to: .now)
        #expect(run.entries.count == 2000 && run.skipped.isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
        let seconds = { (duration: Duration) in
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        print(
            String(
                format: "PURGE-BENCH mode=%@ items=%d act=%.3fs freed=%.3fs items/s=%.0f", Self.mode ?? "",
                run.entries.count, seconds(acted), seconds(freed), Double(run.entries.count) / seconds(acted)))
    }
}
