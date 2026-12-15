import Darwin
import Foundation
import MUTXSystem

extension SpaceReview {
    /// Only a person's explicit Compare action can create this in-memory approval. The finding
    /// includes both paths and their metadata, so a new scan cannot reuse an old comparison.
    package struct Comparison: Sendable {
        fileprivate let candidate: TidyFinding
        package let equal: Bool
    }

    package func comparing(_ results: [Comparison]) -> Self {
        var copy = self
        copy.verifiedCopies = Set(results.filter(\.equal).map(\.candidate))
        return copy
    }

    /// Normal scans read metadata. This separate, cancellable operation streams one chosen pair.
    package func compare(_ item: Item, in context: TidyContext) async throws -> Comparison {
        guard let finding = item.finding, finding.rule == CopyReviewRule.ruleID,
            let url = finding.url, let other = item.compareWith,
            items.contains(where: { $0.finding == finding && $0.compareWith == other })
        else { throw Failure("Scan for copies again before comparing.") }
        let task = Task.detached(priority: .utility) {
            let rule = CopyReviewRule()
            let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
            let previous = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
            guard previous >= 0,
                setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
            else { throw Failure("MUTX couldn’t limit this comparison to local files.") }
            defer { setiopolicy_np(kind, IOPOL_SCOPE_THREAD, previous) }
            try Task.checkCancellation()
            guard try rule.retained(finding, in: context) == other else {
                throw Failure("The other file changed.")
            }
            let matches = try Self.equalContents(url, other, finding)
            try Task.checkCancellation()
            guard try rule.retained(finding, in: context) == other else { throw Failure("The files changed.") }
            return Comparison(candidate: finding, equal: matches)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func equalContents(_ first: URL, _ second: URL, _ finding: TidyFinding) throws -> Bool {
        let changed = Failure("One of the files changed or is no longer available locally.")
        func input(_ url: URL, _ expected: String?) throws -> (fd: Int32, identity: PathIdentity, size: off_t) {
            let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard descriptor >= 0 else { throw changed }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                SystemFingerprint.of(info) == expected, info.st_nlink == 1, info.st_size > 0,
                info.st_flags & UInt32(SF_DATALESS) == 0
            else { close(descriptor); throw changed }
            _ = fcntl(descriptor, F_NOCACHE, 1)
            return (descriptor, PathIdentity(info), info.st_size)
        }

        let left = try input(first, finding.fingerprint)
        defer { close(left.fd) }
        let right = try input(second, finding.action.arguments[2])
        defer { close(right.fd) }
        guard left.size == right.size, left.identity != right.identity else { throw changed }
        let chunk = 256 * 1024
        let a = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        let b = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { a.deallocate(); b.deallocate() }
        var offset: off_t = 0
        func fill(_ fd: Int32, _ target: UnsafeMutableRawBufferPointer, _ count: Int) throws {
            var used = 0
            while used < count {
                try Task.checkCancellation()
                let n = pread(fd, target.baseAddress!.advanced(by: used), count - used, offset + off_t(used))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw changed }
                used += n
            }
        }
        while offset < left.size {
            let count = min(chunk, Int(left.size - offset))
            try fill(left.fd, a, count)
            try fill(right.fd, b, count)
            if memcmp(a.baseAddress!, b.baseAddress!, count) != 0 { return false }
            offset += off_t(count)
        }
        guard PathIdentity.of(first.path) == left.identity, PathIdentity.of(second.path) == right.identity
        else { throw changed }
        return true
    }
}
