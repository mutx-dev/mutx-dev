import MUTXCore
import SwiftUI

/// Codex windows as reported in local session logs, and Claude limit hits from local 429 lines.
struct UsageLimitsView: View {
    let snapshot: UsageSnapshot
    let provider: AgentProvider?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let windows = CodexLimit.effective(snapshot.codexLimits.filter { $0.isCurrent(at: now) })
            let hits = ClaudeLimitHit.current(snapshot.claudeLimits, at: now)
            VStack(alignment: .leading, spacing: 40) {
                if provider != .claude {
                    section(.codex, detail: windows.first.map { "Reported \(Self.age($0.observedAt, now))" }) {
                        if windows.isEmpty {
                            quiet(
                                "No current window in local Codex logs. Codex records its limits with each turn."
                            )
                        } else {
                            ForEach(windows, id: \.windowMinutes) { window in
                                let original = snapshot.codexLimits.first {
                                    $0.windowMinutes == window.windowMinutes
                                }
                                LimitRow(
                                    limit: window,
                                    blocked: original.map { $0.resetsAt != window.resetsAt } ?? false,
                                    forecast: LimitForecast(
                                        limit: window, readings: snapshot.limitHistory, now: now),
                                    now: now)
                            }
                        }
                    }
                }
                if provider != .codex {
                    section(.claude, detail: nil) {
                        if hits.isEmpty {
                            quiet(
                                "No limit reached right now. Claude Code writes a limit to its logs only when you hit one, so remaining allowance isn’t known here."
                            )
                        } else {
                            ForEach(hits, id: \.name) { HitRow(hit: $0, now: now) }
                        }
                    }
                }
            }
        }
    }

    private func section<Content: View>(
        _ provider: AgentProvider, detail: String?, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Swatch(color: provider.tint)
                Text(provider.name).font(.system(size: 15, weight: .semibold))
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Ink.faint) }
            }
            content()
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Ink.muted).fixedSize(
            horizontal: false, vertical: true
        )
        .frame(maxWidth: 560, alignment: .leading)
    }

    static func age(_ date: Date, _ now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        if minutes < 24 * 60 { return "\(minutes / 60)h \(minutes % 60)m ago" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func countdown(to date: Date, from now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds >= 60 else { return "Resets momentarily" }
        let minutes = Int(seconds / 60)
        let span =
            minutes >= 24 * 60
            ? "\(minutes / 1440)d \(minutes % 1440 / 60)h"
            : minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
        let day =
            Calendar.current.isDate(date, inSameDayAs: now)
            ? "" : date.formatted(.dateTime.weekday(.abbreviated)) + " "
        return "Resets in \(span) · \(day)\(date.formatted(date: .omitted, time: .shortened))"
    }
}

private struct LimitRow: View {
    let limit: CodexLimit
    let blocked: Bool
    let forecast: LimitForecast
    let now: Date

    private var name: String {
        switch limit.windowMinutes {
        case 300: "5-hour window"
        case 10_080: "Weekly window"
        default: "\(limit.label) window"
        }
    }

    var body: some View {
        let used = blocked ? limit.usedPercent : forecast.peakPercent
        let pace = used - limit.elapsed(at: now) * 100
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.system(size: 14, weight: .medium))
                Spacer()
                Text("\(Readout.percent(min(used, 999), of: 100)) used")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                    .contentTransition(.numericText(value: used))
            }
            PaceBar(used: used, elapsed: limit.elapsed(at: now))
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(UsageLimitsView.countdown(to: limit.resetsAt, from: now)).foregroundStyle(Ink.muted)
                Spacer()
                outlook(used: used, pace: pace)
            }
            .font(.system(size: 12.5)).monospacedDigit()
        }
        .padding(18)
        .background(Ink.panel.opacity(0.6), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.line.opacity(0.6), lineWidth: 0.5))
        .frame(maxWidth: 720, alignment: .leading)
    }

    @ViewBuilder private func outlook(used: Double, pace: Double) -> some View {
        if blocked {
            Text("Blocked until the weekly window resets").foregroundStyle(Ink.negative)
        } else if used >= 100 {
            Text("Limit reached").foregroundStyle(Ink.negative)
        } else if let end = forecast.runsOutAt {
            Text("At this rate, runs out \(end.formatted(date: .omitted, time: .shortened))")
                .foregroundStyle(Ink.warning)
                .help("A straight-line fit over this window’s readings")
        } else {
            let text =
                pace > 5
                ? "Ahead of pace · \(Int(pace.rounded())) pts"
                : pace < -5 ? "Under pace · \(Int((-pace).rounded())) pts headroom" : "On pace"
            Text(text).foregroundStyle(pace > 5 ? Ink.warning : Ink.muted)
                .help(
                    pace > 5
                        ? "Ahead of pace: spending faster than the window elapses. The line is where even spending would be."
                        : pace < -5
                            ? "Under pace: headroom left for the rest of the window. The line is where even spending would be."
                            : "On pace with the window. The line is where even spending would be.")
        }
    }
}

/// A capsule bar with a gap cut at the even-spending point.
private struct PaceBar: View {
    let used: Double
    let elapsed: Double

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fill = width * min(1, max(0, used / 100))
            let tick = width * elapsed
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule().fill(used >= 90 ? Ink.orange : Color.primary.opacity(0.78)).frame(width: max(fill, 0))
                if width >= 6, elapsed > 0, elapsed < 1 {
                    Rectangle().fill(Ink.dashboard).frame(width: 3, height: 12).offset(x: tick - 1.5)
                    Capsule().fill(Color.primary.opacity(0.55)).frame(width: 1.5, height: 12).offset(
                        x: tick - 0.75)
                }
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityLabel(
            "\(Int(used.rounded())) percent used, \(Int((elapsed * 100).rounded())) percent of the window elapsed"
        )
    }
}

private struct HitRow: View {
    let hit: ClaudeLimitHit
    let now: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "hourglass").foregroundStyle(Ink.orange)
            VStack(alignment: .leading, spacing: 5) {
                Text("\(hit.name.prefix(1).uppercased() + hit.name.dropFirst()) limit reached")
                    .font(.system(size: 14, weight: .medium))
                Text(
                    "Hit \(UsageLimitsView.age(hit.hitAt, now)) · \(UsageLimitsView.countdown(to: hit.resetsAt, from: now))"
                )
                .font(.system(size: 12.5)).foregroundStyle(Ink.muted).monospacedDigit()
            }
            Spacer()
        }
        .padding(18)
        .background(Ink.panel.opacity(0.6), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.line.opacity(0.6), lineWidth: 0.5))
        .frame(maxWidth: 720, alignment: .leading)
    }
}
