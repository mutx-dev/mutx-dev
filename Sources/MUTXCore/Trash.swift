import Darwin
import Foundation

package enum ReviewedItem: Identifiable, Sendable {
    case file(InventoryCandidate)
    case build(BuildReview)

    package var id: String { url.path }
    package var url: URL {
        switch self {
        case .file(let candidate): candidate.url
        case .build(let review): review.url
        }
    }
    package var bytes: Int64 {
        switch self {
        case .file(let candidate): candidate.bytes
        case .build(let review): review.bytes
        }
    }

    func verify() async throws {
        switch self {
        case .file(let file): _ = try Inventory.validate(file)
        case .build(let build): try await build.revalidate()
        }
    }
}

package struct TrashResult: Sendable {
    package private(set) var moved = 0
    package private(set) var receipts = [TrashReceipt]()
    package private(set) var skipped = [String]()

    /// The caller must display the exact items and obtain confirmation before calling this method.
    package static func move(_ items: [ReviewedItem], useBollard: Bool) async throws -> Self {
        let activity = useBollard ? try await BollardActivity.read() : nil
        return try await perform(
            items, activity: activity, checkOpen: checkOpen,
            trash: { url in
                var result: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                return result as URL?
            })
    }

    static func perform(
        _ items: [ReviewedItem], activity: BollardActivity?,
        checkOpen: ([ReviewedItem]) async throws -> Void, trash: (URL) throws -> URL?
    ) async throws -> Self {
        guard !items.isEmpty else { return Self() }
        var result = Self()
        var pending: [ReviewedItem] = []
        for item in items {
            try Task.checkCancellation()
            do {
                guard activity?.touches(item.url) != true else { throw Failure("In use according to Bollard.") }
                try await item.verify()
                pending.append(item)
            } catch {
                result.skipped.append("\(item.url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        if !pending.isEmpty { try await checkOpen(pending) }
        for item in pending {
            do {
                try Task.checkCancellation()
                let (fd, parent) = try openRoot(item.url.deletingLastPathComponent())
                defer { close(fd) }
                try await item.verify()
                let target = try trash(item.url)
                result.moved += 1
                if let target,
                    let receipt = try? TrashReceipt(original: item.url, parent: parent, target: target)
                {
                    result.receipts.append(receipt)
                }
            } catch {
                result.skipped.append("\(item.url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Check only the selected names. A busy or ambiguous batch stays in place.
    static func checkOpen(_ items: [ReviewedItem]) async throws {
        var arguments = ["-nP", "-t"]
        if items.count == 1, case .build = items[0] {
            arguments += ["+D", items[0].url.path]
        } else {
            guard
                !items.contains(where: {
                    if case .build = $0 { return true }; return false
                })
            else {
                throw Failure("Review one build cache at a time.")
            }
            arguments += ["--"] + items.map(\.url.path)
        }
        let check = try await Command.run(
            "/usr/sbin/lsof", arguments, in: URL(fileURLWithPath: "/"),
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"],
            timeout: 30, limit: 64 * 1024)
        guard check.status == 1 && check.out.isEmpty && check.err.isEmpty && !check.truncated else {
            throw Failure(
                "A file may be open, or macOS couldn’t check the selection. Close the files or review fewer at once."
            )
        }
    }
}

/// A session-only undo. Never overwrite a new file, follow a replacement parent or restore a different item.
package struct TrashReceipt: Sendable {
    package let original: URL
    private let parent: DiskKey
    private let target: URL
    private let identity: DiskKey
    private let changed: timespec

    init(original: URL, parent: DiskKey, target: URL) throws {
        self.original = original
        self.parent = parent
        self.target = target
        var info = stat()
        guard lstat(target.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        identity = DiskKey(info)
        changed = info.st_ctimespec
    }

    package func restore() throws {
        let (from, _) = try openTrash(target.deletingLastPathComponent())
        defer { close(from) }
        let (to, key) = try openRoot(original.deletingLastPathComponent())
        defer { close(to) }
        var info = stat()
        guard key == parent, fstatat(from, target.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
            identity == DiskKey(info), changed.tv_sec == info.st_ctimespec.tv_sec,
            changed.tv_nsec == info.st_ctimespec.tv_nsec
        else { throw Failure("The item or its original folder has changed. Check Trash in Finder.") }
        guard
            renameatx_np(from, target.lastPathComponent, to, original.lastPathComponent, UInt32(RENAME_EXCL))
                == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
