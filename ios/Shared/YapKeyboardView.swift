import SwiftUI
import UIKit
import YapCore

// MARK: - State, Metrics & Palette

/// Geometry of the SwiftUI part of the keyboard: the bar, the voice deck and its drawers.
/// The letter keys are measured by `YapKeyLayoutEngine`, from the keyboard's own width.
public enum YapKeyboardMetrics {
    /// The voice-only keyboard's top bar: the status pill and the drawer toggles.
    public static let barHeight: CGFloat = 44
    public static let keyHeight: CGFloat = 43
    public static let rowGap: CGFloat = 11
    public static let keyGap: CGFloat = 6
    public static let topInset: CGFloat = 3
    /// Room for the window picker and five lines of Catch-Up, so a bullet is never cut
    /// through the middle.
    public static let drawerHeight: CGFloat = 128

    /// The voice-only keyboard: bar, dictation pad, one row of keys. As tall as the
    /// system keyboard, so switching to it with Globe does not move the text above.
    public static let voiceDeckHeight: CGFloat = 268
    /// The same in landscape on iPhone, without and with a drawer.
    public static let compactVoiceDeckHeight: CGFloat = 164
    public static let compactDrawerDeckHeight: CGFloat = 216
    /// Dictation deck with the Catch-Up or Snippets drawer open.
    public static let drawerDeckHeight: CGFloat = voiceDeckHeight + drawerHeight
    /// The width assumed for the letter keys before the keyboard has been laid out once.
    public static let assumedWidth: CGFloat = 390

    /// Height the keyboard asks the system for. `compact` is landscape on iPhone.
    ///
    /// - Parameter width: the keyboard's own width. The letter keys' height follows the
    ///   layout engine's measurements for it: bar, four rows and the reserves round them.
    /// - Parameters:
    ///   - keyboardType: a keypad has none of the user's rows over it.
    ///   - options: the rows, the taller keys and the rest of what the Studio changed.
    ///   - isReed: the letters are folded into one row.
    public static func height(
        isQwerty: Bool,
        drawerOpen: Bool,
        compact: Bool = false,
        width: CGFloat = 0,
        keyboardType: YapKeyboardType = .default,
        options: YapKeyLayoutOptions = .default,
        isReed: Bool = false
    ) -> CGFloat {
        if isQwerty {
            if isReed { return YapReedLayoutEngine.preferredHeight(isLandscape: compact) }
            return YapKeyLayoutEngine.preferredHeight(
                availableWidth: width > 0 ? width : assumedWidth, isCompactLandscape: compact,
                keyboardType: keyboardType, options: options
            )
        }
        if compact {
            return drawerOpen ? compactDrawerDeckHeight : compactVoiceDeckHeight
        }
        return drawerOpen ? drawerDeckHeight : voiceDeckHeight
    }
}

/// One keycap's own colors on the voice-only keyboard, where a theme sets a key apart.
public struct YapKeycapTone: Equatable {
    public var fill: Color
    public var pressedFill: Color
    public var label: Color
    /// A word on the cap, such as "space": quieter than the symbol where that still reads.
    public var caption: Color
    /// A line round the cap, on a key the user styled as an outline, and its width.
    public var stroke: Color?
    public var strokeWidth: CGFloat = 0

    /// One of the function keys in a cap of its own.
    public init(_ cap: YapResolvedKeycap, increaseContrast: Bool) {
        self.init(
            YapKeycapFinish(fill: cap.fill, pressedFill: cap.pressedFill, legend: cap.legend),
            increaseContrast: increaseContrast
        )
        stroke = cap.stroke.map { Color(uiColor: UIColor($0)) }
        strokeWidth = CGFloat(cap.strokeWidth)
    }

    /// - Parameter increaseContrast: the legend is black or white, whichever is further
    ///   from the cap, and the caption is as strong as the legend.
    public init(_ finish: YapKeycapFinish, increaseContrast: Bool = false) {
        fill = Color(uiColor: UIColor(finish.fill))
        pressedFill = Color(uiColor: UIColor(finish.pressedFill))
        label = Color(uiColor: UIColor(finish.legend(increaseContrast: increaseContrast)))
        caption = Color(uiColor: UIColor(finish.caption(increaseContrast: increaseContrast)))
    }
}

/// Keycap colors. On iOS 26 and later the system keyboard draws every key in one flat
/// color with no drop shadow; earlier systems use lighter character keys, darker
/// function keys and a 1 px bottom shadow. Both are reproduced here.
public struct YapKeyboardPalette {
    public var key: Color
    public var keyPressed: Color
    public var functionKey: Color
    public var functionKeyPressed: Color
    public var keyShadow: Color
    public var backdrop: Color
    /// Text and icons drawn straight on the keyboard's backdrop: the bar, the drawers.
    public var label: Color
    public var secondaryLabel: Color
    /// What is printed on a key: the same as `label` on the system's own look, and the
    /// theme's legend color on a themed one, whose keys and tray may be far apart.
    public var keyLabel: Color
    public var keySecondaryLabel: Color
    public var functionKeyLabel: Color
    /// Space, Delete and Return where a theme gives them a cap of their own: Analog
    /// Orange's vermilion Space and Delete, Porcelain's cobalt Return. Nil for a key that
    /// is a plain letter or function cap, which is every one of them on System Glass.
    public var spaceTone: YapKeycapTone? = nil
    public var deleteTone: YapKeycapTone? = nil
    public var returnTone: YapKeycapTone? = nil
    /// The microphone at rest, where the theme or the user set it apart. Live, it is Yap's
    /// orange whatever this says.
    public var micTone: YapKeycapTone? = nil
    public var divider: Color
    /// A QuickType candidate. A step quieter than a key's label, as the system's are.
    public var candidateLabel: Color
    /// The QuickType candidate that Space or punctuation will put in: a neutral capsule
    /// with the label color on it, the way the system keyboard marks its own on iOS 27.
    public var activeCandidateFill: Color
    public var activeCandidateLabel: Color
    public var cornerRadius: CGFloat
    public var showsBarHairline: Bool

    private static func gray(_ value: Double) -> Color {
        Color(red: value / 255, green: value / 255, blue: value / 255)
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(red: r / 255, green: g / 255, blue: b / 255)
    }

    // Built once for each look: this is asked for on every pass of the bar.
    private static let cachedLight: YapKeyboardPalette = build(dark: false, translucent: false)
    private static let cachedDark: YapKeyboardPalette = build(dark: true, translucent: false)
    private static let cachedLightTranslucent: YapKeyboardPalette = build(dark: false, translucent: true)
    private static let cachedDarkTranslucent: YapKeyboardPalette = build(dark: true, translucent: true)

    /// - Parameter translucent: the keyboard sits on the system's keyboard glass, in the
    ///   extension, and the user has asked for neither less transparency nor more
    ///   contrast. Keys and the candidate capsule are then let through as the system's
    ///   own are (`YapKeyboardSurfacePalette.GlassKeyFill`); otherwise they are solid.
    public static func resolve(_ scheme: ColorScheme, translucent: Bool = false) -> YapKeyboardPalette {
        if scheme == .dark {
            return translucent ? cachedDarkTranslucent : cachedDark
        }
        return translucent ? cachedLightTranslucent : cachedLight
    }

    private static func build(dark: Bool, translucent: Bool) -> YapKeyboardPalette {
        // Fixed values for the scheme asked for, not the one the device happens to be in:
        // a field that asks for a dark keyboard in a light app still gets the dark bar.
        let candidateLabel = Color(uiColor: YapKeyboardSurfacePalette.quickTypeLabel(isDark: dark))
        let activeCandidateLabel = Color(uiColor: YapKeyboardSurfacePalette.quickTypeActiveLabel(isDark: dark))
        if #available(iOS 26.0, *) {
            let activeCandidateFill = Color(uiColor: YapKeyboardSurfacePalette.quickTypeActiveFill(
                isDark: dark, translucent: translucent
            ))
            let glass = YapKeyboardSurfacePalette.GlassKeyFill.self
            let key: Color
            let keyPressed: Color
            if translucent {
                key = Color(uiColor: dark ? glass.dark : glass.light)
                keyPressed = Color(uiColor: dark ? glass.darkPressed : glass.lightPressed)
            } else {
                key = dark ? gray(0x44) : .white
                keyPressed = dark ? gray(0x62) : rgb(0xCD, 0xCF, 0xD6)
            }
            return YapKeyboardPalette(
                key: key,
                keyPressed: keyPressed,
                functionKey: key,
                functionKeyPressed: keyPressed,
                keyShadow: .clear,
                backdrop: dark ? gray(0x20) : rgb(0xE2, 0xE3, 0xE8),
                label: dark ? .white : .black,
                secondaryLabel: dark ? Color.white.opacity(0.6) : Color.black.opacity(0.62),
                keyLabel: dark ? .white : .black,
                keySecondaryLabel: dark ? Color.white.opacity(0.6) : Color.black.opacity(0.62),
                functionKeyLabel: dark ? .white : .black,
                divider: dark ? Color.white.opacity(0.14) : Color.black.opacity(0.14),
                candidateLabel: candidateLabel,
                activeCandidateFill: activeCandidateFill,
                activeCandidateLabel: activeCandidateLabel,
                cornerRadius: YapKeyboardSurfacePalette.glassEraKeycapCornerRadius,
                showsBarHairline: false
            )
        }
        let activeCandidateFill = Color(uiColor: YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: dark))
        return YapKeyboardPalette(
            key: dark ? rgb(0x5A, 0x5A, 0x5E) : .white,
            keyPressed: dark ? rgb(0x3A, 0x3A, 0x3C) : rgb(0xAE, 0xB3, 0xBE),
            functionKey: dark ? rgb(0x3A, 0x3A, 0x3C) : rgb(0xAE, 0xB3, 0xBE),
            functionKeyPressed: dark ? rgb(0x5A, 0x5A, 0x5E) : .white,
            keyShadow: Color.black.opacity(0.28),
            backdrop: dark ? rgb(0x1C, 0x1C, 0x1E) : Color(uiColor: .systemGray5),
            label: dark ? .white : .black,
            secondaryLabel: dark ? Color.white.opacity(0.6) : Color.black.opacity(0.6),
            keyLabel: dark ? .white : .black,
            keySecondaryLabel: dark ? Color.white.opacity(0.6) : Color.black.opacity(0.6),
            functionKeyLabel: dark ? .white : .black,
            divider: dark ? Color.white.opacity(0.16) : Color.black.opacity(0.16),
            candidateLabel: candidateLabel,
            activeCandidateFill: activeCandidateFill,
            activeCandidateLabel: activeCandidateLabel,
            cornerRadius: 5,
            showsBarHairline: true
        )
    }

    /// The bar and the voice keyboard in a theme's colors: its tray behind them, its
    /// letter cap for the keys and the pad, its modifier cap for Delete and Return, and
    /// its ink for everything written on the tray. The glass themes are the system's own look.
    ///
    /// No opacity here is a fixed one. A theme says how quiet its secondary text may be,
    /// and each color comes back as quiet as that or as strong as it takes to read on
    /// what is behind it: 4.5 to 1 for words, whatever the tray and the cap. With
    /// Increase Contrast on, everything written is black or white at full strength.
    ///
    /// - Parameter translucent: System Glass sits on the system's keyboard glass, and its
    ///   keys are let through as the system's own are. A theme of Yap's own paints its
    ///   tray and its caps, and is never let through.
    public static func resolve(
        _ variant: YapKeyboardThemeVariant, increaseContrast: Bool = false, translucent: Bool = false
    ) -> YapKeyboardPalette {
        guard !variant.themeID.isGlass, let tray = variant.tray else {
            return resolve(variant.isDark ? .dark : .light, translucent: translucent && !increaseContrast)
        }
        func color(_ themeColor: YapThemeColor) -> Color {
            Color(uiColor: UIColor(themeColor))
        }
        // The caps as the letter keyboard draws them: a theme may move them further from
        // their ink with Increase Contrast on.
        func cap(_ role: YapKeycapRoleStyle) -> YapKeycapFinish {
            variant.finish(role, increaseContrast: increaseContrast)
        }
        let alpha = cap(.alpha)
        let modifier = cap(.modifier)
        let keyInk = color(alpha.legend(increaseContrast: increaseContrast))
        return YapKeyboardPalette(
            key: color(alpha.fill),
            keyPressed: color(alpha.pressedFill),
            functionKey: color(modifier.fill),
            functionKeyPressed: color(modifier.pressedFill),
            keyShadow: Color.black.opacity(variant.trayIsDark ? 0.5 : 0.18),
            backdrop: color(tray),
            label: color(variant.trayLabel(increaseContrast: increaseContrast)),
            secondaryLabel: color(variant.traySecondaryLabel(increaseContrast: increaseContrast)),
            keyLabel: keyInk,
            keySecondaryLabel: color(alpha.caption(increaseContrast: increaseContrast)),
            functionKeyLabel: color(modifier.legend(increaseContrast: increaseContrast)),
            spaceTone: variant.space == variant.alpha
                ? nil : YapKeycapTone(cap(.space), increaseContrast: increaseContrast),
            deleteTone: variant.delete == variant.modifier
                ? nil : YapKeycapTone(cap(.delete), increaseContrast: increaseContrast),
            returnTone: variant.accentsPlainReturn
                ? YapKeycapTone(cap(.action), increaseContrast: increaseContrast) : nil,
            divider: color(variant.trayDivider(increaseContrast: increaseContrast)),
            candidateLabel: color(variant.candidateLabel(increaseContrast: increaseContrast)),
            activeCandidateFill: color(alpha.fill),
            activeCandidateLabel: keyInk,
            cornerRadius: CGFloat(variant.cornerRadius),
            showsBarHairline: false
        )
    }
}

extension YapKeyboardPalette {
    /// Puts the Studio's choices for single keys on the bar and the voice keyboard, as the
    /// letter deck has them: the same colors, from the same place.
    mutating func dress(in craft: YapKeycapCraftConfig, on variant: YapKeyboardThemeVariant, increaseContrast: Bool) {
        // The glass themes take their caps from the system, so an accent goes on them here.
        let accents = craft.accents
        if accents.space != nil { spaceTone = YapKeycapTone(variant.space, increaseContrast: increaseContrast) }
        if accents.delete != nil { deleteTone = YapKeycapTone(variant.delete, increaseContrast: increaseContrast) }
        if accents.action != nil { returnTone = YapKeycapTone(variant.action, increaseContrast: increaseContrast) }
        func tone(_ key: YapFunctionKey) -> YapKeycapTone? {
            variant.keycap(key, style: craft.functionKeys[key], increaseContrast: increaseContrast)
                .map { YapKeycapTone($0, increaseContrast: increaseContrast) }
        }
        if let space = tone(.space) { spaceTone = space }
        if let delete = tone(.delete) { deleteTone = delete }
        if let action = tone(.returnKey) { returnTone = action }
        micTone = tone(.mic)
        if let radius = craft.seams.cornerRadius { cornerRadius = CGFloat(radius) }
    }
}

public struct YapKeyboardActions {
    /// Quick tap on the voice key: start or finish hands-free listening.
    public var onVoiceTap: () -> Void
    /// The voice key has been held past `YapBridgeTiming.holdThreshold`.
    public var onVoiceHoldBegan: () -> Void
    public var onVoiceHoldEnded: () -> Void
    /// Cancel in the bar while listening: stop and throw the audio away.
    public var onVoiceCancel: () -> Void
    public var onInsertText: (String) -> Void
    public var onDeleteBackward: () -> Void
    public var onDeleteWord: () -> Void
    public var onNewLine: () -> Void
    public var onUndo: () -> Void
    /// Copy the last dictation to the clipboard.
    public var onCopyLast: () -> Void
    /// Insert the last dictation again at the cursor.
    public var onInsertLastAgain: () -> Void
    /// "Dictation ready": put the waiting text in at the cursor, or drop it.
    public var onInsertPending: () -> Void
    public var onDiscardPending: () -> Void
    /// The Catch-Up window was switched in the drawer; it is remembered everywhere.
    public var onCatchUpWindowChange: ((YapCatchUpWindow) -> Void)?
    /// The Catch-Up drawer was opened: the host reads the transcript now, if it has not.
    public var onCatchUpOpen: (() -> Void)?
    /// A quick punctuation key on the voice-only keyboard: `,` `.` or `?`. The host puts
    /// it against the word before it (`YapQuickPunctuation`). Without this it is typed as
    /// any other text.
    public var onInsertPunctuation: ((String) -> Void)?
    public var onNextKeyboard: (() -> Void)?
    /// Called when the deck changes size, so a keyboard extension can update its height constraint.
    public var onLayoutChange: ((_ isQwerty: Bool, _ drawerOpen: Bool) -> Void)?
    /// The lip-reading tile in the drawers: the host opens it in Yap. `nil` hides the tile.
    public var onLipRead: (() -> Void)?
    /// Opens Yap's iOS Stickers importer so the user can bring in stickers saved in Apple's iOS keyboard.
    public var onImportStickers: (() -> Void)?
    /// The microphone on the note card: speaks into that note, or finishes it. `nil` hides it.
    public var onDictateNote: ((UUID) -> Void)?
    /// What the bar does with Scratchpad drafts, and with a dictation that was cancelled. `nil` where
    /// there are none, as in the sandbox.
    public var drafts: YapKeyboardDraftActions?

    public init(
        onVoiceTap: @escaping () -> Void,
        onVoiceHoldBegan: @escaping () -> Void,
        onVoiceHoldEnded: @escaping () -> Void,
        onVoiceCancel: @escaping () -> Void,
        onInsertText: @escaping (String) -> Void,
        onDeleteBackward: @escaping () -> Void,
        onDeleteWord: @escaping () -> Void,
        onNewLine: @escaping () -> Void,
        onUndo: @escaping () -> Void,
        onCopyLast: @escaping () -> Void,
        onInsertLastAgain: @escaping () -> Void,
        onInsertPending: @escaping () -> Void = {},
        onDiscardPending: @escaping () -> Void = {},
        onCatchUpWindowChange: ((YapCatchUpWindow) -> Void)? = nil,
        onCatchUpOpen: (() -> Void)? = nil,
        onInsertPunctuation: ((String) -> Void)? = nil,
        onNextKeyboard: (() -> Void)? = nil,
        onLayoutChange: ((_ isQwerty: Bool, _ drawerOpen: Bool) -> Void)? = nil,
        onLipRead: (() -> Void)? = nil,
        onImportStickers: (() -> Void)? = nil,
        onDictateNote: ((UUID) -> Void)? = nil,
        drafts: YapKeyboardDraftActions? = nil
    ) {
        self.drafts = drafts
        self.onDictateNote = onDictateNote
        self.onImportStickers = onImportStickers
        self.onVoiceTap = onVoiceTap
        self.onVoiceHoldBegan = onVoiceHoldBegan
        self.onVoiceHoldEnded = onVoiceHoldEnded
        self.onVoiceCancel = onVoiceCancel
        self.onInsertText = onInsertText
        self.onDeleteBackward = onDeleteBackward
        self.onDeleteWord = onDeleteWord
        self.onNewLine = onNewLine
        self.onUndo = onUndo
        self.onCopyLast = onCopyLast
        self.onInsertLastAgain = onInsertLastAgain
        self.onInsertPending = onInsertPending
        self.onDiscardPending = onDiscardPending
        self.onCatchUpWindowChange = onCatchUpWindowChange
        self.onCatchUpOpen = onCatchUpOpen
        self.onInsertPunctuation = onInsertPunctuation
        self.onNextKeyboard = onNextKeyboard
        self.onLayoutChange = onLayoutChange
        self.onLipRead = onLipRead
    }
}

/// The host decides about every one of them anew, by Privacy Lock and by the field.
public struct YapKeyboardDraftActions {
    /// The dictation being taken goes into a new draft from here on, and the pad shows it.
    public var onTalkInto: () -> Void
    /// The microphone was held and slid up: into a draft, and done.
    public var onHoldInto: () -> Void
    /// The dictation being taken goes on in Yap, or the one that waits on the bar opens there.
    public var onContinueInYap: () -> Void
    /// Brings a cancelled dictation back.
    public var onUndoCancel: () -> Void
    public var onBar: (YapDraftBar.Action) -> Void
    /// Types the draft that is open on the pad.
    public var onPaste: (_ id: UUID, _ text: String, _ state: YapNoteDraft.State) -> Void
    public var onCopy: (_ text: String) -> Void
    /// Takes the dictation that just went in out of the field again, and keeps it as a draft.
    public var onLift: () -> Void

    public init(
        onTalkInto: @escaping () -> Void, onHoldInto: @escaping () -> Void, onContinueInYap: @escaping () -> Void,
        onUndoCancel: @escaping () -> Void, onBar: @escaping (YapDraftBar.Action) -> Void,
        onPaste: @escaping (UUID, String, YapNoteDraft.State) -> Void, onCopy: @escaping (String) -> Void,
        onLift: @escaping () -> Void
    ) {
        self.onTalkInto = onTalkInto
        self.onHoldInto = onHoldInto
        self.onContinueInYap = onContinueInYap
        self.onUndoCancel = onUndoCancel
        self.onBar = onBar
        self.onPaste = onPaste
        self.onCopy = onCopy
        self.onLift = onLift
    }
}

/// What the bar needs to know of a dictation beside its phase and its words.
public struct YapKeyboardDictationState: Equatable {
    public var destination: YapDictationBar.Destination
    public var takesSoFar: Int
    /// One was cancelled a moment ago.
    public var canUndoCancel: Bool
    public var draftBar: YapDraftBar?

    public init(
        destination: YapDictationBar.Destination = .field, takesSoFar: Int = YapDictationBar.coachedTakes,
        canUndoCancel: Bool = false, draftBar: YapDraftBar? = nil
    ) {
        self.destination = destination
        self.takesSoFar = takesSoFar
        self.canUndoCancel = canUndoCancel
        self.draftBar = draftBar
    }
}

// MARK: - Keycaps

/// A keycap that fills its cell. The cell includes half of the gap to each neighbour,
/// so there is no dead space between keys, as on the system keyboard.
private struct YapKeyStyle: ButtonStyle {
    let palette: YapKeyboardPalette
    var isFunction: Bool = false
    var insets: EdgeInsets = EdgeInsets(
        top: YapKeyboardMetrics.rowGap / 2,
        leading: YapKeyboardMetrics.keyGap / 2,
        bottom: YapKeyboardMetrics.rowGap / 2,
        trailing: YapKeyboardMetrics.keyGap / 2
    )

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFunction ? palette.functionKeyLabel : palette.keyLabel)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(YapKeycapShape(palette: palette, isFunction: isFunction, isPressed: configuration.isPressed))
            .padding(insets)
            .contentShape(Rectangle())
    }
}

struct YapKeycapShape: View {
    let palette: YapKeyboardPalette
    var isFunction: Bool = false
    var isPressed: Bool = false
    var cornerRadius: CGFloat? = nil
    /// A cap of the key's own, in place of the letter or function one.
    var tone: YapKeycapTone? = nil

    private var fill: Color {
        if let tone {
            return isPressed ? tone.pressedFill : tone.fill
        }
        if isFunction {
            return isPressed ? palette.functionKeyPressed : palette.functionKey
        }
        return isPressed ? palette.keyPressed : palette.key
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? palette.cornerRadius, style: .continuous)
        shape
            .fill(fill)
            .overlay {
                if let stroke = tone?.stroke { shape.strokeBorder(stroke, lineWidth: tone?.strokeWidth ?? 1) }
            }
            .shadow(color: palette.keyShadow, radius: 0, x: 0, y: 1)
    }
}

/// A key that fires once on touch-down and then repeats while held, like the system Delete
/// key. Held long enough it speeds up into `acceleratedAction`, the way holding Delete on
/// the system keyboard goes from letters to whole words.
struct YapRepeatingKey<Label: View>: View {
    /// Single repeats before the key speeds up: about a second and a half of holding.
    private static var repeatsBeforeAccelerating: Int { 12 }

    let palette: YapKeyboardPalette
    var isFunction: Bool = true
    var tone: YapKeycapTone? = nil
    var drawsKeycap: Bool = true
    var insets: EdgeInsets
    let action: () -> Void
    var acceleratedAction: (() -> Void)? = nil
    /// Felt on the first press and on each whole-word delete.
    var haptic: () -> Void = {}
    @ViewBuilder var label: () -> Label

    @GestureState private var isDown = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        label()
            .foregroundStyle(
                drawsKeycap
                    ? (tone?.label ?? (isFunction ? palette.functionKeyLabel : palette.keyLabel))
                    : (isDown ? palette.label : palette.secondaryLabel)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if drawsKeycap {
                    YapKeycapShape(palette: palette, isFunction: isFunction, isPressed: isDown, tone: tone)
                } else if isDown {
                    Circle()
                        .fill(palette.activeCandidateFill)
                        .frame(width: 30, height: 30)
                }
            }
            .padding(insets)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDown) { _, state, _ in state = true }
            )
            .onChange(of: isDown) { _, down in
                repeatTask?.cancel()
                repeatTask = nil
                guard down else { return }
                haptic()
                action()
                repeatTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(420))
                    var repeats = 0
                    while !Task.isCancelled {
                        if let acceleratedAction, repeats >= Self.repeatsBeforeAccelerating {
                            haptic()
                            acceleratedAction()
                            try? await Task.sleep(for: .milliseconds(190))
                        } else {
                            action()
                            repeats += 1
                            try? await Task.sleep(for: .milliseconds(85))
                        }
                    }
                }
            }
            .onDisappear {
                repeatTask?.cancel()
                repeatTask = nil
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// A key that is felt and heard the moment a finger lands and acts when it lifts, like a
/// key on the system keyboard. A finger that slides well off the key before lifting types
/// nothing.
private struct YapMomentaryKey<Label: View>: View {
    let palette: YapKeyboardPalette
    var isFunction: Bool = false
    var tone: YapKeycapTone? = nil
    var insets: EdgeInsets
    /// Touch-down: the click and the haptic.
    var onDown: () -> Void = {}
    let action: () -> Void
    @ViewBuilder var label: () -> Label

    @State private var isDown = false
    @State private var isInside = true
    @State private var size: CGSize = .zero

    /// How far outside its cell a finger may drift and still press the key.
    private static var slop: CGFloat { 14 }

    var body: some View {
        label()
            .foregroundStyle(tone?.label ?? (isFunction ? palette.functionKeyLabel : palette.keyLabel))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(YapKeycapShape(palette: palette, isFunction: isFunction, isPressed: isDown && isInside, tone: tone))
            .padding(insets)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDown {
                            isDown = true
                            isInside = true
                            onDown()
                        }
                        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -Self.slop, dy: -Self.slop)
                        let inside = size == .zero || bounds.contains(value.location)
                        if inside != isInside { isInside = inside }
                    }
                    .onEnded { _ in
                        let commits = isDown && isInside
                        isDown = false
                        isInside = true
                        if commits { action() }
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// The main guess on the bar, letter by letter: `YapMorphingWordView`.
private struct YapMorphingWord: UIViewRepresentable {
    let text: String
    let confidence: YapGuessConfidence
    let color: Color
    let pointSize: CGFloat
    let reduceMotion: Bool

    func makeUIView(context: Context) -> YapMorphingWordView { YapMorphingWordView() }

    func updateUIView(_ view: YapMorphingWordView, context: Context) {
        view.show(text, confidence: confidence, color: UIColor(color), pointSize: pointSize, reduceMotion: reduceMotion)
    }
}

/// The dot that says the microphone is open: Yap's orange, breathing. Still, with Reduce
/// Motion on.
private struct YapLiveDot: View {
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDim = false

    var body: some View {
        Circle()
            .fill(YapTheme.accent)
            .frame(width: size, height: size)
            .overlay {
                Circle()
                    .stroke(YapTheme.accent.opacity(0.35), lineWidth: 2)
                    .scaleEffect(isDim ? 1.9 : 1)
                    .opacity(isDim ? 0 : 1)
            }
            .opacity(isDim ? 0.55 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    isDim = true
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Keyboard

/// The SwiftUI part of Yap's keyboard. Shared by the real `YapKeyboard` extension (clear
/// background, so the system's keyboard material shows through) and the in-app sandbox
/// (which paints the system backdrop color itself).
///
/// It is one of two keyboards, and which one is a setting (Settings → Keyboard), never a
/// key: neither has a control that switches to the other.
///
///   Voice-Only, the default      a status pill and the Catch-Up and Snippets toggles,
///                                the dictation pad, and one row of keys: Globe, `,` `.`
///                                `?`, Space, Delete and Return
///   Native Keyboard (Beta)       the accessory bar over the letter keys. The letters are
///                                not here: they are one UIKit touch surface,
///                                `YapKeyDeckSurfaceView`, laid over the space this view
///                                leaves under the bar by `YapKeyboardSurfaceController`.
///                                The microphone is at the end of the bar in every field:
///                                hold it to talk, tap it for hands-free. The letters stay
///                                on screen throughout, and the rest of the bar becomes the
///                                recording strip meanwhile.
///
/// On both, the small key at the start of the bar opens a drawer in the keys' place: emoji,
/// kaomoji, the clipboard, notes or stickers (`YapKeyboardDrawerPanel`).
///
/// The two share a `YapKeyboardTypingSession`: this view shows its QuickType slots.
public struct YapKeyboardView: View {
    private enum Drawer: Equatable {
        case catchUp
        case snippets
    }

    public var phase: YapKeyboardVoicePhase
    /// Words recognized so far in the current dictation.
    public var liveText: String
    public var audioLevel: Double
    /// Short transient status for the bar, for example "Inserted" or "Didn't catch that".
    public var note: String?
    /// A dictation was just inserted: the bar offers Undo, Copy and Insert Again for it.
    public var showsResultActions: Bool
    /// A finished dictation is waiting because the cursor may not be where it was asked
    /// for: the bar asks, with Insert and Discard, instead of inserting it blindly.
    public var hasPendingResult: Bool
    public var needsInputModeSwitchKey: Bool
    public var canUndo: Bool
    /// The last dictation went in without being asked for here (from the hardware button
    /// shortcut, or on the way back from Yap): Undo leads the bar until it is used or
    /// something is typed.
    public var offersUndoFirst: Bool
    public var snippets: [YapSnippet]
    public var turns: [YapTranscriptTurn]
    public var privacyLockEnabled: Bool
    /// The Catch-Up window chosen last, in Yap or in this drawer.
    public var defaultCatchUpWindow: YapCatchUpWindow
    public var dictation: YapKeyboardDictationState
    /// `true` in the in-app sandbox; the extension leaves it `false` for a clear background.
    public var paintsBackdrop: Bool
    /// Landscape on iPhone: shorter rows.
    public var isCompact: Bool
    public var actions: YapKeyboardActions

    /// The typing the letter keys do, and the QuickType bar that goes with it.
    @ObservedObject private var typing: YapKeyboardTypingSession
    /// Emoji, kaomoji, the clipboard, notes and stickers: the drawers that take the keys' place.
    @ObservedObject private var drawers: YapKeyboardDrawerModel
    @ObservedObject private var macDraft: YapContinueFromMacModel
    /// What was copied, or was sent here from Yap.
    @ObservedObject private var incoming: YapIncomingChipModel
    /// What the Customization Studio puts on the bar.
    @ObservedObject private var studio: YapKeyboardStudio
    /// What Silent & Fast Typing puts on the bar and over the keys.
    @ObservedObject private var silent: YapSilentTypingCoordinator
    /// What to say next, right after a message was sent.
    @ObservedObject private var followUps: YapFollowUpModel

    @Environment(\.colorScheme) private var colorScheme
    /// Increase Contrast, in Settings → Accessibility → Display & Text Size.
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var drawer: Drawer? = nil
    @State private var selectedWindow: YapCatchUpWindow
    @State private var isHolding = false
    /// The finger on the bar's microphone has slid well off it: lifting is no tap.
    @State private var hasLeftMic = false
    /// The finger holding the microphone was flicked to the left: lifting throws away what was
    /// said. Sliding back takes that back.
    @State private var throwsAway = false
    /// The same upwards: lifting puts what was said in a draft.
    @State private var isBoundForDraft = false
    @State private var holdTask: Task<Void, Never>?
    @GestureState private var isVoiceDown = false

    private let recapEngine: YapQuickRecapEngine

    public init(
        phase: YapKeyboardVoicePhase,
        liveText: String = "",
        audioLevel: Double = 0,
        note: String? = nil,
        showsResultActions: Bool = false,
        hasPendingResult: Bool = false,
        needsInputModeSwitchKey: Bool,
        canUndo: Bool,
        offersUndoFirst: Bool = false,
        snippets: [YapSnippet],
        turns: [YapTranscriptTurn],
        privacyLockEnabled: Bool,
        defaultCatchUpWindow: YapCatchUpWindow = .tenMinutes,
        dictation: YapKeyboardDictationState = .init(),
        paintsBackdrop: Bool = false,
        isCompact: Bool = false,
        visualMoments: (@Sendable () -> [YapVisualMoment])? = nil,
        typing: YapKeyboardTypingSession,
        actions: YapKeyboardActions
    ) {
        self.phase = phase
        self.liveText = liveText
        self.audioLevel = audioLevel
        self.note = note
        self.showsResultActions = showsResultActions
        self.hasPendingResult = hasPendingResult
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.canUndo = canUndo
        self.offersUndoFirst = offersUndoFirst
        self.snippets = snippets.contains(where: \.isDeleted) ? snippets.filter { !$0.isDeleted } : snippets
        self.turns = turns
        self.privacyLockEnabled = privacyLockEnabled
        self.defaultCatchUpWindow = defaultCatchUpWindow
        self.dictation = dictation
        self.paintsBackdrop = paintsBackdrop
        self.isCompact = isCompact
        self.recapEngine = YapQuickRecapEngine(
            visualMomentSource: visualMoments ?? { YapSharedStore.shared.loadVisualMoments() }
        )
        self.typing = typing
        self.drawers = typing.drawers
        self.macDraft = typing.macDraft
        self.incoming = typing.incoming
        self.studio = typing.studio
        self.silent = typing.silent
        self.followUps = typing.followUps
        self.actions = actions
        self._selectedWindow = State(initialValue: defaultCatchUpWindow)
    }

    /// Native Keyboard: the letter keys are up.
    private var isQwerty: Bool {
        typing.isDeckActive
    }

    /// Light or dark as the field asked. Its `keyboardAppearance` wins; the app's own
    /// color scheme only decides when the field says `.default`.
    ///
    /// A theme held to Light or Dark in Settings overrules both, and a theme whose tray is
    /// dark in its Light (Analog Orange's black chassis) has its bar drawn for a dark one.
    private var resolvedScheme: ColorScheme {
        if isSafelit { return .dark }
        return themeVariant.trayIsDark ? .dark : .light
    }

    /// The theme chosen in Settings → Keyboard → Theme, in the Light or Dark it is in now.
    private var themeVariant: YapKeyboardThemeVariant {
        let variant = typing.settings.themeVariant(field: typing.field.appearance, fallbackIsDark: colorScheme == .dark)
        let craft = customization.craft
        // The theme is what it says for as long as the Studio has no colorway of its own.
        return craft == .default ? variant : craft.variant(theme: typing.settings.themeID, isDark: variant.isDark)
    }

    private var customization: YapKeyboardCustomization { typing.settings.customization }
    private var isSafelit: Bool { studio.profile?.isSafelit ?? false }

    /// System Glass in the extension, on the system's own keyboard glass, for a user who
    /// has asked for neither less transparency nor more contrast. Not while the theme is
    /// held to the appearance the glass is not in: the keyboard then paints a backdrop of
    /// its own behind the keys (`YapKeyboardSurfacePalette.tray`), as the letter deck
    /// does, and white let through at 16% is no dark key on a light one.
    private var sitsOnSystemGlass: Bool {
        !paintsBackdrop && !asksForSolid && !isSafelit && themeVariant.isDark == glassIsDark
    }

    /// The system's glass behind the keyboard is dark, whatever the theme is held to.
    private var glassIsDark: Bool {
        typing.field.appearance.isDark(fallbackIsDark: colorScheme == .dark)
    }

    private var asksForSolid: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    /// In the extension the keyboard sits on the system's glass and its keys let it
    /// through, as the letter keys do. The sandbox paints its own backdrop and keeps them
    /// solid, and so does anyone who has asked for less transparency or more contrast. A
    /// theme of Yap's own brings its tray and its caps, and is never let through.
    private var palette: YapKeyboardPalette {
        // The safelight is a dark keyboard, whatever the theme is in: black ink has no red.
        if isSafelit { return YapKeyboardPalette.resolve(.dark).safelit }
        let variant = themeVariant
        var palette = YapKeyboardPalette.resolve(
            // What is written on the bar is measured on what is seen behind it.
            variant.seated(
                hostIsDark: glassIsDark, solid: asksForSolid, blendsWithDock: typing.settings.blendWithBottomDock
            ),
            increaseContrast: colorSchemeContrast == .increased,
            translucent: sitsOnSystemGlass
        )
        palette.dress(in: customization.craft, on: variant, increaseContrast: colorSchemeContrast == .increased)
        return palette
    }

    /// Under the letter keys the bar is as tall as the key layout reserves for it.
    private var barHeight: CGFloat {
        if isReed { return YapReedMetrics.resolve(isLandscape: isCompact).barHeight }
        // A little lower over the emoji, for a fourth whole row of them.
        if isQwerty { return drawers.open == .emoji ? min(typing.barHeight, 40) : typing.barHeight }
        return isCompact ? 36 : YapKeyboardMetrics.barHeight
    }

    private var keyHeight: CGFloat {
        isCompact ? 34 : YapKeyboardMetrics.keyHeight
    }

    private var rowGap: CGFloat {
        isCompact ? 7 : YapKeyboardMetrics.rowGap
    }

    /// Height of one key row including half a row gap above and below.
    private var rowCellHeight: CGFloat {
        keyHeight + rowGap
    }

    private var cellInsets: EdgeInsets {
        EdgeInsets(
            top: rowGap / 2,
            leading: YapKeyboardMetrics.keyGap / 2,
            bottom: rowGap / 2,
            trailing: YapKeyboardMetrics.keyGap / 2
        )
    }

    /// The letters are folded into Reed's strip. It has a bar of its own, drawn with it, and
    /// this view has the microphone in that and whatever Yap itself has to say.
    private var isReed: Bool { typing.isReed && isQwerty && drawers.open == nil && silent.panel == nil }

    /// A drawer is open. Only ever on the voice-only keyboard: over the letters there is
    /// nowhere for one to go without hiding them.
    private var openDrawer: Drawer? {
        isQwerty ? nil : drawer
    }

    /// Whether the keyboard has to be taller than without a drawer. The ones that take the
    /// keys' place fit where those were, but for the voice-only keyboard in landscape.
    private var needsDrawerRoom: Bool {
        openDrawer != nil || (isCompact && !isQwerty && drawers.open != nil)
    }

    public var body: some View {
        VStack(spacing: 0) {
            accessoryBar
                .overlay(alignment: .top) { blendSlider }

            if let openDrawer {
                drawerView(openDrawer)
                    .frame(height: isCompact ? nil : YapKeyboardMetrics.drawerHeight)
                    .frame(maxHeight: isCompact ? .infinity : nil)
                    .transition(.opacity)
            }

            if drawers.open != nil {
                YapKeyboardDrawerPanel(
                    model: drawers, tabs: drawerTabs, thumbnails: typing.stickerThumbnails,
                    palette: palette, feedback: typing.feedback, isCompact: isCompact,
                    coversLetters: isQwerty,
                    onInsert: { actions.onInsertText($0) },
                    onDelete: actions.onDeleteBackward,
                    onDeleteWord: actions.onDeleteWord,
                    onLipRead: actions.onLipRead,
                    onImportStickers: actions.onImportStickers,
                    onJot: typing.canJot ? { typing.beginJotting() } : nil,
                    onDictateNote: actions.onDictateNote,
                    onPasteDraft: actions.drafts?.onPaste,
                    onCopyDraft: actions.drafts?.onCopy,
                    liveText: liveText
                )
                .padding(.leading, isQwerty ? typing.barInsets.left : 0)
                .padding(.trailing, isQwerty ? typing.barInsets.right : 0)
                .transition(.opacity)
                if !isQwerty { utilityStrip }
            } else if isQwerty, let panel = silent.panel {
                YapSilentPanelView(panel: panel, silent: silent, palette: palette, feedback: typing.feedback)
                    .padding(.leading, typing.barInsets.left)
                    .padding(.trailing, typing.barInsets.right)
                    .transition(.opacity)
            } else if isQwerty {
                // The UIKit key deck is laid over this space and takes its touches. It is
                // there the whole time, while dictating included.
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                voiceDeck
            }
        }
        // Rows carry half a gap above and below; trim it at the top and remove it at the bottom
        // so the last row sits flush with the bottom edge, as the system keyboard does.
        .padding(.bottom, isQwerty ? 0 : -rowGap / 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(paintsBackdrop ? palette.backdrop : Color.clear)
        .environment(\.colorScheme, resolvedScheme)
        .coordinateSpace(name: Self.space)
        .onChange(of: audioLevel) { _, level in typing.voiceLevel = level }
        .onChange(of: isReedBarBusy, initial: true) { _, isBusy in typing.yieldsReedBar = isBusy }
        .onChange(of: typing.isDeckActive) { _, _ in
            actions.onLayoutChange?(isQwerty, needsDrawerRoom)
        }
        .onChange(of: drawer) { _, _ in
            actions.onLayoutChange?(isQwerty, needsDrawerRoom)
        }
        .onChange(of: drawers.open) { _, open in
            // One drawer at a time.
            if open != nil, drawer != nil { drawer = nil }
            actions.onLayoutChange?(isQwerty, needsDrawerRoom)
        }
        .onChange(of: isCompact) { _, _ in
            if drawers.open != nil { actions.onLayoutChange?(isQwerty, needsDrawerRoom) }
        }
        .onChange(of: typing.settings.showToolbarExtras) { _, shows in
            // Switched off in Yap with a drawer open: it has no button left to close it.
            if !shows, drawer != nil {
                drawer = nil
            }
        }
        .onChange(of: phase, initial: true) { _, newPhase in
            // The Mic key on the letters is drawn for the same phase the pad is.
            if typing.voicePhase != newPhase {
                typing.voicePhase = newPhase
            }
            // The pad shows the live words while listening: a drawer would only be in the way.
            if newPhase.isListening, drawer != nil {
                drawer = nil
            }
            // Over the letters the bar says all there is to say, and the drawer may stay.
            // Nor does a note that is spoken into go: it is on the card.
            if newPhase.isListening, !isQwerty, drawers.notes.dictating == nil { drawers.close() }
        }
        .onChange(of: defaultCatchUpWindow) { _, window in
            // Switched in Yap while the keyboard was open.
            if selectedWindow != window {
                selectedWindow = window
            }
        }
    }

    private static let space = "yap.keyboard"

    // MARK: - Accessory Bar

    /// What the bar is for right now. One thing at a time: it never shows the same control
    /// twice, and never repeats what the voice key already says.
    private enum BarMode: Equatable {
        /// Starting or listening.
        case capture
        /// A dictation was cancelled a moment ago: Undo.
        case cancelled
        /// Something happened to a Scratchpad draft: it is ready, or was pasted, or sent.
        case draft(YapDraftBar)
        /// A dictation is waiting to be placed: Insert or Discard.
        case pending
        /// A dictation was just inserted: Undo, Copy, Insert Again.
        case result
        case standard
    }

    private var barMode: BarMode {
        if phase.isCapturing {
            return .capture
        }
        // Never under Privacy Lock, whatever the host still thinks.
        if !phase.isBusy, !privacyLockEnabled, actions.drafts != nil {
            if dictation.canUndoCancel { return .cancelled }
            if let draft = dictation.draftBar { return .draft(draft) }
        }
        if hasPendingResult {
            return .pending
        }
        if showsResultActions, phase == .ready || phase == .needsWake {
            return .result
        }
        return .standard
    }

    /// The three QuickType slots, while the letter keys are up and there is something to
    /// suggest. Capture, a waiting dictation, a fresh result or a passing note come first,
    /// and a field that allows no predictions shows Yap's own status line.
    ///
    /// A bar the typing engine pinned itself is shown wherever the letters are, with the
    /// predictive bar switched off as well: the other words a swipe could have been, and
    /// the Undo pill after a swipe left from Delete, are answers to what the user just
    /// did, not predictions.
    private var quickTypeState: YapQuickTypeBarState? {
        guard isQwerty else { return nil }
        let activity: YapAccessoryBarContent.Activity
        switch barMode {
        case .capture: activity = .capturing
        case .pending: activity = .pending
        case .result, .cancelled, .draft: activity = .result
        case .standard: activity = statusText.isEmpty ? .idle : .result
        }
        if typing.quickType.isPinned, barMode == .standard {
            return typing.quickType
        }
        // Names and addresses, in a field for one. Words are not predicted there.
        if typing.showsFieldCompletions, activity == .idle { return typing.quickType }
        guard typing.settings.predictiveBar else { return nil }
        let content = YapAccessoryBarContent.resolve(
            activity: activity, quickType: typing.quickType, policy: typing.policy
        )
        if case .quickType(let state) = content {
            return state
        }
        return nil
    }

    /// Over the letters the microphone has the end of the bar to itself. It is beside
    /// whatever else the bar shows and never part of it, so it is the same view from the
    /// touch that starts a dictation to the lift that ends it.
    @ViewBuilder
    private var accessoryBar: some View {
        if isQwerty, drawers.searchQuery != nil {
            YapEmojiSearchBar(model: drawers, palette: palette, feedback: typing.feedback) { typing.typeEmoji($0) }
                .padding(.leading, typing.barInsets.left)
                .padding(.trailing, typing.barInsets.right)
                .frame(height: barHeight)
        } else if isQwerty, drawers.isJotting {
            YapNoteJotBar(model: drawers.notes, palette: palette, feedback: typing.feedback) { typing.endJotting() }
                .padding(.leading, typing.barInsets.left)
                .padding(.trailing, typing.barInsets.right)
                .frame(height: barHeight)
        } else if isReed {
            reedBar
        } else if isQwerty, hasArrangedBar, drawers.open != .emoji {
            arrangedBar
        } else if isQwerty {
            HStack(spacing: 0) {
                if showsEmojiBar {
                    YapEmojiTopBar(
                        model: drawers, tabs: drawerTabs, palette: palette, feedback: typing.feedback, height: barHeight,
                        onSearch: typing.canSearchEmoji ? { typing.beginEmojiSearch() } : nil, onLipRead: actions.onLipRead
                    )
                } else {
                    drawerKey
                    lamps
                    silentChips
                    tuckedChipKey
                    suggestionArea
                        .frame(maxWidth: .infinity)
                }
                barMicKey
            }
            .padding(.leading, typing.barInsets.left)
            .padding(.trailing, typing.barInsets.right)
            .frame(height: barHeight)
        } else {
            HStack(spacing: 0) {
                drawerKey
                lamps
                if let takeover {
                    takeoverBar(takeover)
                } else {
                    yapControlsBar
                }
            }
        }
    }

    /// With the emoji up there is nothing to suggest a word for: the bar has the search and the
    /// other drawers. A dictation, one that waits and a passing note still come first.
    private var showsEmojiBar: Bool {
        guard isQwerty, drawers.open == .emoji, !hasPassingStatus,
              studio.proof.state == .empty, studio.panel == nil else { return false }
        switch barMode {
        case .standard, .result: return true
        case .capture, .pending, .cancelled, .draft: return false
        }
    }

    // MARK: Words and Sentences

    /// What the bar has between the drawers' key and the microphone: words, or whole sentences.
    /// A swipe along it goes from one to the other.
    private var suggestionArea: some View {
        Group {
            if let takeover {
                takeoverBar(takeover)
            } else if let receipt = shownReceipt {
                YapSilentReceiptStrip(edit: receipt, silent: silent, palette: palette, height: barHeight)
            } else if let wideChip {
                incomingBar(wideChip)
            } else if typing.isSentenceMode, offersSentences {
                sentenceBar
            } else if showsFollowUps {
                YapFollowUpBar(
                    chips: followUps.chips, palette: palette, height: barHeight, capsuleHeight: candidateCapsuleHeight,
                    onPress: { followUps.pressed($0) }, onTap: { typing.followUpTapped(slot: $0) }
                )
            } else if let state = quickTypeState {
                if !offeredSelectionPills.isEmpty, !studio.isShowingSelectionTools {
                    HStack(spacing: 0) {
                        quickTypeBar(state)
                        selectionEditToggleButton(labeled: false)
                    }
                } else {
                    quickTypeBar(state)
                }
            } else if !offeredSelectionPills.isEmpty, !studio.isShowingSelectionTools {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    selectionEditToggleButton(labeled: true)
                    Spacer(minLength: 0)
                }
                .frame(height: barHeight)
            } else {
                yapControlsBar
            }
        }
        .contentShape(Rectangle())
        // Before the buttons under it: a finger that goes along the bar taps none of them. Where
        // the bar has something else on it, that has the finger to itself.
        .highPriorityGesture(sentenceSwipe, including: offersSentences ? .all : .subviews)
        .accessibilityAction(named: typing.isSentenceMode ? "Show Words" : "Show Sentences") {
            if offersSentences { typing.toggleSentenceMode() }
        }
    }

    /// The bar has nothing to say of its own, and sentences may be offered in this field.
    private var offersSentences: Bool {
        guard typing.allowsSentenceMode, barMode == .standard, statusText.isEmpty else { return false }
        return takeover == nil && wideChip == nil && shownReceipt == nil && !typing.quickType.isPinned
    }

    /// A message was just sent, and the bar has nothing of its own to say.
    private var showsFollowUps: Bool {
        !followUps.chips.isEmpty && isQwerty && !typing.isPrivacyLocked && !privacyLockEnabled
            && barMode == .standard && statusText.isEmpty && !typing.quickType.isPinned
    }

    /// What Silent & Fast Typing has just written, while the bar has nothing else to say.
    private var shownReceipt: YapSilentEdit? {
        isQwerty && barMode == .standard && statusText.isEmpty ? silent.receipt : nil
    }

    @ViewBuilder
    private var silentChips: some View {
        if barMode == .standard, takeover == nil, shownReceipt == nil {
            YapSilentChipSlot(silent: silent, palette: palette, height: barHeight, feedback: typing.feedback)
        }
    }

    private var sentenceSwipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard Self.isSentenceSwipe(value.translation) else { return }
                typing.toggleSentenceMode()
                typing.feedback.selectionChanged(now: YapKeyboardTypingSession.now())
            }
    }

    /// Along the bar, either way, and further than a finger slips in a tap.
    static func isSentenceSwipe(_ translation: CGSize) -> Bool {
        let across = abs(translation.width), upright = abs(translation.height)
        return across > 28 && across > upright * 1.4
    }

    /// One sentence at a time, whole: clean exit back to words, a single-line centered sentence
    /// pill (with Ambient badge when heard), and a compact next-sentence button.
    private var sentenceBar: some View {
        HStack(spacing: 6) {
            sentenceModePill
            if let sentence = typing.currentSentence {
                sentencePill(sentence)
                if typing.sentenceCandidates.count > 1 { nextSentenceButton }
            } else {
                noSentences
            }
        }
        .padding(.horizontal, 4)
        .frame(height: barHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_sentence_bar")
    }

    private var sentenceModePill: some View {
        Button {
            typing.feedback.tap()
            typing.toggleSentenceMode()
        } label: {
            Text("Words")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.secondaryLabel)
                .padding(.horizontal, 8)
                .frame(height: candidateCapsuleHeight)
                .background(
                    Capsule()
                        .fill(palette.functionKey)
                        .overlay(Capsule().strokeBorder(palette.divider, lineWidth: 0.5))
                )
                .frame(height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sentence Mode, tap for Words")
        .accessibilityIdentifier("yap_keyboard_sentence_mode")
    }

    private func sentencePill(_ sentence: YapSentenceCandidate) -> some View {
        Button {
            typing.feedback.tap()
            typing.acceptCurrentSentence()
        } label: {
            HStack(spacing: 5) {
                if sentence.source == .ambient {
                    // Heard or dictated lately, and not something the user has typed.
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(YapTheme.accent)
                }
                sentenceText(sentence.text)
            }
            .foregroundStyle(palette.activeCandidateLabel)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: candidateCapsuleHeight)
            .background(
                Capsule()
                    .fill(palette.activeCandidateFill)
                    .overlay(Capsule().strokeBorder(palette.divider, lineWidth: 0.5))
            )
            .frame(height: barHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sentence.text)
        .accessibilityValue(sentence.source == .ambient ? "From Ambient" : "")
        .accessibilityHint("Types this sentence")
        .accessibilityIdentifier("yap_keyboard_sentence")
    }

    /// Clean single-line centered sentence text that scales gently before truncating.
    private func sentenceText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .truncationMode(.tail)
            .multilineTextAlignment(.center)
    }

    private var nextSentenceButton: some View {
        Button {
            typing.cycleSentenceCandidate()
            typing.feedback.selectionChanged(now: YapKeyboardTypingSession.now())
        } label: {
            HStack(spacing: 2) {
                Text("\(typing.sentenceIndex + 1)/\(typing.sentenceCandidates.count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(palette.secondaryLabel)
            .padding(.horizontal, 8)
            .frame(height: candidateCapsuleHeight)
            .background(
                Capsule()
                    .fill(palette.functionKey)
                    .overlay(Capsule().strokeBorder(palette.divider, lineWidth: 0.5))
            )
            .frame(height: barHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Next Sentence")
        .accessibilityValue("\(typing.sentenceIndex + 1) of \(typing.sentenceCandidates.count)")
        .accessibilityIdentifier("yap_keyboard_sentence_next")
    }

    private var noSentences: some View {
        Button {
            typing.feedback.tap()
            typing.toggleSentenceMode()
        } label: {
            Text("Keep typing for sentence ideas…")
                .font(.system(size: 14))
                .foregroundStyle(palette.secondaryLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .frame(height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Goes back to words")
        .accessibilityIdentifier("yap_keyboard_sentence_empty")
    }

    // MARK: What the Studio Puts on the Bar

    /// Something the user asked for, or has to decide on, in the suggestions' place.
    private enum Takeover: Equatable {
        case panel(YapKeyboardStudio.Panel)
        case proof
        case pills([YapSelectionPill])
    }

    /// Formatting and edit pills available for the currently selected text.
    private var offeredSelectionPills: [YapSelectionPill] {
        guard barMode == .standard, !privacyLockEnabled else { return [] }
        let active = studio.selection ?? typing.selectedText
        return YapSelectionPill.offered(
            customization.commandBar.selectionPills, selection: active, hasFullAccess: drawers.hasStorage,
            isSensitiveField: typing.policy.isRestricted
        )
    }

    /// A single button shown beside word suggestions when text is selected; tapping it expands
    /// the full row of formatting and edit options (Bold, Case, Cut, Copy, etc.).
    private func selectionEditToggleButton(labeled: Bool) -> some View {
        Button {
            typing.feedback.tap()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                studio.isShowingSelectionTools = true
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "textformat")
                    .font(.system(size: 13, weight: .semibold))
                if labeled {
                    Text("Edit")
                        .font(.system(size: 14, weight: .medium))
                }
            }
            .foregroundStyle(palette.label)
            .padding(.horizontal, labeled ? 12 : 9)
            .frame(minWidth: 34, height: candidateCapsuleHeight)
            .background(Capsule().fill(palette.functionKey))
            .frame(height: barHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, labeled ? 0 : 4)
        .accessibilityLabel("Edit Options")
        .accessibilityHint("Shows bold, case, cut, copy and other formatting options")
        .accessibilityIdentifier("yap_bar_selection_options")
    }

    private var takeover: Takeover? {
        guard barMode == .standard else { return nil }
        if studio.proof.state != .empty { return .proof }
        if let panel = studio.panel { return .panel(panel) }
        // On QWERTY (non-Reed), keep word replacement suggestions visible by default and reveal
        // edit pills when the user taps the Edit button. On Voice-Only / Reed (which have no
        // QuickType word bar), show the edit pills directly so formatting remains reachable.
        let revealsPills = studio.isShowingSelectionTools || !isQwerty || isReed
        if revealsPills {
            let pills = offeredSelectionPills
            if !pills.isEmpty { return .pills(pills) }
        }
        return nil
    }

    @ViewBuilder
    private func takeoverBar(_ takeover: Takeover) -> some View {
        switch takeover {
        case .proof:
            YapProofStripView(studio: studio, palette: palette, height: barHeight, feedback: typing.feedback)
        case .pills(let pills):
            YapBarChips(
                chips: pills.map { pill in
                    .init(id: pill.rawValue, title: pill.title, symbol: pill.symbolName) { studio.perform(pill) }
                },
                palette: palette, height: barHeight, feedback: typing.feedback,
                onClose: {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        studio.isShowingSelectionTools = false
                    }
                }
            )
        case .panel(.snippets):
            YapBarChips(
                chips: studio.shelvedSnippets.map { snippet in
                    .init(id: snippet.id.uuidString, title: snippet.label) {
                        studio.panel = nil
                        actions.onInsertText(snippet.expansion + " ")
                    }
                },
                emptyText: "No snippets yet. Add some in Yap.", palette: palette, height: barHeight, feedback: typing.feedback,
                onClose: { studio.panel = nil }
            )
        case .panel(.catchUp):
            let summary = catchUpSummary
            YapBarChips(
                chips: (summary.isPrivacyLocked ? [] : summary.bullets).enumerated().map { index, bullet in
                    .init(id: "catchup_\(index)", title: bullet) {
                        studio.panel = nil
                        actions.onInsertText(bullet + " ")
                    }
                },
                emptyText: summary.isPrivacyLocked ? "Privacy Lock is on" : "Nothing was said in the last \(selectedWindow.displayTitle)",
                palette: palette, height: barHeight, feedback: typing.feedback, onClose: { studio.panel = nil }
            )
        case .panel(.fieldProfile):
            fieldProfileBar
        }
    }

    /// What the indicator says, in words, and what there is to do about it: hide the indicator,
    /// pause the learning, or choose what to remember for fields like this one.
    private var fieldProfileBar: some View {
        let isBlocked = typing.policy.isRestricted || typing.isPrivacyLocked
        var chips: [YapBarChips.Chip] = []
        if customization.fields.showsLearningLamp {
            // First, and with no symbol: on the narrowest iPhone it is there without scrolling.
            chips.append(.init(id: "field_hide_indicator", title: "Hide Indicator") { studio.hideLearningIndicator() })
        }
        if !isBlocked {
            let isPaused = studio.profile?.learning == .paused
            chips.append(.init(
                id: "field_learning", title: isPaused ? "Resume Learning" : "Pause Learning", symbol: isPaused ? "play" : "pause"
            ) { studio.toggleLearning() })
        }
        if !isBlocked {
            let remembered = studio.rememberedChoice
            chips += YapKeyboardStudio.fieldChoices.map { choice in
                .init(id: "field_\(choice.rawValue)", title: choice.title, isOn: remembered == choice) { studio.remember(choice) }
            }
        }
        return YapBarChips(
            heading: studio.learningHeading, chips: chips, palette: palette, height: barHeight, feedback: typing.feedback,
            onClose: { studio.panel = nil }
        )
    }

    /// The learning indicator where it was asked for, and the Exact one for whoever uses Reed.
    @ViewBuilder
    private var lamps: some View {
        if customization.fields.showsLearningLamp, !phase.isCapturing, let learning = studio.profile?.learning {
            YapLearningLampView(state: learning, palette: palette, height: barHeight) {
                typing.feedback.tap()
                studio.toggle(.fieldProfile)
            }
        }
        if isQwerty, typing.showsExactLamp, !phase.isCapturing {
            YapExactLampView(palette: palette, height: barHeight)
        }
    }

    @ViewBuilder
    private var blendSlider: some View {
        if let blend = customization.fusion.blend, !isReed, !phase.isCapturing, !showsEmojiBar {
            YapBlendSlider(
                blend: blend, palette: palette, onChange: { studio.onBlendChange?($0) }, onPosture: { typing.feedback.tap() }
            )
        }
    }

    // MARK: The Bar as the User Arranged It

    /// The modules are not in the places they came in, or not the same ones.
    private var hasArrangedBar: Bool { customization.commandBar.slots != YapCommandBarLayout.defaultSlots }

    /// Yap has something to say, or the typing engine does: it needs the whole of the bar but
    /// for the microphone.
    private var needsWholeBar: Bool {
        barMode != .standard || takeover != nil || shownReceipt != nil || wideChip != nil || hasPassingStatus
            || typing.quickType.isPinned
            || (typing.isSentenceMode && offersSentences)
    }

    /// A note, or a dictation that is being written out: it goes again by itself. That Full
    /// Access is off is there for good, and takes nothing from anyone.
    private var hasPassingStatus: Bool { note?.isEmpty == false || phase == .processing }

    private func placements(in size: CGSize) -> [YapCommandBarLayout.Placement] {
        var bar = customization.commandBar
        if needsWholeBar {
            for module in YapCommandBarModule.allCases where module != .mic { bar.set(module, isOn: module == .suggestions) }
        }
        return bar.placements(
            in: YapCommandBarLayout.Context(
                allowsSuggestions: true, showsExtras: typing.settings.showToolbarExtras, isPrivacyLocked: privacyLockEnabled,
                isSensitiveField: typing.policy.isRestricted, canUndo: studio.canUndo || studio.canRedo,
                hasMathResult: studio.mathResult != nil, hasClipboard: studio.clipboardPeek != nil,
                offersPocket: silent.offers(.pocket), offersReply: silent.offers(.replyPad)
            ),
            size: size
        )
    }

    /// The microphone is one view in it from the touch that starts a dictation to the lift that
    /// ends it, wherever it stands and whatever comes and goes beside it.
    private var arrangedBar: some View {
        HStack(spacing: 0) {
            drawerKey
            lamps
            silentChips
            tuckedChipKey
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    ForEach(placements(in: proxy.size), id: \.module) { place in
                        module(place.module)
                            .frame(width: place.frame.width, height: place.frame.height)
                            .offset(x: place.frame.minX)
                    }
                }
            }
        }
        .padding(.leading, typing.barInsets.left)
        .padding(.trailing, typing.barInsets.right)
        .frame(height: barHeight)
    }

    @ViewBuilder
    private func module(_ module: YapCommandBarModule) -> some View {
        switch module {
        case .mic: barMicKey
        case .suggestions:
            suggestionArea
                .clipped()
        case .tapeUndo:
            moduleButton("arrow.uturn.backward", "Undo", isEnabled: studio.canUndo) { studio.undo() }
                .contextMenu { Button("Redo", systemImage: "arrow.uturn.forward") { studio.redo() }.disabled(!studio.canRedo) }
        case .cursorNudge:
            HStack(spacing: 0) {
                moduleButton("chevron.left", "Cursor Left") { studio.moveCursor(.arrowLeft) }
                moduleButton("chevron.right", "Cursor Right") { studio.moveCursor(.arrowRight) }
            }
        case .snippets:
            moduleButton("text.badge.plus", "Snippets") { studio.toggle(.snippets) }
        case .catchUp:
            moduleButton("sparkles", "Catch-Up") { studio.toggle(.catchUp) }
        case .toneDial:
            YapToneDialView(tone: studio.tone ?? .clean, palette: palette, height: barHeight) { tone, notches in
                for _ in 0..<notches { typing.feedback.selectionChanged(now: YapKeyboardTypingSession.now()) }
                studio.dial(tone)
            }
        case .mathResult:
            moduleChip("= \(studio.mathResult ?? "")", "Insert the Answer", identifier: "math") { studio.insertMathResult() }
        case .clipboardPeek:
            moduleChip(studio.clipboardPeek ?? "", "Insert What You Copied", identifier: "clipboard") { studio.insertPeek() }
        case .pocket:
            moduleButton("tray.and.arrow.up", "Pocket") { silent.perform(.pocket) }
        case .reply:
            moduleButton("arrowshape.turn.up.left", "Reply") { silent.perform(.replyPad) }
        }
    }

    private func moduleButton(
        _ symbol: String, _ title: String, isEnabled: Bool = true, action: @escaping () -> Void
    ) -> some View {
        Button {
            typing.feedback.tap()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(palette.label)
                .opacity(isEnabled ? 1 : 0.35)
                .frame(maxWidth: .infinity)
                .frame(height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier("yap_bar_\(title.lowercased().replacingOccurrences(of: " ", with: "_"))")
    }

    private func moduleChip(_ text: String, _ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button {
            typing.feedback.barTap()
            action()
        } label: {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.activeCandidateLabel)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: candidateCapsuleHeight)
                .background(Capsule().fill(palette.activeCandidateFill))
                .frame(height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(text)
        .accessibilityIdentifier("yap_bar_\(identifier)")
    }

    // MARK: Reed's Bar

    /// Reed's own bar makes way for a recording, a dictation that waits and a passing note.
    private var isReedBarBusy: Bool {
        isReed && (barMode != .standard || takeover != nil || wideChip != nil || hasPassingStatus)
    }

    /// The microphone, where Reed's strip leaves room for it, and nothing else until there is
    /// something to say: the words, Delete and the lamp are `YapReedStripView`'s.
    private var reedBar: some View {
        HStack(spacing: 0) {
            Group {
                if let takeover {
                    takeoverBar(takeover)
                } else if isReedBarBusy {
                    yapControlsBar
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            barMicKey
                .frame(width: YapReedController.micWidth)
                // The Loupe's letters are spread over it.
                .opacity(typing.isLoupeOpen ? 0 : 1)
            Color.clear
                .frame(width: YapReedController.micWidth)
                .accessibilityHidden(true)
        }
        .padding(.leading, typing.barInsets.left)
        .padding(.trailing, typing.barInsets.right)
        .frame(height: barHeight)
    }

    /// The drawers' tabs as the user arranged them.
    private var drawerTabs: [YapKeyboardDrawer] {
        drawers.tabs(customization.commandBar.drawerTabs)
    }

    // MARK: The Drawers' Key

    /// One small key at the start of the bar for all the drawers, so that the suggestions
    /// keep their room and the microphone its end. It makes way while a dictation is taken.
    @ViewBuilder
    private var drawerKey: some View {
        if typing.field.allowsDrawers, !phase.isCapturing,
           customization.commandBar.showsDrawerKey || drawers.open != nil {
            let isOpen = drawers.open != nil
            Button {
                guard !typing.isEmojiKeyHeld else { return }
                typing.feedback.tap()
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { typing.toggleDrawer() }
            } label: {
                Image(systemName: isOpen ? (isQwerty ? "keyboard" : "chevron.down") : "face.smiling")
                    .font(.system(size: 18))
                    .foregroundStyle(isOpen ? palette.label : palette.secondaryLabel)
                    .frame(width: Self.drawerKeyWidth, height: barHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Held, it rolls out the favourites, and held in one place it is about this field:
            // `YapEmojiRibbonHold`, which has to know where it is.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { typing.barEmojiFrame = $0 }
            .onDisappear { typing.barEmojiFrame = .null }
            .accessibilityAction(named: "Remember for Fields Like This") { studio.toggle(.fieldProfile) }
            .padding(.leading, 4)
            .accessibilityLabel(isOpen ? "Close Drawer" : "Emoji, Clipboard, Notes and Stickers")
            .accessibilityAddTraits(isOpen ? .isSelected : [])
            .accessibilityIdentifier("yap_keyboard_drawer_toggle")
        }
    }

    private static let drawerKeyWidth: CGFloat = 36

    // MARK: The Chip From Elsewhere

    /// What was just copied, read off a picture, sent from Yap or dictated on the Mac, while the
    /// bar has nothing of its own to say. One of them, the newest. Never under Privacy Lock,
    /// whatever the models still think.
    private var incomingChip: YapIncomingChip? {
        guard !privacyLockEnabled, barMode == .standard, note?.isEmpty != false,
              !(isQwerty && (typing.quickType.isPinned || !statusText.isEmpty)) else { return nil }
        return typing.incomingChip
    }

    /// The chip in full. Once the user types on it steps back and the suggestions have the bar.
    private var wideChip: YapIncomingChip? {
        guard let chip = incomingChip else { return nil }
        if case .mac = chip.source { return chip }
        return isQwerty && incoming.isTucked ? nil : chip
    }

    @ViewBuilder
    private var tuckedChipKey: some View {
        if wideChip == nil, takeover == nil, let chip = incomingChip {
            YapTuckedChipKey(
                chip: chip, palette: palette, height: barHeight, capsuleHeight: candidateCapsuleHeight,
                onUse: { use(chip) }, onDismiss: { typing.dismissIncomingChip(chip) }
            )
        }
    }

    private func incomingBar(_ chip: YapIncomingChip) -> some View {
        YapIncomingChipBar(
            chip: chip, palette: palette, height: barHeight, capsuleHeight: candidateCapsuleHeight,
            onUse: { use(chip) }, onDismiss: { typing.dismissIncomingChip(chip) }
        )
    }

    private func use(_ chip: YapIncomingChip) {
        typing.useIncomingChip(chip) { actions.onInsertText($0) }
    }

    // MARK: The Microphone on the Bar

    /// How wide the microphone's part of the bar is: a full-size target round a round key.
    private static let barMicWidth: CGFloat = 50

    /// Dictation, one tap away in every field. Hold it to talk and lift to insert, or tap it
    /// and tap again. Filled with the accent while the microphone is live.
    private var barMicKey: some View {
        let mic = phase.micKey
        let size = min(34, max(barHeight - 10, 22))
        let cap = customization.fusion.micCap
        let artisan = customization.craft.artisans.mic
        let hidesGlyph = !isShutterClosed && cap.map { YapMicCapView.hidesGlyph($0, phase: phase) } == true
        return Image(systemName: isShutterClosed ? "mic.slash.fill" : mic.symbolName)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(
                mic.isAccentFilled ? Color.white
                    : artisan != .none ? Color(uiColor: YapArtisanKeycap.legend(on: artisan))
                    : palette.micTone?.label ?? palette.functionKeyLabel
            )
            .opacity(hidesGlyph ? 0 : mic.emphasis == .dimmed || isShutterClosed ? 0.4 : 1)
            .frame(width: size + 6, height: size)
            .background {
                if artisan != .none, !mic.isAccentFilled,
                   let image = YapArtisanKeycap.image(
                       artisan, size: CGSize(width: size + 6, height: size), radius: size / 2, scale: displayScale
                   ) {
                    Image(decorative: image, scale: displayScale)
                } else if cap == nil || mic.isAccentFilled && cap == .warmthLampRing {
                    Capsule().fill(
                        mic.isAccentFilled ? YapTheme.accent : (isVoiceDown
                            ? palette.micTone?.pressedFill ?? palette.functionKeyPressed
                            : palette.micTone?.fill ?? palette.functionKey)
                    )
                    if !mic.isAccentFilled, let tone = palette.micTone, let line = tone.stroke {
                        Capsule().strokeBorder(line, lineWidth: tone.strokeWidth)
                    }
                }
            }
            .background {
                if let cap, !isShutterClosed {
                    YapMicCapView(personality: cap, phase: phase, level: audioLevel, ink: palette.label)
                        .frame(width: size, height: size)
                }
            }
            .overlay(alignment: .topTrailing) {
                // A tap opens Yap, or Settings, before anything is heard.
                if mic.showsAttentionDot {
                    Circle()
                        .fill(YapTheme.accent)
                        .frame(width: 6, height: 6)
                        .offset(x: -3, y: 3)
                }
            }
            .shadow(color: palette.keyShadow, radius: 0, x: 0, y: 1)
            .scaleEffect((isVoiceDown ? 0.94 : 1) * micScale)
            .animation(.snappy(duration: 0.14), value: isVoiceDown)
            .animation(.snappy(duration: 0.2), value: mic)
            .frame(width: Self.barMicWidth, height: barHeight)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { typing.barMicFrame = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isVoiceDown) { _, state, _ in state = true }
                    .onChanged { value in
                        let hasLeft = hypot(value.translation.width, value.translation.height) > 48
                        if hasLeftMic != hasLeft { hasLeftMic = hasLeft }
                        followHold(value.translation)
                    }
            )
            .onChange(of: isVoiceDown) { _, down in
                if down {
                    voicePressBegan()
                } else if hasLeftMic, !isHolding {
                    holdTask?.cancel()
                    holdTask = nil
                } else {
                    voicePressEnded()
                }
                if !down { hasLeftMic = false }
            }
            .onDisappear {
                // The letters went with a finger still on it: a hold ends as a lift would.
                typing.barMicFrame = .null
                holdTask?.cancel()
                holdTask = nil
                guard isHolding else { return }
                isHolding = false
                actions.onVoiceHoldEnded()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(mic.accessibilityLabel)
            .accessibilityValue(isShutterClosed ? "Closed while Privacy Lock is on" : "")
            .accessibilityAddTraits(mic.isAccentFilled ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if !isShutterClosed { actions.onVoiceTap() } }
            .accessibilityIdentifier("yap_keyboard_bar_mic")
    }

    /// The microphone key does nothing: the user has Privacy Lock close it.
    private var isShutterClosed: Bool {
        customization != .default && studio.profile?.micCap == .shutterClosed && !phase.isBusy
    }

    /// Nearer the microphone's end of the blend its key is larger, as far as the bar has room.
    private var micScale: CGFloat {
        customization.fusion.blend.map { min(CGFloat(YapVoiceKeyBlend.layout($0).micScale), 1.25) } ?? 1
    }

    /// Slot 0 keeps what was typed or offers to take a correction back, slot 1 is the best
    /// candidate, slot 2 the next. They share what the microphone leaves of the bar evenly,
    /// and nothing on it leaves the letters.
    ///
    /// Hairlines stand between ordinary predictions. The ones on either side of the
    /// candidate that will be applied are hidden, so its capsule stands by itself.
    @ViewBuilder
    private func quickTypeBar(_ state: YapQuickTypeBarState) -> some View {
        if let restore = state.restoreCandidate, let slot = state.slots.firstIndex(of: restore) {
            undoPill(restore, slot: slot)
        } else {
            let applies = state.slots.map { $0?.willAutoApply ?? false }
            // A swipe that could only have been two words leaves the third slot empty:
            // no hairline stands beside nothing.
            let empty = state.slots.map { $0 == nil && state.isPinned }
            HStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { slot in
                    if slot > 0 {
                        barDivider
                            .opacity(applies[slot - 1] || applies[slot] || empty[slot - 1] || empty[slot] ? 0 : 1)
                    }
                    quickTypeSlot(state.slots[slot], slot: slot)
                }
            }
            .padding(.horizontal, 4)
            .frame(height: barHeight)
            .opacity(studio.isBarSlim ? 0.6 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: YapBreathingBar.transition), value: studio.isBarSlim)
        }
    }

    /// After a swipe left from Delete: one pill, in the middle of the bar, that puts back
    /// everything the swipe took out. It says what that was, and goes with the next edit.
    private func undoPill(_ candidate: YapQuickTypeCandidate, slot: Int) -> some View {
        Button {
            typing.suggestionTapped(slot: slot)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .semibold))
                Text(candidate.displayText)
                    .font(.system(size: 16))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(palette.activeCandidateLabel)
            .padding(.horizontal, 14)
            .frame(height: candidateCapsuleHeight)
            .background(Capsule().fill(palette.activeCandidateFill))
            .frame(maxWidth: .infinity)
            .frame(height: barHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .accessibilityLabel("Undo delete")
        .accessibilityValue(candidate.text)
        .accessibilityIdentifier("yap_keyboard_undo_delete")
    }

    /// Height of the capsule round the candidate that will be applied, and of the
    /// microphone beside it: 34 pt with 5 pt over it and under it in portrait, and the same
    /// air round a lower one where the bar is lower.
    private var candidateCapsuleHeight: CGFloat {
        var height = min(34, max(barHeight - 10, 22))
        // Slim while the user types fast, and lower toward the microphone's end of the blend.
        if studio.isBarSlim { height *= YapBreathingBar.slimFraction }
        if let blend = customization.fusion.blend { height *= CGFloat(YapVoiceKeyBlend.layout(blend).barProportion) }
        return height
    }

    @ViewBuilder
    private func quickTypeSlot(_ candidate: YapQuickTypeCandidate?, slot: Int) -> some View {
        if let candidate {
            Button {
                typing.suggestionTapped(slot: slot)
            } label: {
                let dress = customization.craft.suggestionDress
                let text = dress.display(candidate.displayText)
                let color = dress == .embossedLabelMaker ? Color.white
                    : candidate.willAutoApply && dress == .pills ? palette.activeCandidateLabel : palette.candidateLabel
                Group {
                    if slot == 1, dress != .embossedLabelMaker, YapWordMorph.canMorph(text) {
                        // The main guess turns from one word into the next.
                        YapMorphingWord(
                            text: text, confidence: YapGuessConfidence(candidate), color: color,
                            pointSize: studio.isBarSlim ? 13 : 16, reduceMotion: reduceMotion
                        )
                    } else {
                        Text(text)
                            // Short for something, and left as it is for now.
                            .underline(candidate.kind == .verbatim && typing.isProtectedToken(candidate.text), pattern: .dot)
                            .font(
                                dress == .embossedLabelMaker
                                    ? .system(size: 13, weight: .bold, design: .monospaced) : .system(size: studio.isBarSlim ? 13 : 16)
                            )
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: candidateCapsuleHeight)
                    .background {
                        // Space or punctuation will put this one in: a neutral capsule,
                        // not a blue one. Blue is for Return and a chosen alternate.
                        if candidate.willAutoApply, dress == .pills {
                            Capsule()
                                .fill(palette.activeCandidateFill)
                        } else if dress == .embossedLabelMaker {
                            // The tape out of a label maker, red for the one that goes in.
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color(uiColor: UIColor(YapThemeColor(candidate.willAutoApply ? 0xB3261E : 0x22252B))))
                                .padding(.vertical, 3)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if dress == .underlines {
                            Rectangle()
                                .fill(candidate.willAutoApply ? Color(uiColor: UIColor(themeVariant.accent)) : palette.divider)
                                .frame(width: 36, height: candidate.willAutoApply ? 2 : 1)
                                .padding(.bottom, 2)
                        }
                    }
                    .padding(.horizontal, 3)
                    .frame(height: barHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(candidate.displayText)
            .accessibilityAddTraits(candidate.willAutoApply ? .isSelected : [])
            .accessibilityIdentifier("yap_keyboard_quicktype_\(slot)")
        } else {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: barHeight)
        }
    }

    private var yapControlsBar: some View {
        HStack(spacing: 0) {
            switch barMode {
            case .capture:
                if isQwerty {
                    recordingStrip
                } else {
                    statusPill
                        .padding(.leading, 10)
                    Spacer(minLength: 8)
                    ForEach(captureBar.trailing, id: \.self) { control($0) }
                        .padding(.trailing, 2)
                }

            case .cancelled:
                barText("Discarded", identifier: "yap_keyboard_cancelled_status")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 14)
                    .padding(.trailing, 8)
                barButton(
                    "Undo", systemImage: "arrow.uturn.backward", compact: false, isOn: true, hint: "Keeps it as a draft",
                    identifier: "yap_keyboard_cancel_undo"
                ) {
                    actions.drafts?.onUndoCancel()
                }
                .layoutPriority(1)
                .padding(.trailing, 6)

            case .draft(let draft):
                draftStrip(draft)

            case .pending:
                barText("Dictation ready", identifier: "yap_keyboard_pending_status")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 14)
                    .padding(.trailing, 8)
                HStack(spacing: 0) {
                    if offersDrafts { control(.continueInYap) }
                    barButton("Discard", systemImage: nil, compact: false, isOn: false, identifier: "yap_keyboard_pending_discard") {
                        actions.onDiscardPending()
                    }
                    barDivider
                    barButton("Insert", systemImage: nil, compact: false, isOn: true, identifier: "yap_keyboard_pending_insert") {
                        actions.onInsertPending()
                    }
                }
                .layoutPriority(1)
                .padding(.trailing, 6)

            case .result:
                Group {
                    if offersUndoFirst, canUndo {
                        // Text that arrived by itself: what it was and how to take it
                        // back out, side by side, for as long as that is possible.
                        HStack(spacing: 0) {
                            barText(note?.isEmpty == false ? (note ?? "") : "Inserted", identifier: "yap_keyboard_status")
                                .padding(.leading, 14)
                                .padding(.trailing, 6)
                            barButton(
                                "Undo",
                                systemImage: "arrow.uturn.backward",
                                compact: false,
                                isOn: true,
                                identifier: "yap_keyboard_result_undo_first"
                            ) {
                                actions.onUndo()
                            }
                        }
                    } else if let note, !note.isEmpty {
                        // "Inserted", "Copied": said once, in place of the actions.
                        barText(note, identifier: "yap_keyboard_status")
                            .padding(.leading, 14)
                    } else {
                        resultActions
                            .padding(.leading, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The drawer toggles make room by shrinking to their symbols.
                drawerToggles(compact: true)
                    .layoutPriority(1)
                    .padding(.trailing, 6)

            case .standard where wideChip != nil:
                if let wideChip { incomingBar(wideChip) }

            case .standard:
                standardStatus
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, isQwerty ? 14 : 10)
                    .padding(.trailing, 8)
                HStack(spacing: 0) {
                    if !isQwerty, canUndo {
                        // What the keyboard last put in can always be taken back out.
                        barButton(
                            "Undo",
                            systemImage: "arrow.uturn.backward",
                            compact: true,
                            isOn: false,
                            identifier: "yap_keyboard_undo"
                        ) {
                            actions.onUndo()
                        }
                        if typing.settings.showToolbarExtras { barDivider }
                    }
                    ViewThatFits(in: .horizontal) {
                        drawerToggles(compact: false)
                        drawerToggles(compact: true)
                    }
                }
                .layoutPriority(1)
                .padding(.trailing, 6)
            }
        }
        .frame(height: barHeight)
        .overlay(alignment: .bottom) {
            if palette.showsBarHairline {
                Rectangle()
                    .fill(palette.divider)
                    .frame(height: 1 / max(displayScale, 1))
            }
        }
    }

    /// The voice-only keyboard leads with its status pill, or with a passing note in its
    /// place. Over the letters there is only the note, or what would otherwise go unseen.
    @ViewBuilder
    private var standardStatus: some View {
        if isQwerty {
            barText(statusText, identifier: "yap_keyboard_status")
        } else if let note, !note.isEmpty {
            barText(note, identifier: "yap_keyboard_status")
                .padding(.leading, 4)
        } else {
            statusPill
        }
    }

    // MARK: Status Pill

    /// "Bridge Ready", "Tap to Wake", "Listening", "Processing", "Full Access": what a
    /// press on the pad will do, said once, where the eye lands first. The only color in
    /// it is the dot, and the dot is only orange while the microphone is open.
    private var statusPill: some View {
        HStack(spacing: 6) {
            statusGlyph
                .frame(width: 12, height: 12)
            Text(phase.statusTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.keyLabel)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.leading, 9)
        .padding(.trailing, 11)
        .frame(height: isCompact ? 24 : 28)
        .background(Capsule().fill(palette.key))
        .overlay(
            Capsule().strokeBorder(
                phase.statusIsLive ? YapTheme.accent.opacity(0.6) : palette.divider,
                lineWidth: phase.statusIsLive ? 1 : 1 / max(displayScale, 1)
            )
        )
        .shadow(color: palette.keyShadow, radius: 0, x: 0, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase.statusTitle)
        .accessibilityIdentifier("yap_keyboard_status_pill")
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch phase {
        case .ready:
            Circle()
                .fill(YapTheme.success)
                .frame(width: 8, height: 8)
        case .needsWake:
            // Hollow: the bridge is not up. The accent says a tap is asked for.
            Circle()
                .strokeBorder(YapTheme.accent, lineWidth: 1.5)
                .frame(width: 9, height: 9)
        case .listening:
            YapLiveDot(size: 8)
        case .connecting, .processing:
            ProgressView()
                .controlSize(.mini)
                .tint(palette.secondaryLabel)
        case .needsFullAccess:
            Image(systemName: "lock.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.secondaryLabel)
        }
    }

    // MARK: Recording Strip (Native Keyboard)

    /// The bar while a dictation is being taken on the letter keyboard: a way out, a live dot, the
    /// level, the words so far, and the two ways to go on with it somewhere else. The letters stay
    /// up under it.
    ///
    /// Nothing on it finishes. That is the microphone key at its end, the only thing here that is
    /// filled with the accent: held, it says "Release to insert"; hands-free, a second tap does it.
    private var recordingStrip: some View {
        GeometryReader { proxy in
            let bar = captureBar
            HStack(spacing: 0) {
                ForEach(bar.leading, id: \.self) { control($0) }
                HStack(spacing: 8) {
                    if phase.isListening {
                        YapLiveDot(size: 8)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(palette.secondaryLabel)
                    }
                    if bar.showsWaveform(width: proxy.size.width) { stripWaveform }
                    Text(bar.line.text)
                        .font(.system(size: 15))
                        .foregroundStyle(bar.line.isSpoken ? palette.label : palette.secondaryLabel)
                        .lineLimit(1)
                        .truncationMode(bar.line.isSpoken ? .head : .tail)
                        .minimumScaleFactor(bar.line.isSpoken ? 1 : 0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("yap_keyboard_live_text")
                    if phase == .listening(hold: true) {
                        Text(releaseHint)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.secondaryLabel)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityIdentifier("yap_keyboard_release_hint")
                    }
                }
                .padding(.leading, bar.leading.isEmpty ? 12 : 2)
                .padding(.trailing, 4)
                ForEach(bar.trailing, id: \.self) { control($0) }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_recording_strip")
    }

    @ViewBuilder
    private var stripWaveform: some View {
        if let instrument = customization.commandBar.waveform {
            YapInstrumentView(
                instrument: instrument, level: audioLevel, isActive: phase.isListening, tint: YapTheme.accent, ink: palette.label
            )
            .frame(width: 52, height: min(26, barHeight - 12))
        } else {
            YapWaveformView(
                level: audioLevel,
                isActive: phase.isListening,
                barCount: 9,
                tint: YapTheme.accent,
                maxBarHeight: min(20, barHeight - 18),
                barWidth: 2.5,
                spacing: 2.5
            )
            .accessibilityHidden(true)
        }
    }

    /// Drafts may be written and shown here, as far as this view knows. The host asks again.
    private var offersDrafts: Bool { actions.drafts != nil && drawers.offersDrafts && !privacyLockEnabled }

    /// What `YapDictationBar` has on the bar right now.
    private var captureBar: YapDictationBar {
        YapDictationBar.resolve(
            phase: phase, isHeld: phase == .listening(hold: true), hasMicOnBar: isQwerty, offersDrafts: offersDrafts,
            destination: dictation.destination, words: liveText, takesSoFar: dictation.takesSoFar
        ) ?? .closed
    }

    @ViewBuilder
    private func control(_ control: YapDictationBar.Control) -> some View {
        switch control {
        case .cancel: cancelButton
        case .talkIntoDraft:
            stripButton(control, hint: "Takes the words out of the field and into a draft") { actions.drafts?.onTalkInto() }
        case .continueInYap:
            stripButton(control, hint: "Opens Yap, and keeps it as a draft") { actions.drafts?.onContinueInYap() }
        }
    }

    /// Stop listening and keep nothing, but for what Undo needs.
    private var cancelButton: some View {
        stripButton(.cancel, hint: "Stops the dictation and discards it") { throwAway() }
    }

    private func stripButton(_ control: YapDictationBar.Control, hint: String, action: @escaping () -> Void) -> some View {
        Button {
            if control != .cancel { typing.feedback.tap() }
            action()
        } label: {
            Image(systemName: control.symbolName)
                .font(.system(size: control == .cancel ? 20 : 17))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: YapDictationBar.controlWidth, height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.accessibilityLabel)
        .accessibilityHint(hint)
        .accessibilityIdentifier("yap_keyboard_\(control == .cancel ? "cancel" : control == .talkIntoDraft ? "talk_into_draft" : "continue_in_yap")")
    }

    /// What became of a draft, and what there is to do about it.
    private func draftStrip(_ draft: YapDraftBar) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                if case .pasted = draft {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.secondaryLabel)
                        .accessibilityHidden(true)
                }
                barText(draft.message, identifier: "yap_keyboard_draft_status")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14)
            .padding(.trailing, 8)
            HStack(spacing: 0) {
                ForEach(Array(draft.actions.enumerated()), id: \.element) { index, action in
                    if index > 0, draft.actions[index - 1] != .continueInYap { barDivider }
                    if action == .continueInYap {
                        stripButton(.continueInYap, hint: "Opens the draft in Yap") { actions.drafts?.onBar(action) }
                    } else {
                        barButton(
                            action.title, systemImage: nil, compact: false, isOn: action == .paste || action == .undo,
                            identifier: "yap_keyboard_draft_\(action.rawValue)"
                        ) {
                            actions.drafts?.onBar(action)
                        }
                    }
                }
            }
            .layoutPriority(1)
            .padding(.trailing, 6)
        }
    }

    private func barText(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(palette.secondaryLabel)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityIdentifier(identifier)
    }

    /// A passing note, or nothing. Over the letters there is no pad to say what the voice
    /// key is doing, so the bar reports what would otherwise go unseen.
    private var statusText: String {
        if let note, !note.isEmpty {
            return note
        }
        guard isQwerty else { return "" }
        switch phase {
        case .ready, .needsWake, .connecting, .listening: return ""
        case .processing: return "Formatting…"
        case .needsFullAccess: return "Full Access is off"
        }
    }

    /// Catch-Up and Snippets: "Show Catch-Up & Snippets Bar" in Settings → Keyboard, and
    /// the voice-only keyboard only. Over the letters they would have to hide the keys,
    /// and the letters never leave the screen.
    @ViewBuilder
    private func drawerToggles(compact: Bool) -> some View {
        if !isQwerty, typing.settings.showToolbarExtras {
            HStack(spacing: 0) {
                barButton(
                    "Catch-Up",
                    systemImage: "sparkles",
                    compact: compact,
                    isOn: drawer == .catchUp,
                    identifier: "yap_keyboard_catchup"
                ) {
                    toggleDrawer(.catchUp)
                }
                barDivider
                barButton(
                    "Snippets",
                    systemImage: "text.badge.plus",
                    compact: compact,
                    isOn: drawer == .snippets,
                    identifier: "yap_keyboard_snippets"
                ) {
                    toggleDrawer(.snippets)
                }
            }
        }
    }

    /// What can be done with the dictation that was just inserted: Undo, Copy, Insert
    /// Again. They shrink to their symbols when the keyboard is too narrow for the words.
    private var resultActions: some View {
        ViewThatFits(in: .horizontal) {
            resultActionRow(compact: false)
            resultActionRow(compact: true)
        }
    }

    private func resultActionRow(compact: Bool) -> some View {
        HStack(spacing: 0) {
            if canUndo {
                barButton(
                    "Undo",
                    systemImage: "arrow.uturn.backward",
                    compact: compact,
                    isOn: false,
                    identifier: "yap_keyboard_result_undo"
                ) {
                    actions.onUndo()
                }
                barDivider
                if offersDrafts {
                    barButton(
                        "Lift", systemImage: "tray.and.arrow.up", compact: compact, isOn: false,
                        hint: "Takes it out of the field and keeps it as a draft", identifier: "yap_keyboard_result_lift"
                    ) {
                        actions.drafts?.onLift()
                    }
                    barDivider
                }
            }
            barButton("Copy", systemImage: "doc.on.doc", compact: compact, isOn: false, identifier: "yap_keyboard_result_copy") {
                actions.onCopyLast()
            }
            barDivider
            barButton(
                "Insert Again",
                systemImage: "text.insert",
                compact: compact,
                isOn: false,
                identifier: "yap_keyboard_result_insert_again"
            ) {
                actions.onInsertLastAgain()
            }
        }
    }

    private var barDivider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(width: 1, height: 20)
    }

    private func barButton(
        _ title: String,
        systemImage: String?,
        compact: Bool,
        isOn: Bool,
        isEnabled: Bool = true,
        hint: String = "",
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            typing.feedback.tap()
            action()
        } label: {
            Group {
                if compact, let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 16, weight: isOn ? .semibold : .regular))
                } else {
                    Text(title)
                        .font(.system(size: 15, weight: isOn ? .semibold : .regular))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(isOn ? palette.label : palette.secondaryLabel)
            .opacity(isEnabled ? 1 : 0.4)
            .padding(.horizontal, 8)
            .frame(minWidth: compact ? 36 : nil)
            .frame(height: barHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func toggleDrawer(_ target: Drawer) {
        let opens = drawer != target
        if opens { drawers.close() }
        drawer = opens ? target : nil
        if opens, target == .catchUp {
            // The transcript is read now, the first time it is wanted, and not before.
            actions.onCatchUpOpen?()
        }
    }

    // MARK: - Drawer (Catch-Up / Snippets)

    @ViewBuilder
    private func drawerView(_ drawer: Drawer) -> some View {
        switch drawer {
        case .catchUp:
            catchUpDrawer
        case .snippets:
            snippetsDrawer
        }
    }

    private static let catchUpFontSize: CGFloat = 13
    /// The height of one line of Catch-Up text.
    private static let catchUpLineHeight = UIFont.systemFont(ofSize: catchUpFontSize).lineHeight

    private var catchUpSummary: YapCatchUpSummary {
        recapEngine.summarize(turns: turns, window: selectedWindow, privacyLockEnabled: privacyLockEnabled)
    }

    private var catchUpDrawer: some View {
        let summary = catchUpSummary
        let canInsert = !summary.isPrivacyLocked && !summary.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Picker("Catch-Up window", selection: Binding(
                    get: { selectedWindow },
                    set: { window in
                        selectedWindow = window
                        actions.onCatchUpWindowChange?(window)
                    }
                )) {
                    ForEach(YapCatchUpWindow.allCases) { window in
                        Text(window.shortLabel).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 168)

                Spacer(minLength: 0)

                Button {
                    typing.feedback.tap()
                    actions.onInsertText(summary.shareableText + "\n")
                } label: {
                    Text("Insert")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.keyLabel)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(YapKeycapShape(palette: palette, cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(!canInsert)
                .opacity(canInsert ? 1 : 0.4)
                .accessibilityIdentifier("yap_keyboard_catchup_insert")
            }

            // The text area is cut to a whole number of lines, and scrolling comes to rest
            // on a bullet, so a line is never sliced through the middle. The scroll
            // indicator shows when there is more than fits.
            GeometryReader { proxy in
                let lineHeight = Self.catchUpLineHeight
                let lines = max(1, (proxy.size.height / lineHeight).rounded(.down))
                ScrollView(.vertical) {
                    catchUpBody(summary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 8)
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.visible)
                .scrollIndicatorsFlash(onAppear: true)
                .yapWithoutScrollEdgeEffect()
                .frame(height: lines * lineHeight, alignment: .top)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func catchUpBody(_ summary: YapCatchUpSummary) -> some View {
        if summary.isPrivacyLocked {
            Label("Privacy Lock is on. Turn it off in Yap to see Catch-Up.", systemImage: "lock.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondaryLabel)
        } else if summary.isEmpty {
            Text("Nothing was said in the last \(selectedWindow.displayTitle).")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondaryLabel)
        } else {
            // No gap between bullets: every row is then a whole number of text lines tall,
            // which is what lets the drawer stop on a line boundary.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(summary.bullets.prefix(4).enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(palette.secondaryLabel)
                        Text(bullet)
                            .foregroundStyle(palette.label)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: Self.catchUpFontSize))
                }
            }
            .scrollTargetLayout()
        }
    }

    private var snippetsDrawer: some View {
        Group {
            if snippets.isEmpty {
                Text("No snippets yet. Add some in Yap → Settings.")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.secondaryLabel)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Two rows that scroll sideways together, like the emoji keyboard.
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        snippetRow(startingAt: 0)
                        snippetRow(startingAt: 1)
                    }
                    .padding(.horizontal, 10)
                }
                .yapWithoutScrollEdgeEffect()
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func snippetRow(startingAt offset: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(stride(from: offset, to: snippets.count, by: 2)), id: \.self) { index in
                let snippet = snippets[index]
                Button {
                    typing.feedback.tap()
                    actions.onInsertText(snippet.expansion + " ")
                } label: {
                    Text(snippet.label)
                        .font(.system(size: 15))
                        .foregroundStyle(palette.keyLabel)
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(YapKeycapShape(palette: palette, cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 36)
    }

    // MARK: - Voice-Only Keyboard

    private var voiceDeck: some View {
        VStack(spacing: 0) {
            if !(isCompact && openDrawer != nil) {
                voicePad
                    .frame(minHeight: 44, maxHeight: .infinity)
            }
            utilityStrip
        }
        .padding(.top, YapKeyboardMetrics.topInset - rowGap / 2)
    }

    /// The row under the pad: Globe when the system asks for it, `,` `.` `?`, Space, Delete
    /// and Return. Keycaps like the system's, clicked and felt as a finger lands.
    private var utilityStrip: some View {
        HStack(spacing: 0) {
            if needsInputModeSwitchKey, let onNextKeyboard = actions.onNextKeyboard {
                YapMomentaryKey(
                    palette: palette, isFunction: true, insets: cellInsets,
                    onDown: { typing.feedback.keyDown(.modifier) },
                    action: onNextKeyboard
                ) {
                    Image(systemName: "globe")
                        .font(.system(size: 20))
                }
                .frame(width: 46)
                .accessibilityLabel("Next Keyboard")
                .accessibilityIdentifier("yap_keyboard_globe")
            }

            ForEach(YapQuickPunctuation.marks, id: \.self) { mark in
                YapMomentaryKey(
                    palette: palette, insets: cellInsets,
                    onDown: { typing.feedback.keyDown(.character) },
                    action: { insertPunctuation(mark) }
                ) {
                    Text(mark)
                        .font(.system(size: 22))
                        // A comma and a period sit low in their line: lifted to the key's middle.
                        .baselineOffset(mark == "?" ? 0 : 5)
                }
                .frame(width: isCompact ? 44 : 38)
                .accessibilityLabel(Self.punctuationName(mark))
                .accessibilityIdentifier("yap_keyboard_punctuation_\(Self.punctuationName(mark).lowercased().replacingOccurrences(of: " ", with: "_"))")
            }

            YapMomentaryKey(
                palette: palette, tone: palette.spaceTone, insets: cellInsets,
                onDown: { typing.feedback.keyDown(.space) },
                action: { actions.onInsertText(" ") }
            ) {
                Text("space")
                    .font(.system(size: 16))
                    .foregroundStyle(palette.spaceTone?.caption ?? palette.keySecondaryLabel)
            }
            .accessibilityLabel("Space")
            .accessibilityIdentifier("yap_keyboard_space")

            // A tap deletes a character. Held, it repeats, and after a second and a half
            // goes on to whole words, as on the system keyboard.
            YapRepeatingKey(
                palette: palette,
                tone: palette.deleteTone,
                insets: cellInsets,
                action: actions.onDeleteBackward,
                acceleratedAction: actions.onDeleteWord,
                haptic: { typing.feedback.keyDown(.delete) }
            ) {
                Image(systemName: "delete.left")
                    .font(.system(size: 21))
            }
            .frame(width: 50)
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("yap_keyboard_backspace")

            YapMomentaryKey(
                palette: palette, isFunction: true, tone: palette.returnTone, insets: cellInsets,
                onDown: { typing.feedback.keyDown(.modifier) },
                action: actions.onNewLine
            ) {
                Image(systemName: "return")
                    .font(.system(size: 19))
            }
            .frame(width: isCompact ? 84 : 64)
            .accessibilityLabel("Return")
            .accessibilityIdentifier("yap_keyboard_return")
        }
        .padding(.horizontal, YapKeyboardMetrics.keyGap / 2)
        .frame(height: rowCellHeight)
    }

    private func insertPunctuation(_ mark: String) {
        if let onInsertPunctuation = actions.onInsertPunctuation {
            onInsertPunctuation(mark)
        } else {
            actions.onInsertText(mark)
        }
    }

    private static func punctuationName(_ mark: String) -> String {
        switch mark {
        case ",": return "Comma"
        case ".": return "Period"
        case "?": return "Question Mark"
        default: return mark
        }
    }

    // MARK: - Dictation Pad (hold to talk, tap for hands-free)

    /// The corner radius of the pad: a keycap's, scaled up to its size.
    private var padRadius: CGFloat {
        isCompact ? 16 : 22
    }

    /// The pad: one large key. Hold it to talk, tap it for hands-free; cold, one tap opens
    /// Yap to wake the microphone. It is drawn as a keycap, the keyboard's own material,
    /// lit from above; the accent appears on it only while it is listening.
    private var voicePad: some View {
        let shape = RoundedRectangle(cornerRadius: padRadius, style: .continuous)
        let isLive = phase.isListening
        return shape
            .fill(isVoiceDown ? palette.keyPressed : palette.key)
            .overlay {
                // Lit from above, as a raised key is: a highlight that fades by the middle.
                shape
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(resolvedScheme == .dark ? 0.07 : 0.6), .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .opacity(isVoiceDown ? 0 : 1)
                    .allowsHitTesting(false)
            }
            .overlay {
                shape
                    .strokeBorder(
                        isLive ? YapTheme.accent.opacity(0.85) : palette.divider,
                        lineWidth: isLive ? 1.5 : 1 / max(displayScale, 1)
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: isLive ? YapTheme.accent.opacity(0.28) : Color.black.opacity(resolvedScheme == .dark ? 0.35 : 0.12),
                radius: isLive ? 7 : 1.5,
                x: 0,
                y: isLive ? 0 : 1
            )
            .overlay {
                padContent
                    .padding(.horizontal, 16)
                    .padding(.vertical, isCompact ? 4 : 10)
                    .allowsHitTesting(false)
            }
            .scaleEffect(isVoiceDown ? 0.985 : 1)
            .animation(.snappy(duration: 0.14), value: isVoiceDown)
            .animation(.snappy(duration: 0.22), value: isLive)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isVoiceDown) { _, state, _ in state = true }
                    .onChanged { followHold($0.translation) }
            )
            .onChange(of: isVoiceDown) { _, down in
                down ? voicePressBegan() : voicePressEnded()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(phase.micKey.accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { actions.onVoiceTap() }
            .accessibilityIdentifier("yap_keyboard_dictate_button")
            // Nothing else lives on this key: buttons on top of a press-and-hold surface
            // would fight it for the touch.
            .padding(cellInsets)
    }

    private func voicePressBegan() {
        guard !isShutterClosed else { return }
        holdTask?.cancel()
        isHolding = false
        throwsAway = false
        isBoundForDraft = false
        typing.feedback.tap()
        holdTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(YapBridgeTiming.holdThreshold * 1000)))
            guard !Task.isCancelled else { return }
            isHolding = true
            typing.feedback.holdBegan()
            actions.onVoiceHoldBegan()
        }
    }

    private func voicePressEnded() {
        guard !isShutterClosed else { return }
        holdTask?.cancel()
        holdTask = nil
        if isHolding {
            isHolding = false
            if throwsAway {
                throwsAway = false
                throwAway()
            } else if isBoundForDraft {
                isBoundForDraft = false
                actions.drafts?.onHoldInto()
            } else {
                actions.onVoiceHoldEnded()
            }
        } else {
            actions.onVoiceTap()
        }
    }

    /// While the microphone is held: a flick to the left arms throwing away what was said, and one
    /// upwards has it go into a draft.
    private func followHold(_ translation: CGSize) {
        let discards = isHolding && YapMicKeyGesture.discards(dx: translation.width, dy: translation.height)
        let drafts = isHolding && phase.isListening && offersDrafts && dictation.destination == .field
            && YapMicKeyGesture.drafts(dx: translation.width, dy: translation.height)
        guard throwsAway != discards || isBoundForDraft != drafts else { return }
        throwsAway = discards
        isBoundForDraft = drafts
        typing.feedback.selectionChanged(now: YapKeyboardTypingSession.now())
    }

    /// Stops listening and keeps nothing, and says so to the finger.
    private func throwAway() {
        actions.onVoiceCancel()
        typing.feedback.say(.discarded)
    }

    /// What ends a dictation that is held, and what becomes of it.
    private var releaseHint: String {
        if isBoundForDraft { return "Release to draft" }
        if !throwsAway, dictation.destination != .field { return "Release to finish" }
        return throwsAway ? "Release to discard" : "Release to insert"
    }

    @ViewBuilder
    private var padContent: some View {
        switch phase {
        case .ready:
            padIdle(
                symbol: phase.micKey.symbolName,
                showsDot: false,
                title: nil,
                caption: "Hold to Talk  ·  Tap for Hands-Free"
            )
        case .needsWake:
            padIdle(
                symbol: phase.micKey.symbolName,
                showsDot: true,
                title: "Open Yap to Wake Mic",
                caption: "One tap, then come straight back and hold to talk"
            )
        case .needsFullAccess:
            padIdle(
                symbol: phase.micKey.symbolName,
                showsDot: true,
                title: "Allow Full Access",
                caption: "Settings → Keyboards → Yap Keyboard"
            )
        case .connecting:
            padProgress(caption: "Starting…")
        case .processing:
            padProgress(caption: "Processing…")
        case .listening(let hold):
            padListening(hold: hold)
        }
    }

    /// The glyph in its well. A dot in the well's corner says a press leaves this app
    /// first, exactly as it does on the letter keyboard's Mic key.
    private func padGlyph(_ symbol: String, showsDot: Bool) -> some View {
        let side: CGFloat = isCompact ? 34 : 50
        return ZStack {
            Circle()
                .fill(palette.keyLabel.opacity(resolvedScheme == .dark ? 0.10 : 0.06))
            Circle()
                .strokeBorder(palette.divider, lineWidth: 1 / max(displayScale, 1))
            Image(systemName: symbol)
                .font(.system(size: isCompact ? 16 : 22, weight: .medium))
                .foregroundStyle(palette.keyLabel)
        }
        .frame(width: side, height: side)
        .overlay(alignment: .topTrailing) {
            if showsDot {
                Circle()
                    .fill(YapTheme.accent)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(palette.key, lineWidth: 1.5))
                    .offset(x: 1, y: -1)
            }
        }
    }

    @ViewBuilder
    private func padIdle(symbol: String, showsDot: Bool, title: String?, caption: String) -> some View {
        if isCompact {
            HStack(spacing: 12) {
                padGlyph(symbol, showsDot: showsDot)
                padLabels(title: title, caption: caption, alignment: .leading)
            }
        } else {
            VStack(spacing: title == nil ? 10 : 7) {
                HStack(spacing: 14) {
                    // Warm, the microphone sits in a level meter at rest: the same bars
                    // that move once it is listening. Cold there is no level to show.
                    if title == nil { padRestingLevel(mirrored: true) }
                    padGlyph(symbol, showsDot: showsDot)
                    if title == nil { padRestingLevel(mirrored: false) }
                }
                padLabels(title: title, caption: caption, alignment: .center)
            }
        }
    }

    /// Bar heights of the level meter at rest, from the microphone outward.
    private static let restingLevel: [CGFloat] = [14, 22, 10, 17, 8, 12, 6, 8, 4]

    /// One side of the resting level meter, fading away from the microphone.
    private func padRestingLevel(mirrored: Bool) -> some View {
        let heights = mirrored ? Array(Self.restingLevel.reversed()) : Self.restingLevel
        let count = heights.count
        return HStack(alignment: .center, spacing: 3.5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                // How far this bar is from the microphone, 0 at the well and 1 at the edge.
                let distance = Double(mirrored ? count - 1 - index : index) / Double(max(count - 1, 1))
                Capsule()
                    .fill(palette.keyLabel.opacity(0.22 - 0.15 * distance))
                    .frame(width: 3, height: height)
            }
        }
        .frame(height: 24)
        .accessibilityHidden(true)
    }

    private func padLabels(title: String?, caption: String, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            if let title {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.keyLabel)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(caption)
                .font(.system(size: 13, weight: title == nil ? .medium : .regular))
                .foregroundStyle(palette.keySecondaryLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private func padProgress(caption: String) -> some View {
        VStack(spacing: isCompact ? 4 : 10) {
            ProgressView()
                .tint(palette.keyLabel)
            Text(caption)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.keySecondaryLabel)
        }
    }

    /// Listening: the level across the pad, the words so far under it, and what ends it.
    private func padListening(hold: Bool) -> some View {
        VStack(spacing: isCompact ? 3 : 7) {
            if let instrument = customization.commandBar.waveform {
                YapInstrumentView(
                    instrument: instrument, level: audioLevel, isActive: true, tint: YapTheme.accent, ink: palette.keyLabel
                )
                .frame(width: 176, height: isCompact ? 18 : 40)
            } else {
                YapWaveformView(
                    level: audioLevel,
                    isActive: true,
                    barCount: isCompact ? 21 : 27,
                    tint: YapTheme.accent,
                    maxBarHeight: isCompact ? 16 : 34,
                    barWidth: 3,
                    spacing: 3.5
                )
            }
            if !isCompact {
                // The end of what has been heard: the newest words are the ones watched.
                Text(liveText.isEmpty ? "Listening…" : YapLiveTranscriptTail.tail(of: liveText))
                    .font(.system(size: 15))
                    .foregroundStyle(liveText.isEmpty ? palette.keySecondaryLabel : palette.keyLabel)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("yap_keyboard_live_text")
            }
            HStack(spacing: 6) {
                YapLiveDot(size: 6)
                Text(hold ? releaseHint : "Tap to finish")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.keySecondaryLabel)
            }
        }
    }
}
