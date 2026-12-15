import Foundation

/// Browser and Finder suffixes only. A matching name is a reason to compare, never to delete.
enum DownloadNames {
    static func original(of file: URL) -> URL? {
        let ext = file.pathExtension
        guard !ext.isEmpty, !file.lastPathComponent.hasPrefix(".") else { return nil }
        let stem = file.deletingPathExtension().lastPathComponent
        let suffix = #/ (?:\([1-9][0-9]{0,2}\)|copy(?: [1-9][0-9]{0,2})?|[2-9]|[1-9][0-9]{1,2})$/#
        guard let match = stem.firstMatch(of: suffix) else { return nil }
        let base = String(stem[..<match.range.lowerBound])
        guard !base.isEmpty, !base.hasPrefix("."), base.firstMatch(of: suffix) == nil,
            !base.hasSuffix(" ")
        else { return nil }
        return file.deletingLastPathComponent().appending(
            component: base + "." + ext,
            directoryHint: .notDirectory)
    }
}

/// Suggestions stay local to the personal review and never become cleanup findings.
struct ManagedStorage {
    let path: String
    let name: String
    let note: String

    static let areas = [
        ManagedStorage(
            path: "Library/Messages/Attachments", name: "Messages attachments",
            note:
                "Review large attachments in System Settings → General → Storage → Messages. Deleting a message can affect every device using Messages in iCloud."
        ),
        ManagedStorage(
            path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads", name: "Mail downloads",
            note: "Check for edited attachments you want to keep. Manage downloads in Mail settings."),
        ManagedStorage(
            path: "Library/Mail", name: "Mail accounts",
            note:
                "Mail can contain local mailboxes and unsynced drafts. Review large messages and attachment settings in Mail."
        ),
        ManagedStorage(
            path: "Library/Application Support/Adobe/Common/Media Cache Files", name: "Adobe media cache",
            note:
                "Use Media Cache in your Adobe app to remove unused files. Leave active edits and source media in place."
        ),
    ]
}

extension SpaceReview {
    /// The expensive model and VM inventory belongs only to a person opening this section.
    package static func aiData(_ context: TidyContext) async -> Self {
        var scoped = context
        scoped.caches = nil
        let rules: [any TidyRule] = [
            AreaReportRule.agentData, AreaReportRule.localModels, AreaReportRule.virtualMachines,
            AreaReportRule.toolchains,
        ]
        let scan = await TidyEngine.survey(
            scoped, rules: rules, seconds: TidyEngine.ruleSeconds, saveSnapshot: false)
        var paths = Set<String>()
        let items: [Item] = scan.outcomes.flatMap(\.findings).compactMap { item in
            guard !item.actionable, let url = item.url, paths.insert(url.path).inserted else { return nil }
            return Item(
                url: url, title: item.owner ?? item.title, detail: item.detail, bytes: item.bytes,
                finding: nil, groups: [])
        }
        let problems = scan.outcomes.compactMap(\.problem)
        return Self(
            items: items.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
            problems: problems)
    }
}
