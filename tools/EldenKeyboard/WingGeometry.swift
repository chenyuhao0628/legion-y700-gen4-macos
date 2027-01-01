// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

// Keep the opposite corner fixed while dragging. Each half has its own
// workspace, so the two NSPanel frames can never meet in the middle.
struct WingGeometry {
    let screen: CGRect
    let right: Bool
    var scope = ""
    var portraitOverride: Bool? = nil
    var portrait: Bool { portraitOverride ?? (screen.height > screen.width) }
    var prefix: String { scope + (portrait ? "Portrait" : "Landscape") + (right ? "Right" : "Left") }
    var span: CGFloat { screen.width - 8 }
    var minWidth: CGFloat { ceil(span * (portrait ? 0.36 : 0.27)) }
    var maxWidth: CGFloat { floor(span * 0.49) }
    var minHeight: CGFloat { min(maxHeight, max(235,ceil(screen.height * (portrait ? 0.22 : 0.30)))) }
    var maxHeight: CGFloat { floor(screen.height * (portrait ? 0.53 : 0.63)) }
    var edge: CGFloat { right ? screen.maxX - 4 : screen.minX + 4 }
    var bottom: CGFloat { screen.minY + 5 }

    var top: CGFloat { screen.maxY - KeyboardGeometry.gripSize.height }
    static func handleFrame(_ frame: CGRect) -> CGRect {
        let size = KeyboardGeometry.gripSize
        return CGRect(x: (frame.midX-size.width/2).rounded(), y: frame.maxY, width: size.width, height: size.height)
    }
    func moved(_ frame: CGRect, by delta: CGPoint) -> CGRect {
        let left = right ? edge-maxWidth : edge
        let x = min(left+maxWidth-frame.width,max(left,frame.minX+delta.x.rounded()))
        let y = min(top-frame.height,max(bottom,frame.minY+delta.y.rounded()))
        return CGRect(origin:CGPoint(x:x,y:y),size:frame.size)
    }

    static func value(in prefs: UserDefaults, scope: String, sideKey: String,
                      commonKey: String, legacyPrefs: UserDefaults = .standard) -> Double? {
        if let value = prefs.object(forKey: scope + sideKey) as? Double { return value }
        for page in [Board.digits.rawValue + ".", Board.symbols.rawValue + "."] where scope.hasSuffix("." + page) {
            let base = String(scope.dropLast(page.count))
            if let value = prefs.object(forKey: base + sideKey) as? Double { return value }
        }
        for key in [sideKey, commonKey] {
            if let value = prefs.object(forKey: key) as? Double { return value }
            if let value = legacyPrefs.object(forKey: key) as? Double { return value }
        }
        return nil
    }

    func restored(_ prefs: UserDefaults = .standard, legacyPrefs: UserDefaults = .standard) -> CGRect {
        let old = portrait ? "Portrait" : "Landscape"
        let legacy = old + (right ? "Right" : "Left")
        func read(_ key: String, _ fallback: Double) -> Double {
            Self.value(in: prefs, scope: scope, sideKey: legacy + key,
                       commonKey: old + key, legacyPrefs: legacyPrefs) ?? fallback
        }
        let w = min(maxWidth,max(minWidth,(read("Width",portrait ? 46 : 36)*span/100).rounded()))
        let h = min(maxHeight,max(minHeight,(read("Height",portrait ? 31 : 43)*screen.height/100).rounded()))
        let dx = max(0,min(maxWidth-w,read("Inset",0)))
        let dy = max(0,min(top-bottom-h,read("Bottom",0)))
        return CGRect(x:right ? edge-dx-w : edge+dx,y:bottom+dy,width:w,height:h)
    }
    func drag(_ frame: CGRect, _ corner: KeyboardGeometry.Corner, by delta: CGPoint) -> CGRect {
        let left = right ? edge-maxWidth : edge
        let rightLimit = left+maxWidth
        let availableW = corner.left ? frame.maxX-left : rightLimit-frame.minX
        let availableH = corner.top ? top-frame.minY : frame.maxY-bottom
        let w = min(availableW,max(minWidth,frame.width + (corner.left ? -delta.x : delta.x).rounded()))
        let h = min(availableH,maxHeight,max(minHeight,frame.height + (corner.top ? delta.y : -delta.y).rounded()))
        return CGRect(x:corner.left ? frame.maxX-w : frame.minX,
                      y:corner.top ? frame.minY : frame.maxY-h,width:w,height:h)
    }
    func save(_ frame: CGRect, to prefs: UserDefaults = .standard) {
        prefs.set(Double(100*frame.width/span),forKey:prefix+"Width")
        prefs.set(Double(100*frame.height/screen.height),forKey:prefix+"Height")
        prefs.set(Double(right ? edge-frame.maxX : frame.minX-edge),forKey:prefix+"Inset")
        prefs.set(Double(frame.minY-bottom),forKey:prefix+"Bottom")
    }
}
