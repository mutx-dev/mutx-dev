import Foundation
import MUTXCore

/// A plan saved for a later `--apply`, with who made it. Agents must not approve their own review findings,
/// so only plans made in the app or by a person at a terminal are accepted by `tidy_apply`.
struct SavedPlan: Codable, Sendable {
    enum Creator: String, Codable, Sendable {
        /// `script` is the command line without a person at a terminal, which includes an agent's shell.
        case app, cli, script, mcp

        var isPerson: Bool { self == .app || self == .cli }
        /// The trigger recorded when a person's plan is applied, so the engine treats it as attended.
        var trigger: TidyTrigger { self == .app ? .manual : .cli }
    }

    let plan: TidyPlan
    let creator: Creator
}

enum PlanStore {
    /// A plan older than this describes a disk that has moved on. Ask for a new one.
    static let lifetime: TimeInterval = 3600

    static func directory(in support: URL) -> URL {
        support.appending(path: "plans", directoryHint: .isDirectory)
    }

    static func save(_ plan: TidyPlan, creator: SavedPlan.Creator, in support: URL) throws {
        let folder = directory(in: support)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        prune(folder)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(SavedPlan(plan: plan, creator: creator))
            .write(to: folder.appending(path: plan.id + ".json"), options: .atomic)
    }

    /// Loads exactly the plan with `id`. Refuses malformed ids, edited files and expired plans.
    static func load(_ id: String, from support: URL, now: Date) throws -> SavedPlan {
        guard valid(id) else { throw Failure("“\(id)” isn’t a plan id.") }
        let file = directory(in: support).appending(path: id + ".json")
        guard let data = try? Data(contentsOf: file) else { throw Failure("There’s no plan \(id).") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let saved = try? decoder.decode(SavedPlan.self, from: data),
            TidyPlan(findings: saved.plan.findings, created: saved.plan.created).id == id, saved.plan.id == id
        else { throw Failure("Plan \(id) doesn’t match its findings.") }
        let age = now.timeIntervalSince(saved.plan.created)
        guard age <= lifetime, age >= -60 else {
            throw Failure("Plan \(id) has expired. Run --plan again and apply the new plan within an hour.")
        }
        return saved
    }

    static func valid(_ id: String) -> Bool {
        id.utf8.count == 16 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Removes this folder's own plan files once they can no longer be applied. Modification times come
    /// from the real clock, so they are compared with it rather than with the injected one.
    private static func prune(_ folder: URL) {
        let now = Date()
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
        for file in files
        where file.pathExtension == "json" && valid(file.deletingPathExtension().lastPathComponent) {
            guard
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]
                ),
                values.isRegularFile == true, let modified = values.contentModificationDate,
                now.timeIntervalSince(modified) > 24 * 3600
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// What the last survey left to do. Read by `--status`, the app and Bollard. Never holds paths' contents.
struct TidyStatusFile: Codable, Sendable, Equatable {
    var updated: Date
    /// Bytes the next automatic run would act on, if the master switch is on.
    var automatic: Int64
    /// Bytes waiting for a person's review.
    var review: Int64
    var findings: Int
    /// False when the process census was incomplete, so every finding was held back.
    var census: Bool

    static func file(in support: URL) -> URL { support.appending(path: "status.json") }

    static func load(from support: URL) -> TidyStatusFile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file(in: support))).flatMap { try? decoder.decode(Self.self, from: $0) }
    }

    func save(in support: URL) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: Self.file(in: support), options: .atomic)
    }
}
