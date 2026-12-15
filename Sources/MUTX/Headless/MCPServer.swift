import Foundation
import MUTXCore

/// Model Context Protocol server over stdio (newline-delimited JSON-RPC 2.0), so coding agents can see and
/// tidy what they left behind. Register it with `claude mcp add -s user mutx -- mutx --mcp`.
/// Agents may act on automatic findings and on plans a person made; they can never approve review findings.
enum MCPServer {
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static var reading: [String: Any] {
        [
            "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false,
        ]
    }
    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    static var tools: [[String: Any]] {
        [
            [
                "name": "tidy_status",
                "description":
                    "Free disk space, bytes reclaimed today, the last tidy run and the bytes pending for automatic tidying and for review. With fresh true, surveys the disk first.",
                "annotations": reading,
                "inputSchema": schema(["fresh": ["type": "boolean"]]),
            ],
            [
                "name": "tidy_plan",
                "description":
                    "Survey with MUTX's deterministic rules and save a plan of findings grouped by rule, with size and evidence. Plans made here are marked as made by an agent: only a person can apply their review findings.",
                "annotations": [
                    "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true,
                    "openWorldHint": false,
                ],
                "inputSchema": schema([
                    "rules": [
                        "type": "array", "items": ["type": "string"], "description": "Rule ids, see list_rules",
                    ],
                    "scope": ["type": "string", "description": "Absolute path; only findings at or under it"],
                ]),
            ],
            [
                "name": "tidy_apply",
                "description":
                    "Without plan_id, act now on automatic findings only (regenerable scratch and caches nothing uses), if the user turned automatic tidying on. With plan_id, apply a plan a person made in the app or at a terminal; plans made by agents or scripts are refused. Every item is revalidated first and trashed items can be undone.",
                "annotations": [
                    "readOnlyHint": false, "destructiveHint": true, "idempotentHint": false,
                    "openWorldHint": false,
                ],
                "inputSchema": schema(["plan_id": ["type": "string"]]),
            ],
            [
                "name": "recovery",
                "description":
                    "List cleanup receipts, checked Undo availability and recorded Git revisions. Supply a run_id to inspect one run. Reads local metadata only.",
                "annotations": reading,
                "inputSchema": schema(["run_id": ["type": "string", "minLength": 1]]),
            ],
            [
                "name": "tidy_undo",
                "description":
                    "Put back one trashed item from a run. Use recovery to find its entry_id, required when more than one item remains in Trash. MUTX checks identity and never overwrites an existing path.",
                "annotations": [
                    "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true,
                    "openWorldHint": false,
                ],
                "inputSchema": schema(
                    [
                        "run_id": ["type": "string", "minLength": 1],
                        "entry_id": ["type": "string", "minLength": 1],
                    ], required: ["run_id"]),
            ],
            [
                "name": "explain_path",
                "description":
                    "Explain an absolute path: which rules cover it, whether it is protected or held by a process, any finding for it, and what the user corrected there (items they put back or protected, and where a rule now asks first).",
                "annotations": reading,
                "inputSchema": schema(["path": ["type": "string"]], required: ["path"]),
            ],
            [
                "name": "protect_path",
                "description": "Protect an absolute path so MUTX never touches it or anything inside it.",
                "annotations": [
                    "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true,
                    "openWorldHint": false,
                ],
                "inputSchema": schema(["path": ["type": "string"]], required: ["path"]),
            ],
            [
                "name": "list_rules",
                "description": "Every rule with its id, title, safety class, mode and idle hours.",
                "annotations": reading,
                "inputSchema": schema([:]),
            ],
            [
                "name": "usage_summary",
                "description":
                    "Token counts, an API list-price cost estimate (not a bill) and rate limits from local Codex and Claude Code logs, by provider, model and source. Only when the user turned usage reading on in MUTX.",
                "annotations": reading,
                "inputSchema": schema([
                    "range": ["type": "string", "enum": TimeRange.names.map(\.0), "description": "Default 7d"]
                ]),
            ],
            [
                "name": "folder_usage",
                "description":
                    "Size, file and folder counts of an absolute folder path and its largest subfolders, from MUTX's disk index. With since_generation, also the folders below it whose size changed after that generation and by how much. Answers from shared memory when the resident indexer runs; every answer carries the current generation to pass back later.",
                "annotations": reading,
                "inputSchema": schema(
                    [
                        "path": ["type": "string"],
                        "since_generation": ["type": "integer", "minimum": 0],
                    ], required: ["path"]),
            ],
            [
                "name": "disk_coverage",
                "description":
                    "Measure the whole data volume and account for every byte: what rules explain, known project work, the user's own files (by place and folder type, contents never read), apps and system data, and the largest unexplained folders, then how it adds up to the container's used space macOS reports, with the other volumes, unreadable folders and the remainder named. Reads metadata only; can take minutes when the disk index is cold.",
                "annotations": reading,
                "inputSchema": schema([:]),
            ],
            [
                "name": "worktrees",
                "description":
                    "Linked worktrees kept or ready for review, the reasons, and any incomplete survey results.",
                "annotations": reading,
                "inputSchema": schema([:]),
            ],
        ]
    }

    static func serve(
        environment: HeadlessEnvironment, input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) async {
        let tidier = Tidier(environment: environment)
        for await line in lines(input) {
            guard let response = await respond(to: line, tidier: tidier),
                let data = try? JSONSerialization.data(withJSONObject: response)
            else { continue }
            output.write(data + Data("\n".utf8))
        }
    }

    /// Newline-delimited messages, delivered as soon as each line arrives. `FileHandle.bytes` can hold
    /// pipe input back until its buffer fills, which would stall a client waiting for one reply, and
    /// `availableData` raises an Objective-C exception on a read error, so this reads the descriptor directly.
    static func lines(_ handle: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            Thread {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = read(handle.fileDescriptor, &chunk, chunk.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    buffer.append(contentsOf: chunk[..<count])
                    while let newline = buffer.firstIndex(of: 10) {
                        continuation.yield(String(decoding: buffer[..<newline], as: UTF8.self))
                        buffer.removeSubrange(...newline)
                    }
                }
                if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                continuation.finish()
            }.start()
        }
    }

    static func respond(to line: String, tidier: Tidier) async -> [String: Any]? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return nil
        }
        let id = message["id"]
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            result = [
                "protocolVersion": protocolVersions.first { $0 == params["protocolVersion"] as? String }
                    ?? protocolVersions[0],
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "mutx", "version": Headless.version],
            ]
        case "notifications/initialized", "notifications/cancelled": return nil
        case "ping": result = [:]
        case "tools/list": result = ["tools": tools]
        case "tools/call":
            // A notification has no response channel. Never run a tool for one.
            guard let id, message["jsonrpc"] as? String == "2.0",
                id is String || (id is NSNumber && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID())
            else { return nil }
            guard let arguments = (params["arguments"] ?? [String: Any]()) as? [String: Any] else {
                return [
                    "jsonrpc": "2.0", "id": id,
                    "error": ["code": -32602, "message": "Expected a tool argument object."],
                ]
            }
            result = await call(params["name"] as? String ?? "", arguments, tidier)
        default:
            guard let id else { return nil }
            return [
                "jsonrpc": "2.0", "id": id,
                "error": ["code": -32601, "message": "Method not found: \(method)"],
            ]
        }
        guard let id else { return nil }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func call(_ name: String, _ arguments: [String: Any], _ tidier: Tidier) async -> [String: Any] {
        func text(_ s: String, error: Bool = false) -> [String: Any] {
            ["content": [["type": "text", "text": s]], "isError": error]
        }
        func result(_ report: HeadlessReport) -> [String: Any] {
            text(
                report.json, error: report.code == HeadlessReport.error || report.code == HeadlessReport.refused
            )
        }
        guard let tool = tools.first(where: { $0["name"] as? String == name }),
            let schema = tool["inputSchema"] as? [String: Any],
            let properties = schema["properties"] as? [String: Any]
        else { return text("Unknown tool \(name)", error: true) }
        if let extra = arguments.keys.first(where: { properties[$0] == nil }) {
            return text("\(name) doesn’t take \(extra).", error: true)
        }
        // Agents have no working directory here, so only absolute paths mean anything.
        func path(_ key: String) -> String? {
            guard let value = arguments[key] as? String, value.hasPrefix("/") else { return nil }
            return value
        }
        switch name {
        case "tidy_status":
            guard arguments["fresh"] == nil || arguments["fresh"] is Bool else {
                return text("fresh must be true or false.", error: true)
            }
            return result(await tidier.status(fresh: arguments["fresh"] as? Bool ?? false))
        case "tidy_plan":
            guard let rules = (arguments["rules"] ?? [String]()) as? [String],
                arguments["scope"] == nil || path("scope") != nil
            else { return text("rules must be a list of rule ids and scope an absolute path.", error: true) }
            return result(await tidier.plan(rules: rules, scope: path("scope"), creator: .mcp))
        case "tidy_apply":
            guard let id = arguments["plan_id"] else {
                return result(await tidier.tidy(trigger: .mcp, scope: nil))
            }
            guard let id = id as? String else { return text("plan_id must be text.", error: true) }
            return result(await tidier.apply(id, by: .agent))
        case "recovery", "tidy_undo":
            let run = arguments["run_id"] as? String
            let entry = arguments["entry_id"] as? String
            if arguments["run_id"] != nil && run?.isEmpty != false {
                return text("run_id must be nonempty text.", error: true)
            }
            if name == "recovery" { return result(await tidier.recovery(run)) }
            guard let run else { return text("Give a run_id.", error: true) }
            if arguments["entry_id"] != nil && entry?.isEmpty != false {
                return text("entry_id must be nonempty text.", error: true)
            }
            return result(await tidier.undo(run, entry: entry, single: true))
        case "explain_path":
            guard let target = path("path") else { return text("path must be absolute.", error: true) }
            return result(await tidier.explain(target))
        case "protect_path":
            guard let target = path("path") else { return text("path must be absolute.", error: true) }
            return result(tidier.protect(target))
        case "list_rules":
            return result(tidier.rules())
        case "folder_usage":
            guard let target = path("path") else { return text("path must be absolute.", error: true) }
            let since = arguments["since_generation"]
            guard since == nil || (since as? NSNumber).map({ $0.int64Value >= 0 }) == true else {
                return text("since_generation must be a generation number.", error: true)
            }
            return result(await tidier.size(target, since: (since as? NSNumber)?.uint64Value))
        case "usage_summary":
            guard let range = (arguments["range"] ?? "7d") as? String, let parsed = TimeRange(name: range)
            else {
                return text("range must be 24h, 7d, 30d or 90d.", error: true)
            }
            return result(await tidier.usage(range: parsed))
        case "disk_coverage":
            return result(await tidier.coverage())
        default:
            return result(await tidier.worktrees())
        }
    }
}
