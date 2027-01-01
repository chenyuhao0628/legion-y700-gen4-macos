// SPDX-License-Identifier: BSD-2-Clause-Patent
// Derived from OPPO-Pad-Mini-macOS-Release OPDPatternGridView.swift (BSD-2-Clause-Patent),
// adapted for Lenovo Legion Y700 Gen 4 (TB322FC / elden, 1904x3040 @ 60-165 Hz).

import SwiftUI

struct EldenPatternGridView: View {
    let gridSize: CGFloat
    let hideTrail: Bool
    let isDisabled: Bool
    let isError: Bool
    var theme: LockscreenThemeSpec = .glass
    let onBegin: () -> Void
    let onComplete: ([Int]) -> Void

    @State private var selectedNodes: [Int] = []
    @State private var currentPoint: CGPoint? = nil
    @State private var isDragging: Bool = false

    private var cellSpacing: CGFloat { gridSize / 3.0 }
    private var hitRadius: CGFloat { max(30.0, cellSpacing * 0.36) }
    private var nodeDiameter: CGFloat { max(56.0, cellSpacing * 0.56) }

    private func center(for node: Int) -> CGPoint {
        let row = node / 3
        let col = node % 3
        return CGPoint(
            x: cellSpacing * (CGFloat(col) + 0.5),
            y: cellSpacing * (CGFloat(row) + 0.5)
        )
    }

    private func midpoint(between a: Int, and b: Int) -> Int? {
        if a == b || a < 0 || a > 8 || b < 0 || b > 8 { return nil }
        let ar = a / 3, ac = a % 3
        let br = b / 3, bc = b % 3
        let dr = ar - br, dc = ac - bc
        if (dr == 0 && abs(dc) == 2) || (dc == 0 && abs(dr) == 2) || (abs(dr) == 2 && abs(dc) == 2) {
            return ((ar + br) / 2) * 3 + ((ac + bc) / 2)
        }
        return nil
    }

    private func hitTest(_ pt: CGPoint) -> Int? {
        for i in 0..<9 {
            let c = center(for: i)
            let dx = pt.x - c.x
            let dy = pt.y - c.y
            if dx * dx + dy * dy <= hitRadius * hitRadius { return i }
        }
        return nil
    }

    private func appendNode(_ node: Int) {
        if selectedNodes.contains(node) { return }
        if let prev = selectedNodes.last,
           let mid = midpoint(between: prev, and: node),
           !selectedNodes.contains(mid) {
            selectedNodes.append(mid)
        }
        selectedNodes.append(node)
    }

    var body: some View {
        ZStack {
            Canvas { ctx, _ in
                guard !hideTrail, !selectedNodes.isEmpty else { return }
                var path = Path()
                path.move(to: center(for: selectedNodes[0]))
                for idx in selectedNodes.dropFirst() {
                    path.addLine(to: center(for: idx))
                }
                if isDragging, let pt = currentPoint {
                    path.addLine(to: pt)
                }
                let strokeColor: Color = isError ? theme.patternErrorColor.swiftUIColor : theme.patternLineColor.swiftUIColor
                ctx.stroke(
                    path,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: 5.0, lineCap: .round, lineJoin: .round)
                )
            }
            .allowsHitTesting(false)

            ForEach(0..<9, id: \.self) { idx in
                let active = !hideTrail && selectedNodes.contains(idx)
                let pos = center(for: idx)
                let activeClr = theme.patternActiveColor.swiftUIColor
                let errClr = theme.patternErrorColor.swiftUIColor
                let nodeClr = theme.patternNodeColor.swiftUIColor
                let shapeRadius: CGFloat = theme.isRoundedSquareKeys ? nodeDiameter * 0.28 : nodeDiameter * 0.5
                ZStack {
                    RoundedRectangle(cornerRadius: shapeRadius, style: .continuous)
                        .fill(active ? (isError ? errClr.opacity(0.32) : activeClr.opacity(0.24)) : theme.keyFill.swiftUIColor.opacity(0.35))
                        .frame(width: nodeDiameter, height: nodeDiameter)
                        .glassEffect(.clear.tint(.black.opacity(0.18)), in: RoundedRectangle(cornerRadius: shapeRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: shapeRadius, style: .continuous)
                                .strokeBorder(
                                    active ? (isError ? errClr : activeClr) : theme.keyBorder.swiftUIColor,
                                    lineWidth: active ? 2.5 : 1.0
                                )
                        )

                    Circle()
                        .fill(active ? (isError ? errClr : activeClr) : nodeClr)
                        .frame(width: active ? 16 : 11, height: active ? 16 : 11)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                }
                .scaleEffect(active ? 1.08 : 1.0)
                .animation(.spring(response: 0.14, dampingFraction: 0.72), value: active)
                .position(pos)
                .allowsHitTesting(false)
            }
        }
        .frame(width: gridSize, height: gridSize)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { val in
                    guard !isDisabled else { return }
                    if !isDragging { onBegin() }
                    isDragging = true
                    currentPoint = val.location
                    if let hit = hitTest(val.location) { appendNode(hit) }
                }
                .onEnded { _ in
                    guard !isDisabled else {
                        isDragging = false
                        currentPoint = nil
                        selectedNodes.removeAll()
                        return
                    }
                    isDragging = false
                    currentPoint = nil
                    let captured = selectedNodes
                    selectedNodes.removeAll()
                    if !captured.isEmpty { onComplete(captured) }
                }
        )
    }
}
