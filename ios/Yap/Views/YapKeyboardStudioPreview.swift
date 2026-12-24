import SwiftUI
import UIKit
import YapCore

// The keyboard as it is set, drawn while it is being set.
//
// The keys are not a picture of the keyboard's: they are laid out by its own
// `YapKeyLayoutEngine`, colored by its own `YapKeyboardSurfacePalette` and drawn by its own
// `YapKeycapRenderer`, with the Studio's layers, the open space and the callouts over them.
// The bar, Reed's strip and the dictation pad are SwiftUI and session-bound on the keyboard, so
// they are painted here, by the measures of `YapKeyboardView` and `YapReedStripView` and in the
// colors of the same `YapKeyboardPalette`. Nothing typed on it goes anywhere.

// MARK: - What Is Drawn

/// Something the preview acts out for a moment, because it cannot be seen on a keyboard that
/// is only lying there.
enum YapStudioDemo: Equatable {
    /// A key goes down: the callout, the ink.
    case press
    /// The microphone is live: the meter, the glow, the line on Space.
    case voice
    /// The keyboard by its red safelight.
    case safelight
}

/// Everything the preview is drawn from that does not change from frame to frame.
struct YapStudioLook: Equatable {
    var customization = YapKeyboardCustomization.default
    var theme = YapKeyboardThemeID.defaultTheme
    /// The theme is in its Dark.
    var isDark = false
    /// The system's keyboard glass behind it is dark. `nil` is the same as the theme.
    var systemIsDark: Bool?
    var trail = YapGlideTrailStyle.default
    var canvas = YapBlankCanvasMode.clean
    var showsNumberRow = false
    var wear = YapKeycapWear()
    /// Shows keys after months of typing for as long as this iPhone has counted none.
    var imaginesWear = false
    var posture = YapVoiceKeyBlend.Posture.fullQwerty
    /// Today's Vibes colors, for the wash. The accent's own when there are none.
    var wash: [YapThemeColor] = []
    var blendsWithDock = true
    /// Predictive Text Bar.
    var showsSuggestions = true
    /// Catch-Up and Snippets on the bar.
    var showsExtras = true
    /// Key Press Popup Callouts.
    var showsCallouts = true

    /// The layout with the number row, which is kept apart from the rest of it.
    var layoutOptions: YapKeyLayoutOptions {
        var options = customization.layoutOptions()
        if showsNumberRow {
            options.extraRows.insert(.pinned((1...9).map(String.init) + ["0"]), at: 0)
        }
        return options
    }

    var hostIsDark: Bool { systemIsDark ?? isDark }
}

extension YapStudioLook {
    /// The keyboard as the preferences have it.
    init(_ prefs: YapKeyboardPreferences, isSystemDark: Bool) {
        customization = prefs.customization
        theme = prefs.themeID
        isDark = prefs.themeAppearance.isDark(field: .default, fallbackIsDark: isSystemDark)
        systemIsDark = isSystemDark
        trail.color = prefs.glideTrailColor
        blendsWithDock = prefs.blendWithBottomDock
        showsSuggestions = prefs.predictiveTextBar
        showsExtras = prefs.showToolbarExtras
        showsCallouts = prefs.keyPressCallouts
    }
}

/// What does change from frame to frame.
struct YapStudioMoment {
    var time: TimeInterval = 0
    var pressed: YapKeyID?
    var isListening = false
    /// Where a finger has been on the preview, oldest first.
    var finger: [(point: CGPoint, time: TimeInterval)] = []
    /// The preview slides a word by itself.
    var showsGlide = false
    var holdsStill = false
}

// MARK: - The Keys

/// What the keys are drawn from.
struct YapStudioKeysState: Equatable {
    var snapshot: YapKeyLayoutSnapshot
    var palette: YapKeyboardSurfacePalette
    var alphaLayout: YapKeyboardAlphaLayout
    /// How much is left of each letter, on a keyboard that goes blank as it is learned.
    var legendOpacities: [String: Double] = [:]
    var spaceLegend: String?
    /// How worn each key is, by what it types.
    var shine: [String: Double] = [:]
    var canvas = YapBlankCanvasMode.clean
    var wash: [YapThemeColor] = []
    var showsCallouts = true
    var isListening = false

    /// Only the keys that type `letters`, where they are on the whole deck.
    func showing(only letters: [String]) -> YapStudioKeysState {
        let keys = snapshot.keys.map { key -> YapKeySpec in
            guard !letters.contains(key.output ?? "") else { return key }
            // A blank cell is not drawn, and still counts as a key of its row.
            var blank = key
            blank.role = .blank
            blank.action = nil
            return blank
        }
        var some = self
        some.canvas = .clean
        some.snapshot = YapKeyLayoutSnapshot(
            request: snapshot.request, metrics: snapshot.metrics, layer: snapshot.layer, size: snapshot.size,
            accessoryBarFrame: snapshot.accessoryBarFrame, deckFrame: snapshot.deckFrame, keys: keys,
            returnKey: snapshot.returnKey, isCollapsed: snapshot.isCollapsed
        )
        return some
    }
}

/// The keyboard's own keys, at any size.
struct YapStudioKeys: UIViewRepresentable {
    let state: YapStudioKeysState
    var pressed: YapKeyID?
    /// How loud the voice is, 0 to 1, while the microphone is live.
    var level = 0.0
    var scale: CGFloat = 1
    /// Where the deck's top left corner goes.
    var origin = CGPoint.zero

    func makeUIView(context: Context) -> YapStudioKeysView {
        YapStudioKeysView(state: state)
    }

    func updateUIView(_ view: YapStudioKeysView, context: Context) {
        view.place(scale: scale, origin: origin)
        view.show(state)
        view.press(pressed)
        view.setLevel(level)
    }
}

/// `YapKeyDeckSurfaceView` without the typing: the same renderer, layers and callouts, stacked
/// in the same order.
@MainActor
final class YapStudioKeysView: UIView {
    /// The deck at its real size. It is moved and scaled as one.
    private let stage = UIView()
    private let renderer = YapKeycapRenderer()
    private let overlay: YapCalloutOverlayView
    private var craft: YapKeycapCraftLayers?
    private var canvas: YapBlankCanvasOverlayView?
    private var state: YapStudioKeysState
    private var pressed: YapKeyID?

    private static let finger: UInt64 = 1

    init(state: YapStudioKeysState) {
        self.state = state
        overlay = YapCalloutOverlayView(palette: state.palette)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        // A preview draws what it shows and no other cap.
        renderer.prewarms = false
        stage.layer.anchorPoint = .zero
        stage.layer.addSublayer(renderer.capsContainer)
        stage.layer.addSublayer(renderer.glyphContainer)
        stage.addSubview(overlay)
        addSubview(stage)
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: YapStudioKeysView, _: UITraitCollection) in
            view.draw()
        }
        draw()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func place(scale: CGFloat, origin: CGPoint) {
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        if stage.transform != transform { stage.transform = transform }
        if stage.layer.position != origin { stage.layer.position = origin }
    }

    func show(_ next: YapStudioKeysState) {
        guard next != state else { return }
        state = next
        draw()
    }

    func setLevel(_ level: Double) {
        guard state.isListening else { return }
        craft?.showVoice(phase: phase, level: level)
        canvas?.setLevel(level)
    }

    // MARK: A press

    func press(_ key: YapKeyID?) {
        guard key != pressed else { return }
        let released = pressed
        pressed = key
        if let released {
            renderer.setPressed(false, keyID: released)
            craft?.setPressTravel(0, for: released)
        }
        if let key {
            renderer.setPressed(true, keyID: key)
            craft?.pressed(key, shine: state.snapshot.key(key).map(shine(of:)) ?? 0)
            craft?.setPressTravel(renderer.pressTravel, for: key)
        }
        showCallout()
        // The small mark over a letter may only be there while it is held.
        if state.palette.craft.subLegends == .onHold { draw() }
    }

    private func showCallout() {
        guard state.showsCallouts, let key = pressed.flatMap({ state.snapshot.key($0) }) else {
            overlay.dismissCallout(touchID: Self.finger, at: nil)
            return
        }
        let label = key.label(shifted: false)
        guard state.palette.theme.showsCallout(forLabel: label),
              let geometry = YapKeyLayoutEngine.calloutGeometry(for: key, in: state.snapshot) else {
            overlay.dismissCallout(touchID: Self.finger, at: nil)
            return
        }
        overlay.showCallout(touchID: Self.finger, geometry: geometry, label: label)
    }

    // MARK: Drawing

    private var phase: YapKeyboardVoicePhase { state.isListening ? .listening(hold: false) : .ready }

    private func shine(of key: YapKeySpec) -> Double {
        state.shine[YapKeycapCraftLayers.wearName(of: key)] ?? 0
    }

    private func draw() {
        let snapshot = state.snapshot, palette = state.palette
        let scale = max(traitCollection.displayScale, 1)
        stage.bounds = CGRect(origin: .zero, size: snapshot.size)
        overlay.frame = stage.bounds
        overlay.palette = palette
        drawCanvas()
        var shown = YapKeycapRenderState(
            palette: palette, shiftState: .off, isShiftHeld: false, isUppercase: false,
            pressed: pressed.map { [$0] } ?? [], displayScale: scale, voicePhase: phase
        )
        shown.alphaLayout = state.alphaLayout
        shown.legendOpacities = state.legendOpacities
        shown.spaceLegend = state.spaceLegend
        renderer.render(snapshot, state: shown)
        drawCraft(scale: scale)
        if pressed != nil { showCallout() }
    }

    private func drawCraft(scale: CGFloat) {
        guard YapKeycapCraftLayers.isNeeded(for: state.palette.craft) else {
            craft?.overCaps.removeFromSuperlayer()
            craft?.underCaps.removeFromSuperlayer()
            craft = nil
            return
        }
        let layers = craft ?? {
            let made = YapKeycapCraftLayers()
            stage.layer.insertSublayer(made.overCaps, above: renderer.capsContainer)
            stage.layer.insertSublayer(made.underCaps, below: renderer.capsContainer)
            craft = made
            return made
        }()
        let shine = state.shine
        layers.render(state.snapshot, palette: state.palette, scale: scale) { shine[$0] ?? 0 }
        layers.showVoice(phase: phase, level: 0.5)
    }

    /// What was chosen for the open space, on the letters of a theme that prints none.
    private func drawCanvas() {
        let snapshot = state.snapshot, palette = state.palette
        guard state.canvas != .clean, palette.theme.hidesLetterLegends, !snapshot.letterKeyIndices.isEmpty else {
            canvas?.removeFromSuperview()
            canvas = nil
            renderer.capsContainer.zPosition = 0
            return
        }
        let canvas = self.canvas ?? {
            let made = YapBlankCanvasOverlayView()
            stage.insertSubview(made, at: 0)
            self.canvas = made
            return made
        }()
        // Caps that let nothing through go under it, and the marks on F and J stay over it.
        let hidesWhatIsBehind = palette.surfaceStyle.isSculpted || palette.keyFill.cgColor.alpha > 0.99
        renderer.capsContainer.zPosition = hidesWhatIsBehind ? -1 : 0
        canvas.frame = snapshot.letterKeyIndices.reduce(CGRect.null) { $0.union(snapshot.keys[$1].visualFrame) }
        let wash = state.wash.isEmpty ? [palette.theme.accent] : state.wash
        canvas.show(YapBlankCanvasOverlayView.Look(
            mode: state.canvas, ink: palette.label, wash: wash.map { UIColor($0) },
            reduceMotion: palette.accessibility.reduceMotion
        ))
        canvas.setListening(state.isListening)
    }
}

// MARK: - The Painter

/// Paints what is round the keys, and says what they are drawn from.
struct YapStudioPainter {
    /// An iPhone 16 Pro, and a Pro Max for a deck that has to be that wide to be split.
    static let width: CGFloat = 402
    static let wideWidth: CGFloat = 440
    /// The word the preview slides. Every layout has its letters.
    private static let glideWord = ["v", "o", "i", "c", "e"]
    private static let glideDuration = 1.5
    private static let glideCycle = 2.6
    /// The microphone's part of the bar, the drawers' key and the learning indicator's.
    private static let barMicWidth: CGFloat = 50
    private static let drawerKeyWidth: CGFloat = 36
    private static let lampWidth = YapLearningLampView.width

    let look: YapStudioLook
    let variant: YapKeyboardThemeVariant
    let snapshot: YapKeyLayoutSnapshot
    let isSafelit: Bool
    /// The colors the keys are drawn in.
    let palette: YapKeyboardSurfacePalette
    /// The colors the bar and the dictation pad are drawn in.
    let bar: YapKeyboardPalette
    /// The keys while nothing is going on.
    let keys: YapStudioKeysState
    private let reed: YapReedLayout?
    /// The microphone's one-off keycap, and the ink on it.
    private let micArtisan: (image: CGImage, ink: Color)?

    @MainActor
    init(look: YapStudioLook, width: CGFloat? = nil, isSafelit: Bool = false) {
        self.look = look
        self.isSafelit = isSafelit
        let options = look.layoutOptions
        let craft = look.customization.craft
        let variant = craft.variant(theme: look.theme, isDark: look.isDark)
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
            availableWidth: width ?? (options.splitsDeck ? Self.wideWidth : Self.width), options: options
        ))
        let accessibility = YapKeyboardAccessibility.current
        var palette = YapKeyboardSurfacePalette.resolve(
            appearance: .default,
            fallbackIsDark: look.hostIsDark,
            overSystemBackdrop: true,
            accessibility: accessibility,
            theme: look.theme,
            themeAppearance: look.isDark ? .dark : .light,
            blendsWithDock: look.blendsWithDock,
            glideTrailColor: look.trail.color,
            glideTrailStyle: look.trail,
            craft: craft,
            isSafelit: isSafelit
        )
        // The keyboard's callouts are plain plates: glass is only for a screen of the app's own.
        palette.usesGlassPlates = false
        self.variant = variant
        self.snapshot = snapshot
        self.palette = palette
        bar = Self.barPalette(look: look, variant: variant, isSafelit: isSafelit, accessibility: accessibility)
        reed = look.posture == .reed ? YapReedLayoutEngine.layout(snapshot) : nil

        let artisan = craft.artisans.mic
        let micSize = Self.micSize(barHeight: snapshot.accessoryBarFrame.height)
        if artisan != .none, let image = YapArtisanKeycap.image(
            artisan, size: micSize, radius: micSize.height / 2, scale: 3
        ) {
            micArtisan = (image, Color(uiColor: YapArtisanKeycap.legend(on: artisan)))
        } else {
            micArtisan = nil
        }

        var keys = YapStudioKeysState(
            snapshot: snapshot, palette: palette, alphaLayout: options.alphaLayout,
            spaceLegend: craft.spacebar.legend(language: Locale.current.identifier),
            canvas: look.canvas, wash: look.wash, showsCallouts: look.showsCallouts
        )
        if craft.legendStyle == .graduatedBlank { keys.legendOpacities = Self.legendOpacities(look) }
        if craft.patinaEnabled { keys.shine = Self.shine(look, keys: snapshot.keys) }
        self.keys = keys
    }

    /// As `YapKeyboardView.palette` has it.
    @MainActor
    private static func barPalette(
        look: YapStudioLook, variant: YapKeyboardThemeVariant, isSafelit: Bool, accessibility: YapKeyboardAccessibility
    ) -> YapKeyboardPalette {
        if isSafelit { return YapKeyboardPalette.resolve(ColorScheme.dark).safelit }
        let contrast = accessibility.increaseContrast
        let solid = accessibility.reduceTransparency || contrast
        let seated = variant.seated(hostIsDark: look.hostIsDark, solid: solid, blendsWithDock: look.blendsWithDock)
        var palette = YapKeyboardPalette.resolve(
            seated, increaseContrast: contrast, translucent: !solid && variant.isDark == look.hostIsDark
        )
        palette.dress(in: look.customization.craft, on: variant, increaseContrast: contrast)
        return palette
    }

    private var craft: YapKeycapCraftConfig { look.customization.craft }

    var size: CGSize {
        let width = snapshot.size.width
        switch look.posture {
        case .fullQwerty: return CGSize(width: width, height: snapshot.size.height + 6)
        case .reed: return CGSize(width: width, height: YapReedLayoutEngine.preferredHeight(isLandscape: false) + 6)
        case .voiceOnly: return CGSize(width: width, height: YapKeyboardMetrics.voiceDeckHeight + 6)
        }
    }

    // MARK: Colors

    func color(_ color: YapThemeColor) -> Color {
        let color = isSafelit ? YapDarkroomSchedule.safelit(color) : color
        return Self.plain(color)
    }

    /// As it is: the palettes are red already by a safelight.
    private static func plain(_ color: YapThemeColor) -> Color {
        Color(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
    }

    /// The system's keyboard glass, over a plain page.
    private var glass: YapThemeColor { YapKeyboardThemeVariant.systemBackdrop(isDark: look.hostIsDark) }

    /// What is seen behind a key in the middle of the deck.
    var trayColor: Color {
        guard let tint = palette.tray.color else { return Self.plain(glass) }
        return Self.plain(tint.composited(over: glass))
    }

    private var barIsDark: Bool { isSafelit || variant.trayIsDark }

    // MARK: Behind the keys

    /// The tray and all that is on it but the keys.
    func drawBehind(in context: inout GraphicsContext, moment: YapStudioMoment) {
        drawBackdrop(in: &context)
        switch look.posture {
        case .fullQwerty:
            drawBar(in: &context, frame: snapshot.accessoryBarFrame, moment: moment)
            drawBlendSlider(in: &context)
        case .reed:
            drawReed(in: &context, moment: moment)
        case .voiceOnly:
            drawVoiceOnly(in: &context, moment: moment)
        }
    }

    /// The system's glass, and the theme's tint of it as `YapKeyboardTrayView` lays it on.
    private func drawBackdrop(in context: inout GraphicsContext) {
        let whole = CGRect(origin: .zero, size: size)
        context.fill(Path(whole), with: .color(Self.plain(glass)))
        guard let tint = palette.tray.color else { return }
        let stops = palette.tray.stops(height: Double(whole.height)).map { stop -> Gradient.Stop in
            let shade = tint.opacity(tint.alpha * stop.strength)
            return Gradient.Stop(color: Self.plain(shade), location: CGFloat(stop.location))
        }
        context.fill(Path(whole), with: .linearGradient(
            Gradient(stops: stops), startPoint: .zero, endPoint: CGPoint(x: 0, y: whole.maxY)
        ))
    }

    // MARK: The bar

    /// `YapKeyboardView.accessoryBar`: the drawers' key, the learning indicator, the words or
    /// the modules, and the microphone.
    private func drawBar(in context: inout GraphicsContext, frame: CGRect, moment: YapStudioMoment) {
        let start = drawBarStart(in: &context, frame: frame, isListening: moment.isListening)
        let rest = CGRect(x: start, y: frame.minY, width: frame.maxX - start, height: frame.height)
        var layout = look.customization.commandBar
        guard layout.slots != YapCommandBarLayout.defaultSlots else {
            let mic = CGRect(x: rest.maxX - Self.barMicWidth, y: rest.minY, width: Self.barMicWidth, height: rest.height)
            let middle = CGRect(x: rest.minX, y: rest.minY, width: mic.minX - rest.minX, height: rest.height)
            drawMiddle(in: middle, context: &context, moment: moment)
            drawMic(in: mic, context: &context, moment: moment)
            return
        }
        if moment.isListening {
            // A dictation has all of the bar but the microphone's place.
            for module in YapCommandBarModule.allCases where module != .mic {
                layout.set(module, isOn: module == .suggestions)
            }
        }
        // Every module with something to show, so it can be seen where it stands.
        let everything = YapCommandBarLayout.Context(
            showsExtras: look.showsExtras, canUndo: true, hasMathResult: true, hasClipboard: true,
            offersPocket: true, offersReply: true
        )
        for place in layout.placements(in: everything, size: rest.size) {
            let rect = place.frame.offsetBy(dx: rest.minX, dy: rest.minY)
            switch place.module {
            case .suggestions: drawMiddle(in: rect, context: &context, moment: moment)
            case .mic: drawMic(in: rect, context: &context, moment: moment)
            default: drawModule(place.module, in: rect, context: &context)
            }
        }
    }

    /// The smiling key and the learning indicator, which make way for a dictation. Returns where
    /// the rest of the bar begins.
    private func drawBarStart(in context: inout GraphicsContext, frame: CGRect, isListening: Bool) -> CGFloat {
        guard !isListening else { return frame.minX }
        var x = frame.minX
        if look.customization.commandBar.showsDrawerKey {
            let drawers = CGRect(x: frame.minX + 4, y: frame.minY, width: Self.drawerKeyWidth, height: frame.height)
            symbol("face.smiling", at: drawers, size: 18, ink: bar.secondaryLabel, context: &context)
            x = drawers.maxX
        }
        guard look.customization.fields.showsLearningLamp else { return x }
        let lamp = CGRect(x: x + Self.lampWidth / 2 - 10, y: frame.midY - 10, width: 20, height: 20)
        context.fill(Path(ellipseIn: lamp), with: .color(YapTheme.success.opacity(0.16)))
        symbol(YapLearningLampView.symbolName, at: lamp, size: 11, weight: .semibold, ink: YapTheme.success, context: &context)
        return x + Self.lampWidth
    }

    private func drawMiddle(in rect: CGRect, context: inout GraphicsContext, moment: YapStudioMoment) {
        if moment.isListening {
            drawRecordingStrip(in: rect, context: &context, time: moment.time)
        } else if look.showsSuggestions {
            drawSuggestions(in: rect, context: &context)
        }
    }

    private func drawModule(_ module: YapCommandBarModule, in rect: CGRect, context: inout GraphicsContext) {
        switch module {
        case .mic, .suggestions: break
        case .tapeUndo: symbol("arrow.uturn.backward", at: rect, size: 16, ink: bar.label, context: &context)
        case .snippets: symbol("text.badge.plus", at: rect, size: 16, ink: bar.label, context: &context)
        case .catchUp: symbol("sparkles", at: rect, size: 16, ink: bar.label, context: &context)
        case .cursorNudge:
            let halves = rect.divided(atDistance: rect.width / 2, from: .minXEdge)
            symbol("chevron.left", at: halves.slice, size: 16, ink: bar.label, context: &context)
            symbol("chevron.right", at: halves.remainder, size: 16, ink: bar.label, context: &context)
        case .toneDial: drawToneDial(in: rect, context: &context)
        case .mathResult: drawChip("= 42", in: rect, context: &context)
        case .clipboardPeek: drawChip("Copied", in: rect, context: &context)
        case .pocket: symbol("tray.and.arrow.up", at: rect, size: 16, ink: bar.label, context: &context)
        case .reply: symbol("arrowshape.turn.up.left", at: rect, size: 16, ink: bar.label, context: &context)
        }
    }

    private func drawChip(_ string: String, in rect: CGRect, context: inout GraphicsContext) {
        let height = capsuleHeight(barHeight: rect.height)
        let chip = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        context.fill(Path(roundedRect: chip, cornerRadius: height / 2), with: .color(bar.activeCandidateFill))
        text(
            string, at: CGPoint(x: chip.midX, y: chip.midY), font: .system(size: 13, weight: .medium).monospacedDigit(),
            ink: bar.activeCandidateLabel, context: &context, fitting: chip.width - 16
        )
    }

    private func drawToneDial(in rect: CGRect, context: inout GraphicsContext) {
        let tone = look.customization.fusion.tone ?? .clean
        text(
            tone.title, at: CGPoint(x: rect.midX, y: rect.midY - 6), font: .system(size: 11, weight: .semibold),
            ink: bar.label, context: &context, fitting: rect.width
        )
        let wheel = CGRect(x: rect.minX, y: rect.midY + 3, width: rect.width, height: 9)
        context.fill(Path(roundedRect: wheel, cornerRadius: 3), with: .color(bar.functionKey))
        let count = 15
        for index in 0..<count {
            let turn: Double = Double(index) / Double(count) * Double.pi
            let across: CGFloat = CGFloat(cos(turn)) * wheel.width / 2
            let strength: Double = 0.15 + 0.45 * sin(turn)
            let rib = CGRect(x: wheel.midX - across - 0.5, y: wheel.minY, width: 1, height: wheel.height)
            context.fill(Path(rib), with: .color(bar.label.opacity(strength)))
        }
        let all = YapToneDialSetting.allCases
        let place = CGFloat(all.firstIndex(of: tone) ?? 0) / CGFloat(max(all.count - 1, 1))
        let marker = CGRect(x: wheel.minX + 3 + place * (wheel.width - 8), y: wheel.minY, width: 2, height: wheel.height)
        context.fill(Path(marker), with: .color(YapTheme.accent))
    }

    /// 34 pt with 5 over it and under it, as the microphone beside it.
    private func capsuleHeight(barHeight: CGFloat) -> CGFloat {
        let height = min(34, max(barHeight - 10, 22))
        guard let blend = look.customization.fusion.blend else { return height }
        return height * CGFloat(YapVoiceKeyBlend.layout(blend).barProportion)
    }

    /// `YapKeyboardView.quickTypeBar` with one word that Space would put in. As there, a
    /// hairline stands between two ordinary words and not beside the capsule.
    private func drawSuggestions(in rect: CGRect, context: inout GraphicsContext) {
        let words = ["this", "is", "great"]
        let applied = 0
        let inner = rect.insetBy(dx: 4, dy: 0)
        let slot = (inner.width - 2) / 3
        let height = capsuleHeight(barHeight: rect.height)
        for (index, word) in words.enumerated() {
            let left = inner.minX + CGFloat(index) * (slot + 1)
            if index > 0, index != applied, index - 1 != applied {
                let hairline = CGRect(x: left - 1, y: rect.midY - 10, width: 1, height: 20)
                context.fill(Path(hairline), with: .color(bar.divider))
            }
            let area = CGRect(x: left + 3, y: rect.midY - height / 2, width: slot - 6, height: height)
            drawSuggestion(word, isApplied: index == applied, in: area, context: &context)
        }
    }

    private func drawSuggestion(_ word: String, isApplied: Bool, in area: CGRect, context: inout GraphicsContext) {
        let dress = craft.suggestionDress
        let center = CGPoint(x: area.midX, y: area.midY)
        var font = Font.system(size: 16)
        var ink = bar.candidateLabel
        switch dress {
        case .pills:
            if isApplied {
                context.fill(Path(roundedRect: area, cornerRadius: area.height / 2), with: .color(bar.activeCandidateFill))
                ink = bar.activeCandidateLabel
            }
        case .underlines:
            let weight: CGFloat = isApplied ? 2 : 1
            let line = CGRect(x: area.midX - 18, y: area.maxY - 2 - weight, width: 36, height: weight)
            context.fill(Path(line), with: .color(isApplied ? color(variant.accent) : bar.divider))
        case .embossedLabelMaker:
            let tape = area.insetBy(dx: 0, dy: 3)
            let red = YapThemeColor(0xB3261E), black = YapThemeColor(0x22252B)
            context.fill(Path(roundedRect: tape, cornerRadius: 2), with: .color(color(isApplied ? red : black)))
            font = .system(size: 13, weight: .bold, design: .monospaced)
            ink = .white
        }
        text(dress.display(word), at: center, font: font, ink: ink, context: &context, fitting: area.width - 16)
    }

    /// `YapKeyboardView.recordingStrip`, hands-free.
    private func drawRecordingStrip(in rect: CGRect, context: inout GraphicsContext, time: TimeInterval) {
        let dot = CGRect(x: rect.minX + 12, y: rect.midY - 4, width: 8, height: 8)
        context.fill(Path(ellipseIn: dot), with: .color(YapTheme.accent))
        let meterHeight = min(26, rect.height - 12)
        let meter = CGRect(x: dot.maxX + 8, y: rect.midY - meterHeight / 2, width: 52, height: meterHeight)
        drawInstrument(look.customization.commandBar.waveform, in: meter, context: &context, time: time)

        let cancel = CGRect(x: rect.maxX - 40, y: rect.minY, width: 36, height: rect.height)
        symbol("xmark.circle.fill", at: cancel, size: 20, ink: bar.secondaryLabel, context: &context)
        let done = CGRect(x: cancel.minX - 8 - 58, y: rect.midY - 14, width: 58, height: 28)
        context.fill(Path(roundedRect: done, cornerRadius: 14), with: .color(YapTheme.accent))
        text("Done", at: CGPoint(x: done.midX, y: done.midY), font: .system(size: 14, weight: .semibold), ink: .white, context: &context)
        let words = CGPoint(x: meter.maxX + 8, y: rect.midY)
        text("Listening…", at: words, font: .system(size: 15), ink: bar.secondaryLabel, context: &context, anchor: .leading)
    }

    // MARK: The microphone

    private static func micSize(barHeight: CGFloat) -> CGSize {
        let height = min(34, max(barHeight - 10, 22))
        return CGSize(width: height + 6, height: height)
    }

    /// `YapKeyboardView.barMicKey`: the glyph in its well, or the cap that was chosen for it.
    private func drawMic(in rect: CGRect, context: inout GraphicsContext, moment: YapStudioMoment) {
        let isLive = moment.isListening
        let personality = look.customization.fusion.micCap
        let base = Self.micSize(barHeight: rect.height)
        let enlarged = look.customization.fusion.blend.map { min(CGFloat(YapVoiceKeyBlend.layout($0).micScale), 1.25) } ?? 1
        let well = CGRect(
            x: rect.midX - base.width * enlarged / 2, y: rect.midY - base.height * enlarged / 2,
            width: base.width * enlarged, height: base.height * enlarged
        )
        let round = well.insetBy(dx: (well.width - well.height) / 2, dy: 0)
        if let personality { drawMicCap(personality, in: round, context: &context, moment: moment) }
        if let micArtisan, !isLive {
            context.draw(Image(decorative: micArtisan.image, scale: 3), in: well)
        } else if personality == nil || (isLive && personality == .warmthLampRing) {
            let shape = Path(roundedRect: well, cornerRadius: well.height / 2)
            context.fill(shape.offsetBy(dx: 0, dy: 1), with: .color(bar.keyShadow))
            context.fill(shape, with: .color(isLive ? YapTheme.accent : bar.micTone?.fill ?? bar.functionKey))
            if !isLive, let tone = bar.micTone, let line = tone.stroke {
                context.stroke(shape, with: .color(line), lineWidth: tone.strokeWidth)
            }
        }
        // A record button and a shutter release say what they do by themselves.
        guard personality == nil || personality == .warmthLampRing else { return }
        let ink = isLive ? Color.white : micArtisan?.ink ?? bar.micTone?.label ?? bar.functionKeyLabel
        symbol("mic.fill", at: well, size: 16 * enlarged, weight: .medium, ink: ink, context: &context)
    }

    private func drawMicCap(
        _ personality: YapMicCapPersonality, in disc: CGRect, context: inout GraphicsContext, moment: YapStudioMoment
    ) {
        let phase: YapKeyboardVoicePhase = moment.isListening ? .listening(hold: false) : .ready
        let lamp = personality.lamp(phase: phase, level: Self.voiceLevel(at: moment.time))
        switch personality {
        case .recButton:
            context.stroke(Path(ellipseIn: disc.insetBy(dx: 0.75, dy: 0.75)), with: .color(bar.label.opacity(0.35)), lineWidth: 1.5)
            let inset: CGFloat = moment.isListening ? 9 : 5
            let button = disc.insetBy(dx: inset, dy: inset)
            let red = Color(red: 0.9, green: 0.2, blue: 0.17).opacity(0.7 + 0.3 * lamp)
            context.fill(
                Path(roundedRect: button, cornerRadius: moment.isListening ? 3 : button.height / 2, style: .continuous), with: .color(red)
            )
        case .shutterRelease:
            context.fill(Path(ellipseIn: disc), with: .linearGradient(
                Gradient(colors: [Color(white: 0.95), Color(white: 0.62)]),
                startPoint: CGPoint(x: disc.midX, y: disc.minY), endPoint: CGPoint(x: disc.midX, y: disc.maxY)
            ))
            let ring = lamp > 0 ? Color.red.opacity(min(lamp + 0.3, 1)) : Color.black.opacity(0.25)
            context.stroke(Path(ellipseIn: disc.insetBy(dx: 6.75, dy: 6.75)), with: .color(ring), lineWidth: 1.5)
        case .warmthLampRing:
            let warm = Color(red: 1, green: 0.64, blue: 0.29).opacity(0.2 + 0.8 * lamp)
            context.stroke(Path(ellipseIn: disc.insetBy(dx: 1.5, dy: 1.5)), with: .color(warm), lineWidth: 3)
        }
    }

    /// The slider on the bar's top edge, for someone who has set the blend.
    private func drawBlendSlider(in context: inout GraphicsContext) {
        guard let blend = look.customization.fusion.blend else { return }
        let track = CGRect(x: size.width / 2 - 66, y: 4.5, width: 132, height: 2)
        context.fill(Path(roundedRect: track, cornerRadius: 1), with: .color(bar.label.opacity(0.14)))
        let thumb = CGRect(x: track.minX + CGFloat(blend) * (track.width - 26), y: 3.5, width: 26, height: 4)
        context.fill(Path(roundedRect: thumb, cornerRadius: 2), with: .color(bar.label.opacity(0.5)))
    }

    // MARK: The open space, on a card

    /// One of the canvas modes, also for the cards it is chosen from. `emphasis` makes what is
    /// meant to be hardly there visible at the size of a card.
    func drawCanvasMode(
        _ mode: YapBlankCanvasMode, in frame: CGRect, context: inout GraphicsContext, time: TimeInterval,
        isLive: Bool, emphasis: Double = 1
    ) {
        let ink = Color(uiColor: palette.label)
        let strength = min((isLive ? mode.liveOpacity : mode.restOpacity) * emphasis, 1)
        func path(_ points: [CGPoint], closed: Bool = false) -> Path {
            var path = Path()
            path.addLines(points.map { CGPoint(x: frame.minX + $0.x, y: frame.minY + $0.y) })
            if closed { path.closeSubpath() }
            return path
        }
        switch mode {
        case .clean:
            break
        case .voiceWave:
            let points = YapBlankCanvasGeometry.wave(
                in: frame.size, level: isLive ? Self.voiceLevel(at: time) : (emphasis > 1 ? 0.35 : 0), phase: isLive ? time * 7 : 1
            )
            context.stroke(path(points), with: .color((isLive ? YapTheme.accent : ink).opacity(strength)), lineWidth: 1)
        case .topographic:
            context.drawLayer { layer in
                layer.clip(to: Path(frame))
                for contour in YapBlankCanvasGeometry.contours(in: frame.size) {
                    layer.stroke(path(contour, closed: true), with: .color(ink.opacity(strength)), lineWidth: 0.75)
                }
            }
        case .vibesWash:
            let colors = look.wash.isEmpty ? [variant.accent] : look.wash
            for (index, wash) in colors.prefix(3).enumerated() {
                // As the keyboard places them: each has faded out by the edge of its own part, so
                // there is no line where the wash ends.
                let part = colors.count == 1 ? CGRect(x: 0, y: 0, width: 1, height: 1) : [
                    CGRect(x: 0, y: 0, width: 0.68, height: 1), CGRect(x: 0.32, y: 0, width: 0.68, height: 1),
                    CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.8)
                ][index]
                var stretched = context
                stretched.translateBy(x: frame.minX + frame.width * part.midX, y: frame.minY + frame.height * part.midY)
                stretched.scaleBy(x: frame.width * part.width / 2, y: frame.height * part.height / 2)
                stretched.fill(Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)), with: .radialGradient(
                    Gradient(colors: [color(wash.opacity(strength)), color(wash.opacity(strength / 2)), color(wash.opacity(0))]),
                    center: .zero, startRadius: 0, endRadius: 1
                ))
            }
        case .minimalClock:
            let clock = YapBlankCanvasClock(), now = Date()
            text(clock.timeText(now), at: CGPoint(x: frame.midX, y: frame.midY - frame.height * 0.14),
                 font: .system(size: frame.height * 0.32, weight: .thin).monospacedDigit(), ink: ink.opacity(strength), context: &context)
            text(clock.dayText(now), at: CGPoint(x: frame.midX, y: frame.midY + frame.height * 0.2),
                 font: .system(size: max(frame.height * 0.09, 6), weight: .medium), ink: ink.opacity(strength), context: &context, fitting: frame.width - 8)
        case .rhythmPulse:
            let count = 9, pitch = min(14, frame.width / 11)
            for index in 0..<count {
                let distance = abs(index - count / 2)
                let lit = isLive || emphasis > 1 ? max(0, 1 - Double(distance) * 0.24) : 0
                let opacity = (mode.restOpacity + (mode.liveOpacity - mode.restOpacity) * lit) * emphasis
                let x = frame.midX + CGFloat(index - count / 2) * pitch
                let height = min(12, frame.height * 0.3)
                context.fill(
                    Path(roundedRect: CGRect(x: x - 0.75, y: frame.minY + frame.height * 0.62 - height / 2, width: 1.5, height: height), cornerRadius: 0.75),
                    with: .color(ink.opacity(min(opacity, 1)))
                )
            }
        }
    }

    // MARK: Wear

    /// How often each letter is typed in English, against the most common. What the keys are
    /// shown worn by before this iPhone has counted any of its own.
    private static let usage: [String: Double] = [
        "e": 1, "t": 0.72, "a": 0.65, "o": 0.6, "i": 0.56, "n": 0.54, "s": 0.5, "h": 0.49, "r": 0.48, "d": 0.34,
        "l": 0.32, "c": 0.22, "u": 0.22, "m": 0.19, "w": 0.19, "f": 0.18, "g": 0.16, "y": 0.16, "p": 0.15, "b": 0.12,
        "v": 0.08, "k": 0.06, "j": 0.01, "x": 0.01, "q": 0.01, "z": 0.01
    ]

    @MainActor
    private static func shine(_ look: YapStudioLook, keys: [YapKeySpec]) -> [String: Double] {
        var shine: [String: Double] = [:]
        if look.wear.patina.counts.isEmpty {
            guard look.imaginesWear else { return [:] }
            shine = usage
            shine["space"] = 0.9
            return shine
        }
        var patina = look.wear.patina
        patina.isEnabled = true
        for key in keys {
            let name = YapKeycapCraftLayers.wearName(of: key)
            shine[name] = patina.shine(for: name)
        }
        return shine
    }

    private static func legendOpacities(_ look: YapStudioLook) -> [String: Double] {
        guard look.wear.accuracy.records.isEmpty, look.imaginesWear else {
            return YapGraduatedBlankCalculator.opacities(
                history: look.wear.accuracy, layout: look.customization.layout.alphaLayout
            )
        }
        return usage.mapValues { 1 - min($0 * 1.5, 0.94) }
    }

    // MARK: The trail

    private var glidePlaces: [CGPoint] {
        Self.glideWord.compactMap { letter in
            snapshot.key(typing: letter).map { CGPoint(x: $0.visualFrame.midX, y: $0.visualFrame.midY) }
        }
    }

    /// The place `share` of the way through the word, on a curve through its letters.
    private static func place(_ share: Double, along points: [CGPoint]) -> CGPoint {
        let position = min(max(share, 0), 1) * Double(points.count - 1)
        let index = min(Int(position), points.count - 2)
        let t = CGFloat(position - Double(index))
        let p1 = points[index], p2 = points[index + 1]
        let p0 = index > 0 ? points[index - 1] : p1
        let p3 = index + 2 < points.count ? points[index + 2] : p2
        func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
            0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t)
        }
        return CGPoint(x: curve(p0.x, p1.x, p2.x, p3.x), y: curve(p0.y, p1.y, p2.y, p3.y))
    }

    func drawTrail(in context: inout GraphicsContext, moment: YapStudioMoment, geometry: YapGlideTrailGeometry) {
        geometry.reset()
        geometry.lifetime = look.trail.lifetime
        geometry.reducesMotion = moment.holdsStill
        let now: TimeInterval
        if moment.finger.count > 1 {
            now = moment.time
            for sample in moment.finger where now - sample.time <= geometry.lifetime * 1.2 {
                geometry.append(sample.point, at: sample.time)
            }
        } else if moment.showsGlide {
            let places = glidePlaces
            guard places.count == Self.glideWord.count else { return }
            // Far enough along to be seen whole when it does not move.
            now = moment.holdsStill ? 1.05 : moment.time.truncatingRemainder(dividingBy: Self.glideCycle)
            let life = geometry.lifetime
            guard now <= Self.glideDuration + life else { return }
            func share(_ time: TimeInterval) -> Double { min(time / Self.glideDuration, 1) }
            for time in stride(from: max(0, now - life), through: min(now, Self.glideDuration), by: 1.0 / 100) {
                geometry.append(Self.place(share(time), along: places), at: time)
            }
            if craft.glideTrailNodes { drawNodes(at: places, share: share(now), context: &context) }
        } else {
            return
        }
        geometry.update(style: look.trail, now: now)
        draw(geometry, in: &context)
    }

    /// A ring opens at each letter as the finger comes to it.
    private func drawNodes(at places: [CGPoint], share: Double, context: inout GraphicsContext) {
        let ink = color(variant.accent)
        for (index, place) in places.enumerated() {
            let age = (share - Double(index) / Double(places.count - 1)) / 0.35
            guard age >= 0, age < 1 else { continue }
            let radius = 5 + 10 * age
            context.stroke(
                Path(ellipseIn: CGRect(x: place.x - radius, y: place.y - radius, width: 2 * radius, height: 2 * radius)),
                with: .color(ink.opacity(0.7 * (1 - age))), lineWidth: 1.5
            )
        }
    }

    /// The trail as `YapGlideTrailGeometry` has it, in the colors the keyboard gives it.
    func draw(_ geometry: YapGlideTrailGeometry, in context: inout GraphicsContext) {
        let style = look.trail
        let palette = YapGlideTrailPalette(
            color: style.color, accent: variant.glideTrail(increaseContrast: false),
            cap: variant.legendBackdrop(.alpha, increaseContrast: false), isDark: variant.isDark
        )
        context.drawLayer { layer in
            // On open glass there are no keys for it to stand out from.
            if self.palette.glideTrailGlows { layer.addFilter(.shadow(color: Color(uiColor: self.palette.glideTrailFill), radius: 6)) }
            YapTrailPainter.draw(
                geometry, style: style, palette: palette, onLightCaps: variant.alpha.fill.luminance > 0.4, in: &layer, color: color
            )
        }
    }

    // MARK: Reed

    /// `YapReedStripView`: a bar with three words in it over one strip with all 26 letters.
    private func drawReed(in context: inout GraphicsContext, moment: YapStudioMoment) {
        guard let reed else { return }
        let style = YapReedVisualStyle(theme: variant.themeID)
        let label = Color(uiColor: palette.label)
        let barLabel = style.isGlass ? label : bar.label
        drawReedBar(reed, ink: barLabel, in: &context, moment: moment)

        let plate = reed.stripFrame.insetBy(dx: 3, dy: 0)
        let shape = Path(roundedRect: plate, cornerRadius: palette.cornerRadius, style: .continuous)
        if style != .phantom {
            if !style.isGlass {
                context.fill(shape.offsetBy(dx: 0, dy: 1), with: .color(.black.opacity(palette.isDark ? 0.5 : 0.2)))
            }
            context.fill(shape, with: .color(Color(uiColor: palette.keyFill)))
        }
        if let stroke = palette.keyStroke {
            context.stroke(shape, with: .color(Color(uiColor: stroke)), lineWidth: palette.keyStrokeWidth)
        }
        if style.showsTierLines {
            for tier in reed.tierFrames.dropFirst() {
                let line = CGRect(x: plate.minX + 7, y: tier.minY, width: plate.width - 14, height: 0.5)
                context.fill(Path(line), with: .color(label.opacity(0.14)))
            }
        }
        guard style.showsLetters else { return }
        for (index, frame) in reed.letterFrames.enumerated() {
            let letter = String(UnicodeScalar(UInt8(97 + index)))
            let pointSize = min(15, max(10, frame.height * 0.7))
            text(
                variant.printsCapitals ? letter.uppercased() : letter, at: CGPoint(x: frame.midX, y: frame.midY),
                font: Font(palette.legendFont(ofSize: pointSize) as CTFont), ink: label, context: &context
            )
        }
    }

    private func drawReedBar(_ reed: YapReedLayout, ink: Color, in context: inout GraphicsContext, moment: YapStudioMoment) {
        let grip = CGRect(x: reed.barFrame.midX - 18, y: 3, width: 36, height: 3)
        context.fill(Path(roundedRect: grip, cornerRadius: 1.5), with: .color(ink.opacity(0.28)))
        // The microphone stands beside Delete, and the words share what is left.
        let mic = CGRect(x: reed.deleteFrame.minX - 44, y: reed.barFrame.minY, width: 44, height: reed.barFrame.height)
        drawMic(in: mic, context: &context, moment: moment)
        guard !moment.isListening else {
            let strip = CGRect(x: 0, y: 0, width: mic.minX, height: reed.barFrame.height)
            drawRecordingStrip(in: strip, context: &context, time: moment.time)
            return
        }
        symbol("delete.left", at: reed.deleteFrame, size: 18, ink: ink, context: &context)
        let lamp = CGRect(x: reed.lampFrame.midX - 3.5, y: reed.lampFrame.midY - 3.5, width: 7, height: 7)
        context.stroke(Path(ellipseIn: lamp), with: .color(ink.opacity(0.35)), lineWidth: 1)
        let slot = (mic.minX - reed.lampFrame.maxX) / 3
        for (index, word) in ["this", "is", "great"].enumerated() {
            let place = CGRect(
                x: reed.lampFrame.maxX + CGFloat(index) * slot, y: reed.barFrame.minY, width: slot, height: reed.barFrame.height
            )
            let isChosen = index == 0
            if isChosen {
                let capsule = place.insetBy(dx: 3, dy: 5)
                context.fill(Path(roundedRect: capsule, cornerRadius: capsule.height / 2), with: .color(Color(uiColor: palette.functionFill)))
            }
            text(
                word, at: CGPoint(x: place.midX, y: place.midY),
                font: Font(palette.legendFont(ofSize: 16, weight: isChosen ? .medium : .regular) as CTFont),
                ink: isChosen ? Color(uiColor: palette.functionLabel) : ink, context: &context, fitting: place.width - 12
            )
        }
    }

    // MARK: Voice-Only

    /// `YapKeyboardView.voiceDeck`: the status pill, the dictation pad and one row of keys.
    private func drawVoiceOnly(in context: inout GraphicsContext, moment: YapStudioMoment) {
        let whole = CGRect(x: 0, y: 0, width: size.width, height: YapKeyboardMetrics.voiceDeckHeight)
        let frame = CGRect(x: 0, y: 0, width: whole.width, height: YapKeyboardMetrics.barHeight)
        drawVoiceBar(in: &context, frame: frame, isListening: moment.isListening)
        let row = CGRect(
            x: 0, y: whole.maxY - YapKeyboardMetrics.keyHeight, width: whole.width, height: YapKeyboardMetrics.keyHeight
        )
        let top = frame.maxY + YapKeyboardMetrics.topInset
        let pad = CGRect(
            x: YapKeyboardMetrics.keyGap / 2, y: top, width: whole.width - YapKeyboardMetrics.keyGap,
            height: row.minY - YapKeyboardMetrics.rowGap - top
        )
        drawPad(in: pad, context: &context, moment: moment)
        drawUtilityStrip(in: row, context: &context)
    }

    private func drawVoiceBar(in context: inout GraphicsContext, frame: CGRect, isListening: Bool) {
        let start = drawBarStart(in: &context, frame: frame, isListening: isListening)
        let phase: YapKeyboardVoicePhase = isListening ? .listening(hold: false) : .ready
        let title = Text(verbatim: phase.statusTitle).font(.system(size: 13, weight: .semibold)).foregroundColor(bar.keyLabel)
        let resolved = context.resolve(title)
        let measured = resolved.measure(in: CGSize(width: 300, height: 40))
        let pill = CGRect(x: start + 10, y: frame.midY - 14, width: measured.width + 38, height: 28)
        let shape = Path(roundedRect: pill, cornerRadius: 14)
        context.fill(shape, with: .color(bar.key))
        context.stroke(shape, with: .color(isListening ? YapTheme.accent.opacity(0.6) : bar.divider), lineWidth: isListening ? 1 : 0.5)
        let dot = CGRect(x: pill.minX + 11, y: pill.midY - 4, width: 8, height: 8)
        context.fill(Path(ellipseIn: dot), with: .color(isListening ? YapTheme.accent : YapTheme.success))
        context.draw(resolved, at: CGPoint(x: pill.minX + 27, y: pill.midY), anchor: .leading)

        if isListening {
            let cancel = CGRect(x: frame.maxX - 42, y: frame.minY, width: 36, height: frame.height)
            symbol("xmark.circle.fill", at: cancel, size: 20, ink: bar.secondaryLabel, context: &context)
        } else if look.showsExtras {
            let right = CGPoint(x: frame.maxX - 14, y: frame.midY)
            text("Snippets", at: right, font: .system(size: 15), ink: bar.secondaryLabel, context: &context, anchor: .trailing)
            let divider = CGRect(x: frame.maxX - 84, y: frame.midY - 10, width: 1, height: 20)
            context.fill(Path(divider), with: .color(bar.divider))
            let left = CGPoint(x: divider.minX - 8, y: frame.midY)
            text("Catch-Up", at: left, font: .system(size: 15), ink: bar.secondaryLabel, context: &context, anchor: .trailing)
        }
    }

    private func drawPad(in pad: CGRect, context: inout GraphicsContext, moment: YapStudioMoment) {
        let isLive = moment.isListening
        let shape = Path(roundedRect: pad, cornerRadius: 22, style: .continuous)
        context.fill(shape.offsetBy(dx: 0, dy: 1), with: .color(.black.opacity(barIsDark ? 0.35 : 0.12)))
        context.fill(shape, with: .color(bar.key))
        // Lit from above, as a raised key is.
        context.fill(shape, with: .linearGradient(
            Gradient(colors: [Color.white.opacity(barIsDark ? 0.07 : 0.6), Color.white.opacity(0)]),
            startPoint: CGPoint(x: pad.midX, y: pad.minY), endPoint: CGPoint(x: pad.midX, y: pad.midY)
        ))
        context.stroke(shape, with: .color(isLive ? YapTheme.accent.opacity(0.85) : bar.divider), lineWidth: isLive ? 1.5 : 0.5)
        let caption = CGPoint(x: pad.midX, y: pad.midY + 35)
        guard !isLive else {
            let meter = CGRect(x: pad.midX - 88, y: pad.midY - 44, width: 176, height: 40)
            drawInstrument(look.customization.commandBar.waveform, in: meter, context: &context, time: moment.time)
            let words = CGPoint(x: pad.midX, y: pad.midY + 12)
            text("Listening…", at: words, font: .system(size: 15), ink: bar.keySecondaryLabel, context: &context)
            text("Tap to finish", at: caption, font: .system(size: 13, weight: .medium), ink: bar.keySecondaryLabel, context: &context)
            return
        }
        let well = CGRect(x: pad.midX - 25, y: pad.midY - 37, width: 50, height: 50)
        context.fill(Path(ellipseIn: well), with: .color(bar.keyLabel.opacity(barIsDark ? 0.10 : 0.06)))
        context.stroke(Path(ellipseIn: well), with: .color(bar.divider), lineWidth: 0.5)
        symbol("mic.fill", at: well, size: 22, weight: .medium, ink: bar.keyLabel, context: &context)
        drawRestingLevel(beside: well, context: &context)
        text(
            "Hold to Talk  ·  Tap for Hands-Free", at: caption, font: .system(size: 13, weight: .medium),
            ink: bar.keySecondaryLabel, context: &context
        )
    }

    /// The level meter at rest, fading away from the microphone on both sides.
    private func drawRestingLevel(beside well: CGRect, context: inout GraphicsContext) {
        let heights: [CGFloat] = [14, 22, 10, 17, 8, 12, 6, 8, 4]
        for (index, height) in heights.enumerated() {
            let share: Double = Double(index) / Double(heights.count - 1)
            let ink = bar.keyLabel.opacity(0.22 - 0.15 * share)
            let away: CGFloat = 14 + CGFloat(index) * 6.5
            for x in [well.maxX + away, well.minX - away - 3] {
                let line = CGRect(x: x, y: well.midY - height / 2, width: 3, height: height)
                context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(ink))
            }
        }
    }

    /// Comma, period, question mark, Space, Delete and Return.
    private func drawUtilityStrip(in row: CGRect, context: inout GraphicsContext) {
        let gap = YapKeyboardMetrics.keyGap
        var x = row.minX + gap
        func next(_ cell: CGFloat) -> CGRect {
            let key = CGRect(x: x, y: row.minY, width: cell - gap, height: row.height)
            x += cell
            return key
        }
        for mark in [",", ".", "?"] {
            let key = next(38)
            drawPlainCap(in: key, fill: bar.key, context: &context)
            let lift: CGFloat = mark == "?" ? 0 : 5
            text(mark, at: CGPoint(x: key.midX, y: key.midY - lift), font: .system(size: 22), ink: bar.keyLabel, context: &context)
        }
        let space = next(row.width - gap - 3 * 38 - 50 - 64)
        drawPlainCap(in: space, fill: bar.spaceTone?.fill ?? bar.key, context: &context)
        let caption = bar.spaceTone?.caption ?? bar.keySecondaryLabel
        text("space", at: CGPoint(x: space.midX, y: space.midY), font: .system(size: 16), ink: caption, context: &context)
        let delete = next(50)
        drawPlainCap(in: delete, fill: bar.deleteTone?.fill ?? bar.functionKey, context: &context)
        symbol("delete.left", at: delete, size: 21, ink: bar.deleteTone?.label ?? bar.functionKeyLabel, context: &context)
        let back = next(64)
        drawPlainCap(in: back, fill: bar.returnTone?.fill ?? bar.functionKey, context: &context)
        symbol("return", at: back, size: 19, ink: bar.returnTone?.label ?? bar.functionKeyLabel, context: &context)
    }

    /// `YapKeycapShape`.
    func drawPlainCap(in frame: CGRect, fill: Color, context: inout GraphicsContext) {
        let cap = Path(roundedRect: frame, cornerRadius: bar.cornerRadius, style: .continuous)
        context.fill(cap.offsetBy(dx: 0, dy: 1), with: .color(bar.keyShadow))
        context.fill(cap, with: .color(fill))
    }

    // MARK: Instruments

    /// A voice that is not there: rises and falls as one does.
    static func voiceLevel(at time: TimeInterval) -> Double {
        let time = time.truncatingRemainder(dividingBy: 1_000)
        return min(max(0.48 + 0.3 * sin(time * 5.3) * sin(time * 1.9) + 0.18 * sin(time * 11.7), 0.05), 1)
    }

    /// One of the voice meters. `nil` is the waveform the bar has always had.
    func drawInstrument(
        _ instrument: YapWaveformInstrument?, in rect: CGRect, context: inout GraphicsContext,
        time: TimeInterval, isListening: Bool = true
    ) {
        var meter = YapInstrumentMeter()
        for step in 0..<YapInstrumentMeter.historyLength {
            let then = time - Double(YapInstrumentMeter.historyLength - step) / 30
            meter.advance(level: isListening ? Self.voiceLevel(at: then) : 0.04, by: 1.0 / 30)
        }
        let ink = bar.label
        let hot = YapTheme.accent
        switch instrument {
        case nil:
            // Loudest in the middle, as `YapWaveformView` has it.
            let count = rect.width > 120 ? 27 : 9
            let pitch: CGFloat = rect.width / CGFloat(count)
            let center: Double = Double(count - 1) / 2
            for (index, level) in meter.history.suffix(count).enumerated() {
                let distance: Double = abs(Double(index) - center) / center
                let envelope: Double = max(0.3, 1 - distance * 0.6)
                let height: CGFloat = max(rect.height * CGFloat(level * envelope), 3)
                let line = CGRect(
                    x: rect.minX + CGFloat(index) * pitch, y: rect.midY - height / 2, width: min(pitch * 0.5, 3), height: height
                )
                context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(hot.opacity(0.9)))
            }
        case .vuNeedle:
            let pivot = CGPoint(x: rect.midX, y: rect.maxY + rect.height * 0.25)
            let reach = rect.height * 1.15
            func tip(_ degrees: Double, _ length: CGFloat) -> CGPoint {
                let angle = (degrees - 90) * .pi / 180
                let across = CGFloat(cos(angle))
                let down = CGFloat(sin(angle))
                return CGPoint(x: pivot.x + across * length, y: pivot.y + down * length)
            }
            for step in 0...10 {
                let degrees = -45 + 9 * Double(step)
                var tick = Path()
                tick.move(to: tip(degrees, reach))
                tick.addLine(to: tip(degrees, reach - (step % 5 == 0 ? 6 : 3.5)))
                context.stroke(tick, with: .color(step > 7 ? hot : ink.opacity(0.55)), lineWidth: 1)
            }
            var needle = Path()
            needle.move(to: tip(meter.needleAngle, reach * 0.24))
            needle.addLine(to: tip(meter.needleAngle, reach - 2))
            context.stroke(needle, with: .color(hot), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        case .ledLadder:
            let count = 14, pitch = rect.width / CGFloat(count)
            let ladder = meter.ladder(of: count)
            for index in 0..<count {
                let lamp = CGRect(x: rect.minX + CGFloat(index) * pitch + 1, y: rect.midY - rect.height * 0.28, width: max(pitch - 2.5, 1), height: rect.height * 0.56)
                let isLit = index < ladder.lit || index == ladder.peak
                context.fill(Path(roundedRect: lamp, cornerRadius: 1.5), with: .color(isLit ? hot : ink.opacity(0.15)))
            }
        case .dotMatrix:
            let rows = 5, pitch = min(rect.height / CGFloat(rows), rect.width / 12)
            let columns = max(Int(rect.width / pitch), 1)
            for (column, lit) in meter.matrix(columns: columns, rows: rows).enumerated() {
                for row in 0..<rows {
                    let dot = CGRect(
                        x: rect.minX + CGFloat(column) * pitch, y: rect.midY + pitch * (CGFloat(rows) / 2 - CGFloat(row + 1)),
                        width: pitch * 0.66, height: pitch * 0.66
                    )
                    context.fill(Path(ellipseIn: dot), with: .color(row < lit ? hot : ink.opacity(0.14)))
                }
            }
        case .oscilloscope:
            let trace = meter.trace(points: 90)
            var line = Path()
            line.addLines(trace.enumerated().map { index, value in
                CGPoint(x: rect.minX + rect.width * CGFloat(index) / CGFloat(max(trace.count - 1, 1)), y: rect.midY - rect.height / 2 * value)
            })
            context.stroke(line, with: .color(hot), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        case .spinningPlatter:
            let side = min(rect.height, rect.width)
            let disc = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            context.fill(Path(ellipseIn: disc), with: .color(ink.opacity(0.85)))
            for groove in 1...3 {
                context.stroke(Path(ellipseIn: disc.insetBy(dx: side * 0.08 * CGFloat(groove), dy: side * 0.08 * CGFloat(groove))), with: .color(.white.opacity(0.14)), lineWidth: 0.5)
            }
            context.fill(Path(ellipseIn: disc.insetBy(dx: side * 0.33, dy: side * 0.33)), with: .color(hot))
            let turn = (time * 200).truncatingRemainder(dividingBy: 360) * .pi / 180
            let across = CGFloat(cos(turn))
            let down = CGFloat(sin(turn))
            var marker = Path()
            marker.move(to: CGPoint(x: disc.midX + across * side * 0.2, y: disc.midY + down * side * 0.2))
            marker.addLine(to: CGPoint(x: disc.midX + across * side * 0.46, y: disc.midY + down * side * 0.46))
            context.stroke(marker, with: .color(.white.opacity(0.7)), lineWidth: 1)
        }
    }

    // MARK: Words and symbols

    private func text(
        _ string: String, at point: CGPoint, font: Font, ink: Color, context: inout GraphicsContext,
        fitting width: CGFloat? = nil, anchor: UnitPoint = .center
    ) {
        let resolved = context.resolve(Text(verbatim: string).font(font).foregroundColor(ink))
        let measured = resolved.measure(in: CGSize(width: 1_000, height: 200))
        guard let width, measured.width > width, width > 0 else {
            context.draw(resolved, at: point, anchor: anchor)
            return
        }
        // Smaller, rather than cut short or broken over two lines.
        var scaled = context
        let scale = width / measured.width
        scaled.translateBy(x: point.x, y: point.y)
        scaled.scaleBy(x: scale, y: scale)
        scaled.draw(resolved, at: .zero, anchor: anchor)
    }

    private func symbol(
        _ name: String, at rect: CGRect, size: CGFloat, weight: Font.Weight = .regular, ink: Color, context: inout GraphicsContext
    ) {
        let glyph = Text(Image(systemName: name)).font(.system(size: size, weight: weight)).foregroundColor(ink)
        context.draw(context.resolve(glyph), at: CGPoint(x: rect.midX, y: rect.midY))
    }
}

// MARK: - The Preview

/// The whole keyboard at `scale`: the tray and the bar, the keys over them, and the trail over
/// those.
struct YapStudioDeckLayers: View {
    let painter: YapStudioPainter
    let scale: CGFloat
    let moment: YapStudioMoment
    let trail: YapGlideTrailGeometry

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                context.scaleBy(x: scale, y: scale)
                painter.drawBehind(in: &context, moment: moment)
            }
            if painter.look.posture == .fullQwerty {
                YapStudioKeys(
                    state: keys, pressed: moment.pressed, level: YapStudioPainter.voiceLevel(at: moment.time), scale: scale
                )
                Canvas { context, _ in
                    context.scaleBy(x: scale, y: scale)
                    painter.drawTrail(in: &context, moment: moment, geometry: trail)
                }
            }
        }
    }

    private var keys: YapStudioKeysState {
        var keys = painter.keys
        keys.isListening = moment.isListening
        return keys
    }
}

/// As wide as there is room for, and no taller than `maxHeight`. It takes up no more than it
/// fills: Reed's one row is one row here too.
private struct YapStudioFit: Layout {
    let size: CGSize
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = max(proposal.replacingUnspecifiedDimensions(by: size).width, 1)
        let scale = min(width / max(size.width, 1), maxHeight / max(size.height, 1))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Draws a trail in a SwiftUI canvas as `YapGlideTrailLayer` does over the keys: the Studio's
/// preview and tiles, and the small ones in Settings.
enum YapTrailPainter {
    /// - Parameter color: what a color of the palette is drawn as.
    static func draw(
        _ geometry: YapGlideTrailGeometry, style: YapGlideTrailStyle, palette: YapGlideTrailPalette, onLightCaps: Bool,
        in context: inout GraphicsContext, color: @escaping (YapThemeColor) -> Color
    ) {
        let shape = style.shape
        guard let last = palette.ramp.last else { return }
        func polygon(_ points: [CGPoint]) -> Path {
            var path = Path()
            path.addLines(points)
            path.closeSubpath()
            return path
        }
        context.drawLayer { layer in
            layer.opacity = style.renderedOpacity
            if shape.edgeSoftness > 0 { layer.addFilter(.blur(radius: shape.edgeSoftness)) }
            if shape == .neon { layer.addFilter(.shadow(color: color(last).opacity(0.85), radius: 6)) }
            let isLine = shape.coreKind == .line
            if shape.isContinuous, palette.ramp.count == 1 {
                let ink = color(last)
                layer.fill(
                    polygon(geometry.outline), with: .color(isLine ? ink.opacity(YapGlideTrailGeometry.laserGlowAlpha) : ink)
                )
                if isLine { layer.fill(polygon(geometry.core), with: .color(ink)) }
            } else if shape.isContinuous {
                layer.drawLayer { band in
                    // A shape with an edge of its own keeps it: the colors are cut to it.
                    if !isLine { band.clip(to: polygon(geometry.outline)) }
                    let nodes = geometry.nodes
                    for index in nodes.indices.dropFirst() {
                        var step = Path()
                        step.move(to: nodes[index - 1].center)
                        step.addLine(to: nodes[index].center)
                        band.stroke(step, with: .color(color(palette.color(for: nodes[index]))), style: StrokeStyle(
                            lineWidth: max(nodes[index].halfWidth * (isLine ? 0.8 : 2.6), 0.5), lineCap: .round
                        ))
                    }
                }
            }
            for mark in geometry.marks {
                if shape.marksAreSquare {
                    let half = mark.halfWidth
                    layer.fill(
                        Path(CGRect(x: mark.start.x - half, y: mark.start.y - half, width: 2 * half, height: 2 * half)),
                        with: .color(color(palette.color(for: mark.node)).opacity(mark.alpha + 0.125))
                    )
                    continue
                }
                var line = Path()
                line.move(to: mark.start)
                line.addLine(to: CGPoint(x: mark.end.x + 0.01, y: mark.end.y))
                // Beside an outline they are filled with it.
                let ink = shape.isContinuous ? color(last) : color(palette.color(for: mark.node)).opacity(mark.alpha)
                layer.stroke(line, with: .color(ink), style: StrokeStyle(lineWidth: 2 * mark.halfWidth, lineCap: .round))
            }
            if shape.coreKind == .highlight, let light = shape.highlight(over: last, onLightCaps: onLightCaps) {
                layer.fill(polygon(geometry.core), with: .color(color(light)))
            }
        }
    }

    /// The trail in an S across `size`, all of it as it is just as the finger arrives.
    static func sample(_ style: YapGlideTrailStyle, in size: CGSize, sway height: Double = 0.2) -> YapGlideTrailGeometry {
        let geometry = YapGlideTrailGeometry(lifetime: style.lifetime)
        geometry.reducesMotion = true
        let steps = 40
        for step in 0...steps {
            let share: Double = Double(step) / Double(steps)
            let sway: Double = sin(share * 2 * Double.pi)
            let x: CGFloat = size.width * CGFloat(0.16 + 0.68 * share)
            let y: CGFloat = size.height * CGFloat(0.5 + height * sway)
            geometry.append(CGPoint(x: x, y: y), at: share * geometry.lifetime * 0.96)
        }
        geometry.update(style: style, now: geometry.lifetime * 0.96)
        return geometry
    }
}

/// Keeps the trail's storage from one frame to the next.
private final class YapStudioTrail {
    let geometry = YapGlideTrailGeometry()
}

/// The keyboard over every page of the Studio, and on the card that leads there. Press a key
/// for its callout, or slide across the letters for the trail.
struct YapStudioDeckPreview: View {
    let look: YapStudioLook
    var demo: YapStudioDemo?
    /// Slides a word over and over, for the page the trail is chosen on.
    var showsGlide = false
    var maxHeight: CGFloat = 240
    var isInteractive = true
    /// A key went down.
    var onPress: ((YapKeySpec, YapKeyLayoutSnapshot) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var trail = YapStudioTrail()
    @State private var finger: [(point: CGPoint, time: TimeInterval)] = []
    @State private var origin: CGPoint?
    @State private var pressed: YapKeyID?

    /// Round at the top as the system's sheet is, and round the last row of keys at the bottom.
    private static let shape = UnevenRoundedRectangle(
        topLeadingRadius: 20, bottomLeadingRadius: 12, bottomTrailingRadius: 12, topTrailingRadius: 20, style: .continuous
    )

    var body: some View {
        let painter = YapStudioPainter(look: look, isSafelit: demo == .safelight)
        let size = painter.size
        YapStudioFit(size: size, maxHeight: maxHeight) {
            GeometryReader { place in
                let scale = place.size.width / max(size.width, 1)
                // Still while there is nothing to see move.
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !isMoving)) { timeline in
                    YapStudioDeckLayers(
                        painter: painter, scale: scale, moment: moment(at: timeline.date), trail: trail.geometry
                    )
                }
                .contentShape(Rectangle())
                .gesture(isInteractive ? touch(scale: scale, painter: painter) : nil)
            }
        }
        .clipShape(Self.shape)
        .overlay { rim }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isImage)
    }

    /// The edge of the system's glass: light along the top, where it catches it.
    private var rim: some View {
        let shape = Self.shape
        let light = Color.white.opacity(look.hostIsDark ? 0.22 : 0.9)
        return ZStack {
            shape.strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3)
            shape.strokeBorder(
                LinearGradient(colors: [light, light.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.25)),
                lineWidth: 0.75
            )
        }
        .allowsHitTesting(false)
    }

    private var isMoving: Bool {
        if origin != nil { return true }
        return !reduceMotion && (demo == .voice || demo == .press || showsGlide)
    }

    private func moment(at date: Date) -> YapStudioMoment {
        let now = date.timeIntervalSinceReferenceDate
        var moment = YapStudioMoment(
            time: now, pressed: pressed, isListening: demo == .voice, finger: finger, showsGlide: showsGlide,
            holdsStill: reduceMotion
        )
        if demo == .press, pressed == nil {
            // Down for half of each beat, so both what rises and what lingers are seen.
            let beat = now.truncatingRemainder(dividingBy: 1.4)
            if reduceMotion || beat < 0.6 { moment.pressed = YapKeyID.character("g") }
        }
        return moment
    }

    private func touch(scale: CGFloat, painter: YapStudioPainter) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let point = CGPoint(x: value.location.x / scale, y: value.location.y / scale)
                let time = value.time.timeIntervalSinceReferenceDate
                if origin == nil {
                    origin = point
                    finger = []
                    guard look.posture == .fullQwerty, let key = painter.snapshot.visualKey(at: point) else { return }
                    pressed = key.id
                    YapHaptics.light()
                    onPress?(key, painter.snapshot)
                }
                guard look.posture == .fullQwerty, let origin else { return }
                if hypot(point.x - origin.x, point.y - origin.y) > 14 { pressed = nil }
                finger.append((point, time))
                if finger.count > 160 { finger.removeFirst(finger.count - 160) }
            }
            .onEnded { _ in
                origin = nil
                pressed = nil
                finger = []
            }
    }

    private var accessibilityLabel: String {
        let keyboard: String
        switch look.posture {
        case .fullQwerty: keyboard = look.customization.layout.alphaLayout.title
        case .reed: keyboard = "Reed"
        case .voiceOnly: keyboard = "Voice-Only"
        }
        return "Keyboard preview, \(look.theme.displayName), \(keyboard), \(look.isDark ? "dark" : "light")"
    }
}
