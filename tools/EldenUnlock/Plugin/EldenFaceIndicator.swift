// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

// Presentation only. Camera lifetime and authorization stay in the existing callbacks.
struct EldenFaceIndicator: View {
    let side: CGFloat
    let inset: CGFloat
    let resultAt: Date?
    let matched: Bool
    var theme: LockscreenThemeSpec = .glass
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduced)) { tick in
            EldenFaceFrame(side: side, inset: inset, elapsed: max(0, tick.date.timeIntervalSince(start)),
                           result: resultAt.map { max(0, tick.date.timeIntervalSince($0)) },
                           matched: matched, reduced: reduced, theme: theme)
        }
        .frame(width: side, height: side)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resultAt == nil ? "正在识别人脸" : (matched ? "识别成功" : "识别未通过"))
    }
}

private struct EldenFaceFrame: View {
    let side: CGFloat
    let inset: CGFloat
    let elapsed: Double
    let result: Double?
    let matched: Bool
    let reduced: Bool
    let theme: LockscreenThemeSpec

    private func ease(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    var body: some View {
        let age = result ?? 0
        let failure = result != nil && !matched
        let frown = failure ? (reduced ? 1.0 : ease(age / 0.09)) : 0
        let progress = matched ? (reduced ? 1.0 : ease(age / 0.15)) : 0
        let wave = min(1, age / 0.55)
        let shake = failure && !reduced ? sin(6 * .pi * wave) * (1 - pow(wave, 3)) : 0
        let turn = reduced ? 0 : sin((elapsed - 0.22) * 4.7) * ease((elapsed - 0.2) / 0.22) * (1 - frown)
        let blink = reduced ? 0 : max(0, 1 - abs(elapsed.truncatingRemainder(dividingBy: 1.64) - 0.84) / 0.085)
        let t = min(1, elapsed / 0.38) - 1
        let entry = reduced ? 0 : (2.15 * t + 1.15) * t * t
        let exit = failure && !reduced ? ease((age - 0.61) / 0.19) : 0
        ZStack {
            RoundedRectangle(cornerRadius: side * 0.265, style: .continuous)
                .fill(theme.faceTileBackground.swiftUIColor)
                .overlay {
                    RoundedRectangle(cornerRadius: side * 0.265, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.75)
                }
                .shadow(color: .black.opacity(0.18), radius: side * 0.08, y: side * 0.04)
            Canvas { ctx, size in
                let accent = theme.faceAccentColor.swiftUIColor
                // Coordinates on a 100-unit square, independent of display scale.
                ctx.scaleBy(x: size.width / 100, y: size.height / 100)
                let pen = StrokeStyle(lineWidth: 4.1, lineCap: .round, lineJoin: .round)
                var face = ctx
                face.opacity = 1 - progress
                face.translateBy(x: 50, y: 50)
                face.scaleBy(x: 1 - progress * 0.35, y: 1 - progress * 0.35)
                var corner = Path()
                corner.move(to: CGPoint(x: -12, y: -26))
                corner.addLine(to: CGPoint(x: -17, y: -26))
                corner.addQuadCurve(to: CGPoint(x: -26, y: -17), control: CGPoint(x: -26, y: -26))
                corner.addLine(to: CGPoint(x: -26, y: -12))
                for _ in 0..<4 {
                    face.stroke(corner, with: .color(accent), style: pen)
                    face.rotate(by: .degrees(90))
                }
                // Only the features shake. The tile and its four registration marks stay anchored.
                face.translateBy(x: turn * 4 + shake * 8.2, y: -1.3 * abs(turn))
                face.rotate(by: .degrees(shake * 10))
                face.scaleBy(x: 1 - 0.08 * abs(turn) - 0.26 * abs(shake), y: 1)
                var lines = Path()
                for x in [-11.0, 11.0] {
                    let dir = x < 0 ? 1.0 : -1.0
                    let eye = (3.2 - 3.0 * blink) * (1 - frown)
                    lines.move(to: CGPoint(x: x - dir * 2.6 * frown, y: -6 - eye - 1.8 * frown))
                    lines.addLine(to: CGPoint(x: x + dir * 2.6 * frown, y: -6 + eye + 1.8 * frown))
                }
                let nose = turn * 2 + shake * 2.2
                lines.move(to: CGPoint(x: nose + 1, y: -6))
                lines.addLine(to: CGPoint(x: nose + 1, y: 1))
                lines.addQuadCurve(to: CGPoint(x: nose - 2, y: 4), control: CGPoint(x: nose + 1, y: 4))
                lines.move(to: CGPoint(x: -8, y: 10 + 4 * frown))
                lines.addQuadCurve(to: CGPoint(x: 8, y: 10 + 4 * frown), control: CGPoint(x: 0, y: 18 - 12 * frown))
                face.stroke(lines, with: .color(accent), style: pen)
                if progress > 0 {
                    var check = Path()
                    check.move(to: CGPoint(x: 30, y: 51))
                    check.addLine(to: CGPoint(x: 45, y: 66))
                    check.addLine(to: CGPoint(x: 71, y: 35))
                    ctx.opacity = min(1, progress * 3)
                    ctx.stroke(check.trimmedPath(from: 0, to: progress), with: .color(accent),
                               style: StrokeStyle(lineWidth: 5.7, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .frame(width: side, height: side)
        .offset(y: (inset + side + 12) * (entry - exit))
    }
}
