import Darwin
import Foundation
import Testing

@testable import MUTXCore

private final class BuildFixture: Sendable {
    let root: URL
    let old = Date().addingTimeInterval(-15 * 86_400)
    let product = ".next/cache/webpack/client-production/index.pack.gz"
    var cache: URL { url(".next/cache/webpack") }

    init() async throws {
        let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try await git("init", "-q")
        try Data(".next/\n.turbo/\n.build/\ntarget/\n".utf8).write(to: url(".gitignore"))
        for name in ["package.json", "Cargo.toml", "Package.swift"] { try Data().write(to: url(name)) }
        try await git("add", "--", ".gitignore", "package.json", "Cargo.toml", "Package.swift")
        try await git("commit", "-qm", "Fixture")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func git(_ arguments: String...) async throws {
        _ = try await Git(at: root).run(arguments, timeout: 5)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func age(_ item: URL) throws {
        var current = item
        while current.path != root.path && current.path.hasPrefix(root.path + "/") {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: current.path)
            current.deleteLastPathComponent()
        }
    }

    func write(_ path: String, byte: UInt8 = 1) throws {
        let file = url(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 8_192).write(to: file)
        try age(file)
    }
}

@Test(.attended) func buildReviewAcceptsOnlySpecificOldProductsWithoutWritingToGit() async throws {
    let f = try await BuildFixture()
    let index = try Data(contentsOf: f.url(".git/index"))
    let fixtures = [
        (".next", ".next/cache/webpack", f.product),
        (".turbo", ".turbo/cache", ".turbo/cache/abcdef0123456789.tar.zst"),
        (
            "target", "target/debug/incremental",
            "target/debug/incremental/crate-a1b/s-abc-123-def/dep-graph.bin"
        ),
        (
            ".build", ".build/arm64-apple-macosx/release/ModuleCache",
            ".build/arm64-apple-macosx/release/ModuleCache/6X42/Foundation-QV7A.pcm"
        ),
        (
            ".build", ".build/out/SDKExplicitPrecompiledModules",
            ".build/out/SDKExplicitPrecompiledModules/LocalAuthentication-CYXXTF5L5QL83UIA06EF5UBE0.pcm"
        ),
        (
            ".build", ".build/out/ModuleCache.noindex",
            ".build/out/ModuleCache.noindex/20QOOI6VUMLAV/MachO-20RPYVQSX341K.pcm"
        ),
    ]
    for (group, directory, file) in fixtures {
        try f.write(file)
        let url = f.url(directory)
        #expect(BuildReview.candidates(in: f.url(group)).contains(where: { $0.path == url.path }))
        let review = try await BuildReview.evaluate(url)
        #expect(review.url == url)
        #expect(review.fileCount == 1)
        var info = stat()
        try #require(lstat(f.url(file).path, &info) == 0)
        #expect(review.bytes == info.st_blocks * 512)
        #expect(abs(review.lastModified.timeIntervalSince(f.old)) < 0.001)
        try await review.revalidate()
    }
    #expect(try Data(contentsOf: f.url(".git/index")) == index)
}

@Test(.attended) func buildReviewRechecksProtectedAncestorsAndChildNames() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    let review = try await BuildReview.evaluate(f.cache)
    try f.write(".mutx-keep")
    await #expect(throws: Failure.self) { try await review.revalidate() }
    try FileManager.default.removeItem(at: f.url(".mutx-keep"))
    try await review.revalidate()
    try f.write(".build/out/ModuleCache.noindex/UNREAD-Archive.pcm")
    await #expect(throws: Failure.self) {
        try await BuildReview.evaluate(f.url(".build/out/ModuleCache.noindex"))
    }
}

@Test(.attended) func buildReviewAllowsLinkedWorktreesAndRejectsDependencyCheckouts() async throws {
    let f = try await BuildFixture()
    try await f.git("worktree", "add", "--detach", "linked", "HEAD")
    try f.write("linked/" + f.product)
    let linked = f.url("linked/.next/cache/webpack")
    let review = try await BuildReview.evaluate(linked)
    try await review.revalidate()
    try await f.git("worktree", "add", "--detach", ".build/checkouts/nested", "HEAD")
    try f.write(".build/checkouts/nested/" + f.product)
    let nested = f.url(".build/checkouts/nested/.next/cache/webpack")
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(nested) }
}

@Test(.attended) func buildReviewRejectsSpecialFilesAndSymlinkedGitMarkers() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    let pack = f.url(".next/cache/webpack/client-production/1.pack")
    try #require(mkfifo(pack.path, 0o600) == 0)
    try f.age(pack.deletingLastPathComponent())
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    let manager = FileManager.default
    try manager.removeItem(at: pack)
    try f.age(pack.deletingLastPathComponent())
    _ = try await BuildReview.evaluate(f.cache)
    try manager.moveItem(at: f.url(".git"), to: f.url("metadata"))
    try manager.createSymbolicLink(at: f.url(".git"), withDestinationURL: f.url("metadata"))
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
}

@Test(.attended) func buildReviewRejectsNestedWorktreeInsideIgnoredOutput() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    let review = try await BuildReview.evaluate(f.cache)
    try await f.git("-C", ".next/cache", "init", "-q")
    try await f.git("-C", ".next/cache", "add", "--", "webpack/client-production/index.pack.gz")
    await #expect(throws: (any Error).self) { try await review.revalidate() }
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
}

@Test(.attended) func buildReviewRejectsUntrackedManifestUnignoredAndTrackedProducts() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    try Data().write(to: f.url(".gitignore"))
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    try Data(".next/\n".utf8).write(to: f.url(".gitignore"))
    try await f.git("rm", "--cached", "package.json")
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    try await f.git("add", "--", "package.json")
    let review = try await BuildReview.evaluate(f.cache)
    try await f.git("add", "-f", "--", f.product)
    await #expect(throws: (any Error).self) { try await review.revalidate() }
    try await f.git("commit", "-qm", "Track product")
    try await f.git("rm", "--cached", "--", f.product)
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
}

@Test(.attended) func buildReviewRejectsNewDescendantsAndSameSizeRewrites() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    let review = try await BuildReview.evaluate(f.cache)
    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: f.url(f.product).path)
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    try f.write(f.product, byte: 2)
    _ = try await BuildReview.evaluate(f.cache)
    await #expect(throws: (any Error).self) { try await review.revalidate() }
    try f.write(".next/cache/webpack/client-production/notes.txt")
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
}

@Test(.attended) func buildReviewDetectsReplacedAncestorsAndLinks() async throws {
    let f = try await BuildFixture()
    try f.write(f.product)
    let review = try await BuildReview.evaluate(f.cache)
    let manager = FileManager.default
    try manager.moveItem(at: f.url(".next"), to: f.url("prior"))
    try manager.createDirectory(at: f.url(".next"), withIntermediateDirectories: false)
    try manager.moveItem(at: f.url("prior/cache"), to: f.url(".next/cache"))
    _ = try await BuildReview.evaluate(f.cache)
    await #expect(throws: (any Error).self) { try await review.revalidate() }
    try manager.linkItem(at: f.url(f.product), to: f.url("linked"))
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    try manager.removeItem(at: f.url("linked"))
    let pack = f.url(".next/cache/webpack/client-production/0.pack.gz")
    try manager.createSymbolicLink(at: pack, withDestinationURL: f.url("package.json"))
    try f.age(pack.deletingLastPathComponent())
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
    try manager.removeItem(at: pack)
    try f.age(pack.deletingLastPathComponent())
    try manager.moveItem(at: f.url(".next"), to: f.url("other"))
    try manager.createSymbolicLink(at: f.url(".next"), withDestinationURL: f.url("other"))
    await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.cache) }
}

@Test(.attended) func buildReviewRejectsBroadFoldersAndRespectsCancellation() async throws {
    let f = try await BuildFixture()
    for path in [".git", "node_modules", "dist", ".build", "target", "target/debug", ".next/cache", ".cache"] {
        await #expect(throws: (any Error).self) { try await BuildReview.evaluate(f.url(path)) }
    }
    try f.write(f.product)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await BuildReview.evaluate(f.cache)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}
