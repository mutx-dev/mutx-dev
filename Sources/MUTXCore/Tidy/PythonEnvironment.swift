import Darwin
import Foundation

/// A lockfile recreates the Python installation, but agents also save unrelated work in ignored environments.
enum PythonEnvironment {
    static func isNamed(_ name: String) -> Bool {
        guard name.utf8.count == 4 || name.utf8.count == 5 else { return false }
        let folded = name.lowercased()
        return folded == ".venv" || folded == "venv"
    }

    /// The index already has the directory open and is enumerating its entries. Check the same layout in place.
    struct Layout {
        private var required: Set<String> = ["pyvenv.cfg", "bin", "lib"]
        var complete: Bool { required.isEmpty }

        init() {}

        init?(path: String) {
            guard path.utf8.last == UInt8(ascii: "v") || path.utf8.last == UInt8(ascii: "V"),
                PythonEnvironment.isNamed((path as NSString).lastPathComponent)
            else { return nil }
        }

        mutating func include(_ entry: DirectoryEntry, on device: dev_t) -> Bool {
            guard entry.error == 0, entry.info.st_dev == device, !entry.isMountPoint, !entry.isDataless,
                let name = entry.name, PythonEnvironment.accepts(name, type: entry.type)
            else { return false }
            required.remove(name)
            return true
        }
    }

    /// Check only the environment's immediate entries, including hidden ones. A partial listing can't prove safety.
    static func isStandard(_ folder: URL) -> Bool {
        guard !AppData.closed(folder.path) else { return false }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        var layout = Layout()
        let result = try? DirectoryReader().read(fd) { entry in
            guard layout.include(entry, on: root.st_dev) else { throw POSIXError(.EINVAL) }
        }
        return result == 0 && layout.complete && PathIdentity.of(folder.path) == PathIdentity(root)
    }

    private static func accepts(_ name: String, type: mode_t) -> Bool {
        switch name {
        case "pyvenv.cfg", ".gitignore", ".lock", "CACHEDIR.TAG", ".DS_Store": type == S_IFREG
        case "bin", "lib", "include", "share", "etc": type == S_IFDIR
        case "lib64": type == S_IFDIR || type == S_IFLNK
        default: false
        }
    }
}
