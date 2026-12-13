import Foundation

/// One file event, copied out of an Endpoint Security message so everything after it is plain Swift.
package struct EndpointEvent: Sendable, Hashable {
    package enum Kind: Sendable, Hashable {
        case create, write, truncate, unlink, clone
        /// A close after the file was modified. Unmodified closes are dropped before they get here.
        case close
        /// `source` moved to `path`.
        case rename
    }
    package let kind: Kind
    package let pid: Int32
    package let uid: UInt32
    /// The file the event is about: the new file for create and clone, the destination for rename.
    package let path: String
    /// Where a renamed file came from, or the file a clone copied.
    package let source: String?
    package let device: Int64
    package let inode: UInt64
    /// Allocated bytes when the event happened (st_blocks × 512). 0 when unknown.
    package let allocated: Int64
    package let links: Int
    package let isDirectory: Bool

    package init(
        kind: Kind, pid: Int32, uid: UInt32, path: String, source: String? = nil, device: Int64 = 0,
        inode: UInt64 = 0, allocated: Int64 = 0, links: Int = 1, isDirectory: Bool = false
    ) {
        self.kind = kind
        self.pid = pid
        self.uid = uid
        self.path = path
        self.source = source
        self.device = device
        self.inode = inode
        self.allocated = allocated
        self.links = links
        self.isDirectory = isDirectory
    }
}

/// What the extension knows about one process: from fork and exec events, or from libproc for older processes.
package struct EndpointProcess: Sendable, Hashable {
    package let pid: Int32
    package let parent: Int32
    package let executable: String
    /// For interpreters such as node, the script it runs (`argv[1]`), which names the tool better.
    package let script: String?

    package init(pid: Int32, parent: Int32, executable: String, script: String? = nil) {
        self.pid = pid
        self.parent = parent
        self.executable = executable
        self.script = script
    }
}

/// Who a write is charged to: the nearest agent above the writing process, else the app it runs in, else itself.
package struct EndpointResponsible: Sendable, Hashable, Codable {
    /// "Claude Code", "Codex", "Terminal", "node"…
    package let name: String
    package let executable: String
    package let pid: Int32

    package init(name: String, executable: String, pid: Int32) {
        self.name = name
        self.executable = executable
        self.pid = pid
    }
}

/// Charges each process's writes to the agent whose process tree it belongs to.
package struct EndpointAttribution: Sendable {
    package var lookup: @Sendable (Int32) -> EndpointProcess?

    package init(lookup: @escaping @Sendable (Int32) -> EndpointProcess?) { self.lookup = lookup }

    /// Walks parents from `pid` up to launchd. The first known agent wins; otherwise the outermost app bundle, so a
    /// shell in Terminal charges Terminal; otherwise the process itself.
    package func responsible(for pid: Int32) -> EndpointResponsible {
        var chain: [EndpointProcess] = []
        var next = pid
        var seen = Set<Int32>()
        while next > 1, chain.count < 64, seen.insert(next).inserted, let process = lookup(next) {
            if let agent = Self.agent(process) {
                return EndpointResponsible(name: agent, executable: process.executable, pid: process.pid)
            }
            chain.append(process)
            next = process.parent
        }
        if let app = chain.last(where: { Self.app($0.executable) != nil }), let name = Self.app(app.executable)
        {
            return EndpointResponsible(name: name, executable: app.executable, pid: app.pid)
        }
        guard let first = chain.first else {
            return EndpointResponsible(name: "process \(pid)", executable: "", pid: pid)
        }
        return EndpointResponsible(
            name: (first.executable as NSString).lastPathComponent, executable: first.executable, pid: first.pid
        )
    }

    /// Coding agents by executable or script. Matches by whole path components so `/x/codexfoo` isn't Codex.
    package static func agent(_ process: EndpointProcess) -> String? {
        let parts = [process.executable, process.script ?? ""].flatMap {
            $0.split(separator: "/").map(String.init)
        }
        let name = (process.executable as NSString).lastPathComponent
        if name == "claude" || parts.contains("claude-code")
            || (parts.contains(".claude") && parts.contains("local"))
            || zip(parts, parts.dropFirst()).contains(where: { $0 == "claude" && $1 == "versions" })
        {
            return "Claude Code"
        }
        if name == "codex" || (parts.contains("codex") && process.script != nil) { return "Codex" }
        if name == "cursor-agent" { return "Cursor Agent" }
        if name == "gemini" || parts.contains("gemini-cli") { return "Gemini CLI" }
        if name == "opencode" { return "OpenCode" }
        if name == "aider" { return "Aider" }
        if name == "amp" { return "Amp" }
        return nil
    }

    /// The app an executable belongs to, by its outermost `.app` folder.
    package static func app(_ executable: String) -> String? {
        executable.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
    }
}
