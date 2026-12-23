import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct TrashTests {
    private final class Files {
        let home = StorageLocation.physical(URL.temporaryDirectory).appendingPathComponent(UUID().uuidString)
        var shots: URL { home.appendingPathComponent("Pictures/Screenshots") }
        var image: URL { shots.appendingPathComponent("Screen shot.png") }
        var trash: URL { home.appendingPathComponent("Test Trash") }
        var moved: URL { trash.appendingPathComponent(image.lastPathComponent) }
        let item: ReviewedItem

        init() throws {
            let folder = home.appendingPathComponent("Pictures/Screenshots")
            let path = folder.appendingPathComponent("Screen shot.png")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent("Test Trash"), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: path)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: path.path)
            let locations = StorageLocation.locations(for: [.captures], home: home)
            let snapshot = try StorageSnapshot(at: Date(), locations: locations)
            item = .file(try #require(snapshot.rows.first?.summary.candidates.first))
        }

        func move(_ source: URL) throws -> URL? {
            try FileManager.default.moveItem(at: source, to: moved)
            return moved
        }

        deinit { try? FileManager.default.removeItem(at: home) }
    }

    @Test func bollardPathsAreComponentBoundedAndProtectActiveSelections() async throws {
        let files = try Files()
        let paths = [
            ["directory": files.shots.path, "command": "ignored"], ["directory": "/"], ["directory": ""],
        ]
        let active = try BollardActivity(data: JSONEncoder().encode(paths))
        #expect(active.count == 1)
        #expect(active.touches(files.image))
        #expect(active.touches(files.home))
        #expect(!active.touches(files.home.appendingPathComponent("Pictures/Screenshots-archive")))
        let result = try await TrashResult.perform(
            [files.item], activity: active,
            checkOpen: { _ in Issue.record("No open-file check needed for excluded items") }, trash: files.move)
        #expect(result.moved == 0 && result.skipped.count == 1)
        #expect(FileManager.default.fileExists(atPath: files.image.path))
    }

    @Test func aChangeDuringConfirmationLeavesTheReplacementAlone() async throws {
        let files = try Files()
        let result = try await TrashResult.perform(
            [files.item], activity: nil,
            checkOpen: { _ in
                try Data("new image".utf8).write(to: files.image, options: .atomic)
            }, trash: files.move)
        #expect(result.moved == 0 && result.skipped.count == 1)
        #expect(try String(contentsOf: files.image, encoding: .utf8) == "new image")
    }

    @Test func undoIsExclusiveAndTiedToTheTrashedItem() async throws {
        let files = try Files()
        let result = try await TrashResult.perform(
            [files.item], activity: nil, checkOpen: { _ in }, trash: files.move)
        #expect(result.moved == 1 && result.skipped.isEmpty)
        let receipt = try #require(result.receipts.first)
        try Data("different".utf8).write(to: files.image)
        #expect(throws: (any Error).self) { try receipt.restore() }
        #expect(try String(contentsOf: files.image, encoding: .utf8) == "different")
        try FileManager.default.removeItem(at: files.image)
        try receipt.restore()
        #expect(try String(contentsOf: files.image, encoding: .utf8) == "fixture")
        #expect(!FileManager.default.fileExists(atPath: files.moved.path))
        #expect(throws: (any Error).self) { try receipt.restore() }
    }

    @Test func undoRejectsAReplacementInTrash() async throws {
        let files = try Files()
        let result = try await TrashResult.perform(
            [files.item], activity: nil, checkOpen: { _ in }, trash: files.move)
        let receipt = try #require(result.receipts.first)
        try Data("new".utf8).write(to: files.moved, options: .atomic)
        #expect(throws: (any Error).self) { try receipt.restore() }
        #expect(!FileManager.default.fileExists(atPath: files.image.path))
    }

    @Test func openFilesAreBlockedBeforeMoving() async throws {
        let files = try Files()
        let handle = try FileHandle(forReadingFrom: files.image)
        await #expect(throws: Failure.self) {
            try await TrashResult.checkOpen([files.item])
        }
        try handle.close()
        try await TrashResult.checkOpen([files.item])
        #expect(FileManager.default.fileExists(atPath: files.image.path))
    }

    @Test func optionalAndOverlappingFolderScopesNeverReadUnselectedRoots() throws {
        let files = try Files()
        let noFolders = StorageLocation.locations(for: [.codex], folders: [files.shots], home: files.home)
        #expect(noFolders.allSatisfy { $0.group == .codex })
        let nested = StorageLocation.locations(
            for: [.captures, .folders],
            folders: [files.shots, files.shots, files.home, files.home.appendingPathComponent("Pictures")],
            home: files.home)
        #expect(nested.count == 2)
        let report = try StorageSnapshot(at: Date(), locations: nested)
        #expect(report.rows.reduce(0) { $0 + $1.summary.fileCount } == 1)
        #expect(report.sizes.keys.allSatisfy { !$0.contains(files.home.lastPathComponent) })
        #expect(
            StorageLocation.physical(URL(filePath: "/var/folders/AB/T")).path == "/private/var/folders/AB/T")
    }
}
