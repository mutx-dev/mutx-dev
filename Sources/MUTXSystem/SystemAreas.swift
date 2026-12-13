import Darwin
import Foundation

/// A root-only area the helper measures for coverage. Sizes only: names inside are never returned.
package struct SystemArea: Sendable, Hashable {
    package let id: String
    package let title: String
    package let path: String
    package let parent: String?

    package init(id: String, title: String, path: String, parent: String? = nil) {
        self.id = id
        self.title = title
        self.path = path
        self.parent = parent
    }

    package static let all = [
        SystemArea(id: "var-db", title: "System databases", path: "/private/var/db"),
        SystemArea(
            id: "diagnostics", title: "Unified logs and diagnostics", path: "/private/var/db/diagnostics",
            parent: "var-db"),
        SystemArea(
            id: "uuidtext", title: "Log symbol text", path: "/private/var/db/uuidtext", parent: "var-db"),
        SystemArea(id: "spotlight", title: "Spotlight index", path: "/System/Volumes/Data/.Spotlight-V100"),
        SystemArea(id: "var-log", title: "System logs", path: "/private/var/log"),
        SystemArea(id: "var-vm", title: "Swap and sleep image", path: "/private/var/vm"),
        SystemArea(id: "library-caches", title: "System caches", path: "/Library/Caches"),
        SystemArea(
            id: "core-simulator", title: "Simulator system files", path: "/Library/Developer/CoreSimulator"),
        SystemArea(id: "library-updates", title: "Downloaded macOS updates", path: "/Library/Updates"),
    ]
}

extension SystemRoots {
    /// Every area, each macOS installer app, and the other accounts' temporary folders as one total.
    /// `client` is the user who asked; their own temporary folders are theirs to measure.
    package func measure(client: uid_t, secondsPerArea: TimeInterval = 120) -> [SystemMeasurement] {
        var results: [SystemMeasurement] = []
        for area in areas {
            var info = stat()
            guard lstat(area.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let tree = SystemTree.measure(area.path, deadline: Date().addingTimeInterval(secondsPerArea))
            results.append(
                SystemMeasurement(
                    area: area.id, title: area.title, path: area.path, bytes: tree.bytes,
                    complete: tree.complete,
                    parent: area.parent))
        }
        let installers = (try? FileManager.default.contentsOfDirectory(atPath: applications)) ?? []
        for name in installers.sorted() where SystemGate.installerRelease(name) != nil {
            let path = applications + "/" + name
            let tree = SystemTree.measure(path, deadline: Date().addingTimeInterval(secondsPerArea))
            results.append(
                SystemMeasurement(
                    area: "installer", title: String(name.dropLast(".app".count)), path: path,
                    bytes: tree.bytes,
                    complete: tree.complete))
        }
        if let others = otherAccounts(client: client, seconds: secondsPerArea) { results.append(others) }
        return results
    }

    /// `/private/var/folders/<xx>/<id>` belongs to one account. Totals of every account but `client`'s.
    private func otherAccounts(client: uid_t, seconds: TimeInterval) -> SystemMeasurement? {
        let manager = FileManager.default
        guard let buckets = try? manager.contentsOfDirectory(atPath: temporaryFolders) else { return nil }
        let deadline = Date().addingTimeInterval(seconds)
        var bytes: Int64 = 0
        var count = 0
        var complete = true
        for bucket in buckets.sorted() {
            guard let folders = try? manager.contentsOfDirectory(atPath: temporaryFolders + "/" + bucket) else {
                complete = false
                continue
            }
            for folder in folders.sorted() {
                let path = temporaryFolders + "/" + bucket + "/" + folder
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid != client else {
                    continue
                }
                let tree = SystemTree.measure(path, deadline: deadline)
                bytes &+= tree.bytes
                count += 1
                complete = complete && tree.complete
            }
        }
        return SystemMeasurement(
            area: "other-accounts-temporary", title: "Other accounts’ temporary folders",
            path: temporaryFolders,
            bytes: bytes, complete: complete, count: count)
    }
}
