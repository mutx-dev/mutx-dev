import Darwin
import Foundation

/// Git refreshes the modification times of existing objects, even in an
/// alternate. Keep an independent store for this open repository. On APFS
/// clonefile shares the bytes while giving each copy independent metadata.
actor ObjectMirror {
    private var scratch: Scratch?
    private var updated = [String: Date]()

    func prepare(_ repository: Repository) async throws -> URL {
        let root: URL
        if let scratch {
            root = scratch.url
        } else {
            let directory = try Scratch()
            scratch = directory
            root = directory.url
        }
        let primary = repository.commonDirectory.appendingPathComponent("objects", isDirectory: true)
        var stores = [primary]
        if FileManager.default.fileExists(atPath: primary.appendingPathComponent("info/alternates").path) {
            let report = try await Git(at: repository.folder).text("count-objects", "-v")
            for line in report.split(separator: "\n") where line.hasPrefix("alternate: ") {
                let path = String(line.dropFirst(11))
                guard path.hasPrefix("/") else {
                    throw Failure("Couldn’t locate this repository’s shared Git objects.")
                }
                stores.append(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        for store in stores {
            let files = FileManager.default
            for name in try files.contentsOfDirectory(atPath: store.path) {
                try Task.checkCancellation()
                let isPack = name == "pack"
                guard isPack || (name.utf8.count == 2 && name.allSatisfy(\.isHexDigit)) else { continue }
                let folder = store.appendingPathComponent(name, isDirectory: true)
                let date = try folder.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                if let date, updated[folder.path] == date { continue }
                let destination = root.appendingPathComponent(name, isDirectory: true)
                try files.createDirectory(at: destination, withIntermediateDirectories: true)
                let entries = try files.contentsOfDirectory(atPath: folder.path)
                for entry in entries {
                    try Task.checkCancellation()
                    if isPack {
                        guard entry.hasPrefix("pack-"), entry.hasSuffix(".pack") || entry.hasSuffix(".idx")
                        else { continue }
                    } else {
                        guard [38, 62].contains(entry.utf8.count), entry.allSatisfy(\.isHexDigit) else {
                            continue
                        }
                    }
                    let source = folder.appendingPathComponent(entry)
                    let target = destination.appendingPathComponent(entry)
                    if files.fileExists(atPath: target.path) { continue }
                    if clonefile(source.path, target.path, 0) != 0 {
                        let code = errno
                        guard code == EXDEV || code == ENOTSUP else {
                            throw Failure("Couldn’t snapshot Git objects. \(String(cString: strerror(code)))")
                        }
                        let resolved = source.resolvingSymlinksInPath()
                        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                        else {
                            throw Failure("Expected a regular Git object file.")
                        }
                        try files.copyItem(at: resolved, to: target)
                    }
                }
                updated[folder.path] = date
            }
        }
        return root
    }
}
