import SwiftUI
import UIKit
import YapCore

// What the camera's themes are built from (`YapCameraThemeID`): their colours and materials, and
// the controls that every housing has and each draws its own way.
//
// A housing supplies faces only. What a control does, how it is touched, what VoiceOver says and
// what a test finds it by is in here and in `YapCameraDecks`, once.

// MARK: - Palettes

extension YapDeck {
    /// The housing of a camera theme, with `base`, the hardware deck, for Classic. What the camera
    /// shares between themes, like the deck of Scan, is drawn in these colours.
    init(camera theme: YapCameraThemeID, base: YapDeck) {
        func dark(_ top: UInt32, _ bottom: UInt32, well: UInt32 = 0x000000, key: (UInt32, UInt32) = (0x2A2A2C, 0x1C1C1E)) -> YapDeck {
            YapDeck(cameraChassis: (Color(hex: top), Color(hex: bottom)), dark: true, well: Color(hex: well), key: (Color(hex: key.0), Color(hex: key.1)))
        }
        switch theme {
        case .classic: self = base
        case .plate, .slipstream: self = dark(0x131314, 0x0A0A0B)
        case .lightMeter: self = dark(0x0F0F10, 0x070708)
        case .limeGrid: self = dark(0x000000, 0x000000, key: (0x1B1B1B, 0x121212))
        case .glass: self = dark(0x1A1A1C, 0x101012)
        case .dataBack:
            self = YapDeck(
                cameraChassis: (Color(hex: 0xF1F1EF), Color(hex: 0xE4E4E1)), dark: false,
                well: Color(hex: 0xC9C9C6), key: (.white, Color(hex: 0xEBEBE8))
            )
        case .heritage: self = dark(0x121212, 0x0C0C0C, well: 0x070707, key: (0x232323, 0x1B1B1D))
        case .reel: self = dark(0x000000, 0x000000, key: (0x1A1A1A, 0x101010))
        }
    }

    private init(cameraChassis: (Color, Color), dark: Bool, well: Color, key: (Color, Color)) {
        let ink = dark ? Color(hex: 0xF0F0ED) : Color(hex: 0x161616)
        // The nearest of the hardware decks, for the parts that ask which one it is.
        style = dark ? .monolith : .alabaster
        self.dark = dark
        chassisTop = cameraChassis.0
        chassisBottom = cameraChassis.1
        panel = dark ? Color(hex: 0x0F0F11) : Color(hex: 0xF6F6F4)
        card = dark ? Color(hex: 0x1F1F22) : .white
        cardStroke = dark ? Color.white.opacity(0.07) : Color.black.opacity(0.08)
        seamDark = dark ? Color(hex: 0x050505) : Color.black.opacity(0.13)
        seamLight = dark ? Color.white.opacity(0.06) : Color.white.opacity(0.95)
        self.ink = ink
        ink2 = ink.opacity(0.62)
        ink3 = ink.opacity(0.42)
        self.well = well
        keyTop = key.0
        keyBottom = key.1
        keyInk = dark ? Color(hex: 0xDADAD7) : Color(hex: 0x1C1C1C)
        engrave = dark ? Color(hex: 0x98989A) : Color(hex: 0x6C6C6A)
    }
}

/// The inks of the camera's themes that are nobody else's.
enum YapCameraInk {
    static let plateOrange = Color(hex: 0xF0512A)
    static let needle = Color(hex: 0xFF3B2F)
    static let amber = Color(hex: 0xF2B233)
    static let amberInk = Color(hex: 0x1D1403)
    static let lime = Color(hex: 0xC5F25C)
    /// Heritage: the next photo will not be the camera's own. Lamps, fills and glyphs, and no small text.
    static let vermilion = Color(hex: 0xDD482C)
    /// What is written on a key that is lit, and what the key is filled with.
    static let vermilionText = Color(hex: 0xFFD8CC)
    static let vermilionWell = Color(hex: 0x2B1912)
    /// Reel: record, and nothing else.
    static let coral = Color(hex: 0xE22A1C)
    /// Reel: recorded tape, and nothing else.
    static let cobalt = Color(hex: 0x2A46FF)
}

// MARK: - Feel

extension YapHaptics {
    /// A key, the shutter or a clip, as the theme feels.
    static func camera(_ tap: YapCameraThemeFeel.Tap) {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        switch tap.weight {
        case .light: style = .light
        case .medium: style = .medium
        case .rigid: style = .rigid
        case .soft: style = .soft
        case .heavy: style = .heavy
        }
        UIImpactFeedbackGenerator(style: style).impactOccurred(intensity: tap.intensity)
    }
}

// MARK: - Materials

/// Fine grain, as on blasted metal and moulded plastic. One small tile, made once.
struct YapCameraGrain: View {
    var strength = 0.1

    var body: some View {
        Image(uiImage: Self.tile)
            .resizable(resizingMode: .tile)
            .opacity(strength)
            .blendMode(.overlay)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private static let tile: UIImage = {
        let side = 128
        // The same grain every time it is drawn.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pixels = [UInt8](repeating: 0, count: side * side)
        for index in pixels.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            pixels[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        let image = pixels.withUnsafeMutableBytes { bytes -> CGImage? in
            CGContext(
                data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )?.makeImage()
        }
        return image.map { UIImage(cgImage: $0, scale: 3, orientation: .up) } ?? UIImage()
    }()
}

extension View {
    /// The controls of a housing as one picture, on the theme picker's stage: a few dozen layers of
    /// gradients, shadows and masks that are not put together again as they move. Not with the housing's
    /// own body in it, whose grain comes out lighter that way than it does in the camera.
    @ViewBuilder
    func yapCameraFlat(isOn: Bool) -> some View {
        if isOn { drawingGroup() } else { self }
    }

    /// The edge of a part that stands proud: lit from above, and in its own shade below.
    func yapMachinedEdge<S: InsettableShape>(_ shape: S, light: Double = 0.3, dark: Double = 0.5, width: CGFloat = 1) -> some View {
        overlay(
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(light), location: 0),
                        .init(color: .white.opacity(light * 0.12), location: 0.35),
                        .init(color: .black.opacity(dark), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: width)
            .allowsHitTesting(false)
        )
    }

    /// The edge of a recess: shaded above, and lit where the far lip catches the light.
    func yapRecessedEdge<S: InsettableShape>(_ shape: S, light: Double = 0.16, dark: Double = 0.7, width: CGFloat = 1) -> some View {
        overlay(
            shape.strokeBorder(
                LinearGradient(colors: [.black.opacity(dark), .white.opacity(light)], startPoint: .top, endPoint: .bottom),
                lineWidth: width)
            .allowsHitTesting(false)
        )
    }
}

/// The metal or enamel face of a shutter, with the red square of a clip while one runs.
struct YapCameraShutterCap: View {
    let state: YapCameraDeckState
    let diameter: CGFloat
    let colors: [Color]
    var glyph: Color = YapDeckInk.red

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                .overlay(YapCameraGrain(strength: 0.06).clipShape(Circle()))
                .yapMachinedEdge(Circle(), light: 0.75, dark: 0.25, width: 1.25)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 3)
                .scaleEffect(state.isBusy ? 0.94 : 1)
            if state.isRecording {
                RoundedRectangle(cornerRadius: diameter * 0.07, style: .continuous)
                    .fill(glyph)
                    .frame(width: diameter * 0.32, height: diameter * 0.32)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .frame(width: diameter, height: diameter)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: state.isRecording)
        .animation(.easeOut(duration: 0.12), value: state.isBusy)
    }
}

// MARK: - Frosted Glass

extension View {
    /// Liquid Glass where there is any, the thin material before that. Always monochrome.
    ///
    /// - Parameter isPlain: as bright as the glass is, and nothing behind it is blurred.
    @ViewBuilder
    func yapCameraGlass<S: Shape>(in shape: S, isPlain: Bool = false) -> some View {
        if isPlain {
            background(Color(white: 0.42).opacity(0.5), in: shape)
        } else if #available(iOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

// MARK: - Look

/// What a housing knows about the looks. There is none without a look to choose, and none under
/// Privacy Lock: the control is then drawn blank.
struct YapCameraLookState: Equatable {
    struct Option: Equatable, Identifiable {
        /// `nil` is Original.
        let day: String?
        /// `TUE`.
        let engraving: String
        /// `Today`, `Monday`, `Original`.
        let label: String

        var id: String { day ?? "original" }
    }

    /// Original first, and then the days, newest first.
    let options: [Option]
    let selected: Int
    /// The colours of the day that is on, from its Vibes.
    let palette: [Color]

    var current: Option { options[selected] }
    var isLit: Bool { current.day != nil }

    init?(looks: [YapLookRecipe], current: YapLookRecipe?, palettes: [String: YapVibesPalette]) {
        guard !looks.isEmpty else { return nil }
        let options = [Option(day: nil, engraving: "OFF", label: "Original")] + looks.map {
            Option(day: $0.day, engraving: YapCameraLookDial.engraving(forDay: $0.day), label: YapDayLook.label(forDay: $0.day))
        }
        self.options = options
        selected = current.flatMap { look in options.firstIndex { $0.day == look.day } } ?? 0
        palette = current.flatMap { palettes[$0.day] }.map { [$0.dominant.color, $0.secondary.color, $0.accent.color] } ?? []
    }

    /// What the picker's stage shows: a week of looks, with one on.
    static let showcase = YapCameraLookState(
        options: ["OFF", "WED", "TUE", "MON", "SUN", "SAT"].enumerated().map { index, name in
            Option(day: index == 0 ? nil : name, engraving: name, label: name.capitalized)
        },
        selected: 1,
        palette: [Color(hex: 0xE2703A), Color(hex: 0x6E5BA8), Color(hex: 0x3E8FA8)]
    )

    private init(options: [Option], selected: Int, palette: [Color]) {
        self.options = options
        self.selected = selected
        self.palette = palette
    }
}

/// The looks as a housing shows them, made again only as they change: the camera asks each time its
/// zoom moves, and a day's name takes a date formatter.
@MainActor
final class YapCameraLookMemo {
    private var looks: [YapLookRecipe] = []
    private var current: YapLookRecipe?
    private var today = ""
    private var state: YapCameraLookState?

    func state(
        looks: [YapLookRecipe], current: YapLookRecipe?, today: String, palettes: () -> [String: YapVibesPalette]
    ) -> YapCameraLookState? {
        if looks != self.looks || current != self.current || today != self.today {
            self.looks = looks
            self.current = current
            self.today = today
            state = YapCameraLookState(looks: looks, current: current, palettes: palettes())
        }
        return state
    }
}

/// The look lamp as a housing has it: a tap switches the look, and holding it opens the strip.
struct YapCameraLookKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: (YapCameraLookState?) -> Face

    @GestureState private var isDown = false

    private var isUsable: Bool { state.look != nil && !state.isRecording }

    var body: some View {
        face(state.look)
            .scaleEffect(isDown && isUsable ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: isDown)
            .contentShape(Rectangle())
            .onTapGesture { if isUsable { actions.toggleLook() } }
            .gesture(
                LongPressGesture(minimumDuration: 0.35)
                    .updating($isDown) { down, state, _ in state = down }
                    .onEnded { _ in if isUsable { actions.chooseLook() } }
            )
            .allowsHitTesting(isUsable)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(isUsable ? .isButton : [])
            .accessibilityLabel("Look")
            .accessibilityValue(state.look.map { $0.isLit ? $0.current.label : "Off" } ?? "None")
            .accessibilityHint(isUsable ? "Switches the day's look for new photos" : "")
            .accessibilityAction { if isUsable { actions.toggleLook() } }
            .accessibilityAction(named: "Choose a Look") { if isUsable { actions.chooseLook() } }
            .accessibilityHidden(state.look == nil)
            .accessibilityIdentifier("camera_look_lamp")
    }
}

/// The dial with every look on it: a finger turns it from one to the next, with a click at each,
/// and VoiceOver moves it up and down. A tap switches the look, as it does on the lamp.
struct YapCameraLookDialControl<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let size: CGFloat
    /// Drawn with this look under the index.
    @ViewBuilder var face: (YapCameraLookState?, Int) -> Face

    @State private var drag: YapRotaryDrag?
    @State private var start = 0
    @State private var hasTurned = false
    @State private var click = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        face(state.look, state.look?.selected ?? 0)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(turning)
            .allowsHitTesting(state.look != nil && !state.isRecording)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Look")
            .accessibilityValue(state.look?.current.label ?? "None")
            .accessibilityHint("Swipe up or down to change the day's look for new photos")
            .accessibilityAdjustableAction { direction in
                guard let look = state.look else { return }
                pick(look.selected + (direction == .increment ? 1 : -1), of: look)
            }
            .accessibilityHidden(state.look == nil)
            .accessibilityIdentifier("camera_look_dial")
    }

    private var turning: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard let look = state.look else { return }
                let centre = Double(size) / 2
                let angle = YapRotary.angle(x: value.location.x, y: value.location.y, centreX: centre, centreY: centre)
                guard var current = drag else {
                    drag = YapRotaryDrag(startAngle: angle)
                    start = look.selected
                    hasTurned = false
                    click.prepare()
                    return
                }
                current.move(to: angle)
                drag = current
                guard hasTurned || abs(current.turned) > 6 else { return }
                hasTurned = true
                pick(YapCameraLookDial.index(from: start, turnedBy: current.turned, count: look.options.count), of: look)
            }
            .onEnded { _ in
                if drag != nil, !hasTurned { actions.toggleLook() }
                drag = nil
            }
    }

    private func pick(_ index: Int, of look: YapCameraLookState) {
        guard look.options.indices.contains(index), index != look.selected else { return }
        if state.hapticsEnabled { click.impactOccurred() }
        click.prepare()
        actions.pickLook(look.options[index].day)
    }
}

// MARK: - Optics

/// Natural, the shape or the film can be changed on a housing now. Without a `craft`, as under Privacy
/// Lock, there is nothing to change and nothing to say.
private extension YapCameraDeckState {
    var shownCraft: YapCameraCraftState? { isPrivacyLocked ? nil : craft }
    var canCraft: Bool { shownCraft != nil && isOperable && !isRecording }
}

/// Natural, on a housing that has it. Its face is given whether it is on.
struct YapCameraNaturalKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: (Bool) -> Face

    var body: some View {
        let isOn = state.shownCraft?.isNatural ?? false
        Button { actions.craft?.toggleNatural() } label: { face(isOn) }
            .buttonStyle(YapDeckPressStyle())
            .disabled(!state.canCraft)
            .accessibilityLabel(YapNaturalOpticsPlan.label)
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityHint("Less processing: softer sharpening and quieter colors")
            .accessibilityShowsLargeContentViewer { Label(YapNaturalOpticsPlan.label, systemImage: "leaf") }
            .accessibilityIdentifier("camera_natural")
    }
}

/// The frame's shape on one key: a press goes to the next. Its face is given what the shape is called,
/// and whether the photo is cut to it.
struct YapCameraShapeKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: (String, Bool) -> Face

    var body: some View {
        let ratio = state.shownCraft?.ratio
        Button {
            if let ratio { actions.craft?.setRatio(ratio.next) }
        } label: {
            face(ratio?.label ?? "–", ratio.map { $0 != .native } ?? false)
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(!state.canCraft)
        .accessibilityLabel("Frame Shape")
        .accessibilityValue(ratio?.spoken ?? "Off")
        .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
        .accessibilityShowsLargeContentViewer { Label(ratio?.label ?? "Frame Shape", systemImage: "aspectratio") }
        .accessibilityIdentifier("camera_ratio")
    }

    /// Up and down stop at both ends.
    private func step(_ by: Int) {
        let all = YapCameraAspectRatio.allCases
        guard state.canCraft, let ratio = state.shownCraft?.ratio, let index = all.firstIndex(of: ratio),
              all.indices.contains(index + by) else { return }
        actions.craft?.setRatio(all[index + by])
    }
}

/// The way to the film recipes. Its face is given whether one is on, and never which.
struct YapCameraFilmKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: (Bool) -> Face

    var body: some View {
        let isOn = state.shownCraft?.hasRecipe ?? false
        Button { actions.craft?.openRecipes() } label: { face(isOn) }
            .buttonStyle(YapDeckPressStyle())
            .disabled(!state.canCraft)
            .accessibilityLabel("Film Recipes")
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityShowsLargeContentViewer { Label("Film Recipes", systemImage: "film") }
            .accessibilityIdentifier("camera_film_recipes")
    }
}

// MARK: - Record

/// Begins a clip that runs with the hands off, and ends one that does.
struct YapCameraRecordKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: (Bool) -> Face

    var body: some View {
        let name = state.isRecording ? "Stop Recording" : "Record Clip"
        Button {
            if state.isRecording {
                actions.shutter(.began)
                actions.shutter(.ended)
            } else if !state.isPrivacyLocked {
                actions.recordHandsFree()
            }
        } label: {
            face(state.isRecording)
        }
        .buttonStyle(YapDeckPressStyle())
        // One begun by holding the shutter ends as the finger comes up.
        .disabled(!state.isOperable || state.isPrivacyLocked || (state.isRecording && !state.isHandsFree))
        .accessibilityLabel(name)
        .accessibilityHint(state.isRecording ? "" : "Records until it is pressed again")
        .accessibilityShowsLargeContentViewer { Label(name, systemImage: state.isRecording ? "stop.fill" : "record.circle") }
        .accessibilityIdentifier("camera_record_key")
    }
}

// MARK: - Flip and Import

struct YapCameraFlipKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: Face

    var body: some View {
        Button(action: actions.flip) { face }
            .buttonStyle(YapDeckPressStyle())
            .disabled(!state.isOperable || state.isRecording)
            .accessibilityLabel(state.isBackCamera ? "Switch to Front Camera" : "Switch to Back Camera")
            .accessibilityIdentifier("camera_flip_button")
    }
}

struct YapCameraImportKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: Face

    var body: some View {
        Button(action: actions.importPhotos) { face }
            .buttonStyle(YapDeckPressStyle())
            .disabled(!state.canImport || state.isRecording)
            // Its place stays: the housing is made for it.
            .opacity(state.hasLibrary ? 1 : 0)
            .allowsHitTesting(state.hasLibrary)
            .accessibilityHidden(!state.hasLibrary)
            .accessibilityLabel("Import Photos")
            .accessibilityHint("Adds photos from your library to Ambient")
            .accessibilityIdentifier("camera_import_photos")
    }
}

// MARK: - Zoom

/// Anything on a housing that a finger turns or slides to zoom: a ruler, a dial, a knob. It
/// clicks as a lens goes by, settles on one it is let go of near, and goes to one that is tapped.
struct YapCameraZoomControl<Face: View>: View {
    enum Motion {
        /// A finger along a line: this many points are the whole way from the first lens to the last.
        case ruler(length: CGFloat)
        /// The index goes round with the finger.
        case index(size: CGFloat)
        /// The disc goes round with the finger under an index that stands still.
        case disc(size: CGFloat)
    }

    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let motion: Motion
    /// The lenses are on this control only, so VoiceOver finds each of them here.
    var namesLenses = true
    /// The lens drawn where a finger came down, as an angle on `YapLensDial`.
    var touched: (CGPoint) -> Double? = { _ in nil }
    /// Drawn with the zoom at this angle on `YapLensDial`.
    @ViewBuilder var face: (Double) -> Face

    @State private var turnedTo: Double?
    @State private var drag: YapRotaryDrag?
    @State private var atStart = 0.0
    @State private var isDown = false
    @State private var hasTurned = false
    @State private var click = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        let dial = state.dial
        face(turnedTo ?? dial.angle(forRawZoom: state.rawZoom))
            .contentShape(Rectangle())
            .gesture(turning(dial))
            .allowsHitTesting(state.isOperable && !dial.isEmpty)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Lens")
            .accessibilityValue("\(state.zoomLabel), \(state.readout)")
            .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
            .accessibilityIdentifier("camera_lens_dial")
            .overlay {
                if namesLenses {
                    // Something to find and press for VoiceOver and a test. A touch goes through.
                    HStack(spacing: 0) {
                        ForEach(state.lenses) { option in
                            Color.clear
                                .allowsHitTesting(false)
                                .accessibilityElement()
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { select(option) }
                                .yapCameraLens(option, isActive: option.id == state.activeLensID, value: state.zoomLabel)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .opacity(state.isOperable ? 1 : 0.6)
            .onChange(of: state.lenses) { _, _ in turnedTo = nil }
    }

    private func turning(_ dial: YapLensDial) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if !isDown {
                    isDown = true
                    hasTurned = false
                    atStart = dial.angle(forRawZoom: state.rawZoom)
                    drag = YapRotaryDrag(startAngle: angle(of: value.startLocation))
                    click.prepare()
                }
                let turned = turn(value)
                guard hasTurned || abs(turned) > 3 else { return }
                hasTurned = true
                let previous = turnedTo ?? atStart
                let next = dial.clamped(atStart + turned)
                guard next != previous else { return }
                if dial.detent(from: previous, to: next) != nil {
                    if state.hapticsEnabled { click.impactOccurred() }
                    click.prepare()
                }
                turnedTo = next
                actions.zoom(dial.rawZoom(forAngle: next))
            }
            .onEnded { value in
                let settled = hasTurned ? turnedTo : touched(value.location)
                let reach = hasTurned ? YapLensDial.snapTolerance : YapLensDial.standardSpacing / 2
                if let settled, let stop = dial.stop(near: settled, tolerance: reach),
                   let option = state.lenses.first(where: { $0.id == stop.id }) {
                    if hasTurned { actions.selectLens(option) } else { select(option) }
                }
                isDown = false
                hasTurned = false
                drag = nil
                turnedTo = nil
            }
    }

    private func angle(of point: CGPoint) -> Double {
        switch motion {
        case .ruler: return 0
        case .index(let size), .disc(let size):
            return YapRotary.angle(x: point.x, y: point.y, centreX: Double(size) / 2, centreY: Double(size) / 2)
        }
    }

    /// How far the zoom has been turned since the finger came down, in degrees on the dial.
    private func turn(_ value: DragGesture.Value) -> Double {
        switch motion {
        case .ruler(let length):
            let range = state.dial.range
            return Double(value.translation.width / max(1, length)) * (range.upperBound - range.lowerBound)
        case .index, .disc:
            drag?.move(to: angle(of: value.location))
            let turned = drag?.turned ?? 0
            if case .disc = motion { return -turned }
            return turned
        }
    }

    private func select(_ option: YapCameraLensOption) {
        guard state.isOperable else { return }
        if state.hapticsEnabled { click.impactOccurred() }
        actions.selectLens(option)
    }

    private func step(_ by: Int) {
        guard let index = state.lenses.firstIndex(where: { $0.id == state.activeLensID }),
              state.lenses.indices.contains(index + by) else { return }
        select(state.lenses[index + by])
    }
}

/// The lenses as keys of their own, however a housing arranges them.
struct YapCameraLensKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let option: YapCameraLensOption
    /// Drawn with whether it is the one in use, and what it says: `1×`, `1.4×`, `2`.
    @ViewBuilder var face: (Bool, String) -> Face

    var body: some View {
        let isActive = option.id == state.activeLensID
        Button {
            if state.hapticsEnabled { YapHaptics.camera(state.feel.key) }
            actions.selectLens(option)
        } label: {
            face(isActive, isActive ? state.zoomLabel : option.label)
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(!state.isOperable)
        .yapCameraLens(option, isActive: isActive, value: state.zoomLabel)
        .accessibilityShowsLargeContentViewer { Label("\(option.label)×", systemImage: "camera.aperture") }
    }
}

/// A tick ruler with the zoom's red needle on it: long ticks where the lenses are.
struct YapCameraZoomRuler: View {
    let dial: YapLensDial
    let angle: Double
    var ink: Color = .white

    static let inset: CGFloat = 5

    /// Where on a ruler `width` wide an angle of the dial is.
    static func x(_ angle: Double, dial: YapLensDial, width: CGFloat) -> CGFloat {
        let range = dial.range
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return width / 2 }
        return inset + CGFloat((angle - range.lowerBound) / span) * (width - 2 * inset)
    }

    static func angle(x: CGFloat, dial: YapLensDial, width: CGFloat) -> Double {
        let range = dial.range
        guard width > 2 * inset else { return range.lowerBound }
        return range.lowerBound + Double((x - inset) / (width - 2 * inset)) * (range.upperBound - range.lowerBound)
    }

    var body: some View {
        Canvas { ctx, size in
            func tick(_ x: CGFloat, _ height: CGFloat, _ color: Color, _ width: CGFloat) {
                let rect = CGRect(x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(color))
            }
            let stops = dial.stops.map { Self.x($0.angle, dial: dial, width: size.width) }
            let needle = Self.x(angle, dial: dial, width: size.width)
            let count = 25
            for index in 0..<count {
                let x = Self.inset + CGFloat(index) / CGFloat(count - 1) * (size.width - 2 * Self.inset)
                // Room for the ticks that mean something.
                if (stops + [needle]).contains(where: { abs($0 - x) < 2.6 }) { continue }
                tick(x, size.height * 0.42, ink.opacity(0.34), 1.2)
            }
            for x in stops where abs(x - needle) >= 2.6 { tick(x, size.height * 0.7, ink.opacity(0.95), 1.8) }
            if !dial.isEmpty { tick(needle, size.height, YapCameraInk.needle, 2) }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Clip

/// How far the clip is along, out of the longest one there is: 0 to 1, and how many seconds are
/// left. Counted from when it began; as it is before one does when none is running.
struct YapCameraClipProgress<Content: View>: View {
    let state: YapCameraDeckState
    @ViewBuilder var content: (Double, String) -> Content

    var body: some View {
        if state.isRecording, let since = state.recordingStartedAt {
            TimelineView(.periodic(from: since, by: 0.5)) { context in
                let seconds = min(max(0, context.date.timeIntervalSince(since)), YapClipAudio.maximumSeconds)
                content(seconds / YapClipAudio.maximumSeconds, YapCameraReadout.clock(YapClipAudio.maximumSeconds - seconds))
            }
        } else {
            content(0, YapCameraReadout.clock(YapClipAudio.maximumSeconds))
        }
    }
}

/// The black capsule at the top while a clip is recording, for every housing without a clock of
/// its own: `● 0:14 · 1×`, and with the hands off, the zoom's rulers and a key that stops it.
///
/// It is on Close's row, as tall as Close is, and nowhere while nothing is recorded.
struct YapCameraIslandHUD: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    var body: some View {
        Group {
            if state.isHandsFree {
                ViewThatFits(in: .horizontal) {
                    handsFree(rulers: true)
                    handsFree(rulers: false)
                }
            } else {
                HStack(spacing: 10) {
                    clock
                    zoom
                }
                .padding(.horizontal, 18)
            }
        }
        .frame(height: YapCameraIsland.height)
        .background(Color.black, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
    }

    private func handsFree(rulers: Bool) -> some View {
        HStack(spacing: 14) {
            clock
            HStack(spacing: 8) {
                if rulers { ruler }
                zoom
                if rulers { ruler }
            }
            Button {
                actions.shutter(.began)
                actions.shutter(.ended)
            } label: {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(YapCameraInk.needle)
                    .frame(width: 12, height: 12)
                    .frame(width: 34, height: 34)
                    .background(YapCameraInk.needle.opacity(0.24), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(YapDeckPressStyle())
            .accessibilityLabel("Stop Recording")
            .accessibilityIdentifier("camera_hud_stop")
        }
        .padding(.leading, 18)
        .fixedSize()
    }

    private var clock: some View {
        YapCameraClipClock(since: state.recordingStartedAt) { clock in
            HStack(spacing: 7) {
                Circle().fill(YapCameraInk.needle).frame(width: 9, height: 9)
                    .shadow(color: YapCameraInk.needle.opacity(0.8), radius: 3)
                Text(clock)
                    .font(.system(size: 16, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
        }
        .fixedSize()
    }

    private var zoom: some View {
        Text(state.zoomLabel)
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.72))
            .fixedSize()
            .accessibilityHidden(true)
    }

    /// Runs past its needle as the camera zooms.
    private var ruler: some View {
        let turned = state.dial.angle(forRawZoom: state.rawZoom)
        return Canvas { ctx, size in
            let pitch: CGFloat = 5
            let offset = CGFloat(turned / 6).truncatingRemainder(dividingBy: 1) * pitch
            for index in -4...4 {
                let y = size.height / 2 + CGFloat(index) * pitch + offset
                let away = abs(y - size.height / 2) / (size.height / 2)
                guard away < 1, away > 0.12 else { continue }
                let rect = CGRect(x: size.width / 2 - 4, y: y - 0.6, width: 8, height: 1.2)
                ctx.fill(Path(rect), with: .color(.white.opacity(0.75 * (1 - away))))
            }
            ctx.fill(
                Path(CGRect(x: 0, y: size.height / 2 - 0.8, width: size.width, height: 1.6)),
                with: .color(YapCameraInk.needle))
        }
        .frame(width: 14, height: 36)
        .accessibilityHidden(true)
    }
}

// MARK: - Notice

/// Why there is no picture, and what to do about it: Privacy Lock, no leave to use the camera, a
/// camera that will not start. White on the viewfinder's black, and the same in Yap's own camera
/// and in the locked one.
struct YapCameraNotice: View {
    /// One thing to do about it.
    struct Action {
        let title: String
        let identifier: String
        var isDisabled = false
        let perform: () -> Void
    }

    let symbol: String
    let title: String
    let detail: String
    var primary: Action?
    var secondary: Action?
    var identifier = "camera_notice"

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(Color.white.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text(title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text(detail)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.82))
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 20)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            if primary != nil || secondary != nil {
                VStack(spacing: 10) {
                    if let primary { button(primary, isProminent: true) }
                    if let secondary { button(secondary, isProminent: false) }
                }
                .frame(maxWidth: 280)
                .padding(.top, 28)
            }
        }
        .frame(maxWidth: 340)
        .padding(.horizontal, 32)
    }

    private func button(_ action: Action, isProminent: Bool) -> some View {
        Button(action: action.perform) {
            Text(action.title)
                .font(.headline)
                .foregroundStyle(isProminent ? Color.black : Color.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(isProminent ? Color.white : Color.white.opacity(0.18), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(action.isDisabled)
        .accessibilityIdentifier(action.identifier)
    }
}

/// The camera is on its way, and has been for long enough to say so.
struct YapCameraWaiting: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text("Starting Camera…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("camera_starting")
    }
}
