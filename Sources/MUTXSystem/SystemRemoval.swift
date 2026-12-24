import Darwin
import Foundation

/// Deletes what a check just approved, in place and for good. Works through folder descriptors only, so nothing
/// swapped in during the walk can lead it outside: it never follows a symbolic link or enters another volume.
package struct SystemRemoval: Codable, Sendable, Hashable {
    /// What the item took before it was deleted.
    package let bytes: Int64
    /// Why part of it is still there. Nil when all of it is gone.
    package let problem: String?

    package init(bytes: Int64, problem: String? = nil) {
        self.bytes = bytes
        self.problem = problem
    }

    /// Deletes the checked item. Refuses, changing nothing, if something else took its place since the check.
    static func remove(_ checked: SystemGate.Checked) throws -> SystemRemoval {
        var info = stat()
        guard fstatat(checked.parent, checked.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
            SystemFingerprint.of(info) == checked.candidate.fingerprint
        else { throw SystemRefusal("It changed while the helper checked it.") }
        var walk = Walk(device: info.st_dev)
        walk.remove(checked.name, in: checked.parent, info)
        guard let problem = walk.problem else { return SystemRemoval(bytes: checked.candidate.bytes) }
        guard walk.removed > 0 else { throw SystemRefusal("macOS refused to delete it: \(problem).") }
        return SystemRemoval(
            bytes: checked.candidate.bytes, problem: "The helper couldn’t delete all of it: \(problem).")
    }

    /// Deletes the holding folder earlier versions moved approved items into, with everything in it.
    package static func clearHoldingFolder(_ roots: SystemRoots) {
        let parent = open(
            (roots.held as NSString).deletingLastPathComponent,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        let name = (roots.held as NSString).lastPathComponent
        var folder = stat()
        var info = stat()
        guard fstat(parent, &folder) == 0, folder.st_uid == roots.owner,
            fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == roots.owner, info.st_dev == folder.st_dev
        else { return }
        var walk = Walk(device: info.st_dev)
        walk.remove(name, in: parent, info)
        rmdir((roots.held as NSString).deletingLastPathComponent)
    }

    private struct Walk {
        let device: dev_t
        var removed = 0
        /// The first reason something couldn't be deleted. The walk goes on, so the rest of the space comes back.
        var problem: String?

        init(device: dev_t) { self.device = device }

        mutating func remove(_ name: String, in parent: Int32, _ info: stat) {
            guard info.st_dev == device else { return fail("another volume is mounted inside") }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                if unlinkat(parent, name, 0) == 0 { removed += 1 } else { fail() }
                return
            }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return fail() }
            guard let directory = fdopendir(fd) else {
                fail()
                close(fd)
                return
            }
            defer { closedir(directory) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                return fail("something changed inside")
            }
            var names: [String] = []
            while let entry = readdir(directory) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                if name != "." && name != ".." { names.append(name) }
            }
            for name in names {
                var child = stat()
                guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                    fail()
                    continue
                }
                remove(name, in: fd, child)
            }
            if unlinkat(parent, name, AT_REMOVEDIR) == 0 { removed += 1 } else { fail() }
        }

        private mutating func fail(_ reason: String? = nil) {
            let reason = reason ?? String(cString: strerror(errno))
            if problem == nil { problem = reason }
        }
    }
}
