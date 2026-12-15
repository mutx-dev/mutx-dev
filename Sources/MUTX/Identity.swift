import SwiftUI

/// Both halves use the same path, rotated around the diamond in the centre.
struct MUTXMark: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 760
        let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
        var rail = Path()
        rail.move(to: CGPoint(x: -358, y: 85))
        rail.addQuadCurve(to: CGPoint(x: -343, y: 45), control: CGPoint(x: -358, y: 62))
        rail.addLine(to: CGPoint(x: -40, y: -327))
        rail.addQuadCurve(to: CGPoint(x: 40, y: -327), control: CGPoint(x: 0, y: -377))
        rail.addLine(to: CGPoint(x: 220, y: -107))
        rail.addLine(to: CGPoint(x: 133, y: 0))
        rail.addLine(to: CGPoint(x: 9, y: -152))
        rail.addQuadCurve(to: CGPoint(x: -9, y: -152), control: CGPoint(x: 0, y: -163))
        rail.addLine(to: CGPoint(x: -345, y: 260))
        rail.addQuadCurve(to: CGPoint(x: -358, y: 256), control: CGPoint(x: -358, y: 276))
        rail.closeSubpath()

        var mark = Path()
        mark.addPath(rail, transform: transform.scaledBy(x: scale, y: scale))
        mark.addPath(rail, transform: transform.scaledBy(x: -scale, y: -scale))
        var core = Path()
        core.move(to: CGPoint(x: -14, y: -76))
        core.addQuadCurve(to: CGPoint(x: 14, y: -76), control: CGPoint(x: 0, y: -93))
        core.addLine(to: CGPoint(x: 60, y: -19))
        core.addQuadCurve(to: CGPoint(x: 60, y: 15), control: CGPoint(x: 73, y: -2))
        core.addLine(to: CGPoint(x: 14, y: 71))
        core.addQuadCurve(to: CGPoint(x: -14, y: 71), control: CGPoint(x: 0, y: 88))
        core.addLine(to: CGPoint(x: -60, y: 15))
        core.addQuadCurve(to: CGPoint(x: -60, y: -19), control: CGPoint(x: -73, y: -2))
        core.closeSubpath()
        mark.addPath(core, transform: transform.scaledBy(x: scale, y: scale))
        return mark
    }
}

struct Brand: View {
    var size: CGFloat = 22

    var body: some View {
        MUTXMark().fill(Ink.accent)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Outline the wordmark so its cut corners survive at small sizes without a bundled font.
struct MUTXWordmark: Shape {
    private static let outlines: [[CGPoint]] = [
        [
            CGPoint(x: 0, y: 32), CGPoint(x: 0, y: 0), CGPoint(x: 12, y: 0), CGPoint(x: 20.5, y: 12.7),
            CGPoint(x: 29, y: 0), CGPoint(x: 41, y: 0), CGPoint(x: 41, y: 32), CGPoint(x: 30, y: 32),
            CGPoint(x: 30, y: 14.4), CGPoint(x: 20.5, y: 27.5), CGPoint(x: 11, y: 14.4), CGPoint(x: 11, y: 32),
        ],
        [
            CGPoint(x: 45, y: 0), CGPoint(x: 56.5, y: 0), CGPoint(x: 56.5, y: 20), CGPoint(x: 59.7, y: 23.2),
            CGPoint(x: 66.5, y: 23.2), CGPoint(x: 69.7, y: 20), CGPoint(x: 69.7, y: 0), CGPoint(x: 81.2, y: 0),
            CGPoint(x: 81.2, y: 23.5), CGPoint(x: 72.7, y: 32), CGPoint(x: 53.5, y: 32),
            CGPoint(x: 45, y: 23.5),
        ],
        [
            CGPoint(x: 84.5, y: 0), CGPoint(x: 119, y: 0), CGPoint(x: 119, y: 9.3), CGPoint(x: 107.5, y: 9.3),
            CGPoint(x: 107.5, y: 32), CGPoint(x: 96, y: 32), CGPoint(x: 96, y: 9.3), CGPoint(x: 84.5, y: 9.3),
        ],
        [
            CGPoint(x: 121, y: 0), CGPoint(x: 134.5, y: 0), CGPoint(x: 141.4, y: 8.7), CGPoint(x: 148.3, y: 0),
            CGPoint(x: 161.5, y: 0), CGPoint(x: 148.1, y: 15.8), CGPoint(x: 161.9, y: 32),
            CGPoint(x: 148, y: 32), CGPoint(x: 141.1, y: 23.3), CGPoint(x: 134.2, y: 32),
            CGPoint(x: 120.7, y: 32), CGPoint(x: 134.2, y: 16),
        ],
    ]

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / 167, rect.height / 32)
        var path = Path()
        for letter in Self.outlines {
            let points = letter.map { point in
                CGPoint(
                    x: rect.minX + (point.x + (32 - point.y) * 0.145) * scale,
                    y: rect.minY + point.y * scale)
            }
            path.addLines(points)
            path.closeSubpath()
        }
        return path
    }
}

struct MUTXSignature: View {
    var size: CGFloat = 26
    var body: some View {
        HStack(spacing: size * 0.23) {
            Brand(size: size)
            MUTXWordmark().frame(width: size * 2.92, height: size * 0.56)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("MUTX")
    }
}

/// A short stroke at the same angle as the mark. Used only for active controls.
struct SignalCut: Shape {
    func path(in rect: CGRect) -> Path {
        let cut = min(rect.height * 0.84, rect.width * 0.4)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + cut, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - cut, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
