import MUTXCore
import SwiftUI

extension NukeLevel {
    var name: String {
        switch self {
        case .sweep: "Sweep"
        case .deep: "Deep"
        case .moab: "MOAB"
        }
    }

    var caption: String {
        switch self {
        case .sweep: "Clear builds and clutter"
        case .deep: "Clear developer tools"
        case .moab: "Clear everything"
        }
    }

    var explanation: String {
        switch self {
        case .sweep: "Caches, logs, build output and agent worktrees. Everything goes to the Trash."
        case .deep: "Also simulators, Docker, old Xcode, archives, old sessions and screenshots."
        case .moab: "Also local models, virtual machines and device backups."
        }
    }
}

/// Each level folds the same band more tightly. SwiftUI draws only transitions and scan updates.
struct Vortex: View, Animatable {
    nonisolated var power: Double
    var ticks = true

    nonisolated var animatableData: Double {
        get { power }
        set { power = newValue }
    }

    var body: some View {
        Canvas { canvas, size in
            let radius = min(size.width, size.height) / 2
            let tau = 2 * Double.pi
            let energy = max(0, min(1, (power - 1) / 2))
            let turn = 0.29 + energy * 0.88
            canvas.translateBy(x: size.width / 2, y: size.height / 2)
            canvas.scaleBy(x: radius, y: radius)
            func point(_ angle: Double, _ r: Double) -> CGPoint {
                CGPoint(x: cos(angle) * r, y: sin(angle) * r)
            }
            func disk(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
            }
            let halo = Gradient(stops: [
                .init(color: Color(rgb: 0xFE4A02).opacity(0), location: 0.35),
                .init(color: Color(rgb: 0xFE4A02).opacity(0.13 + energy * 0.12), location: 0.73),
                .init(color: Color(rgb: 0xFE4A02).opacity(0), location: 1),
            ])
            canvas.fill(disk(1), with: .radialGradient(halo, center: .zero, startRadius: 0, endRadius: 1))
            if ticks {
                var fine = Path()
                var major = Path()
                for tick in 0..<120 {
                    let t = Double(tick) * tau / 120
                    if tick.isMultiple(of: 10) {
                        major.move(to: point(t, 0.959))
                        major.addLine(to: point(t, 0.994))
                    } else {
                        fine.move(to: point(t, 0.977))
                        fine.addLine(to: point(t, 0.994))
                    }
                }
                canvas.stroke(fine, with: .color(.white.opacity(0.21)), lineWidth: 0.0045)
                canvas.stroke(major, with: .color(.white.opacity(0.46)), lineWidth: 0.0065)
            }
            let steps = 156
            let step = tau / Double(steps)
            var glints = Path()
            for i in 0..<steps {
                let a = Double(i) * step
                let angle = a + energy * 1.65
                let diamond = cos(4 * a + power * 1.08)
                let ripple = diamond * (1 - energy) + cos(3 * a + power * 0.8) * energy
                let light = (cos(2 * a - 0.47 + energy * 1.3) + 1) / 2
                let outer = 0.85 + (0.061 + energy * 0.027) * ripple + 0.01 * sin(a * 6 + energy)
                let inner = 0.658 - 0.095 * energy + (0.022 + 0.014 * energy) * sin(3 * a + power)
                let end = angle + turn + 0.105 * ripple
                let begin = point(angle, inner)
                let tip = point(end, outer)
                let width = step * (0.84 + energy * 0.1)
                let first = point(angle + turn * 0.32, inner + 0.018)
                let last = point(end - turn * 0.33, outer + 0.022)
                var blade = Path()
                blade.move(to: begin)
                blade.addCurve(to: tip, control1: first, control2: last)
                blade.addCurve(
                    to: point(angle + width * 0.72, inner),
                    control1: point(end - turn * 0.33 + width * 1.55, outer + 0.022),
                    control2: point(angle + turn * 0.32 + width, inner + 0.018))
                blade.closeSubpath()
                let ember = Color(
                    red: 1, green: 0.38 - 0.22 * energy + 0.46 * light, blue: 0.065 + 0.24 * light)
                let hot = Color(red: 1, green: 0.26 - 0.21 * energy + 0.28 * light, blue: 0.04 + 0.07 * light)
                let shade = Gradient(stops: [
                    .init(color: ember.opacity(0.64 + light * 0.36), location: 0),
                    .init(color: hot.opacity(0.98), location: 0.52),
                    .init(
                        color: Color(red: 1, green: 0.31 - 0.2 * energy, blue: 0.015)
                            .opacity(0.29 + light * 0.69), location: 1),
                ])
                canvas.fill(blade, with: .linearGradient(shade, startPoint: begin, endPoint: tip))
                if light > 0.72 {
                    glints.move(to: begin)
                    glints.addCurve(to: tip, control1: first, control2: last)
                }
            }
            canvas.stroke(glints, with: .color(Color(rgb: 0xFFD098).opacity(0.23)), lineWidth: 0.0034)
        }
        .accessibilityHidden(true)
    }
}

struct LevelGlyph: View {
    let level: NukeLevel
    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(0..<level.rawValue, id: \.self) { _ in
                Rectangle().frame(width: 3.4, height: 11)
            }
        }.transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.4, d: 1, tx: 2.2, ty: 0))
            .frame(width: 17, height: 14)
    }
}

private struct LevelButton: View {
    let level: NukeLevel
    let selected: Bool
    let marker: Namespace.ID
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 7) {
                LevelGlyph(level: level).foregroundStyle(
                    selected ? Color(rgb: 0xFF7941) : Color.white.opacity(0.48))
                Text(level.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(selected ? .white : .white.opacity(hovered ? 0.95 : 0.72))
            .frame(maxWidth: .infinity, minHeight: 34)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8).fill(Color(rgb: 0x39393B))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(
                                .white.opacity(0.16), lineWidth: 0.75)
                        }
                        .matchedGeometryEffect(id: "level", in: marker)
                } else if hovered {
                    RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .onHover { hovered = $0 }
            .accessibilityLabel("Level \(level.rawValue), \(level.name)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(level.explanation)
    }
}

struct NukeAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .bold)).foregroundStyle(Color(rgb: 0x210C03))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                shape.fill(
                    LinearGradient(
                        colors: [Color(rgb: 0xFF8241), Color(rgb: 0xFF601B)], startPoint: .top,
                        endPoint: .bottom)
                )
                .overlay(alignment: .trailing) {
                    HStack(spacing: 5) {
                        ForEach(0..<4) { i in
                            Rectangle().fill(.black.opacity(0.04 + Double(i) * 0.045)).frame(width: 10)
                        }
                    }.transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.44, d: 1, tx: 16, ty: 0))
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(0.29), lineWidth: 0.85) }
                .shadow(color: Ink.accent.opacity(enabled ? hovered ? 0.26 : 0.13 : 0), radius: 11, y: 4)
            }
            .contentShape(.rect(cornerRadius: 11))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.983 : 1)
            .brightness(hovered && enabled && !configuration.isPressed ? 0.055 : 0)
            .opacity(enabled ? 1 : 0.52)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: configuration.isPressed)
    }
}

struct NukeDial: View {
    @Binding var level: NukeLevel
    @Namespace private var marker
    let plan: NukePlan?
    let busy: Bool
    let progress: SurveyProgress?
    let status: String
    let hint: String
    let button: String
    let disabled: Bool
    let rescan: Bool
    let partial: Bool
    let review: () -> Void
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { frame in
            let diameter = min(296, frame.size.width * 0.405)
            HStack(spacing: 0) {
                ZStack {
                    Vortex(power: Double(level.rawValue))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.54), value: level)
                    if busy && plan == nil, let progress, progress.total > 0 {
                        Circle().trim(from: 0, to: CGFloat(progress.completed) / CGFloat(progress.total))
                            .stroke(Color(rgb: 0xFF995B), style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                            .rotationEffect(.degrees(-90)).padding(1)
                            .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: progress.completed)
                            .accessibilityHidden(true)
                    }
                    VStack(spacing: 5) {
                        if busy && plan == nil {
                            if let progress, progress.total > 0 {
                                let percent = progress.completed * 100 / progress.total
                                Text("\(percent)%").font(.system(size: 38, weight: .bold, design: .default))
                                    .tracking(-1.6).monospacedDigit()
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                            } else {
                                Brand(size: 34).padding(.bottom, 4)
                            }
                            Text(level == .moab && progress == nil ? "Discovering" : "Scanning")
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                        } else if let plan, plan.findings.isEmpty {
                            Image(systemName: partial ? "info.circle" : "checkmark")
                                .font(.system(size: 33, weight: .semibold))
                                .foregroundStyle(Color(rgb: 0xFFA46C)).accessibilityHidden(true)
                            Text(partial ? "No items found" : "All clear").font(
                                .system(size: 14, weight: .medium))
                        } else if let plan, plan.bytes == 0 {
                            Text(plan.findings.count.formatted())
                                .font(.system(size: 39, weight: .bold, design: .default)).monospacedDigit()
                                .tracking(-1.6).lineLimit(1).minimumScaleFactor(0.7)
                            Text(plan.findings.count == 1 ? "item · 0 B" : "items · 0 B")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1).minimumScaleFactor(0.85)
                        } else {
                            let amount = plan.map { Readout.size($0.bytes).split(separator: " ") } ?? []
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(amount.first.map(String.init) ?? "—")
                                    .font(.system(size: 39, weight: .bold, design: .default)).tracking(-1.6)
                                    .monospacedDigit()
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                if amount.count == 2 {
                                    Text(String(amount[1])).font(.system(size: 17, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                            }.lineLimit(1).minimumScaleFactor(0.7)
                            let count = plan?.findings.count ?? 0
                            Text(
                                plan == nil
                                    ? "Ready to scan" : "\(count.formatted()) \(count == 1 ? "item" : "items")"
                            )
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.72))
                        }
                    }
                    .frame(width: diameter * 0.49)
                    .accessibilityElement(children: .combine)
                }
                .frame(width: diameter, height: diameter)
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 3) {
                        ForEach(NukeLevel.allCases, id: \.self) { value in
                            LevelButton(level: value, selected: value == level, marker: marker) {
                                level = value
                            }
                        }
                    }
                    .animation(reduceMotion ? nil : .snappy(duration: 0.25, extraBounce: 0.04), value: level)
                    .padding(4).background(Color.black.opacity(0.33), in: .rect(cornerRadius: 12))
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.09)) }
                    .accessibilityElement(children: .contain).accessibilityLabel("Cleanup level")
                    Text(level.caption).font(.system(size: 28, weight: .bold))
                        .tracking(-0.97).lineLimit(1).minimumScaleFactor(0.82)
                        .padding(.top, 24)
                    Text(level.explanation).font(.system(size: 14)).lineSpacing(2)
                        .foregroundStyle(.white.opacity(0.73))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                    Group {
                        if busy {
                            HStack(spacing: 10) {
                                if progress == nil {
                                    ProgressView().controlSize(.small).colorScheme(.dark)
                                } else {
                                    Image(systemName: "magnifyingglass").foregroundStyle(Color(rgb: 0xFF8A4F))
                                }
                                Text(status).font(.system(size: 13, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                            }.padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44)
                                .background(.white.opacity(0.075), in: .rect(cornerRadius: 11))
                                .overlay(alignment: .leading) {
                                    if let progress, progress.total > 0 {
                                        GeometryReader { bounds in
                                            Color(rgb: 0xF46628).opacity(0.19)
                                                .frame(
                                                    width: bounds.size.width * Double(progress.completed)
                                                        / Double(progress.total)
                                                )
                                                .animation(
                                                    reduceMotion ? nil : .smooth(duration: 0.25),
                                                    value: progress.completed)
                                        }.allowsHitTesting(false)
                                    }
                                }
                                .clipShape(.rect(cornerRadius: 11))
                        } else {
                            HStack(spacing: 17) {
                                Button(action: action) {
                                    HStack(spacing: 8) {
                                        Image(
                                            systemName: rescan
                                                ? "arrow.clockwise"
                                                : level == .sweep ? "bolt.fill" : "checklist"
                                        )
                                        .accessibilityHidden(true)
                                        Text(button)
                                    }
                                }.buttonStyle(NukeAction()).disabled(disabled)
                                if level == .sweep && !rescan {
                                    Button("Review items…", action: review)
                                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.87))
                                        .font(.system(size: 13, weight: .medium))
                                        .fixedSize().frame(minHeight: 40).disabled(disabled)
                                }
                            }
                        }
                    }.padding(.top, 13)
                    Text(hint).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2).minimumScaleFactor(0.85).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.top, 10)
                }
                .frame(width: min(441, frame.size.width * 0.46))
                .padding(.trailing, frame.size.width * 0.074)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 322)
        .task(id: plan?.findings.isEmpty) {
            if !reduceMotion && plan?.findings.isEmpty == false { _ = CleanupPipeline.prepare }
        }
        .foregroundStyle(.white)
        .background {
            let surface = RoundedRectangle(cornerRadius: 21, style: .continuous)
            surface.fill(
                LinearGradient(
                    colors: [Color(rgb: 0x111112), Color(rgb: 0x1C1C1D), Color(rgb: 0x161617)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay {
                Canvas { canvas, size in
                    var marks = Path()
                    for y in stride(from: 9.0, to: size.height, by: 13) {
                        for x in stride(from: 9.0, to: size.width * 0.52, by: 13) {
                            marks.addEllipse(in: CGRect(x: x, y: y, width: 1.2, height: 1.2))
                        }
                    }
                    canvas.fill(
                        marks,
                        with: .linearGradient(
                            Gradient(colors: [
                                .white.opacity(0.14), .white.opacity(0.035), .clear,
                            ]), startPoint: .zero, endPoint: .init(x: size.width * 0.52, y: 0)))
                }.clipShape(surface).allowsHitTesting(false)
            }
            .overlay {
                surface.fill(
                    RadialGradient(
                        colors: [Color(rgb: 0x4C2819).opacity(0.58), .clear],
                        center: .init(x: 0.23, y: 0.54), startRadius: 20, endRadius: 255))
            }
            .overlay { surface.strokeBorder(.white.opacity(0.11), lineWidth: 0.85) }
        }
    }
}
