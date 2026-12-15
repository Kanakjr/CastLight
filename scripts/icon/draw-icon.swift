// Draws the CastLight app icon (concept A, "light beam": a play triangle casting light) as a full-bleed 1024×1024 PNG.
// macOS applies its own rounded-square mask, so the artwork fills the whole square and keeps its subject inside the
// central safe area. Run through scripts/make-app-icon.sh, which also renders every size the asset catalog needs.
//
//   swift scripts/icon/draw-icon.swift <output.png>
import AppKit
import CoreGraphics

let size = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("no context") }
// Work top-down like a design tool.
ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: 1, y: -1)
let full = CGRect(x: 0, y: 0, width: size, height: size)

func gradient(_ stops: [(UInt32, CGFloat, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { rgb($0.0, $0.1) } as CFArray, locations: stops.map { $0.2 })!
}

// Background: deep teal, lit from where the beam leaves the triangle.
ctx.setFillColor(rgb(0x032823))
ctx.fill(full)
let tip = CGPoint(x: 560, y: 512)
ctx.drawRadialGradient(gradient([(0x13806A, 1, 0), (0x0A4A3E, 1, 0.45), (0x032823, 1, 1)]),
                       startCenter: tip, startRadius: 0, endCenter: tip, endRadius: 720, options: [.drawsAfterEndLocation])

// The beam: a wedge widening to the right edge, brightest at the tip.
func beam(halfWidthAtEdge: CGFloat, alpha: CGFloat) {
    ctx.saveGState()
    let path = CGMutablePath()
    path.move(to: CGPoint(x: tip.x - 6, y: tip.y))
    path.addLine(to: CGPoint(x: CGFloat(size) + 40, y: tip.y - halfWidthAtEdge))
    path.addLine(to: CGPoint(x: CGFloat(size) + 40, y: tip.y + halfWidthAtEdge))
    path.closeSubpath()
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(gradient([(0xE1F5EE, alpha, 0), (0x9FE1CB, alpha * 0.55, 0.35), (0x5DCAA5, 0, 1)]),
                           start: tip, end: CGPoint(x: CGFloat(size) + 40, y: tip.y), options: [])
    ctx.restoreGState()
}
beam(halfWidthAtEdge: 250, alpha: 0.38)
beam(halfWidthAtEdge: 120, alpha: 0.75)

// Glow where the light starts.
ctx.drawRadialGradient(gradient([(0xE1F5EE, 0.9, 0), (0x9FE1CB, 0.35, 0.3), (0x5DCAA5, 0, 1)]),
                       startCenter: tip, startRadius: 0, endCenter: tip, endRadius: 150, options: [])

// The play triangle, with rounded corners.
let a = CGPoint(x: 268, y: 286), b = CGPoint(x: 268, y: 738), c = CGPoint(x: 600, y: 512)
let tri = CGMutablePath()
tri.move(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
tri.addArc(tangent1End: b, tangent2End: c, radius: 54)
tri.addArc(tangent1End: c, tangent2End: a, radius: 54)
tri.addArc(tangent1End: a, tangent2End: b, radius: 54)
tri.closeSubpath()
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 40, color: rgb(0x000000, 0.45))
ctx.addPath(tri)
ctx.setFillColor(rgb(0x5DCAA5))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tri)
ctx.clip()
ctx.drawLinearGradient(gradient([(0xE1F5EE, 1, 0), (0x9FE1CB, 1, 0.45), (0x3FB58F, 1, 1)]),
                       start: CGPoint(x: 268, y: 286), end: CGPoint(x: 560, y: 738), options: [])
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { fatalError("encode") }
try data.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
