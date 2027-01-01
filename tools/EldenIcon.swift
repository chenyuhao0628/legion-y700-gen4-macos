// SPDX-License-Identifier: BSD-2-Clause-Patent
// Standalone macOS icon generator. Draw each resolution at its final scale.
import AppKit
let unlock = CommandLine.arguments[1] == "EldenUnlock"
let status = CommandLine.arguments[1] == "EldenStatus"
let toolbox = CommandLine.arguments[1] == "EldenToolbox"
let center = CommandLine.arguments[1] == "EldenCenter"
let dir = URL(fileURLWithPath: CommandLine.arguments[2])
func rgb(_ n: Int) -> NSColor {
    NSColor(srgbRed:CGFloat(n >> 16)/255, green:CGFloat((n >> 8)&255)/255, blue:CGFloat(n&255)/255, alpha:1)
}
func rect(_ x: CGFloat,_ y: CGFloat,_ w: CGFloat,_ h: CGFloat,_ r: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:r,yRadius:r)
}
for pt in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels=pt*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        let gc=NSGraphicsContext(bitmapImageRep:rep)!
        NSGraphicsContext.current=gc
        gc.cgContext.scaleBy(x:CGFloat(pixels)/100,y:CGFloat(pixels)/100)
        gc.cgContext.setShadow(offset:CGSize(width:0,height:-1),blur:2,color:NSColor.black.withAlphaComponent(0.24).cgColor)
        let base=rect(9,9,82,82,19)
        NSGradient(starting:rgb(center ? 0x35d0ff : unlock ? 0x43e5c1 : status ? 0x28cee4 : toolbox ? 0xffb347 : 0x8398ff),
                   ending:rgb(center ? 0x2446d8 : unlock ? 0x06607e : status ? 0x085aca : toolbox ? 0xd94826 : 0x4727be))!.draw(in:base,angle:-73)
        NSColor.white.withAlphaComponent(0.45).setStroke()
        base.lineWidth=0.6
        base.stroke()
        gc.cgContext.setShadow(offset:CGSize(width:0,height:-1),blur:2,color:NSColor.black.withAlphaComponent(0.28).cgColor)
        NSColor.white.setFill()
        if center {
            // Unified EldenCenter hub: clean Control-Center pill + 2 bottom tiles
            rect(22, 54, 56, 20, 10).fill()
            rect(22, 24, 25, 24, 7.5).fill()
            NSColor.white.withAlphaComponent(0.90).setFill()
            rect(53, 24, 25, 24, 7.5).fill()
            gc.cgContext.setShadow(offset:.zero,blur:0,color:nil)
            rgb(0x2255dd).setFill()
            rect(61, 58, 12, 12, 6).fill()
            rect(29, 31, 11, 10, 3).fill()
            rgb(0x1db7e6).setFill()
            rect(60, 31, 11, 10, 5).fill()
        } else if unlock {
            let arch = rect(35,37,30,39,15)
            NSColor.white.setStroke()
            arch.lineWidth=6
            arch.stroke()
            rect(26,24,48,33,9).fill()
            gc.cgContext.setShadow(offset:.zero,blur:0,color:nil)
            rgb(0x10898d).setFill()
            for x in [37,47,57] { rect(CGFloat(x),37,6,6,3).fill() }
        } else if status {
            for (i,y) in [53,29].enumerated() {
                rect(22,CGFloat(y),56,18,9).fill()
                let x:CGFloat=i==0 ? 61:25
                NSGraphicsContext.saveGraphicsState()
                rgb(i==0 ? 0x1584dd:0x5bd9ef).setFill()
                rect(x,CGFloat(y+3),12,12,6).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        } else if toolbox {
            // 2x2 rounded control tiles + top-right shield/check accent
            let tiles: [(CGFloat, CGFloat)] = [(23, 53), (53, 53), (23, 23), (53, 23)]
            for (idx, (x, y)) in tiles.enumerated() {
                if idx == 1 {
                    NSColor.white.withAlphaComponent(0.92).setFill()
                } else {
                    NSColor.white.setFill()
                }
                rect(x, y, 24, 24, 6.5).fill()
            }
            gc.cgContext.setShadow(offset:.zero,blur:0,color:nil)
            rgb(0xe05528).setFill()
            rect(29, 59, 12, 12, 3.5).fill()
            rect(59, 29, 12, 12, 6).fill()
            rect(29, 32, 12, 6, 3).fill()
            rect(59, 62, 12, 6, 3).fill()
        } else {
            rect(18,28,64,44,8).fill()
            gc.cgContext.setShadow(offset:.zero,blur:0,color:nil)
            rgb(0x5547c7).setFill()
            for y in [55,45] {
                for col in 0..<6 {rect(CGFloat(24+col*9),CGFloat(y),7,7,1.8).fill()}
            }
            rect(32,36,36,5,2).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name="icon_\(pt)x\(pt)"+(scale==2 ? "@2x":"")+".png"
        try rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name))
    }
}
