import Darwin
import Foundation

/// The `.context` folder agents keep at a project's top: handoffs, research, film masters and memory. None of it is
/// in Git. Each entry is its own line so the person can keep the ones still in use.
struct ProjectContextRule: TidyRule {
    let id = "project-context"
    let title = "Agent context folders"
    let summary = "Handoffs, research and media agents saved in a project’s .context folder. Not in Git."
    let group = TidyGroup.agents
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] {
        context.projectFolders.map { $0.appending(path: ".context", directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        var seen = Set<String>()
        for root in territory(in: context) where seen.insert(root.path).inserted {
            try Task.checkCancellation()
            let project = root.deletingLastPathComponent().lastPathComponent
            for entry in Toolchain.list(root, untilCancelled: true, where: { name, _ in !name.hasPrefix(".") })
            {
                try Task.checkCancellation()
                guard entry.info.st_uid == geteuid(), entry.isDirectory || entry.isFile,
                    !context.policy.protects(entry.url)
                else { continue }
                let stats = TreeStats.measure(entry.url, deadline: Date().addingTimeInterval(20))
                guard stats.bytes >= AreaReportRule.minimum, let fingerprint = try? Fingerprint.of(entry.url)
                else { continue }
                findings.append(
                    TidyFinding(
                        rule: id, path: entry.url.path, title: "\(project): \(entry.name)",
                        detail: "Saved by agents in \(project)/.context. Not in Git."
                            + (stats.complete ? "" : " MUTX couldn’t measure all of it."),
                        bytes: stats.bytes, lastActivity: stats.newest, owner: project, action: .trash,
                        fingerprint: fingerprint))
            }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            url.deletingLastPathComponent().lastPathComponent == ".context"
        else { throw Failure("Choose an entry of a project’s .context folder.") }
        try Fingerprint.verify(url, finding.fingerprint)
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        if let holder = context.liveness.holder(of: url) { throw Failure("\(holder.name) is using it.") }
    }
}
