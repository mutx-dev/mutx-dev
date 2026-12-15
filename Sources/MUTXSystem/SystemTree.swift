import Darwin
import Foundation

/// What a walk of one folder found: allocated size, the newest change and whether anything inside is kept.
/// Never follows symbolic links or crosses into another volume.
package struct SystemTree: Sendable, Equatable {
    package var bytes: Int64 = 0
    /// The newest modification or status change of any entry, the root included.
    package var newest: Date?
    /// False when an entry couldn't be read or the deadline passed.
    package var complete = true
    /// True when an entry's name protects what contains it, including personal files and credentials.
    package var kept = false
    package var entries = 0

    package init() {}

    package static func measure(_ path: String, deadline: Date = .distantFuture) -> SystemTree {
        var tree = SystemTree()
        guard let copy = strdup(path) else {
            tree.complete = false
            return tree
        }
        defer { free(copy) }
        var roots: [UnsafeMutablePointer<CChar>?] = [copy, nil]
        guard let fts = fts_open(&roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else {
            tree.complete = false
            return tree
        }
        defer { fts_close(fts) }
        var linked = Set<[UInt64]>()
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DP { continue }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS || info == FTS_NSOK || info == FTS_DC {
                tree.complete = false
                continue
            }
            if tree.entries & 1023 == 0, Date() > deadline {
                tree.complete = false
                break
            }
            tree.entries += 1
            if let path = entry.pointee.fts_path {
                let bytes = UnsafeRawBufferPointer(start: path, count: Int(entry.pointee.fts_pathlen))
                let start = bytes.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0
                if SystemKeep.keeps(String(decoding: bytes[start...], as: UTF8.self)) { tree.kept = true }
            }
            guard let stat = entry.pointee.fts_statp?.pointee else {
                tree.complete = false
                continue
            }
            if stat.st_flags & UInt32(SF_DATALESS) != 0 {
                if info == FTS_D { fts_set(fts, entry, FTS_SKIP) }
                tree.complete = false
            }
            let changed = max(Self.date(stat.st_mtimespec), Self.date(stat.st_ctimespec))
            if tree.newest.map({ changed > $0 }) ?? true { tree.newest = changed }
            if stat.st_mode & S_IFMT != S_IFDIR, stat.st_nlink > 1 {
                guard linked.insert([UInt64(stat.st_dev), stat.st_ino]).inserted else { continue }
            }
            tree.bytes &+= Int64(stat.st_blocks) * 512
        }
        return tree
    }

    package static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }
}

/// Names that protect whatever contains them. MUTX's policy uses the same list.
package enum SystemKeep {
    /// Name-only checks shared by the index, live walks and the privileged helper. Never open a suspected secret.
    private static let names: Set<String> = [
        ".mutx-keep", "archives-offline", "backups.backupdb", ".timemachine",
        ".ssh", ".gnupg", ".aws", ".kube", ".netrc", "_netrc", ".git-credentials", ".npmrc", ".pypirc",
        ".pgpass", ".envrc", ".credentials", "credentials", "credentials.json", "credentials.yml",
        "credentials.yaml", "credentials.toml", ".secrets", "secrets.json", "secrets.yml", "secrets.yaml",
        "secrets.toml", "auth.json", "application_default_credentials.json", "google-services.json",
        "googleservice-info.plist", "terraform.tfstate.backup", "wallet.dat",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "id_ecdsa_sk", "id_ed25519_sk",
    ]

    private static let extensions: Set<Substring> = [
        "env", "pem", "crt", "cer", "der", "csr", "p8", "p12", "pfx", "pkcs12", "key", "jks", "keystore",
        "ppk", "mobileprovision", "provisionprofile", "keychain", "keychain-db", "kdbx", "kdb", "ovpn",
        "tfstate", "tfvars", "sqlite", "sqlite3", "sqlite-wal", "sqlite3-wal", "dump", "bak",
        "backupbundle", "photoslibrary", "photolibrary", "sparsebundle", "pages", "numbers", "docx",
        "xlsx", "pptx", "psd", "sketch", "dng", "nef", "cr2", "cr3", "arw",
    ]

    package static func keeps(_ name: String) -> Bool {
        if name.hasPrefix("UNREAD") { return true }
        let folded = name.lowercased()
        if names.contains(folded) { return true }
        guard let dot = folded.utf8.lastIndex(of: UInt8(ascii: ".")) else {
            return folded.hasSuffix("-evidence") || folded.hasSuffix("-release-checks")
                || folded.hasSuffix("-rollback-proof") || folded.hasSuffix("-real-replay")
        }
        let suffix = folded[folded.utf8.index(after: dot)...]
        if folded.hasPrefix(".env.") || folded.hasPrefix(".envrc.") {
            return suffix != "example" && suffix != "sample" && suffix != "template"
        }
        if extensions.contains(suffix) { return true }
        switch suffix {
        case "db": return folded != "build.db" && folded != "cache.db"
        case "json":
            return folded.hasPrefix("service-account") || folded.hasPrefix("service_account")
                || folded.hasPrefix("serviceaccount") || folded.hasPrefix("client_secret")
                || folded.contains("firebase-adminsdk") || folded.hasSuffix(".credentials.json")
                || folded.hasSuffix(".tfvars.json")
        case "gz", "zst", "bz2", "xz": return folded[..<dot].hasSuffix(".sql")
        default: return false
        }
    }

    /// True when `path` or a folder above it holds a `.mutx-keep` marker, or one can't be checked.
    package static func marked(above path: String) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while true {
            var info = stat()
            let marker = folder == "/" ? "/.mutx-keep" : folder + "/.mutx-keep"
            if lstat(marker, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) { return true }
            guard folder != "/" else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }
}

/// "dev:ino:mtime_ns:ctime_ns", the identity every MUTX finding carries.
package enum SystemFingerprint {
    package static func of(_ info: stat) -> String {
        let m = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        let c = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
        return "\(info.st_dev):\(info.st_ino):\(m):\(c)"
    }
}
