// SPDX-License-Identifier: BSD-2-Clause-Patent
// Minimal standalone icon generator for EldenPower.app.
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func rgb(_ n: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((n >> 16) & 255) / 255.0,
            green: CGFloat((n >> 8) & 255) / 255.0,
            blue: CGFloat(n & 255) / 255.0, alpha: 1)
}

for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = pt * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = gc
        gc.cgContext.scaleBy(x: CGFloat(pixels) / 100.0, y: CGFloat(pixels) / 100.0)

        let base = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 84, height: 84), xRadius: 20, yRadius: 20)
        gc.cgContext.setShadow(offset: CGSize(width: 0, height: -1), blur: 2.5,
                               color: NSColor.black.withAlphaComponent(0.28).cgColor)
        NSGradient(starting: rgb(0x35b4ff), ending: rgb(0x0b46d8))!.draw(in: base, angle: -72)
        NSColor.white.withAlphaComponent(0.42).setStroke()
        base.lineWidth = 0.7
        base.stroke()

        // Lightning bolt
        gc.cgContext.setShadow(offset: CGSize(width: 0, height: -1), blur: 2,
                               color: NSColor.black.withAlphaComponent(0.25).cgColor)
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: 58, y: 86))
        bolt.line(to: NSPoint(x: 29, y: 51))
        bolt.line(to: NSPoint(x: 47, y: 51))
        bolt.line(to: NSPoint(x: 40, y: 14))
        bolt.line(to: NSPoint(x: 71, y: 51))
        bolt.line(to: NSPoint(x: 53, y: 51))
        bolt.close()
        NSColor.white.setFill()
        bolt.fill()
        gc.cgContext.setShadow(offset: .zero, blur: 0, color: nil)

        // Small tuning ticks
        rgb(0x0b46d8).withAlphaComponent(0.9).setFill()
        for (i, y) in [34.0, 22.0].enumerated() {
            let x = i == 0 ? 24.0 : 62.0
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 12, height: 3.2), xRadius: 1.6, yRadius: 1.6).fill()
        }

        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(pt)x\(pt)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent(name))
    }
}
