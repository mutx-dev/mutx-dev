import MUTXCore
import SwiftUI

/// The engine supplies the only completion signal. A short job can finish during the opening
/// movement, so the controls and actual result update independently of the artwork.
struct CleanupRunState: Identifiable {
    let id = UUID()
    let level: NukeLevel
    let count: Int
    var started: TimeInterval = CACurrentMediaTime()
    private(set) var finished: TimeInterval?
    private(set) var report: CleanupReport?
    /// What sits in Trash, and how many items.
    private(set) var bytes: Int64 = 0
    private(set) var trashed = 0
    /// What was deleted for good because it rebuilds itself. Counted as back from the start; corrected by `settle`
    /// once the purge folder is emptied.
    private(set) var deleted: Int64 = 0
    /// Items approved for deleting for good that MUTX couldn't delete completely. Their space isn't back.
    private(set) var retained = 0
    /// Items cleared either way.
    private(set) var moved = 0
    /// Set once the person empties this run's items from Trash.
    var freed: Int64?
    /// Items emptying left in place: changed since, held by the system or not removable. Undo still covers them.
    var left = 0
    var emptying = false

    mutating func complete(_ report: CleanupReport, at time: TimeInterval = CACurrentMediaTime()) {
        guard finished == nil else { return }
        self.report = report
        finished = time
        for item in report.removed {
            switch item.state {
            case .trashed:
                moved += 1
                trashed += 1
                bytes &+= item.bytes
            case .deleted:
                moved += 1
                deleted &+= item.promised
            case .retained:
                moved += 1
                retained += 1
            case .removed, .purged, .restored: break
            }
        }
    }

    /// Takes what deleting for good actually did, once it's done: `run` as the journal records it then.
    mutating func settle(_ run: TidyRun) {
        guard report?.run.id == run.id else { return }
        deleted = run.deleted
        retained = run.retained
    }

    var release: TimeInterval? {
        guard let finished else { return nil }
        guard moved > 0 else { return finished }
        let windup: TimeInterval =
            switch level {
            case .sweep: 0.39
            case .deep: 0.55
            case .moab: 0.72
            }
        return max(started + windup, finished)
    }

    var duration: TimeInterval {
        guard moved > 0 else { return 0.22 }
        switch level {
        case .sweep: return 0.85
        case .deep: return 1.10
        case .moab: return 1.48
        }
    }

    func phase(at time: TimeInterval) -> Double {
        guard let release else { return 0 }
        return min(1, max(0, (time - release) / duration))
    }
}

/// The display link draws only the artwork. SwiftUI updates the controls on actual cleanup events.
struct NukeMotion: View {
    let run: CleanupRunState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var renderer: CleanupPipeline?
    @State private var showMark = true
    @State private var settled = false

    var body: some View {
        let moving = !reduceMotion && !settled && phase == .active
        ZStack {
            if moving, let renderer {
                CleanupSurface(pipeline: renderer, run: run)
            }
            endMark
                .opacity(!moving || showMark ? 1 : 0)
                .scaleEffect(!moving || showMark ? 1 : 0.92)
        }
        .task(id: moving) {
            guard moving, let pipeline = await CleanupPipeline.prepare.value,
                !Task.isCancelled, run.phase(at: CACurrentMediaTime()) < 0.62
            else { return }
            renderer = pipeline
            withAnimation(.easeOut(duration: 0.145)) { showMark = false }
        }
        .task(id: run.finished) {
            guard let release = run.release else { return }
            let end = release + run.duration
            let delay = release + run.duration * 0.62 - CACurrentMediaTime()
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            let remaining = max(0, end - CACurrentMediaTime())
            withAnimation(reduceMotion ? nil : .easeInOut(duration: remaining)) { showMark = true }
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { settled = true }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private var endMark: some View {
        ZStack {
            Vortex(power: Double(run.level.rawValue), ticks: false).aspectRatio(1, contentMode: .fit)
                .opacity(run.finished != nil && run.moved == 0 ? 0.42 : 1)
            if let report = run.report {
                Image(systemName: run.moved == 0 ? "minus" : report.run.skipped.isEmpty ? "checkmark" : "info")
                    .font(.system(size: 48, weight: .semibold)).foregroundStyle(.white)
            } else {
                Brand(size: 44)
            }
        }.padding(.vertical, 22)
    }
}
