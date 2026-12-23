import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct CompareCopiesTests {
    @Test func compareStreamsTheLastChunkAndRejectsChangedFiles() async throws {
        let f = try TidyFixture()
        _ = try f.file("home/Library/Safari/Bookmarks.plist", "")
        let contents = String(repeating: "a", count: 603_593)
        let kept = try f.file("home/Movies/Flight.mov", contents + "y")
        _ = try f.file("home/Downloads/Flight (1).mov", contents + "y")
        _ = try f.file("home/Downloads/Flight (2).mov", contents + "n")
        let context = f.context()
        let review = await SpaceReview.copies(context)
        let first = try #require(review.items.first { $0.url.lastPathComponent == "Flight (1).mov" })
        let second = try #require(review.items.first { $0.url.lastPathComponent == "Flight (2).mov" })
        let identical = try await review.compare(first, in: context)
        let different = try await review.compare(second, in: context)
        #expect(identical.equal && !different.equal)
        #expect(review.verifiedCopies.isEmpty)
        let matched = try #require(first.finding)
        #expect(review.comparing([identical, different]).verifiedCopies == [matched])
        try Data((contents + "y").utf8).write(to: kept, options: .atomic)
        await #expect(throws: Failure.self) {
            try await review.compare(first, in: context)
        }
    }

    @Test func sharedToolDataOffersAdviceOnly() async throws {
        let fixture = try TidyFixture()
        let url = try fixture.file("home/Library/Caches/llama.cpp/model")
        try Data(repeating: 7, count: 2 << 20).write(to: url)
        let review = await SpaceReview.aiData(fixture.context())
        #expect(review.items.contains { $0.url.path == url.deletingLastPathComponent().path })
        #expect(review.findings.isEmpty)
        #expect(review.items.allSatisfy { $0.finding == nil && $0.groups.isEmpty })
    }
}
