import UIKit
import YapCore

/// What one sculpted keycap image is drawn from. Two keys that agree on all of it share
/// one image, whatever their roles are called.
struct YapKeycapImageSpec: Hashable {
    var style: YapKeycapSurfaceStyle
    var fill: YapThemeColor
    /// The line round a hairline cap, and round every cap with Increase Contrast on.
    var stroke: YapThemeColor?
    /// How wide that line is, in points. Zero is one device pixel.
    var strokeWidth: CGFloat = 0
    /// The line is a glass pane's own light, which is only along its top.
    var strokesTopOnly = false
    /// The other ink of a print out of register, past the cap's lower right edge.
    var plate: YapThemeColor?
    var cornerRadius: CGFloat
    var isPressed: Bool
    /// The tray under the cap is dark: shadows are deeper and highlights fainter.
    var onDarkTray: Bool
    var scale: CGFloat
}

/// A keycap drawn once: its bevel, its dish, its walls and its lip, in one small image
/// that stretches to any key.
struct YapKeycapImage {
    let image: CGImage
    /// The part of the image that stretches, in unit coordinates, for `contentsCenter`.
    let center: CGRect
}

/// Draws the sculpted keycaps and keeps them.
///
/// A sculpted key is not built from layers, shadows and gradients that Core Animation
/// would have to composite for every key on every frame. Each kind of cap is drawn here
/// once into a 32 by 33 pt image, 38 KB at 3x, and a key shows it through
/// `CALayer.contents` with `contentsCenter`: the corners keep their size and the middle
/// stretches, on the GPU, as one textured quad. A press swaps one layer's `contents` for
/// the pressed image. Nothing is drawn while typing, no `shadowPath` is worked out, and
/// nothing is rendered offscreen.
///
/// A keyboard uses at most twelve kinds of cap: letters, modifiers, Return, Space, Delete,
/// Shift while on and the live microphone, and where they are styled apart, Shift (at rest and
/// on), 123, Globe and the microphone. Each at rest and pressed is twenty-four images at the
/// outside, about 0.9 MB, and less where kinds share a color.
///
/// All of them are drawn when a theme is first shown (`warm`), not when a key first
/// needs one: the first tap on Shift finds its white cap already here.
@MainActor
final class YapKeycapSculptor {
    static let shared = YapKeycapSculptor()

    // MARK: Geometry

    /// How far the image reaches past the key's own frame, for the shadow under it.
    static let bleed = UIEdgeInsets(top: 1, left: 2, bottom: 4, right: 2)
    /// The part of the key at each edge that keeps its size: corners, walls and lip.
    static let capInset: CGFloat = 13
    /// The part in the middle that stretches.
    static let stretch: CGFloat = 2

    static var imageSize: CGSize {
        CGSize(
            width: bleed.left + capInset * 2 + stretch + bleed.right,
            height: bleed.top + capInset * 2 + stretch + bleed.bottom
        )
    }

    /// The frame of the layer that shows a sculpted cap for a key drawn in `keyFrame`.
    static func layerFrame(for keyFrame: CGRect) -> CGRect {
        CGRect(
            x: keyFrame.minX - bleed.left,
            y: keyFrame.minY - bleed.top,
            width: keyFrame.width + bleed.left + bleed.right,
            height: keyFrame.height + bleed.top + bleed.bottom
        )
    }

    /// How far above the middle of its frame a cap's face sits, so a legend can be
    /// centred on the face and not on the walls round it.
    static func faceLift(for style: YapKeycapSurfaceStyle) -> CGFloat {
        switch style {
        case .flatGlass: return 0
        case .sculptedBevel: return 1
        case .pbtDish: return 1.5
        case .hairline: return 0.5
        case .machinedMetal, .glassPane: return 0
        case .lacquerGloss: return 1
        }
    }

    // MARK: Cache

    private var images: [YapKeycapImageSpec: YapKeycapImage] = [:]
    /// A keyboard only ever shows one theme. The app's theme picker shows them all.
    private let capacity = YapKeyboardHost.isAppExtension ? 28 : 640

    /// How many images are held. For the tests and the memory budget.
    var count: Int { images.count }
    /// How many images have ever been drawn. It only goes up, so a test can tell that a
    /// tap drew nothing: the number is what it was before.
    private(set) var drawCount = 0

    func image(for spec: YapKeycapImageSpec) -> YapKeycapImage? {
        guard spec.style.isSculpted else { return nil }
        if let cached = images[spec] { return cached }
        guard let drawn = Self.draw(spec) else { return nil }
        // Layers keep the images they show. Dropping the table only costs a redraw of
        // whatever is asked for again.
        if images.count >= capacity { images.removeAll(keepingCapacity: true) }
        images[spec] = drawn
        drawCount += 1
        return drawn
    }

    /// Draws whichever of `specs` are not held yet, so that none of them is drawn later,
    /// between two keystrokes. Every one of them is held when this returns: where there
    /// is no room for them all, what goes is what `specs` does not name.
    func warm(_ specs: [YapKeycapImageSpec]) {
        var missing: [YapKeycapImageSpec] = []
        for spec in specs where spec.style.isSculpted && images[spec] == nil && !missing.contains(spec) {
            missing.append(spec)
        }
        guard !missing.isEmpty else { return }
        if images.count + missing.count > capacity {
            let wanted = Set(specs)
            images = images.filter { wanted.contains($0.key) }
        }
        for spec in missing {
            guard let drawn = Self.draw(spec) else { continue }
            images[spec] = drawn
            drawCount += 1
        }
    }

    /// Memory is short: lets go of every image but those of `specs`, the caps of the
    /// theme that is up. Dropping those as well would free nothing a layer is not still
    /// showing, and would have them all drawn again on the next keystroke.
    func purge(keeping specs: [YapKeycapImageSpec] = []) {
        guard !specs.isEmpty else {
            images.removeAll()
            return
        }
        let kept = Set(specs)
        images = images.filter { kept.contains($0.key) }
    }

    // MARK: Drawing

    private static func draw(_ spec: YapKeycapImageSpec) -> YapKeycapImage? {
        let size = imageSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(spec.scale, 1)
        format.opaque = false
        format.preferredRange = .standard
        let key = CGRect(
            x: bleed.left, y: bleed.top,
            width: capInset * 2 + stretch, height: capInset * 2 + stretch
        )
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            switch spec.style {
            case .flatGlass: break
            case .sculptedBevel: drawBevel(spec, key: key, in: context)
            case .pbtDish: drawDish(spec, key: key, in: context)
            case .hairline: drawHairline(spec, key: key, in: context)
            case .machinedMetal: drawMetal(spec, key: key, in: context)
            case .lacquerGloss: drawLacquer(spec, key: key, in: context)
            case .glassPane: drawPane(spec, key: key, in: context)
            }
        }
        guard let image = rendered.cgImage else { return nil }
        let center = CGRect(
            x: (bleed.left + capInset) / size.width,
            y: (bleed.top + capInset) / size.height,
            width: stretch / size.width,
            height: stretch / size.height
        )
        return YapKeycapImage(image: image, center: center)
    }

    private static func path(_ rect: CGRect, radius: CGFloat) -> UIBezierPath {
        UIBezierPath(
            roundedRect: rect,
            cornerRadius: max(0, min(radius, rect.width / 2, rect.height / 2))
        )
    }

    private static func fill(_ path: UIBezierPath, _ color: YapThemeColor, in context: CGContext) {
        context.setFillColor(UIColor(color).cgColor)
        context.addPath(path.cgPath)
        context.fillPath()
    }

    /// Fills `path` from `top` at its upper edge to `bottom` at its lower, kept inside `clip`
    /// where there is one.
    private static func fill(
        _ path: UIBezierPath, top: YapThemeColor, bottom: YapThemeColor, clip: UIBezierPath? = nil, in context: CGContext
    ) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [UIColor(top).cgColor, UIColor(bottom).cgColor] as CFArray,
            locations: [0, 1]
        ) else {
            fill(path, top, in: context)
            return
        }
        let bounds = path.bounds
        context.saveGState()
        if let clip {
            context.addPath(clip.cgPath)
            context.clip()
        }
        context.addPath(path.cgPath)
        context.clip()
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: bounds.midX, y: bounds.minY),
            end: CGPoint(x: bounds.midX, y: bounds.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        context.restoreGState()
    }

    /// A line just inside `rect`, one device pixel wide unless a width is given. `band` keeps only that much
    /// of it, measured down from the top of the path: a highlight along the upper edge.
    private static func stroke(
        _ rect: CGRect, radius: CGFloat, _ color: YapThemeColor, scale: CGFloat,
        width: CGFloat = 0, band: CGFloat? = nil, in context: CGContext
    ) {
        let width = max(width, 1 / max(scale, 1))
        let inner = path(rect.insetBy(dx: width / 2, dy: width / 2), radius: radius - width / 2)
        context.saveGState()
        if let band {
            context.clip(to: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: band))
        }
        context.setStrokeColor(UIColor(color).cgColor)
        context.setLineWidth(width)
        context.addPath(inner.cgPath)
        context.strokePath()
        context.restoreGState()
    }

    /// A line of light along the upper edge of `rect`, one device pixel wide unless a width is
    /// given, that thins out down the sides and is gone `reach` points from the top. For the
    /// surfaces that shine: a line that stopped at once would show where it stops.
    private static func rim(
        _ rect: CGRect, radius: CGFloat, _ color: YapThemeColor, scale: CGFloat, reach: CGFloat, width: CGFloat = 0,
        in context: CGContext
    ) {
        let width = max(width, 1 / max(scale, 1))
        let line = path(rect.insetBy(dx: width / 2, dy: width / 2), radius: radius - width / 2)
            .cgPath.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .round, miterLimit: 1)
        let reach = min(reach, capInset - (rect.minY - bleed.top))
        fill(
            UIBezierPath(rect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: reach)),
            top: color, bottom: color.opacity(0), clip: UIBezierPath(cgPath: line), in: context
        )
    }

    /// The soft shadow a cap throws on the tray. Drawn from a copy of the shape that is
    /// itself off the canvas, so only the shadow lands.
    private static func shadow(
        under rect: CGRect, radius: CGFloat, opacity: CGFloat, blur: CGFloat, drop: CGFloat,
        in context: CGContext
    ) {
        guard opacity > 0 else { return }
        let away: CGFloat = 400
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: away, height: drop), blur: blur,
            color: UIColor(white: 0, alpha: opacity).cgColor
        )
        context.setFillColor(UIColor.black.cgColor)
        context.addPath(path(rect.offsetBy(dx: -away, dy: 0), radius: radius).cgPath)
        context.fillPath()
        context.restoreGState()
    }

    /// A shape with a feathered edge, kept inside `clip`: the dish of a cushioned cap.
    private static func softFill(
        _ rect: CGRect, radius: CGFloat, _ color: YapThemeColor, feather: CGFloat,
        clip: UIBezierPath, in context: CGContext
    ) {
        let away: CGFloat = 400
        context.saveGState()
        context.addPath(clip.cgPath)
        context.clip()
        context.setShadow(
            offset: CGSize(width: away, height: 0), blur: feather, color: UIColor(color).cgColor
        )
        context.setFillColor(UIColor.black.cgColor)
        context.addPath(path(rect.offsetBy(dx: -away, dy: 0), radius: radius).cgPath)
        context.fillPath()
        context.restoreGState()
    }

    /// Near white: a porcelain or chalk cap, whose rim can only get brighter by a little
    /// and whose shading has to come from grey.
    private static func isPale(_ color: YapThemeColor) -> Bool {
        YapKeycapDishTop.isPale(color)
    }

    // MARK: Cushioned bevel

    /// A cushion: a bright rim, a soft dish sunk into it, and a crisp lip underneath.
    private static func drawBevel(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let pale = isPale(face)
        let radius = spec.cornerRadius
        let lip: CGFloat = spec.isPressed ? 0.75 : 2
        let sink: CGFloat = spec.isPressed ? 1.25 : 0

        shadow(
            under: key.insetBy(dx: 0.5, dy: 0), radius: radius,
            opacity: spec.onDarkTray ? 0.55 : (spec.isPressed ? 0.1 : 0.2),
            blur: spec.isPressed ? 1.5 : 3, drop: spec.isPressed ? 0.5 : 1.5, in: context
        )
        // The lip: the cap's own color in shade, showing under its front edge.
        fill(path(key, radius: radius), face.darkened(pale ? 0.26 : 0.4), in: context)

        let body = CGRect(x: key.minX, y: key.minY + sink, width: key.width, height: key.height - lip - sink)
        let bodyPath = path(body, radius: radius)
        fill(
            bodyPath,
            top: pale ? face.lightened(0.7) : face.lightened(spec.onDarkTray ? 0.1 : 0.14),
            bottom: pale ? face.lightened(0.15) : face.darkened(0.04),
            in: context
        )

        // The dish: sunk a touch, so it is in shade at the top and catches light lower down.
        let dish = CGRect(
            x: body.minX + 3.25, y: body.minY + 3,
            width: body.width - 6.5, height: body.height - 6.25
        )
        softFill(
            dish, radius: max(radius - 2.5, 2),
            pale ? face.darkened(0.075) : face.darkened(spec.onDarkTray ? 0.2 : 0.13),
            feather: 1.6, clip: bodyPath, in: context
        )
        softFill(
            dish.insetBy(dx: 1.5, dy: 0).offsetBy(dx: 0, dy: dish.height * 0.42),
            radius: max(radius - 3, 2),
            (pale ? face.lightened(0.5) : face.lightened(0.05)).opacity(pale ? 0.55 : 0.5),
            feather: 3.2, clip: path(dish, radius: max(radius - 2.5, 2)), in: context
        )

        // Light along the top of the rim, and a line round the cap where one is asked for.
        stroke(
            body, radius: radius, YapThemeColor.white.opacity(pale ? 0.95 : (spec.onDarkTray ? 0.2 : 0.34)),
            scale: spec.scale, band: radius + 1, in: context
        )
        if spec.onDarkTray, !pale {
            stroke(body, radius: radius, YapThemeColor.white.opacity(0.07), scale: spec.scale, in: context)
        }
        if let line = spec.stroke {
            stroke(body, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
    }

    // MARK: PBT keycap

    /// A physical keycap from above: walls round a flat top, deepest at the front.
    private static func drawDish(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let pale = isPale(face)
        let radius = spec.cornerRadius
        let travel: CGFloat = spec.isPressed ? 1.5 : 0

        shadow(
            under: key.insetBy(dx: 0.5, dy: 0), radius: radius,
            opacity: spec.onDarkTray ? 0.7 : 0.28, blur: 2.5, drop: spec.isPressed ? 0.5 : 1.5, in: context
        )
        // The walls: lit from above, so the far one is brightest and the near one darkest.
        fill(
            path(key, radius: radius),
            top: face.darkened(pale ? 0.1 : 0.16),
            bottom: face.darkened(pale ? 0.3 : 0.46),
            in: context
        )

        let top = CGRect(
            x: key.minX + 2.25, y: key.minY + 1.25 + travel,
            width: key.width - 4.5, height: key.height - 6 - travel * 0.25
        ).intersection(key.insetBy(dx: 2.25, dy: 1.25))
        let topRadius = max(radius - 1.75, 2)
        // The shading a legend is read against, which YapCore measures: `YapKeycapDishTop`.
        let shading = YapKeycapDishTop(fill: face)
        fill(
            path(top, radius: topRadius),
            top: spec.isPressed ? face : shading.upper,
            bottom: shading.lower,
            in: context
        )
        if pale {
            // A chalk cap: its top edge catches the light.
            stroke(
                top, radius: topRadius, YapThemeColor.white.opacity(0.9), scale: spec.scale,
                band: topRadius + 1, in: context
            )
        } else {
            // A dark or a colored cap: the rim of its top reads as a fine lighter line.
            let ring = top.insetBy(dx: 1.75, dy: 1.75)
            stroke(
                ring, radius: max(topRadius - 1.75, 1.5),
                face.lightened(0.42).opacity(spec.onDarkTray ? 0.5 : 0.6),
                scale: spec.scale, in: context
            )
        }
        if let line = spec.stroke {
            stroke(key, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
    }

    // MARK: Hairline

    /// A flat cap with a line round it, a chamfer of light along its top and a thin lip.
    private static func drawHairline(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let radius = spec.cornerRadius
        let light = face.luminance > 0.4

        if let plate = spec.plate {
            fill(path(key.offsetBy(dx: 1.5, dy: 1.5), radius: radius), plate, in: context)
        }
        if !spec.isPressed {
            // The lip: one point of the cap's own shade under its front edge.
            fill(
                path(key, radius: radius),
                light ? face.darkened(0.3) : face.darkened(0.55), in: context
            )
        }
        // Pressed, the cap sits down on its lip: the same size, one point lower.
        let body = CGRect(x: key.minX, y: key.minY + (spec.isPressed ? 1 : 0), width: key.width, height: key.height - 1)
        fill(
            path(body, radius: radius),
            top: spec.isPressed ? face : face.lightened(light ? 0.25 : 0.035),
            bottom: face,
            in: context
        )
        if let line = spec.stroke {
            stroke(body, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
        // The chamfer: a line of light just inside the top edge.
        let pixel = 1 / max(spec.scale, 1)
        stroke(
            body.insetBy(dx: pixel, dy: pixel), radius: radius - pixel,
            YapThemeColor.white.opacity(light ? 0.85 : 0.13), scale: spec.scale,
            band: max(radius, 2.5), in: context
        )
    }

    // MARK: Machined metal

    /// A milled key: a cut edge in shade, a top that is very slightly scooped, and a chamfer of
    /// light round it.
    private static func drawMetal(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let radius = spec.cornerRadius
        let light = face.luminance > 0.4

        shadow(
            under: key.insetBy(dx: 0.5, dy: 0), radius: radius, opacity: spec.onDarkTray ? 0.6 : 0.22,
            blur: 1.2, drop: spec.isPressed ? 0.25 : 0.75, in: context
        )
        fill(path(key, radius: radius), face.darkened(light ? 0.22 : 0.45), in: context)

        // Scooped: in shade along the far edge, lit along the near.
        let body = key.insetBy(dx: 0.5, dy: 0.5).offsetBy(dx: 0, dy: spec.isPressed ? 0.5 : 0)
        fill(
            path(body, radius: radius - 0.5),
            top: spec.isPressed ? face : face.darkened(light ? 0.045 : 0.03),
            bottom: face.lightened(light ? 0.10 : 0.045),
            in: context
        )
        stroke(
            body, radius: radius - 0.5, YapThemeColor.white.opacity(light ? 0.22 : 0.05), scale: spec.scale, in: context
        )
        rim(
            body, radius: radius - 0.5, YapThemeColor.white.opacity(light ? 0.80 : 0.16), scale: spec.scale,
            reach: radius + 5, in: context
        )
        if let line = spec.stroke {
            stroke(key, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
    }

    // MARK: Lacquer

    /// A dome under deep gloss, with the light above reflected in the top of it.
    private static func drawLacquer(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let pale = isPale(face)
        let radius = spec.cornerRadius

        shadow(
            under: key.insetBy(dx: 0.5, dy: 0), radius: radius, opacity: spec.onDarkTray ? 0.6 : 0.26,
            blur: spec.isPressed ? 1.5 : 3.5, drop: spec.isPressed ? 0.5 : 2, in: context
        )
        // The foot: the lacquer's own color in deep shade, under the front edge.
        fill(path(key, radius: radius), face.darkened(pale ? 0.30 : 0.50), in: context)

        let body = CGRect(x: key.minX, y: key.minY + (spec.isPressed ? 1 : 0), width: key.width, height: key.height - 1.5)
        let bodyPath = path(body, radius: radius)
        fill(bodyPath, top: face.lightened(spec.isPressed ? 0.02 : 0.07), bottom: face.darkened(0.07), in: context)
        // The window ends 11 pt down on a key of any height, so it never reaches a legend.
        let window = CGRect(x: body.minX + 2, y: body.minY + 1.5, width: body.width - 4, height: 9.5)
        fill(
            path(window, radius: max(radius - 1.5, 2)),
            top: YapThemeColor.white.opacity(spec.isPressed ? 0.12 : (pale ? 0.55 : 0.24)),
            bottom: YapThemeColor.white.opacity(0),
            clip: bodyPath, in: context
        )
        rim(
            body, radius: radius, YapThemeColor.white.opacity(pale ? 0.90 : 0.34), scale: spec.scale,
            reach: radius + 5, in: context
        )
        if let line = spec.stroke {
            stroke(body, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
    }

    // MARK: Glass pane

    /// A pane of tinted glass. Its fill comes let through already, and only what is behind the
    /// keyboard shows in it. Glass does not travel: pressed, it is another color and no more.
    private static func drawPane(_ spec: YapKeycapImageSpec, key: CGRect, in context: CGContext) {
        let face = spec.fill
        let radius = spec.cornerRadius
        let light = face.luminance > 0.4
        let pane = path(key, radius: radius)

        shadow(
            under: key.insetBy(dx: 0.5, dy: 0), radius: radius, opacity: spec.onDarkTray ? 0.35 : 0.10,
            blur: 3, drop: 1, in: context
        )
        // Nothing of that shadow under the pane itself: a legend was measured on the tray's
        // tint seen through it, and on nothing else.
        context.saveGState()
        context.setBlendMode(.clear)
        context.addPath(pane.cgPath)
        context.fillPath()
        context.restoreGState()

        // One flat tint, so a legend is read against one color.
        fill(pane, face, in: context)
        // Light pooling along the near edge.
        fill(
            UIBezierPath(rect: CGRect(x: key.minX, y: key.maxY - 4, width: key.width, height: 4)),
            top: YapThemeColor.white.opacity(0), bottom: YapThemeColor.white.opacity(light ? 0.30 : 0.10),
            clip: pane, in: context
        )
        stroke(key, radius: radius, face.darkened(0.30).opacity(0.35), scale: spec.scale, in: context)
        guard let line = spec.stroke else { return }
        if spec.strokesTopOnly {
            rim(key, radius: radius, line, scale: spec.scale, reach: radius + 5, in: context)
        } else {
            stroke(key, radius: radius, line, scale: spec.scale, width: spec.strokeWidth, in: context)
        }
    }
}
