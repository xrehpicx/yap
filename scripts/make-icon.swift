// Draws Yap's app icon (Caret Halo) and writes native/Resources/AppIcon.icns.
// Run from the repo root: swift scripts/make-icon.swift [--preview <png>]
//
// A glowing orange text cursor radiating quiet acoustic pulse rings on matte obsidian glass.
import AppKit

let arguments = CommandLine.arguments

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Apple's continuous-corner app icon shape, approximated with a superellipse.
func squircle(_ rect: NSRect, exponent: CGFloat = 5) -> NSBezierPath {
    let path = NSBezierPath()
    let steps = 720
    for step in 0...steps {
        let t = CGFloat(step) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = pow(abs(c), 2 / exponent) * (c < 0 ? -1 : 1)
        let y = pow(abs(s), 2 / exponent) * (s < 0 ? -1 : 1)
        let point = NSPoint(x: rect.midX + x * rect.width / 2, y: rect.midY + y * rect.height / 2)
        step == 0 ? path.move(to: point) : path.line(to: point)
    }
    path.close()
    return path
}

func withShadow(_ shadowColor: NSColor, blur: CGFloat, y: CGFloat = 0, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = shadowColor
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: 0, height: y)
    shadow.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func drawIcon(size: CGFloat) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.scaleBy(x: size / 1024, y: size / 1024)

    // Matte obsidian squircle on the macOS icon grid (824 pt body in a 1024 pt canvas).
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tile = squircle(body)
    withShadow(NSColor.black.withAlphaComponent(0.42), blur: 28, y: -12) {
        color(0x161619).setFill()
        tile.fill()
    }

    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(starting: color(0x232328), ending: color(0x0E0E11))!.draw(in: body, angle: -90)
    // Subtle top rim sheen
    NSGradient(
        colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)],
        atLocations: [0, 0.32],
        colorSpace: .sRGB
    )!.draw(in: body, angle: -90)
    // Ambient warm ember radial glow behind the caret
    NSGradient(
        colors: [color(0xFF5A1F, 0.24), color(0xFF5A1F, 0.06), color(0xFF5A1F, 0.0)],
        atLocations: [0.0, 0.48, 1.0],
        colorSpace: .sRGB
    )!.draw(
        fromCenter: NSPoint(x: 512, y: 512), radius: 0,
        toCenter: NSPoint(x: 512, y: 512), radius: 390,
        options: []
    )
    // Concentric subtle acoustic pulse rings
    for (radius, alpha, lineWidth): (CGFloat, CGFloat, CGFloat) in [(165, 0.24, 5), (260, 0.14, 4), (355, 0.07, 3)] {
        let ring = NSBezierPath(ovalIn: CGRect(x: 512 - radius, y: 512 - radius, width: radius * 2, height: radius * 2))
        color(0xFF6B32, alpha).setStroke()
        ring.lineWidth = lineWidth
        ring.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()

    // Crisp rim highlight
    NSColor.white.withAlphaComponent(0.11).setStroke()
    let edge = squircle(body.insetBy(dx: 1.5, dy: 1.5))
    edge.lineWidth = 3
    edge.stroke()

    // Centered glowing orange text cursor
    let w: CGFloat = 72, h: CGFloat = 500
    let caretRect = CGRect(x: 512 - w / 2, y: 512 - h / 2, width: w, height: h)
    let caret = NSBezierPath(roundedRect: caretRect, xRadius: w / 2, yRadius: w / 2)
    withShadow(color(0xFF5A1F, 0.60), blur: 44, y: -4) {
        color(0xFF5A1F).setFill()
        caret.fill()
    }
    NSGradient(starting: color(0xFF8347), ending: color(0xEF420B))!.draw(in: caret, angle: -90)
    NSGraphicsContext.saveGraphicsState()
    caret.addClip()
    NSGradient(
        colors: [NSColor.white.withAlphaComponent(0.32), NSColor.white.withAlphaComponent(0)],
        atLocations: [0, 0.35],
        colorSpace: .sRGB
    )!.draw(in: caretRect, angle: -90)
    NSGraphicsContext.restoreGraphicsState()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawIcon(size: CGFloat(pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

if let index = arguments.firstIndex(of: "--preview") {
    try! png(pixels: 512).write(to: URL(fileURLWithPath: arguments[index + 1]))
    exit(0)
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try! png(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try! png(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let output = URL(fileURLWithPath: "native/Resources/AppIcon.icns")
try! FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try! iconutil.run()
iconutil.waitUntilExit()
print("Wrote \(output.path)")
