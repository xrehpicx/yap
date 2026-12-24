import UIKit
import YapCore

// What the Customization Studio adds to a keycap that a theme has no part in: the shine of
// wear, the light on a row that leans, a brass Return, ink that glows. `YapKeycapRenderer`
// draws the keys and goes on doing only that; these layers lie over its caps and under its
// legends, and there are none at all on a keyboard nobody has changed.

// MARK: - Legends

extension YapKeyboardSurfacePalette {
    /// How a letter's legend is set: the theme's way, or the one chosen in the Studio.
    func craftedStyle(_ style: YapKeycapLabelStyle, isUppercase: Bool, letter: String) -> YapKeycapLabelStyle {
        var style = style
        let scale = legendStyle.scale * (craft.caseBehavior?.legend(for: letter, isShifted: isUppercase).scale ?? 1)
        guard scale != 1 else { return style }
        style.pointSize = (style.pointSize * CGFloat(scale) * 2).rounded() / 2
        style.baselineOffset *= CGFloat(scale)
        return style
    }

    /// The style as this shape of keycap can have it.
    var legendStyle: YapLegendStyle {
        guard let chosen = craft.legendStyle else { return .centered }
        return chosen.resolved(for: YapKeycapProfile.allCases.first { $0.surface == surfaceStyle } ?? .flatGlass)
    }

    /// Where on the cap a letter is printed: `face` moved so that its middle is there.
    func craftedFrame(_ face: CGRect) -> CGRect {
        let style = legendStyle, anchor = style.anchor
        // Low on the front wall, and still on it: the letter is not to hang over the edge.
        let half = CGFloat(style.scale) * 10
        let drop = min(face.height * CGFloat(anchor.y - 0.5), face.height / 2 - half)
        return face.offsetBy(dx: face.width * CGFloat(anchor.x - 0.5), dy: drop)
    }

    /// The small mark over a letter: every key's own where the Studio says so, and otherwise
    /// the theme's numerals.
    func subLegend(for output: String?, layout: YapKeyboardAlphaLayout, isHeld: Bool) -> String? {
        guard let output else { return nil }
        if let density = craft.subLegends {
            return density.isShown(isHeld: isHeld) ? layout.flickSymbol(for: output) : nil
        }
        // A theme's numerals go by the place on the deck, whichever letters are there.
        if theme.showsTopRowNumerals, layout != .qwerty { return layout.topRowNumeral(for: output) }
        return theme.cornerNumeral(forOutput: output)
    }

    // MARK: Dressing the palette

    /// Puts the Studio's choices on a palette that was resolved for a theme. The shape, the
    /// colors and the flags of `variant` are in it already.
    mutating func dress(in craft: YapKeycapCraftConfig, hostIsDark: Bool, blendsWithDock: Bool) {
        guard craft != .default else { return }
        self.craft = craft
        theme = craft.applied(to: theme)
        // The glass themes take their fills from the system's glass and not from the theme, so
        // an accent has to be put on them here.
        func paint(_ tint: YapAccentTint?, _ role: YapKeycapRoleStyle) -> YapKeycapFinish? {
            tint == nil ? nil : theme.finish(role, increaseContrast: accessibility.increaseContrast)
        }
        let contrast = accessibility.increaseContrast
        if let finish = paint(craft.accents.action, .action) {
            actionFill = UIColor(finish.fill)
            actionPressedFill = UIColor(finish.pressedFill)
            actionLabel = UIColor(finish.legend(increaseContrast: contrast))
            accentsPlainReturn = true
        }
        if let finish = paint(craft.accents.space, .space) {
            spaceFill = UIColor(finish.fill)
            spacePressedFill = UIColor(finish.pressedFill)
        }
        if let finish = paint(craft.accents.delete, .delete) {
            deleteFill = UIColor(finish.fill)
            deletePressedFill = UIColor(finish.pressedFill)
            deleteLabel = UIColor(finish.legend(increaseContrast: contrast))
        }
        if let radius = craft.seams.cornerRadius { cornerRadius = CGFloat(radius) }
        // Only a theme that prints numerals has an ink for them.
        if craft.subLegends != nil { cornerNumeralLabel = label.withAlphaComponent(contrast ? 1 : 0.62) }
        frost(craft.seams.frostTint, hostIsDark: hostIsDark, blendsWithDock: blendsWithDock)
    }

    /// More or less of the tray's own color over the glass. Not where the tray is what the
    /// bar's words are read on: a dark theme on light glass keeps all of it.
    private mutating func frost(_ tint: Double?, hostIsDark: Bool, blendsWithDock: Bool) {
        guard let tint, theme.trayIsDark == hostIsDark, !accessibility.reduceTransparency, !accessibility.increaseContrast
        else { return }
        let color = theme.trayBackdrop
        if tint >= 1 {
            tray = .plate(color, foot: blendsWithDock ? YapKeyboardTrayTreatment.bottomFeather : 0)
        } else {
            tray = tint > 0 ? .veil(color.opacity(tint)) : .none
        }
    }

    /// Everything by a red safelight.
    var safelit: YapKeyboardSurfacePalette {
        func red(_ color: UIColor) -> UIColor { UIColor(YapDarkroomSchedule.safelit(YapThemeColor(color))) }
        var lit = self
        lit.isDark = true
        for path in [
            \YapKeyboardSurfacePalette.sandboxBackdrop, \.keyFill, \.keyPressedFill, \.functionFill, \.functionPressedFill,
            \.activeModifierFill, \.activeModifierGlyph, \.actionFill, \.actionPressedFill, \.actionLabel, \.label,
            \.secondaryLabel, \.plateFill, \.plateGlassTint, \.plateStroke, \.selectionFill, \.selectionLabel, \.functionLabel,
            \.spaceFill, \.spacePressedFill, \.deleteFill, \.deletePressedFill, \.deleteLabel, \.homingMarkFill,
            \.cornerNumeralLabel, \.lampOnFill, \.lampOffFill, \.glideTrailFill
        ] as [WritableKeyPath<YapKeyboardSurfacePalette, UIColor>] {
            lit[keyPath: path] = red(self[keyPath: path])
        }
        lit.keyStroke = keyStroke.map(red)
        lit.glideTrailGradient = nil
        // A color of one key's own is lost by red light: each is drawn as its kind.
        lit.keycaps = [:]
        lit.usesGlassPlates = false
        // The system's glass is not Yap's to turn red, so there is a dark red plate over it.
        lit.tray = .plate(Self.safelightTray, foot: YapKeyboardTrayTreatment.bottomFeather)
        // On that, white let through is red let through, and black legends would be lost.
        if !isDark {
            lit.keyFill = UIColor(YapDarkroomSchedule.safelit(YapThemeColor(0x4A4A4A)))
            lit.keyPressedFill = UIColor(YapDarkroomSchedule.safelit(YapThemeColor(0x7A7A7A)))
            lit.functionFill = UIColor(YapDarkroomSchedule.safelit(YapThemeColor(0x343434)))
            lit.functionPressedFill = lit.keyPressedFill
            lit.spaceFill = lit.keyFill
            lit.spacePressedFill = lit.keyPressedFill
            lit.deleteFill = lit.functionFill
            lit.deletePressedFill = lit.keyPressedFill
            lit.plateFill = lit.keyPressedFill
            for path in [
                \YapKeyboardSurfacePalette.label, \.secondaryLabel, \.functionLabel, \.deleteLabel, \.cornerNumeralLabel,
                \.homingMarkFill
            ] as [WritableKeyPath<YapKeyboardSurfacePalette, UIColor>] {
                lit[keyPath: path] = UIColor(YapDarkroomSchedule.safelit(YapThemeColor(0xF2F2F2)))
            }
        }
        return lit
    }

    static let safelightTray = YapThemeColor(red: 0.09, green: 0.006, blue: 0)
}

// MARK: - The Layers

/// The Studio's layers over the caps of one deck.
@MainActor
final class YapKeycapCraftLayers {
    /// Over the caps and under the legends.
    let overCaps = YapStaticLayer()
    /// Under the caps: the glow while the microphone is live.
    let underCaps = YapStaticLayer()

    private final class Slot {
        /// What the cap is made of, in place of the theme's.
        let artisan = YapStaticLayer()
        let lean = CAGradientLayer()
        let shine = CAGradientLayer()
        let ink = YapStaticLayer()

        init() {
            for layer in [artisan, lean, shine, ink] as [CALayer] {
                layer.cornerCurve = .continuous
                layer.isHidden = true
            }
            for gradient in [lean, shine] {
                gradient.masksToBounds = true
                gradient.actions = ["colors": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
            }
            shine.type = .radial
            shine.startPoint = CGPoint(x: 0.5, y: 0.4)
            shine.endPoint = CGPoint(x: 1, y: 0.95)
            ink.opacity = 0
        }

        var all: [CALayer] { [artisan, lean, shine, ink] }
    }

    private var slots: [YapKeyID: Slot] = [:]
    private let glow = CAGradientLayer()
    private let hairline = YapStaticLayer()
    private var craft = YapKeycapCraftConfig.default
    private var palette: YapKeyboardSurfacePalette?
    private var snapshot: YapKeyLayoutSnapshot?
    private var level = 0.0
    private var phase = YapKeyboardVoicePhase.ready

    init() {
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.9)
        glow.endPoint = CGPoint(x: 1.1, y: 0)
        glow.isHidden = true
        glow.actions = ["colors": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        underCaps.addSublayer(glow)
        hairline.cornerRadius = 0.75
        hairline.isHidden = true
        overCaps.addSublayer(hairline)
    }

    /// Whether these choices need any layer at all.
    static func isNeeded(for craft: YapKeycapCraftConfig) -> Bool {
        craft.patinaEnabled || craft.rowSculpt != .flat || craft.artisans != YapArtisanKeys()
            || craft.reactiveInk != .none || craft.underglow.isEnabled || craft.spacebar.mode == .liveVUHairline
    }

    // MARK: Drawing

    /// - Parameter shine: how worn the key that types a text is, 0 to 1.
    func render(
        _ snapshot: YapKeyLayoutSnapshot, palette: YapKeyboardSurfacePalette, scale: CGFloat, shine: (String) -> Double
    ) {
        self.snapshot = snapshot
        self.palette = palette
        craft = palette.craft
        let bounds = CGRect(origin: .zero, size: snapshot.size)
        overCaps.frame = bounds
        underCaps.frame = bounds
        glow.frame = snapshot.deckFrame

        var stale = Set(slots.keys)
        let firstLetterRow = snapshot.rows.count - 4
        for key in snapshot.keys where key.role != .blank || key.action != nil {
            stale.remove(key.id)
            // Phantom's letters have no cap for anything to lie on.
            let isBare = palette.hidesKeycaps && key.role == .character
            let slot = slots[key.id] ?? makeSlot(key.id)
            let frame = key.visualFrame.pixelAligned(toScale: scale)
            let radius = min(palette.cornerRadius, frame.height / 2, frame.width / 2)
            for layer in slot.all {
                layer.frame = frame
                layer.cornerRadius = radius
            }

            let material = craft.artisans.material(for: key.role)
            slot.artisan.isHidden = material == .none
            if material != .none {
                slot.artisan.contents = YapArtisanKeycap.image(material, size: frame.size, radius: radius, scale: scale)
                slot.artisan.contentsScale = scale
            }

            let lean = material == .none && !isBare ? craft.rowSculpt.shading(letterRow: key.row - firstLetterRow) : 0
            slot.lean.isHidden = abs(lean) < 0.01
            if !slot.lean.isHidden {
                let light = UIColor(white: 1, alpha: 0.34 * abs(lean)).cgColor
                let shade = UIColor(white: 0, alpha: 0.26 * abs(lean)).cgColor
                slot.lean.colors = lean > 0 ? [light, UIColor.clear.cgColor, shade] : [shade, UIColor.clear.cgColor, light]
            }
            setShine(craft.patinaEnabled && !isBare ? shine(Self.wearName(of: key)) : 0, in: slot)

            slot.ink.isHidden = craft.reactiveInk == .none
            // Ink is the legend's own color and stays in the key; a lamp and a screen are the
            // theme's accent.
            slot.ink.backgroundColor = (craft.reactiveInk == .inkBleed ? palette.label : palette.selectionFill).cgColor
        }
        for id in stale { slots.removeValue(forKey: id)?.all.forEach { $0.removeFromSuperlayer() } }
        showVoice(phase: phase, level: level)
    }

    /// What a key is counted under: what it types, and Space by its name.
    static func wearName(of key: YapKeySpec) -> String {
        switch key.role {
        case .character: return key.output ?? ""
        case .space: return "space"
        case .return: return "return"
        case .delete: return "delete"
        default: return key.id.rawValue
        }
    }

    private func makeSlot(_ id: YapKeyID) -> Slot {
        let slot = Slot()
        for layer in slot.all { overCaps.insertSublayer(layer, below: hairline) }
        slots[id] = slot
        return slot
    }

    private func setShine(_ amount: Double, in slot: Slot) {
        guard amount > 0.02, let palette else {
            slot.shine.isHidden = true
            return
        }
        let strength = (YapKeycapDishTop.isPale(palette.theme.alpha.fill) ? 0.85 : 0.3) * amount
        slot.shine.colors = [UIColor(white: 1, alpha: strength).cgColor, UIColor(white: 1, alpha: 0).cgColor]
        slot.shine.isHidden = false
    }

    // MARK: A press

    /// A key went down: its ink comes up and goes out by itself. One animation, handed to Core
    /// Animation whole.
    func pressed(_ id: YapKeyID, shine: Double) {
        guard let slot = slots[id] else { return }
        if craft.patinaEnabled, palette?.hidesKeycaps != true { setShine(shine, in: slot) }
        let ink = craft.reactiveInk
        guard ink != .none else { return }
        let steps = 16
        let peak = ink == .inkBleed ? 0.30 : 0.55
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = (0...steps).map { ink.intensity(at: ink.duration * Double($0) / Double(steps)) * peak }
        animation.duration = ink.duration
        slot.ink.removeAnimation(forKey: "yap.ink")
        slot.ink.add(animation, forKey: "yap.ink")
    }

    // MARK: The voice

    /// The glow under the keys, and the line on Space.
    func showVoice(phase: YapKeyboardVoicePhase, level: Double) {
        let isSamePhase = self.phase == phase
        self.phase = phase
        self.level = level
        guard let palette else { return }
        showHairline(palette)
        let still = palette.accessibility.reduceMotion
        guard let first = craft.underglow.glow(phase: phase, isDark: palette.isDark, time: 0, reducesMotion: still) else {
            glow.isHidden = true
            glow.removeAllAnimations()
            return
        }
        glow.colors = [UIColor(first.color).cgColor, UIColor(first.color.opacity(0)).cgColor]
        glow.isHidden = false
        // The voice lifts it from the outside: the breath underneath is not begun again.
        underCaps.opacity = Float(min(0.75 + 0.25 * level, 1))
        guard !isSamePhase || glow.animation(forKey: "yap.breath") == nil else { return }
        glow.removeAllAnimations()
        glow.opacity = Float(first.intensity)
        guard !still, let period = Self.breath(of: phase) else { return }
        let steps = 24
        let breath = CAKeyframeAnimation(keyPath: "opacity")
        breath.values = (0...steps).map { step in
            craft.underglow.glow(phase: phase, isDark: palette.isDark, time: period * Double(step) / Double(steps))?.intensity ?? 0
        }
        breath.duration = period
        breath.repeatCount = .infinity
        glow.add(breath, forKey: "yap.breath")
    }

    /// `YapUnderglow.glow` breathes this slowly.
    private static func breath(of phase: YapKeyboardVoicePhase) -> TimeInterval? {
        switch phase {
        case .listening: return 3.2
        case .connecting: return 1.4
        case .processing: return 1.8
        case .ready, .needsWake, .needsFullAccess: return nil
        }
    }

    private func showHairline(_ palette: YapKeyboardSurfacePalette) {
        guard let space = snapshot?.key(.space)?.visualFrame,
              let share = craft.spacebar.hairline(level: level, phase: phase) else {
            hairline.isHidden = true
            return
        }
        let width = space.width * CGFloat(share)
        hairline.frame = CGRect(x: space.midX - width / 2, y: space.midY - 0.75, width: width, height: 1.5)
        hairline.backgroundColor = phase.isListening
            ? YapKeyboardVoiceAccent.fill.cgColor : palette.secondaryLabel.withAlphaComponent(0.5).cgColor
        hairline.isHidden = false
    }

    /// What lies on a cap goes down with it, on a keyboard whose keys travel.
    func setPressTravel(_ travel: CGFloat, for id: YapKeyID) {
        guard let slot = slots[id] else { return }
        let moved = CATransform3DMakeTranslation(0, travel, 0)
        for layer in slot.all { layer.transform = moved }
    }
}

// MARK: - One-off keycaps

/// Draws a keycap of brass, resin or steel, once for each size.
@MainActor
enum YapArtisanKeycap {
    private struct Key: Hashable {
        var material: YapArtisanMaterial
        var width: CGFloat
        var height: CGFloat
        var radius: CGFloat
        var scale: CGFloat
    }

    /// Three kinds of key, on its side and upright.
    private static var images = YapRecencyCache<Key, CGImage>(capacity: 8)

    /// What is printed on it.
    static func legend(on material: YapArtisanMaterial) -> UIColor {
        switch material {
        case .none, .shutterButton: return UIColor(YapThemeColor(0x33363B))
        case .knurledBrass: return UIColor(YapThemeColor(0x3A2A08))
        case .resin: return .white
        }
    }

    static func purge() { images.removeAll() }

    static func image(_ material: YapArtisanMaterial, size: CGSize, radius: CGFloat, scale: CGFloat) -> CGImage? {
        guard material != .none, size.width >= 1, size.height >= 1 else { return nil }
        let key = Key(material: material, width: size.width, height: size.height, radius: radius, scale: scale)
        if let known = images.value(forKey: key) { return known }
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(scale, 1)
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            draw(material, in: CGRect(origin: .zero, size: size), radius: radius, context: renderer.cgContext)
        }
        guard let drawn = image.cgImage else { return nil }
        images.insert(drawn, forKey: key)
        return drawn
    }

    private static func draw(_ material: YapArtisanMaterial, in frame: CGRect, radius: CGFloat, context: CGContext) {
        let cap = UIBezierPath(roundedRect: frame, cornerRadius: radius)
        context.saveGState()
        cap.addClip()
        func across(_ colors: [UInt32]) {
            guard let gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: colors.map { UIColor(YapThemeColor($0)).cgColor } as CFArray, locations: nil
            ) else { return }
            context.drawLinearGradient(
                gradient, start: frame.origin, end: CGPoint(x: frame.maxX, y: frame.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        switch material {
        case .none: break
        case .knurledBrass:
            across([0xF3D98B, 0xC79A3B, 0xE9C76E, 0xA87A24])
            context.setStrokeColor(UIColor(white: 0, alpha: 0.14).cgColor)
            context.setLineWidth(0.6)
            for x in stride(from: frame.minX - frame.height, to: frame.maxX, by: 4) {
                context.move(to: CGPoint(x: x, y: frame.maxY))
                context.addLine(to: CGPoint(x: x + frame.height, y: frame.minY))
                context.move(to: CGPoint(x: x, y: frame.minY))
                context.addLine(to: CGPoint(x: x + frame.height, y: frame.maxY))
            }
            context.strokePath()
        case .resin:
            across([0x1B5F6B, 0x3FA7A0, 0x7C5BB0, 0x2B3F7A])
            UIColor(white: 1, alpha: 0.22).setFill()
            UIBezierPath(
                roundedRect: CGRect(x: 2, y: 2, width: frame.width - 4, height: frame.height * 0.36), cornerRadius: max(radius - 2, 0)
            ).fill()
        case .shutterButton:
            across([0xF4F5F6, 0xB9BCC1, 0xE3E5E8, 0x8F9298])
            context.setStrokeColor(UIColor(white: 0, alpha: 0.22).cgColor)
            context.setLineWidth(1)
            let side = min(26, frame.height - 8)
            context.strokeEllipse(in: CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side))
        }
        context.restoreGState()
        UIColor(white: 1, alpha: 0.35).setStroke()
        cap.lineWidth = 0.5
        cap.stroke()
    }
}
