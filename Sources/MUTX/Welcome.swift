import SwiftUI

struct Welcome: View {
    @Environment(Studio.self) private var studio

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Brand(size: 35)
                        Text("MUTX").font(.system(size: 24, weight: .bold)).tracking(1.8)
                    }
                    Spacer()
                    Text("Rehearse\nthe merge.")
                        .font(.system(size: min(geo.size.width * 0.056, 76), weight: .semibold))
                        .tracking(-2.8).lineSpacing(-7).minimumScaleFactor(0.7)
                    Text("Combine Git branches and worktrees.\nTest the result in a temporary copy.")
                        .font(.system(size: 16)).foregroundStyle(Color(rgb: 0xBDBDBB))
                        .lineSpacing(5).padding(.top, 18)
                    Spacer().frame(height: 14)
                }
                .foregroundStyle(Color(rgb: 0xFAF8F3))
                .padding(.horizontal, min(geo.size.width * 0.044, 64))
                .padding(.vertical, 55)
                .frame(width: geo.size.width * 0.49, height: geo.size.height, alignment: .leading)
                .background { WelcomeArt() }.clipped()
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Set up your workspace").font(.system(size: 24, weight: .semibold)).tracking(-0.5)
                        Text("Find your projects and their worktrees in one pass, or drop a repository here.")
                            .foregroundStyle(Ink.muted).lineSpacing(3)
                    }
                    VStack(spacing: 7) {
                        launchOption("Find my projects…", "square.grid.2x2", "⌘L", primary: true) {
                            studio.showWorkspace()
                        }
                        launchOption("Open repository…", "folder", "⌘O", primary: false) {
                            studio.chooseFolder()
                        }
                        launchOption("Storage and usage", "internaldrive", "", primary: false) {
                            studio.section = .storage
                        }
                    }
                    if !studio.recent.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                SectionLabel("Recent repositories")
                                Spacer()
                                Button("Clear") { studio.clearRecent() }.buttonStyle(.plain).foregroundStyle(
                                    Ink.muted
                                )
                                .font(.system(size: 11))
                            }
                            .padding(.bottom, 3)
                            ForEach(studio.recent.prefix(3), id: \.self) { path in
                                Button {
                                    studio.open(URL(fileURLWithPath: path, isDirectory: true))
                                } label: {
                                    HStack {
                                        Image(systemName: "folder").foregroundStyle(Ink.faint)
                                        Text((path as NSString).lastPathComponent).fontWeight(.medium)
                                        Spacer()
                                        Text(
                                            ((path as NSString).deletingLastPathComponent as NSString)
                                                .abbreviatingWithTildeInPath
                                        )
                                        .foregroundStyle(Ink.faint).font(.system(size: 11)).truncationMode(
                                            .head)
                                    }.lineLimit(1).padding(6).rowHover()
                                }.buttonStyle(.plain).help(path)
                            }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "lock").foregroundStyle(Ink.faint)
                            Text("Works locally. No account or code upload required.")
                                .foregroundStyle(Ink.muted).lineSpacing(3).font(.system(size: 12))
                        }
                    }
                }
                .frame(maxWidth: 350)
                .padding(46)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.paper)
            }
        }
    }

    private func launchOption(
        _ title: String, _ icon: String, _ key: String, primary: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium)).frame(width: 20)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(key).opacity(0.75).font(.system(size: 12))
            }
            .padding(.horizontal, 16).frame(height: 48)
            .foregroundStyle(primary ? Color.white : .primary)
            .background(primary ? Color(rgb: 0xCB430D) : Ink.well, in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct WelcomeArt: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let origin = CGPoint(x: 0, y: 0)
            context.fill(
                Path(CGRect(origin: origin, size: size)),
                with: .linearGradient(
                    Gradient(colors: [Color(rgb: 0x222326), Color(rgb: 0x101112)]),
                    startPoint: origin, endPoint: CGPoint(x: w, y: h)
                ))
            for x in stride(from: 4.0, to: w, by: 18) {
                for y in stride(from: 0.0, to: h * 0.64, by: 18) {
                    let opacity = max(0, 0.16 * (1 - y / (h * 0.64)))
                    context.fill(
                        Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)),
                        with: .color(.white.opacity(opacity)))
                }
            }
            for layer in 0..<3 {
                for index in 0..<30 {
                    let t = CGFloat(index) / 29
                    let y = h * [0.24, 0.38, 0.505][layer]
                    let shift = h * 0.11 * t
                    let bend = CGFloat(layer) * w * 0.09
                    var path = Path()
                    path.move(to: CGPoint(x: -4, y: y + shift))
                    path.addCurve(
                        to: CGPoint(x: w * 1.04, y: h * 0.13 + (0.25 - t * 0.22) * h),
                        control1: CGPoint(x: w * 0.48 + bend, y: y + shift),
                        control2: CGPoint(x: w * (0.54 + t * 0.18), y: h * 0.26 + (0.2 - t * 0.35) * h)
                    )
                    let colors: [Color] = [
                        Color(rgb: 0xEEE3CF), Color(rgb: 0xFB4812), Color(rgb: 0xFF853F),
                    ]
                    let color = colors[layer]
                    context.stroke(
                        path,
                        with: .linearGradient(
                            Gradient(colors: [color.opacity(0.32), color.opacity(0.94), color.opacity(0.48)]),
                            startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: w, y: h * 0.16)
                        ), lineWidth: layer == 0 ? 0.9 : 1.35)
                }
            }
        }
        .accessibilityHidden(true)
    }
}
