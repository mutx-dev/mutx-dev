import Darwin
import Foundation

func modifiedDate(_ info: stat) -> Date {
    Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
}

private struct FileIdentity: Hashable, Sendable {
    let key: DiskKey
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    init(_ info: stat) {
        key = DiskKey(info)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

public struct InventoryCandidate: Identifiable, Hashable, Sendable {
    public var id: String { url.path }
    public var rootID: String { root.id }
    public let url: URL
    public let bytes: Int64
    public let logicalBytes: Int64
    public let lastModified: Date
    public let evidence: String
    fileprivate let root: InventoryRoot
    fileprivate let parent: DiskKey
    fileprivate let name: String
    private let identity: FileIdentity

    init?(root: InventoryRoot, key: DiskKey, name: String, info: stat, now: Date) {
        let protected =
            UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE) | UInt32(UF_APPEND)
            | UInt32(SF_APPEND) | UInt32(SF_DATALESS)
        guard info.st_dev == key.device, info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0,
            info.st_flags & protected == 0,
            modifiedDate(info) <= now.addingTimeInterval(-14 * 86_400),
            !name.hasPrefix("."), !name.contains("/"), !name.utf8.contains(0), !TidyPolicy.keeps(name),
            let evidence = root.evidence(for: name)
        else { return nil }
        self.root = root
        self.parent = key
        self.name = name
        self.identity = FileIdentity(info)
        self.url = root.url.appendingPathComponent(name, isDirectory: false)
        self.bytes = info.st_blocks * 512
        self.logicalBytes = info.st_size
        self.lastModified = modifiedDate(info)
        self.evidence = evidence
    }
}

extension InventoryRoot {
    fileprivate func evidence(for name: String) -> String? {
        let directory = url.lastPathComponent
        let parent = url.deletingLastPathComponent().lastPathComponent
        let lower = name.lowercased()
        switch review {
        case .none:
            return nil
        case .logs:
            guard [".claude", ".codex"].contains(parent), ["log", "logs", "debug"].contains(directory)
            else { return nil }
            if parent == ".claude", directory == "debug", lower.hasSuffix(".txt"),
                UUID(uuidString: String(name.dropLast(4))) != nil
            {
                return "Claude debug log with a session UUID"
            }
            if lower.hasSuffix(".log") { return "Agent log in \(parent)/\(directory)" }
            if let dot = lower.lastIndex(of: "."), lower[..<dot].hasSuffix(".log") {
                let rotation = lower[lower.index(after: dot)...]
                if !rotation.isEmpty && rotation.utf8.allSatisfy({ (48...57).contains($0) }) {
                    return "Rotated agent log in \(parent)/\(directory)"
                }
            }
        case .captures, .automationCaptures:
            guard [".png", ".jpg", ".jpeg", ".webp"].contains(where: lower.hasSuffix) else { return nil }
            if review == .captures, directory.lowercased() == "screenshots" {
                return "Image in the Screenshots folder"
            }
            let prefixes = [
                "codex-screenshot-", "playwright-screenshot-", "codex-capture-", "playwright-capture-",
            ]
            if review == .automationCaptures, directory == "T", prefixes.contains(where: lower.hasPrefix) {
                return "Named automation capture in user temporary storage"
            }
        }
        return nil
    }
}

extension Inventory {
    /// Call immediately before the action. A candidate is tied to both its original parent and its inode.
    public static func validate(_ candidate: InventoryCandidate, now: Date = Date()) throws -> URL {
        guard !insideGitWorkTree(candidate.root.url) else { throw POSIXError(.EPERM) }
        let (fd, key) = try openRoot(candidate.root.url)
        defer { close(fd) }
        var info = stat()
        guard key == candidate.parent, TidyPolicy.permitsReview(of: candidate.url),
            fstatat(fd, candidate.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
            InventoryCandidate(root: candidate.root, key: key, name: candidate.name, info: info, now: now)
                == candidate
        else { throw POSIXError(.ESTALE) }
        return candidate.url
    }
}
