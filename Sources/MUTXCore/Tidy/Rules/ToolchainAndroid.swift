import Darwin
import Foundation

/// Android emulator system images that no virtual device uses. Android Studio's SDK Manager downloads them again.
struct AndroidSystemImagesRule: TidyRule {
    let id = "android-system-images"
    let title = "Unused Android system images"
    let summary = "Emulator system images in the Android SDK that no virtual device uses, unused for a month."
    let group = TidyGroup.simulators
    let safety = TidySafety.recoverable
    let defaultHours = 720

    /// Android Studio's default SDK folder on macOS.
    static func images(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Android/sdk/system-images", directoryHint: .isDirectory)
    }

    static func devices(_ context: TidyContext) -> URL {
        context.home.appending(path: ".android/avd", directoryHint: .isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] { [Self.images(context)] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for url in try unused(context) {
            try Task.checkCancellation()
            if let finding = try? evaluate(url, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            try unused(context).contains(where: { $0.path == url.path })
        else { throw Failure("A virtual device uses it now.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    /// `system-images/<api>/<tag>/<abi>` folders, three levels down.
    static func installed(_ context: TidyContext) -> [URL] {
        Toolchain.list(images(context)).filter(\.isDirectory).flatMap { api in
            Toolchain.list(api.url).filter(\.isDirectory).flatMap { tag in
                Toolchain.list(tag.url).filter(\.isDirectory).map(\.url)
            }
        }
    }

    func unused(_ context: TidyContext) throws -> [URL] {
        let installed = Self.installed(context)
        guard !installed.isEmpty else { return [] }
        let used = try Self.referenced(context)
        let root = Self.images(context).deletingLastPathComponent().path + "/"
        return installed.filter { !used.contains(String($0.path.dropFirst(root.count))) }
    }

    /// `system-images/<api>/<tag>/<abi>` paths every virtual device's config.ini names. Throws when any device
    /// can't be read, so an unreadable device never leaves its image unclaimed.
    static func referenced(_ context: TidyContext) throws -> Set<String> {
        var used = Set<String>()
        let folder = devices(context)
        for entry in Toolchain.list(folder) where entry.isFile && entry.name.hasSuffix(".ini") {
            let pointer = try settings(entry.url)
            let device =
                pointer["path"].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? folder.appending(path: String(entry.name.dropLast(4)) + ".avd", directoryHint: .isDirectory)
            let config = try settings(device.appending(path: "config.ini"))
            for (key, value) in config where key.hasPrefix("image.sysdir.") {
                let path = value.split(separator: "/").joined(separator: "/")
                guard path.hasPrefix("system-images/") else {
                    throw Failure("MUTX couldn’t read which system image \(device.lastPathComponent) uses.")
                }
                used.insert(path)
            }
        }
        return used
    }

    /// `key=value` lines of a small settings file.
    static func settings(_ url: URL) throws -> [String: String] {
        guard let info = Toolchain.info(url), info.st_mode & S_IFMT == S_IFREG, info.st_size < 1 << 20,
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { throw Failure("MUTX couldn’t read \(url.path), so it can’t tell which system images are used.") }
        var values = [String: String]()
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(
                in: .whitespaces)
        }
        return values
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        let parts = url.pathComponents.suffix(3)
        guard
            url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
                == Self.images(context).path
        else { throw Failure("It isn’t an Android system image.") }
        return try Toolchain.idleFolder(
            url, rule: self, context: context, title: "Android \(parts.joined(separator: " "))",
            detail:
                "No virtual device uses this system image. Android Studio’s SDK Manager downloads it again.",
            owner: "Android SDK")
    }
}
