import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct SearchTests {
    /// Finds a folder per name, in the names' order. A name of "slow" never finishes.
    private struct NamedRule: TidyRule {
        let fixture: TidyFixture
        let names: [String]
        let id = "named"
        let title = "Named"
        let summary = "Named folders."
        let group = TidyGroup.temporary
        let safety = TidySafety.regenerable
        let defaultHours = 0

        func territory(in context: TidyContext) -> [URL] { [context.home] }

        func findings(in context: TidyContext) async throws -> [TidyFinding] {
            try await search(names) { name in
                if name == "slow" { try await Task.sleep(for: .seconds(600)) }
                if name == "broken" { throw Failure("Not a finding.") }
                return try fixture.finding(fixture.folder("home/\(name)"), rule: id)
            }
        }

        func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}
    }

    @Test func aRuleThatRunsOutOfTimeKeepsWhatItFound() async throws {
        let fixture = try TidyFixture()
        let rule = NamedRule(fixture: fixture, names: ["one", "slow", "two"])
        let survey = await TidyEngine.survey(fixture.context(), rules: [rule], seconds: 5, saveSnapshot: false)
        let outcome = try #require(survey.outcomes.first)
        #expect(outcome.problem == "Stopped after 5 seconds.")
        #expect(Set(outcome.findings.map(\.title)).count == 2)
    }

    @Test func findingsKeepTheirOrderAndFailedChecksAreLeftOut() async throws {
        let fixture = try TidyFixture()
        let names = (0..<40).map { $0 == 7 ? "broken" : "folder-\($0)" }
        let found = try await NamedRule(fixture: fixture, names: names).findings(in: fixture.context())
        #expect(
            found.compactMap { $0.url?.lastPathComponent } == names.filter { $0 != "broken" })
    }

    @Test func recordedFoldersAreReadFromAnywhereInTheText() {
        let text = #"{"cwd":"/a/b"} x "cwd": "/c \"d" "relocatedCwd":"/e" "cwd":"relative" "cwd":"/cut"#
        #expect(AgentRule.recordedFolders(Data(text.utf8)) == ["/a/b", "/c \"d", "/e"])
        #expect(AgentRule.recordedFolders(Data()).isEmpty)
    }
}
