// Renders the Retina (@2x) background artwork for the Yap macOS installer DMG Finder window.
// Matches the clean warm-paper, subtle acoustic rings, dotted arrow & "Drag to Applications" hero DMG.
// Usage: swift scripts/make-dmg-bg.swift <output-png-path>
import AppKit
import CoreGraphics

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift scripts/make-dmg-bg.swift <output.png>\n", stderr)
    exit(1)
}
let outPath = CommandLine.arguments[1]

// Finder window content size is 660 × 380 pt; render crisp @2x (1320 × 760 px) with 144 DPI metadata
// so Finder scales the background 1:1 on Retina displays.
let ptW: CGFloat = 660
let ptH: CGFloat = 380
let scale: CGFloat = 2
let pxW = Int(ptW * scale)
let pxH = Int(ptH * scale)

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: pxW,
    pixelsHigh: pxH,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: ptW, height: ptH)

NSGraphicsContext.saveGraphicsState()
let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.setShouldSmoothFonts(true)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let bounds = NSRect(x: 0, y: 0, width: ptW, height: ptH)

// 1. Clean luminous warm-ivory paper canvas matching the hero DMG well
let bgGrad = NSGradient(
    colors: [rgb(0xFDFCFA), rgb(0xF8F5EE), rgb(0xF5F1E9)],
    atLocations: [0.0, 0.55, 1.0],
    colorSpace: .sRGB
)!
bgGrad.draw(in: bounds, angle: -90)

// Soft sunlit center highlight
if let radial = NSGradient(
    colors: [NSColor.white.withAlphaComponent(0.72), NSColor.white.withAlphaComponent(0.0)],
    atLocations: [0.0, 1.0],
    colorSpace: .sRGB
) {
    radial.draw(in: bounds, relativeCenterPosition: NSPoint(x: 0, y: 0.12))
}

// 2. Subtle concentric acoustic rings centered between Yap.app (x=175) and Applications (x=485)
// Note: AppKit coordinates are bottom-up; icon center at Finder y=172 -> AppKit y = 380 - 172 = 208
let center = CGPoint(x: ptW / 2, y: ptH - 172)
let radii: [(CGFloat, CGFloat)] = [
    (74, 0.085),
    (150, 0.068),
    (232, 0.050),
    (318, 0.032),
]
for (r, alpha) in radii {
    let circle = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    circle.lineWidth = 1.0
    rgb(0x1A1A1A, alpha).setStroke()
    circle.stroke()
}

// 3. Crisp dotted arrow spanning between Yap.app and Applications
let arrowY = center.y
let startX: CGFloat = 256
let endX: CGFloat = 394
let dotCount = 14
for i in 0..<dotCount {
    let t = CGFloat(i) / CGFloat(dotCount - 1)
    let x = startX + (endX - startX - 10) * t
    let dotRect = NSRect(x: x - 1.35, y: arrowY - 1.35, width: 2.7, height: 2.7)
    rgb(0x1A1A1A, 0.30 + 0.14 * t).setFill()
    NSBezierPath(ovalIn: dotRect).fill()
}

// Clean chevron arrowhead
let head = NSBezierPath()
head.lineWidth = 1.85
head.lineCapStyle = .round
head.lineJoinStyle = .round
head.move(to: NSPoint(x: endX - 6.5, y: arrowY + 7.5))
head.line(to: NSPoint(x: endX + 1.5, y: arrowY))
head.line(to: NSPoint(x: endX - 6.5, y: arrowY - 7.5))
rgb(0x1A1A1A, 0.44).setStroke()
head.stroke()

// 4. Clean SF Pro caption right below the dotted arrow
let caption = "Drag to Applications" as NSString
let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
    .foregroundColor: rgb(0x52514A, 0.92),
    .kern: -0.1,
]
let textSize = caption.size(withAttributes: attrs)
caption.draw(
    at: NSPoint(x: (ptW - textSize.width) / 2, y: arrowY - 34),
    withAttributes: attrs
)

// Subtle bottom hairline & quiet footer metadata
let footRule = NSBezierPath()
footRule.move(to: NSPoint(x: 24, y: 38))
footRule.line(to: NSPoint(x: ptW - 24, y: 38))
footRule.lineWidth = 0.5
rgb(0x1A1A1A, 0.08).setStroke()
footRule.stroke()

let footLeft = "Yap · Offline dictation & bot-free meeting notes" as NSString
let footAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
    .foregroundColor: rgb(0x6E6D65, 0.85),
]
footLeft.draw(at: NSPoint(x: 26, y: 15), withAttributes: footAttrs)

let footRight = "yap.raj.how" as NSString
let footRightSize = footRight.size(withAttributes: footAttrs)
footRight.draw(at: NSPoint(x: ptW - 26 - footRightSize.width, y: 15), withAttributes: footAttrs)

NSGraphicsContext.restoreGraphicsState()

let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: outPath))
print("Rendered Retina DMG background (\(pxW)x\(pxH) @2x) -> \(outPath)")
