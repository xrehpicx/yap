import UIKit
import YapCore

/// A layer that never animates by itself. Keycaps change fill on the frame a finger lands;
/// Core Animation's quarter-second implicit fade would make every press look late.
final class YapStaticLayer: CALayer {
    override func action(forKey event: String) -> CAAction? {
        NSNull()
    }
}

final class YapStaticTextLayer: CATextLayer {
    override func action(forKey event: String) -> CAAction? {
        NSNull()
    }
}

/// Everything the renderer needs to draw one frame of the deck.
struct YapKeycapRenderState {
    var palette: YapKeyboardSurfacePalette
    var shiftState: YapShiftState
    var isShiftHeld: Bool
    /// Letters show as capitals.
    var isUppercase: Bool
    var pressed: Set<YapKeyID>
    var displayScale: CGFloat
    /// What the voice key is doing: the Mic keycap is drawn for it.
    var voicePhase: YapKeyboardVoicePhase = .ready
    // The rest is what the Customization Studio adds. As they stand here they change nothing.
    /// Which letters are where, for the marks printed over them.
    var alphaLayout = YapKeyboardAlphaLayout.qwerty
    /// How much is left of a letter's legend, on a keyboard that goes blank as it is learned.
    var legendOpacities: [String: Double] = [:]
    /// Engraved on Space.
    var spaceLegend: String?
    /// Ctrl is on.
    var isControlOn = false
}

extension YapKeySpec {
    /// It has a keycap: it types, or it acts. A blank cell of a keypad does neither.
    var isDrawn: Bool { role != .blank || action != nil }
}

/// Draws the key deck with a small pool of layers: one keycap and one glyph per key.
///
/// Keycaps live in one container and their labels and icons in another, so the trackpad
/// can fade every label with a single animation while the caps stay put. Layers are reused
/// between layouts and layers, never rebuilt per press: a press changes one fill.
///
/// A theme with sculpted keys changes none of that. Its keycap is the same one layer,
/// showing an image `YapKeycapSculptor` drew once and stretches by its middle; a press
/// swaps that layer's `contents` for the pressed image. No key has a shadow path, a mask
/// or a gradient of its own.
///
/// Nothing is drawn for the first time while typing. Every cap a key can turn into, and
/// every symbol Shift and the microphone can show, is drawn when a theme is first put up
/// (`warm`): Shift going white, Caps Lock, a Return that becomes Go, the microphone going
/// live. After that a tap only ever finds what is already there.
@MainActor
final class YapKeycapRenderer {
    /// Keycap fills, under the glyphs.
    let capsContainer = YapStaticLayer()
    /// Labels and icons.
    let glyphContainer = YapStaticLayer()

    /// What a text layer was last given. A label that has not changed is not set again:
    /// a `CATextLayer` redraws its glyphs whenever one of these is assigned.
    private struct TextCache: Equatable {
        var string: String = ""
        var pointSize: CGFloat = -1
        var weight: UIFont.Weight = .regular
        /// The theme's face: the system's, or its monospaced one on Blueprint.
        var design: YapKeycapLegendDesign = .system
        var color: UIColor = .clear
        var opacity: Float = -1
        var scale: CGFloat = -1
        var frame: CGRect = .null
        var kern: CGFloat = -1
        var isVisible = false
    }

    private struct IconCache: Equatable {
        var name: String = ""
        var pointSize: CGFloat = -1
        var weight: UIFont.Weight = .regular
        var scale: CGFloat = -1
        var color: UIColor = .clear
        var opacity: Float = -1
        var frame: CGRect = .null
        var isVisible = false
    }

    /// A small flat mark a theme adds to a key: Blank's homing dash, Analog Orange's lamp.
    private struct MarkCache: Equatable {
        var color: UIColor = .clear
        var frame: CGRect = .null
        var isVisible = false
    }

    private struct FontKey: Hashable {
        var pointSize: CGFloat
        var weight: UIFont.Weight
        var design: YapKeycapLegendDesign
    }

    private struct CachedFont {
        let uiFont: UIFont
        let ctFont: CTFont
        /// The size the face is really set at: a monospaced legend is a little smaller.
        let pointSize: CGFloat
        let lineHeight: CGFloat
        /// `YapKeyboardSurfacePalette.legendDrop`.
        let drop: CGFloat
    }

    private final class Slot {
        let cap = YapStaticLayer()
        let text = YapStaticTextLayer()
        let secondary = YapStaticTextLayer()
        let icon = YapStaticLayer()
        let iconMask = YapStaticLayer()
        /// The dot in the Mic key's corner while a tap would leave this app.
        let badge = YapStaticLayer()
        var keyID: YapKeyID?
        var fill: UIColor = .clear
        var pressedFill: UIColor = .clear
        /// The sculpted cap at rest and pressed. Nil on a flat theme, which uses the fills.
        var image: CGImage?
        var pressedImage: CGImage?
        var isPressed = false
        /// Made for the few keys that have them: a corner numeral, a homing mark, a lamp.
        var corner: YapStaticTextLayer?
        var mark: YapStaticLayer?
        var lamp: YapStaticLayer?

        // What each layer was last given, so that a property that has not changed is
        // never assigned again: an unchanged keycap costs Core Animation nothing, on a
        // flat theme and on a sculpted one alike.
        var capFrame: CGRect = .null
        var capCornerRadius: CGFloat = -1
        var capAppliedColor: UIColor?
        /// The image the cap is showing, by identity. Nil while it shows a flat fill.
        var capAppliedImage: CGImage?
        var capContentsCenter: CGRect = .null
        var capContentsScale: CGFloat = -1
        var capStrokeColor: UIColor?
        var capHasStroke = false
        var capShadowOpacity: Float = -1
        var capShadowSize: CGSize = .zero
        var capShadowRadius: CGFloat = -1
        var badgeVisible = false
        var badgeFrame: CGRect = .null
        var textCache = TextCache()
        var secondaryCache = TextCache()
        var cornerCache = TextCache()
        var iconCache = IconCache()
        var markCache = MarkCache()
        var lampCache = MarkCache()

        init() {
            cap.cornerCurve = .continuous
            for layer in [text, secondary] {
                layer.alignmentMode = .center
                layer.truncationMode = .none
                layer.isWrapped = false
            }
            icon.mask = iconMask
            iconMask.contentsGravity = .resizeAspect
            // Nothing is showing until a key puts something on it, which is what the
            // caches above say too: a glyph layer that is never used is never drawn.
            text.isHidden = true
            secondary.isHidden = true
            icon.isHidden = true
            badge.isHidden = true
            badge.backgroundColor = YapKeyboardVoiceAccent.fill.cgColor
        }

        func setHidden(_ hidden: Bool) {
            if cap.isHidden != hidden { cap.isHidden = hidden }
            if hidden {
                hideGlyphs()
            }
        }

        private func hideGlyphs() {
            if !text.isHidden { text.isHidden = true }
            textCache.isVisible = false
            if !secondary.isHidden { secondary.isHidden = true }
            secondaryCache.isVisible = false
            if !icon.isHidden { icon.isHidden = true }
            iconCache.isVisible = false
            if !badge.isHidden { badge.isHidden = true }
            badgeVisible = false
            if let corner, !corner.isHidden { corner.isHidden = true }
            cornerCache.isVisible = false
            if let mark, !mark.isHidden { mark.isHidden = true }
            markCache.isVisible = false
            if let lamp, !lamp.isHidden { lamp.isHidden = true }
            lampCache.isVisible = false
        }

        /// Puts every layer back to a known plain state and forgets what it was given,
        /// so that whatever is drawn next is applied in full. For a change of theme or
        /// appearance, where nothing that was remembered can be relied on to carry over.
        /// Nothing is seen of it: the key is drawn again before the frame is shown.
        func invalidate() {
            hideGlyphs()
            textCache = TextCache()
            secondaryCache = TextCache()
            cornerCache = TextCache()
            iconCache = IconCache()
            markCache = MarkCache()
            lampCache = MarkCache()
            badgeFrame = .null

            capFrame = .null
            capCornerRadius = -1
            cap.backgroundColor = nil
            capAppliedColor = nil
            cap.contents = nil
            capAppliedImage = nil
            capContentsCenter = .null
            capContentsScale = -1
            image = nil
            pressedImage = nil
            cap.borderWidth = 0
            capHasStroke = false
            capStrokeColor = nil
            cap.shadowOpacity = 0
            cap.shadowPath = nil
            capShadowOpacity = 0
            capShadowSize = .zero
            capShadowRadius = -1
        }
    }

    private var slots: [Slot] = []
    private var indexByKey: [YapKeyID: Int] = [:]
    private let symbols = YapKeycapSymbolCache()
    private var fontCache: [FontKey: CachedFont] = [:]
    private var labelsDimmed = false
    private var containerBounds: CGRect = .null
    /// The palette and scale the slots were last drawn for. A different one (another
    /// theme, its other appearance, an accessibility setting) redraws every key in full.
    private var renderedPalette: YapKeyboardSurfacePalette?
    private var renderedScale: CGFloat = 0

    /// Draws every cap and symbol the deck can come to show before a key asks for one.
    /// On for a deck that is typed on. A swatch in the theme picker only ever shows what
    /// it is first drawn with, and a page of thirty-six has no use for the rest.
    var prewarms = true
    /// The caps of the palette that is up, all of them held by the sculptor.
    private(set) var warmedCaps: [YapKeycapImageSpec] = []
    /// What `warmedCaps` was worked out for: it is worked out once for a palette, and
    /// only checked against the sculptor after that.
    private var warmedPalette: YapKeyboardSurfacePalette?
    private var warmedScale: CGFloat = 0
    /// How many symbol masks have ever been drawn. For the tests.
    var symbolDrawCount: Int { symbols.drawCount }

    init() {
        capsContainer.masksToBounds = false
        glyphContainer.masksToBounds = false
    }

    // MARK: Drawing

    /// Lays out and styles every key of `snapshot`.
    func render(_ snapshot: YapKeyLayoutSnapshot, state: YapKeycapRenderState) {
        let bounds = CGRect(origin: .zero, size: snapshot.size)
        if containerBounds != bounds {
            containerBounds = bounds
            capsContainer.frame = bounds
            glyphContainer.frame = bounds
        }
        indexByKey.removeAll(keepingCapacity: true)
        // Another theme, another appearance, another scale: nothing a slot remembers of
        // the last one is carried over, and every key is drawn in full.
        if renderedScale != state.displayScale || renderedPalette != state.palette {
            if renderedPalette != nil {
                for slot in slots { slot.invalidate() }
                fontCache.removeAll(keepingCapacity: true)
            }
            renderedPalette = state.palette
            renderedScale = state.displayScale
            releaseFade = state.palette.releaseFade
            pressTravel = state.palette.craft.callout == .noneDeepTravel
                ? CGFloat(state.palette.craft.callout.keyTravel) : 0
        }
        if prewarms {
            warm(for: snapshot, state: state)
        }

        // Every slot a key needs is made before any key is drawn, so the four glyph layers
        // of each key come first and in order, ahead of the few a theme adds to some.
        var needed = 0
        for key in snapshot.keys where key.isDrawn { needed += 1 }
        while slots.count < needed {
            let slot = Slot()
            capsContainer.addSublayer(slot.cap)
            glyphContainer.addSublayer(slot.text)
            glyphContainer.addSublayer(slot.secondary)
            glyphContainer.addSublayer(slot.icon)
            glyphContainer.addSublayer(slot.badge)
            slots.append(slot)
        }
        var index = 0
        for key in snapshot.keys where key.isDrawn {
            indexByKey[key.id] = index
            configure(slots[index], key: key, snapshot: snapshot, state: state)
            index += 1
        }
        if index < slots.count {
            for spare in index..<slots.count {
                slots[spare].keyID = nil
                slots[spare].setHidden(true)
            }
        }
    }

    /// Whether a partial update may be made for `state`: the deck was last drawn in full
    /// for this very palette and scale. Anything else needs `render`.
    private func isDrawn(for state: YapKeycapRenderState) -> Bool {
        renderedScale == state.displayScale && renderedPalette == state.palette
    }

    /// Fast partial update when only Shift state / letter case changed (e.g. one-shot Shift
    /// release after typing the first capital letter). Updates only Shift and letter labels
    /// without reconfiguring unrelated function keys, frames, shadows or badges.
    ///
    /// On a theme it draws nothing new either: Shift's other cap and symbol were drawn
    /// when the theme went up, and a legend printed in capitals, or not printed at all,
    /// does not change with Shift.
    func updateShiftAndCase(_ snapshot: YapKeyLayoutSnapshot, state: YapKeycapRenderState) {
        guard isDrawn(for: state) else {
            render(snapshot, state: state)
            return
        }
        if let shiftIndex = indexByKey[.shift], let shiftKey = snapshot.key(.shift) {
            configure(slots[shiftIndex], key: shiftKey, snapshot: snapshot, state: state)
        }
        let palette = state.palette
        let face = Self.faceOffset(for: palette)
        for keyIndex in snapshot.letterKeyIndices {
            let key = snapshot.keys[keyIndex]
            guard let slotIndex = indexByKey[key.id] else { continue }
            let slot = slots[slotIndex]
            let legend = Self.characterLegend(for: key, state: state)
            let style = palette.craftedStyle(
                YapKeycapTypography.style(for: key, label: legend.label, isLandscape: snapshot.isLandscape),
                isUppercase: state.isUppercase, letter: key.output ?? ""
            )
            place(
                legend.label, in: slot.text, cache: &slot.textCache, style: style,
                frame: Self.legendFrame(
                    in: palette.craftedFrame(key.visualFrame.offsetBy(dx: 0, dy: face)), numeral: legend.numeral
                ),
                color: palette.label, opacity: Self.legendOpacity(of: key, state: state), state: state
            )
        }
    }

    /// Fast partial update for a single key (e.g. Mic on `voicePhase` change or Return on
    /// `isReturnEnabled` change). Touches one slot instead of the whole deck.
    func updateKey(_ keyID: YapKeyID, in snapshot: YapKeyLayoutSnapshot, state: YapKeycapRenderState) {
        guard isDrawn(for: state) else {
            render(snapshot, state: state)
            return
        }
        guard let slotIndex = indexByKey[keyID], let key = snapshot.key(keyID) else { return }
        configure(slots[slotIndex], key: key, snapshot: snapshot, state: state)
    }

    /// Shows `keyID` pressed or released. Touches one layer's fill, or on a sculpted
    /// theme swaps one layer's image for another already drawn, and nothing else.
    func setPressed(_ pressed: Bool, keyID: YapKeyID) {
        guard let index = indexByKey[keyID] else { return }
        let slot = slots[index]
        guard slot.isPressed != pressed else { return }
        slot.isPressed = pressed
        if releaseFade > 0 {
            fade(slot.cap, isPressed: pressed)
        }
        if let image = slot.image {
            slot.cap.contents = pressed ? (slot.pressedImage ?? image) : image
            slot.capAppliedImage = pressed ? (slot.pressedImage ?? image) : image
        } else {
            slot.cap.backgroundColor = (pressed ? slot.pressedFill : slot.fill).cgColor
            slot.capAppliedColor = pressed ? slot.pressedFill : slot.fill
        }
        if pressTravel > 0 { sink(slot, isPressed: pressed) }
    }

    /// How far a pressed key goes down, where that is all there is to see of a press. 0 for
    /// every keyboard but one with its callouts turned off in the Studio.
    private(set) var pressTravel: CGFloat = 0

    private func sink(_ slot: Slot, isPressed: Bool) {
        let moved = CATransform3DMakeTranslation(0, isPressed ? pressTravel : 0, 0)
        for layer in [slot.cap, slot.text, slot.secondary, slot.icon] as [CALayer] { layer.transform = moved }
        slot.corner?.transform = moved
        slot.mark?.transform = moved
    }

    /// Glass goes bright the instant a finger lands and lets go of the light slowly. It is
    /// one animation Core Animation runs by itself, made on release, after the letter.
    private func fade(_ cap: CALayer, isPressed: Bool) {
        cap.removeAnimation(forKey: Self.releaseKey)
        guard !isPressed else { return }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = cap.backgroundColor
        fade.duration = releaseFade
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        cap.add(fade, forKey: Self.releaseKey)
    }

    private static let releaseKey = "yap.release"
    /// The palette's, kept here because a press has no palette to ask.
    private var releaseFade: TimeInterval = 0

    /// Fades every label and icon out for the trackpad, or back in.
    func setLabelsDimmed(_ dimmed: Bool, duration: TimeInterval) {
        guard dimmed != labelsDimmed else { return }
        labelsDimmed = dimmed
        let target: Float = dimmed ? 0 : 1
        let current = glyphContainer.presentation()?.opacity ?? glyphContainer.opacity
        glyphContainer.removeAnimation(forKey: "yap.labels")
        glyphContainer.opacity = target
        guard duration > 0 else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = target
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glyphContainer.add(fade, forKey: "yap.labels")
    }

    /// Memory is short. Drops the symbol masks and the cached fonts, which are made again
    /// the next time the deck is drawn, and every keycap image but those of the theme
    /// that is up.
    func purge() {
        symbols.purge()
        fontCache.removeAll()
        for slot in slots {
            slot.iconCache = IconCache()
            slot.iconMask.contents = nil
        }
        YapKeycapSculptor.shared.purge(keeping: warmedCaps)
    }

    /// The theme's legend font at this size, made once and kept.
    private func cachedFont(
        pointSize: CGFloat, weight: UIFont.Weight, palette: YapKeyboardSurfacePalette
    ) -> CachedFont {
        let key = FontKey(pointSize: pointSize, weight: weight, design: palette.theme.legendDesign)
        if let existing = fontCache[key] { return existing }
        let uiFont = palette.legendFont(ofSize: pointSize, weight: weight)
        let entry = CachedFont(
            uiFont: uiFont, ctFont: uiFont as CTFont, pointSize: uiFont.pointSize, lineHeight: ceil(uiFont.lineHeight),
            drop: YapKeyboardSurfacePalette.legendDrop(of: uiFont)
        )
        fontCache[key] = entry
        return entry
    }

    // MARK: Warming

    /// The symbols Shift shows across its states: outline, filled, Caps Lock.
    static let shiftSymbols: [String] = {
        var names: [String] = []
        for state in YapShiftState.allCases {
            for isHeld in [false, true] {
                guard let name = YapKeycapTypography.symbolName(for: .shift, shiftState: state, isShiftHeld: isHeld),
                      !names.contains(name) else { continue }
                names.append(name)
            }
        }
        return names
    }()

    /// The symbols the Mic key shows across the voice phases.
    static let micSymbols: [String] = {
        let phases: [YapKeyboardVoicePhase] = [
            .ready, .connecting, .listening(hold: false), .listening(hold: true), .processing,
            .needsWake, .needsFullAccess
        ]
        var names: [String] = []
        for phase in phases where !names.contains(phase.micKey.symbolName) {
            names.append(phase.micKey.symbolName)
        }
        return names
    }()

    /// The image a cap of these two fills is drawn from, at rest and pressed. The one
    /// place a spec is made, so that what is warmed is exactly what a key asks for.
    static func capSpecs(
        fill: UIColor, pressedFill: UIColor, palette: YapKeyboardSurfacePalette, displayScale: CGFloat,
        stroke: UIColor? = nil, strokeWidth: CGFloat = 0
    ) -> (rest: YapKeycapImageSpec, pressed: YapKeycapImageSpec) {
        let rest = YapKeycapImageSpec(
            style: palette.surfaceStyle,
            fill: YapThemeColor(fill),
            stroke: (stroke ?? palette.keyStroke).map { YapThemeColor($0) },
            strokeWidth: strokeWidth,
            // With Increase Contrast on, the line is there to show where the key is.
            strokesTopOnly: palette.surfaceStyle == .glassPane && stroke == nil && !palette.accessibility.increaseContrast,
            plate: palette.theme.plate,
            cornerRadius: palette.cornerRadius,
            isPressed: false,
            onDarkTray: palette.theme.trayIsDark,
            scale: displayScale
        )
        var pressed = rest
        pressed.fill = YapThemeColor(pressedFill)
        pressed.isPressed = true
        return (rest, pressed)
    }

    /// Every keycap image `palette` can put on a key while the keyboard is up: each kind
    /// of cap at rest and pressed (letters, modifiers, Return as the accent and as a
    /// plain key, Space, Delete, Shift while it is on or locked), the microphone while it is
    /// live, and the function keys that have a cap of their own. Kinds that share a color share
    /// an image. None for a flat theme.
    static func reachableCapSpecs(
        palette: YapKeyboardSurfacePalette, displayScale: CGFloat
    ) -> [YapKeycapImageSpec] {
        guard palette.surfaceStyle.isSculpted else { return [] }
        // Return, Space and Delete are the only keys of their kind: with a cap of its own, the
        // kind's is never seen.
        let hidden = [YapFunctionKey.returnKey, .space, .delete].filter { palette.keycaps[$0] != nil }.map(\.role)
        var fills = YapKeycapRoleStyle.allCases.map { role -> (UIColor, UIColor) in
            let finish = palette.finish(hidden.contains(role) ? .alpha : role)
            return (finish.fill, finish.pressedFill)
        }
        fills.append((YapKeyboardVoiceAccent.fill, YapKeyboardVoiceAccent.pressedFill))
        var specs: [YapKeycapImageSpec] = []
        for (fill, pressedFill) in fills {
            let pair = capSpecs(fill: fill, pressedFill: pressedFill, palette: palette, displayScale: displayScale)
            for spec in [pair.rest, pair.pressed] where !specs.contains(spec) {
                specs.append(spec)
            }
        }
        for key in YapFunctionKey.allCases {
            guard let own = palette.keycaps[key] else { continue }
            for finish in [own.rest, own.active].compactMap({ $0 }) {
                let pair = capSpecs(
                    fill: finish.fill, pressedFill: finish.pressedFill, palette: palette, displayScale: displayScale,
                    stroke: own.stroke, strokeWidth: own.strokeWidth
                )
                for spec in [pair.rest, pair.pressed] where !specs.contains(spec) { specs.append(spec) }
            }
        }
        return specs
    }

    /// Draws what the deck is not showing yet and may: the caps above, and the symbols
    /// Shift and the microphone turn into. It runs with every full redraw and draws only
    /// when the theme, its appearance, the screen's scale or the text weight has changed,
    /// which is when a keyboard comes up and never between two keystrokes. Which caps a
    /// palette can show is worked out once for it; after that they are only looked up.
    private func warm(for snapshot: YapKeyLayoutSnapshot, state: YapKeycapRenderState) {
        if warmedScale != state.displayScale || warmedPalette != state.palette {
            warmedCaps = Self.reachableCapSpecs(palette: state.palette, displayScale: state.displayScale)
            warmedPalette = state.palette
            warmedScale = state.displayScale
        }
        YapKeycapSculptor.shared.warm(warmedCaps)

        for key in snapshot.keys {
            let names: [String]
            switch key.role {
            case .shift: names = Self.shiftSymbols
            case .mic: names = Self.micSymbols
            default: continue
            }
            var pointSize = YapKeycapTypography.symbolPointSize(for: key.role)
            if snapshot.isLandscape { pointSize *= YapKeycapTypography.landscapeScale }
            for name in names {
                _ = symbols.mask(
                    named: name, pointSize: pointSize, weight: state.palette.fontWeight,
                    scale: max(state.displayScale, 1)
                )
            }
        }
    }

    // MARK: One key

    /// How far a legend is moved to sit on the cap's face, which is a little above the
    /// middle of a key that has walls or a lip under it. Nothing on a flat theme.
    private static func faceOffset(for palette: YapKeyboardSurfacePalette) -> CGFloat {
        -YapKeycapSculptor.faceLift(for: palette.surfaceStyle)
    }

    /// What a typing key prints: its legend as the theme prints it, whether it carries
    /// Blank's homing mark instead, and the numeral in its corner on Analog Orange. The
    /// one place this is worked out, for a full redraw and for a tap on Shift alike.
    private static func characterLegend(
        for key: YapKeySpec, state: YapKeycapRenderState
    ) -> (label: String, isHoming: Bool, numeral: String?) {
        let palette = state.palette
        let theme = palette.theme
        var label = key.label(shifted: state.isUppercase)
        var isHoming = false
        if theme.showsLegend(forCharacterLabel: label) {
            // A physical keycap is printed in capitals, whatever Shift is doing.
            label = theme.printedLegend(for: label)
        } else {
            // Blank: no letter. The two home keys carry a mark to find by touch.
            label = ""
            isHoming = theme.isHomingKey(output: key.output)
            // The index fingers rest somewhere else on another layout.
            if state.alphaLayout != .qwerty { isHoming = state.alphaLayout.homingKeys.contains(key.output ?? "") }
        }
        var numeral = theme.cornerNumeral(forOutput: key.output)
        if palette.craft.subLegends != nil || state.alphaLayout != .qwerty {
            numeral = key.isLetter
                ? palette.subLegend(for: key.output, layout: state.alphaLayout, isHeld: state.pressed.contains(key.id)) : nil
        }
        return (label, isHoming, numeral)
    }

    private static func legendOpacity(of key: YapKeySpec, state: YapKeycapRenderState) -> Float {
        guard !state.legendOpacities.isEmpty, key.isLetter, let output = key.output else { return 1 }
        return Float(state.legendOpacities[output] ?? 1)
    }

    /// Where a key's legend goes on its face: the letter gives a numeral in its corner a
    /// little room.
    private static func legendFrame(in face: CGRect, numeral: String?) -> CGRect {
        numeral == nil ? face : face.offsetBy(dx: 0, dy: 1.5)
    }

    private func configure(
        _ slot: Slot,
        key: YapKeySpec,
        snapshot: YapKeyLayoutSnapshot,
        state: YapKeycapRenderState
    ) {
        let palette = state.palette
        let frame = key.visualFrame
        slot.keyID = key.id
        if slot.cap.isHidden { slot.cap.isHidden = false }

        // Fill.
        let theme = palette.theme
        let isShiftOn = key.role == .shift && (state.isShiftHeld || state.shiftState.isUppercase)
        // Return is the accent when the field has named it, and on a theme that accents a
        // plain one as well. A Return that is switched off is never the accent.
        let isAction = key.role == .return && (
            snapshot.returnKey.fill == .systemBlue
                || (palette.accentsPlainReturn && snapshot.returnKey.type == .default && snapshot.returnKey.isEnabled)
        )
        let mic: YapMicKeyAppearance? = key.role == .mic ? state.voicePhase.micKey : nil
        let role = Self.roleStyle(for: key, isAction: isAction, isShiftOn: isShiftOn || (key.action == .control && state.isControlOn))
        // A cap of the key's own: the theme's, or the one the user styled.
        var own = YapFunctionKey(role: key.role, action: key.action).flatMap { palette.keycaps[$0] }
        var glyphColor: UIColor
        switch key.role {
        case .mic where mic?.isAccentFilled == true:
            // Live: the one key on the deck that is ever the accent color.
            slot.fill = YapKeyboardVoiceAccent.fill
            slot.pressedFill = YapKeyboardVoiceAccent.pressedFill
            glyphColor = YapKeyboardVoiceAccent.glyph
            own = nil
        default:
            let finish = own.map { isShiftOn ? $0.active ?? $0.rest : $0.rest } ?? palette.finish(role)
            slot.fill = finish.fill
            slot.pressedFill = finish.pressedFill
            glyphColor = finish.label
        }
        // On brass, resin or steel, in the ink that reads on it.
        let artisan = palette.craft.artisans.material(for: key.role)
        if artisan != .none { glyphColor = YapArtisanKeycap.legend(on: artisan) }
        slot.isPressed = state.pressed.contains(key.id)

        // Each edge on a whole device pixel. A letter key is a fraction of a pixel wide of
        // a whole number, and drawn as measured its sides would be soft and the gap beside
        // it would look wider than it is. Snapped, keys are 98 or 99 px with 20 px between.
        let cap = slot.cap
        let alignedFrame = frame.pixelAligned(toScale: state.displayScale)
        let sculpted = palette.surfaceStyle.isSculpted
            ? sculptedCap(fill: slot.fill, pressedFill: slot.pressedFill, own: own, state: state)
            : nil
        if let sculpted {
            // One image, drawn once for every key of this kind, stretched by its middle.
            slot.image = sculpted.rest.image
            slot.pressedImage = sculpted.pressed.image
            let layerFrame = YapKeycapSculptor.layerFrame(for: alignedFrame)
            if slot.capFrame != layerFrame {
                slot.capFrame = layerFrame
                cap.frame = layerFrame
            }
            if slot.capContentsScale != state.displayScale {
                slot.capContentsScale = state.displayScale
                cap.contentsScale = state.displayScale
            }
            if slot.capContentsCenter != sculpted.rest.center {
                slot.capContentsCenter = sculpted.rest.center
                cap.contentsCenter = sculpted.rest.center
            }
            let shown = slot.isPressed ? sculpted.pressed.image : sculpted.rest.image
            if slot.capAppliedImage !== shown {
                slot.capAppliedImage = shown
                cap.contents = shown
            }
            // The image is the whole cap: no fill, corner, line or shadow of the layer's.
            if slot.capAppliedColor != nil {
                slot.capAppliedColor = nil
                cap.backgroundColor = nil
            }
            if slot.capCornerRadius != 0 {
                slot.capCornerRadius = 0
                cap.cornerRadius = 0
            }
            if slot.capHasStroke {
                slot.capHasStroke = false
                slot.capStrokeColor = nil
                cap.borderWidth = 0
            }
            if slot.capShadowOpacity != 0 {
                slot.capShadowOpacity = 0
                slot.capShadowSize = .zero
                slot.capShadowRadius = -1
                cap.shadowOpacity = 0
                cap.shadowPath = nil
            }
        } else {
            slot.image = nil
            slot.pressedImage = nil
            if slot.capAppliedImage != nil {
                slot.capAppliedImage = nil
                cap.contents = nil
            }
            if slot.capFrame != alignedFrame {
                slot.capFrame = alignedFrame
                cap.frame = alignedFrame
            }
            let radius = min(palette.cornerRadius, frame.height / 2, frame.width / 2)
            if slot.capCornerRadius != radius {
                slot.capCornerRadius = radius
                cap.cornerRadius = radius
            }
            let targetColor = slot.isPressed ? slot.pressedFill : slot.fill
            if slot.capAppliedColor !== targetColor && slot.capAppliedColor != targetColor {
                slot.capAppliedColor = targetColor
                cap.backgroundColor = targetColor.cgColor
            }
            if let stroke = own?.stroke ?? palette.keyStroke {
                slot.capHasStroke = true
                let width = own.map { $0.strokeWidth > 0 ? $0.strokeWidth : palette.keyStrokeWidth } ?? palette.keyStrokeWidth
                if cap.borderWidth != width { cap.borderWidth = width }
                if slot.capStrokeColor !== stroke && slot.capStrokeColor != stroke {
                    slot.capStrokeColor = stroke
                    cap.borderColor = stroke.cgColor
                }
            } else if slot.capHasStroke {
                slot.capHasStroke = false
                slot.capStrokeColor = nil
                cap.borderWidth = 0
            }
            if palette.keyShadowOpacity > 0 {
                if slot.capShadowOpacity != palette.keyShadowOpacity {
                    if slot.capShadowOpacity <= 0 {
                        cap.shadowColor = UIColor.black.cgColor
                        cap.shadowRadius = 0
                        cap.shadowOffset = CGSize(width: 0, height: 1)
                    }
                    slot.capShadowOpacity = palette.keyShadowOpacity
                    cap.shadowOpacity = palette.keyShadowOpacity
                }
                if slot.capShadowSize != alignedFrame.size || slot.capShadowRadius != radius {
                    slot.capShadowSize = alignedFrame.size
                    slot.capShadowRadius = radius
                    cap.shadowPath = CGPath(
                        roundedRect: CGRect(origin: .zero, size: alignedFrame.size),
                        cornerWidth: radius, cornerHeight: radius, transform: nil
                    )
                }
            } else if slot.capShadowOpacity != 0 {
                slot.capShadowOpacity = 0
                slot.capShadowSize = .zero
                slot.capShadowRadius = -1
                cap.shadowOpacity = 0
                cap.shadowPath = nil
            }
        }
        // Legends are centred on the cap's face, which sits a little above the middle of
        // a key that has walls or a lip under it.
        let face = frame.offsetBy(dx: 0, dy: Self.faceOffset(for: palette))

        // The Mic key's corner dot: a tap opens Yap, or Settings, before anything is heard.
        if let mic, mic.showsAttentionDot {
            let side: CGFloat = 6
            let badgeFrame = CGRect(
                x: (alignedFrame.maxX - side - 5).rounded(toScale: state.displayScale),
                y: (alignedFrame.minY + 5).rounded(toScale: state.displayScale),
                width: side, height: side
            )
            if !slot.badgeVisible {
                slot.badgeVisible = true
                slot.badge.isHidden = false
                slot.badge.cornerRadius = side / 2
            }
            if slot.badgeFrame != badgeFrame {
                slot.badgeFrame = badgeFrame
                slot.badge.frame = badgeFrame
            }
        } else if slot.badgeVisible {
            slot.badgeVisible = false
            slot.badge.isHidden = true
        }
        showLamp(theme.showsShiftLamp && key.role == .shift, isLit: isShiftOn, in: slot, face: face, state: state)

        // Glyph. A disabled Return keeps its place and fades its label, and so does a Mic
        // key that is busy starting or formatting.
        var opacity: Float = key.role == .return ? Float(snapshot.returnKey.labelOpacity) : 1
        if mic?.emphasis == .dimmed { opacity = 0.4 }
        // Blank whispers the symbols on its function keys, at no less than 3 to 1 on the
        // cap. A key that is saying something right now (Shift on, a named Return, the
        // live microphone) says it out loud.
        // One the user gave a color of its own is not whispered either.
        if role == .modifier || role == .delete, mic?.isAccentFilled != true, own?.isCustom != true {
            opacity *= palette.functionLegendOpacity
        }
        let symbol = key.action.flatMap(YapKeycapTypography.symbolName(for:)) ?? YapKeycapTypography.symbolName(
            for: key.role, shiftState: state.shiftState, isShiftHeld: state.isShiftHeld,
            returnKeyType: snapshot.returnKey.type, voicePhase: state.voicePhase
        )
        if let symbol {
            if slot.textCache.isVisible {
                slot.text.isHidden = true
                slot.textCache.isVisible = false
            }
            if slot.secondaryCache.isVisible {
                slot.secondary.isHidden = true
                slot.secondaryCache.isVisible = false
            }
            showCornerNumeral(nil, in: slot, face: face, state: state, isLandscape: snapshot.isLandscape)
            showHomingMark(false, in: slot, face: face, state: state)
            showIcon(
                symbol, in: slot, frame: face, role: key.role, color: glyphColor, opacity: opacity,
                state: state, isLandscape: snapshot.isLandscape
            )
            return
        }
        if slot.iconCache.isVisible {
            slot.icon.isHidden = true
            slot.iconCache.isVisible = false
        }

        // The space bar carries no label on the flat iOS 26 keyboard, nor on a themed one.
        var label: String
        var isHoming = false
        var numeral: String?
        if key.role == .space {
            label = palette.isGlassEra || palette.surfaceStyle.isSculpted || palette.theme.hidesLetterLegends ? "" : key.label
            if let engraved = state.spaceLegend { label = engraved }
        } else if key.role == .character {
            (label, isHoming, numeral) = Self.characterLegend(for: key, state: state)
            opacity *= Self.legendOpacity(of: key, state: state)
        } else {
            label = key.label(shifted: state.isUppercase)
        }
        var style = YapKeycapTypography.style(for: key, label: label, isLandscape: snapshot.isLandscape)
        if key.isLetter {
            style = palette.craftedStyle(style, isUppercase: state.isUppercase, letter: key.output ?? "")
        } else if key.role == .character, label.count > 2 {
            // A key of the user's own types all of its text, and says as much of it as fits.
            style.pointSize = min(style.pointSize, max(9, frame.width / CGFloat(label.count) * 1.6))
        }
        place(
            label, in: slot.text, cache: &slot.textCache, style: style,
            frame: Self.legendFrame(in: key.isLetter ? palette.craftedFrame(face) : face, numeral: numeral), color: glyphColor, opacity: opacity, state: state
        )
        showHomingMark(isHoming, in: slot, face: face, state: state)
        showCornerNumeral(numeral, in: slot, face: face, state: state, isLandscape: snapshot.isLandscape)

        if let secondary = key.secondaryLabel, !secondary.isEmpty {
            var letters = YapKeycapTypography.keypadLetters
            if snapshot.isLandscape {
                letters.pointSize *= YapKeycapTypography.landscapeScale
                letters.baselineOffset *= YapKeycapTypography.landscapeScale
            }
            place(
                secondary, in: slot.secondary, cache: &slot.secondaryCache, style: letters, frame: face,
                color: palette.label, opacity: opacity, state: state, weight: .semibold, kern: 1.6
            )
        } else if slot.secondaryCache.isVisible {
            slot.secondary.isHidden = true
            slot.secondaryCache.isVisible = false
        }
    }

    private func place(
        _ string: String,
        in layer: YapStaticTextLayer,
        cache: inout TextCache,
        style: YapKeycapLabelStyle,
        frame: CGRect,
        color: UIColor,
        opacity: Float,
        state: YapKeycapRenderState,
        weight: UIFont.Weight? = nil,
        kern: CGFloat = 0
    ) {
        guard !string.isEmpty else {
            if cache.isVisible {
                layer.isHidden = true
                cache.isVisible = false
            }
            return
        }
        let resolvedWeight = weight ?? state.palette.fontWeight
        let design = state.palette.theme.legendDesign
        let cached = cachedFont(pointSize: style.pointSize, weight: resolvedWeight, palette: state.palette)
        let targetFrame = CGRect(
            x: frame.minX,
            y: (frame.midY - cached.lineHeight / 2 + cached.drop + style.baselineOffset).rounded(toScale: state.displayScale),
            width: frame.width,
            height: cached.lineHeight
        )
        let next = TextCache(
            string: string,
            pointSize: style.pointSize,
            weight: resolvedWeight,
            design: design,
            color: color,
            opacity: opacity,
            scale: state.displayScale,
            frame: targetFrame,
            kern: kern,
            isVisible: true
        )
        if cache == next { return }

        let fontChanged = cache.pointSize != next.pointSize || cache.weight != next.weight
            || cache.design != next.design
        if !cache.isVisible { layer.isHidden = false }
        if cache.scale != next.scale { layer.contentsScale = next.scale }
        if kern == 0 {
            if fontChanged || cache.kern != 0 {
                layer.font = cached.ctFont
                layer.fontSize = cached.pointSize
            }
            if cache.color != next.color || cache.kern != 0 {
                layer.foregroundColor = color.cgColor
            }
            if cache.string != string || cache.kern != 0 {
                layer.string = string
            }
        } else if cache.string != string || fontChanged || cache.color != next.color || cache.kern != kern {
            layer.string = NSAttributedString(string: string, attributes: [
                .font: cached.uiFont, .foregroundColor: color, .kern: kern
            ])
        }
        if cache.opacity != opacity { layer.opacity = opacity }
        if cache.frame != targetFrame { layer.frame = targetFrame }
        cache = next
    }

    private func showIcon(
        _ name: String,
        in slot: Slot,
        frame: CGRect,
        role: YapKeyRole,
        color: UIColor,
        opacity: Float,
        state: YapKeycapRenderState,
        isLandscape: Bool
    ) {
        var pointSize = YapKeycapTypography.symbolPointSize(for: role)
        if isLandscape { pointSize *= YapKeycapTypography.landscapeScale }
        let scale = max(state.displayScale, 1)
        let weight = state.palette.fontWeight

        let maskChanged = !slot.iconCache.isVisible
            || slot.iconCache.name != name
            || slot.iconCache.pointSize != pointSize
            || slot.iconCache.weight != weight
            || slot.iconCache.scale != scale

        let targetFrame: CGRect
        if maskChanged {
            guard let mask = symbols.mask(named: name, pointSize: pointSize, weight: weight, scale: scale) else {
                if slot.iconCache.isVisible {
                    slot.icon.isHidden = true
                    slot.iconCache.isVisible = false
                }
                return
            }
            let size = CGSize(width: CGFloat(mask.width) / scale, height: CGFloat(mask.height) / scale)
            targetFrame = CGRect(
                x: (frame.midX - size.width / 2).rounded(toScale: scale),
                y: (frame.midY - size.height / 2).rounded(toScale: scale),
                width: size.width,
                height: size.height
            )
            slot.iconMask.contents = mask
            slot.iconMask.contentsScale = scale
        } else {
            let size = slot.iconCache.frame.size
            targetFrame = CGRect(
                x: (frame.midX - size.width / 2).rounded(toScale: scale),
                y: (frame.midY - size.height / 2).rounded(toScale: scale),
                width: size.width,
                height: size.height
            )
        }

        let next = IconCache(
            name: name,
            pointSize: pointSize,
            weight: weight,
            scale: scale,
            color: color,
            opacity: opacity,
            frame: targetFrame,
            isVisible: true
        )
        if slot.iconCache == next { return }

        if !slot.iconCache.isVisible { slot.icon.isHidden = false }
        if slot.iconCache.opacity != opacity { slot.icon.opacity = opacity }
        if slot.iconCache.color != color { slot.icon.backgroundColor = color.cgColor }
        if slot.iconCache.frame != targetFrame {
            slot.icon.frame = targetFrame
            slot.iconMask.frame = CGRect(origin: .zero, size: targetFrame.size)
        }
        slot.iconCache = next
    }

    // MARK: What a theme adds

    /// A key that acts wears the cap of Shift and Delete, whatever the engine calls it.
    private static func roleStyle(for key: YapKeySpec, isAction: Bool, isShiftOn: Bool) -> YapKeycapRoleStyle {
        guard key.action != nil else { return roleStyle(for: key.role, isAction: isAction, isShiftOn: isShiftOn) }
        return isShiftOn ? .activeModifier : .modifier
    }

    /// Which of a theme's keycaps a key wears.
    static func roleStyle(for role: YapKeyRole, isAction: Bool, isShiftOn: Bool) -> YapKeycapRoleStyle {
        switch role {
        case .character, .blank: return .alpha
        case .space: return .space
        case .delete: return .delete
        case .return: return isAction ? .action : .modifier
        case .shift: return isShiftOn ? .activeModifier : .modifier
        case .layerToggle, .globe, .mic: return .modifier
        }
    }

    /// The images for a cap of these two fills, from the sculptor's cache. Nil when one
    /// could not be drawn, and the key falls back to a flat fill.
    private func sculptedCap(
        fill: UIColor, pressedFill: UIColor, own: YapKeyboardSurfacePalette.Keycap?, state: YapKeycapRenderState
    ) -> (rest: YapKeycapImage, pressed: YapKeycapImage)? {
        let specs = Self.capSpecs(
            fill: fill, pressedFill: pressedFill, palette: state.palette, displayScale: state.displayScale,
            stroke: own?.stroke, strokeWidth: own?.strokeWidth ?? 0
        )
        guard let rest = YapKeycapSculptor.shared.image(for: specs.rest),
              let pressed = YapKeycapSculptor.shared.image(for: specs.pressed) else { return nil }
        return (rest, pressed)
    }

    /// Blank's mark on F and J: a short dash low on the cap, where a real one has a ridge.
    private func showHomingMark(
        _ shows: Bool, in slot: Slot, face: CGRect, state: YapKeycapRenderState
    ) {
        guard shows else {
            if slot.markCache.isVisible {
                slot.mark?.isHidden = true
                slot.markCache.isVisible = false
            }
            return
        }
        let mark = slot.mark ?? {
            let layer = YapStaticLayer()
            glyphContainer.addSublayer(layer)
            slot.mark = layer
            return layer
        }()
        let size: CGSize
        let drop: CGFloat
        switch state.palette.theme.homingMarkShape {
        case .dash: (size, drop) = (CGSize(width: 9, height: 2), 0.2)
        case .hairline: (size, drop) = (CGSize(width: 9, height: 4 / 3), 0.2)
        case .dot: (size, drop) = (CGSize(width: 4, height: 4), -2 / face.height)
        }
        let next = MarkCache(
            color: state.palette.homingMarkFill,
            frame: CGRect(
                x: (face.midX - size.width / 2).rounded(toScale: state.displayScale),
                y: (face.midY + face.height * drop).rounded(toScale: state.displayScale),
                width: size.width, height: size.height
            ),
            isVisible: true
        )
        if slot.markCache == next { return }
        if !slot.markCache.isVisible {
            mark.isHidden = false
            mark.cornerRadius = size.height / 2
        }
        if slot.markCache.color != next.color {
            mark.backgroundColor = state.palette.homingMarkFill.cgColor
        }
        if slot.markCache.frame != next.frame { mark.frame = next.frame }
        slot.markCache = next
    }

    /// Analog Orange's numerals: `1` to `0` in the corners of the top letter row.
    private func showCornerNumeral(
        _ numeral: String?, in slot: Slot, face: CGRect,
        state: YapKeycapRenderState, isLandscape: Bool
    ) {
        guard let numeral else {
            if slot.cornerCache.isVisible {
                slot.corner?.isHidden = true
                slot.cornerCache.isVisible = false
            }
            return
        }
        let corner = slot.corner ?? {
            let layer = YapStaticTextLayer()
            layer.alignmentMode = .right
            layer.truncationMode = .none
            layer.isWrapped = false
            glyphContainer.addSublayer(layer)
            slot.corner = layer
            return layer
        }()
        let pointSize: CGFloat = isLandscape ? 8.5 : 9.5
        let font = cachedFont(pointSize: pointSize, weight: .medium, palette: state.palette)
        let width: CGFloat = 12
        let next = TextCache(
            string: numeral,
            pointSize: pointSize,
            weight: .medium,
            design: state.palette.theme.legendDesign,
            color: state.palette.cornerNumeralLabel,
            opacity: 1,
            scale: state.displayScale,
            frame: CGRect(
                x: (face.maxX - width - 5).rounded(toScale: state.displayScale),
                y: (face.minY + 3.5).rounded(toScale: state.displayScale),
                width: width, height: font.lineHeight
            ),
            kern: 0,
            isVisible: true
        )
        let cache = slot.cornerCache
        if cache == next { return }
        if !cache.isVisible { corner.isHidden = false }
        if cache.scale != next.scale { corner.contentsScale = next.scale }
        if cache.pointSize != next.pointSize || cache.weight != next.weight || cache.design != next.design {
            corner.font = font.ctFont
            corner.fontSize = font.pointSize
        }
        if cache.color != next.color {
            corner.foregroundColor = state.palette.cornerNumeralLabel.cgColor
        }
        if cache.string != numeral { corner.string = numeral }
        if cache.frame != next.frame { corner.frame = next.frame }
        slot.cornerCache = next
    }

    /// Analog Orange's lamp in the corner of Shift: lit while Shift is on.
    private func showLamp(
        _ shows: Bool, isLit: Bool, in slot: Slot, face: CGRect, state: YapKeycapRenderState
    ) {
        guard shows else {
            if slot.lampCache.isVisible {
                slot.lamp?.isHidden = true
                slot.lampCache.isVisible = false
            }
            return
        }
        let lamp = slot.lamp ?? {
            let layer = YapStaticLayer()
            glyphContainer.addSublayer(layer)
            slot.lamp = layer
            return layer
        }()
        let side: CGFloat = 4
        let next = MarkCache(
            color: isLit ? state.palette.lampOnFill : state.palette.lampOffFill,
            frame: CGRect(
                x: (face.maxX - side - 7).rounded(toScale: state.displayScale),
                y: (face.minY + 7).rounded(toScale: state.displayScale),
                width: side, height: side
            ),
            isVisible: true
        )
        if slot.lampCache == next { return }
        if !slot.lampCache.isVisible {
            lamp.isHidden = false
            lamp.cornerRadius = side / 2
        }
        if slot.lampCache.color != next.color { lamp.backgroundColor = next.color.cgColor }
        if slot.lampCache.frame != next.frame { lamp.frame = next.frame }
        slot.lampCache = next
    }
}

extension YapThemeColor {
    /// A UIKit color's four numbers, in sRGB. A color with none to give reads as clear.
    init(_ color: UIColor) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            self.init(red: Double(red), green: Double(green), blue: Double(blue), alpha: Double(alpha))
        } else {
            self.init(red: 0, green: 0, blue: 0, alpha: 0)
        }
    }
}

extension CGRect {
    /// The rectangle with each of its four edges moved to the nearest device pixel.
    func pixelAligned(toScale scale: CGFloat) -> CGRect {
        let left = minX.rounded(toScale: scale)
        let top = minY.rounded(toScale: scale)
        return CGRect(
            x: left, y: top,
            width: maxX.rounded(toScale: scale) - left,
            height: maxY.rounded(toScale: scale) - top
        )
    }
}

extension CGFloat {
    /// Rounds to a whole device pixel, so a text layer never lands between two and blurs.
    func rounded(toScale scale: CGFloat) -> CGFloat {
        let scale = Swift.max(scale, 1)
        return (self * scale).rounded() / scale
    }
}
