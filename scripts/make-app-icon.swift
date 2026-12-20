// Draws the app icons as 1024x1024 PNGs.
//   iOS (opaque, full bleed; iOS masks the corners):
//     swift scripts/make-app-icon.swift Apps/ClaudeDeck/Assets.xcassets/AppIcon.appiconset/AppIcon.png
//   macOS (transparent margin, rounded body and shadow, per the macOS icon grid):
//     swift scripts/make-app-icon.swift <out.png> mac
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let out = CommandLine.arguments[1]
let mac = CommandLine.arguments.dropFirst(2).first == "mac"
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: (mac ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
// top-left origin
ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: 1, y: -1)

func c(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func grad(_ a: CGColor, _ b: CGColor, in rect: CGRect, path: CGPath? = nil) {
    ctx.saveGState()
    if let path { ctx.addPath(path); ctx.clip() } else { ctx.clip(to: rect) }
    let g = CGGradient(colorsSpace: cs, colors: [a, b] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: rect.minX, y: rect.minY), end: CGPoint(x: rect.maxX * 0.35 + rect.minX * 0.65, y: rect.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

if mac {
    // macOS icon grid: 824pt body centred on the 1024 canvas, continuous-looking corners.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: c(0x000000, 0.35))
    ctx.addPath(bodyPath); ctx.setFillColor(c(0x15151A)); ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(bodyPath); ctx.clip()
    ctx.translateBy(x: body.minX, y: body.minY)
    ctx.scaleBy(x: body.width / S, y: body.height / S)
}

// background
grad(c(0x26262D), c(0x0F0F12), in: CGRect(x: 0, y: 0, width: S, height: S))

let key: CGFloat = 300, gap: CGFloat = 56, r: CGFloat = 74
let o = (S - (key * 2 + gap)) / 2
let origins = [CGPoint(x: o, y: o), CGPoint(x: o + key + gap, y: o), CGPoint(x: o, y: o + key + gap), CGPoint(x: o + key + gap, y: o + key + gap)]
let accent = 1  // top-right

for (i, p) in origins.enumerated() {
    let rect = CGRect(origin: p, size: CGSize(width: key, height: key))
    let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    if i == accent {
        // glow
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 90, color: c(0xF07A3A, 0.55))
        ctx.addPath(path); ctx.setFillColor(c(0xE8743B)); ctx.fillPath()
        ctx.restoreGState()
        grad(c(0xF59A5B), c(0xD9572A), in: rect, path: path)
        // glyph ">_"
        ctx.saveGState()
        ctx.setStrokeColor(c(0xFFFFFF)); ctx.setLineWidth(34); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: p.x + 78, y: p.y + 92))
        ctx.addLine(to: CGPoint(x: p.x + 148, y: p.y + 150))
        ctx.addLine(to: CGPoint(x: p.x + 78, y: p.y + 208))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: p.x + 172, y: p.y + 208))
        ctx.addLine(to: CGPoint(x: p.x + 226, y: p.y + 208))
        ctx.strokePath()
        ctx.restoreGState()
    } else {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 24, color: c(0x000000, 0.45))
        ctx.addPath(path); ctx.setFillColor(c(0x2E2E35)); ctx.fillPath()
        ctx.restoreGState()
        grad(c(0x3C3C45), c(0x26262C), in: rect, path: path)
        // subtle top highlight
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), cornerWidth: r - 1.5, cornerHeight: r - 1.5, transform: nil))
        ctx.setStrokeColor(c(0xFFFFFF, 0.07)); ctx.setLineWidth(3); ctx.strokePath()
        ctx.restoreGState()
    }
}
// live-session dot on bottom-left key
let dl = origins[2]
ctx.setFillColor(c(0x4CD964)); ctx.fillEllipse(in: CGRect(x: dl.x + 56, y: dl.y + 56, width: 44, height: 44))

let img = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("write failed") }
print("wrote", out)
