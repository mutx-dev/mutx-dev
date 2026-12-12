import Testing
@testable import MUTXCore

struct DiffTests {
    @Test func numbersSkipHeadersAndFollowHunks() {
        let patch = Patch(
            text: """
                diff --git a/File b/File
                --- a/File
                +++ b/File
                @@ -1,2 +1,3 @@
                 context
                -old
                +new
                +++also
                @@ -27 +28 @@
                -gone
                +replacement
                \\ No newline at end of file
                """, truncated: false, binary: false)
        #expect(patch.lines.map(\.before) == [nil, 1, 2, nil, nil, nil, 27, nil, nil])
        #expect(patch.lines.map(\.after) == [nil, 1, nil, 2, 3, nil, nil, 28, nil])
        #expect(patch.lines[4].text == "++also")
    }

    @Test func ordinaryDocumentDividersAreNotConflicts() {
        let patch = Patch(text: "@@ -0,0 +1 @@\n+=======\n", truncated: false, binary: false)
        #expect(patch.lines.last?.style == .added)
    }
}
