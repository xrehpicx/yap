import SwiftUI
import UIKit
import YapCore

/// Keyboard Studio → Keycap Craft & Legends: what the keys are made of and what is printed on
/// them. Color, shape and legends are each chosen without the others.
struct YapStudioCraftView: View {
    var body: some View {
        YapStudioHost { YapStudioCraftPage(session: $0) }
    }
}

private struct YapStudioCraftPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme

    private var craft: YapKeycapCraftConfig { session.customization.craft }
    private var look: YapStudioLook { session.look(model: model, isSystemDark: colorScheme == .dark) }
    private var variant: YapKeyboardThemeVariant { craft.variant(theme: look.theme, isDark: look.isDark) }

    var body: some View {
        YapStudioPage(title: "Keycap Craft & Legends", session: session) {
            colorwaySection
            capSection
            legendSection
            accentSection
            lightSection
            detailSection
        }
        .yapSettingsPage()
    }

    private func look(_ edit: (inout YapStudioLook) -> Void) -> YapStudioLook {
        var next = look
        edit(&next)
        return next
    }

    // MARK: - Colorway

    /// The colors are a theme's. Choosing one here is choosing the keyboard's theme, so the two
    /// never disagree.
    private var colorwaySection: some View {
        Section {
            YapStudioStrip(
                title: "Colorway", note: "The colors of the whole keyboard. This is the same choice as Theme.", options: YapKeyboardThemeID.allCases,
                selection: Binding(get: { look.theme }, set: { session.setTheme($0) }), name: \.displayName
            ) { theme in
                // F has the mark to find home by, where there are no letters.
                YapStudioKeyTile(look: look { $0.theme = theme }, letters: ["f"])
                    .overlay(alignment: .bottomTrailing) {
                        let accent = YapKeyboardTheme.variant(theme, isDark: look.isDark).accent
                        Circle()
                            .fill(Color(uiColor: UIColor(accent)))
                            .frame(width: 8, height: 8)
                            .padding(6)
                    }
            }
            .yapSettingRow("studio_colorway")
            if variant.hidesLetterLegends {
                YapBlankCanvasStrip(look: look, mode: Binding(get: { session.canvas }, set: { session.setCanvas($0) }))
            }
        } footer: {
            Text("Glass Blank, Phantom and Blank print no letters, for typing by touch. Phantom hides the letter keys completely; only Space, Return and the other function keys show.")
        }
    }

    // MARK: - Cap

    private var capSection: some View {
        Section {
            YapStudioStrip(
                title: "Cap Profile", note: profileNote, options: YapKeycapProfile.orNone,
                selection: session.binding(\.craft.profile), name: { $0?.studioTitle ?? "Theme’s Own" }
            ) { profile in
                YapStudioKeyTile(look: look {
                    $0.customization.craft.profile = profile
                    // Phantom has no letter caps to show the shape on. Glass Blank is the same glass.
                    if variant.hidesKeycaps { $0.theme = .glassBlank }
                })
            }
            .yapSettingRow("studio_cap_profile")

            DisclosureGroup {
                HStack {
                    Button("Flat") { session.change { $0.craft.rowSculpt = .flat } }
                        .disabled(craft.rowSculpt == .flat)
                    Button("Cherry") { session.change { $0.craft.rowSculpt = .cherry } }
                        .disabled(craft.rowSculpt == .cherry)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                sculpt("Top Row", \.top)
                sculpt("Home Row", \.home)
                sculpt("Bottom Row", \.bottom)
                sculpt("Space Row", \.space)
            } label: {
                YapStudioValueRow(
                    title: "Row Sculpt", note: "Shades each row so it looks angled, like the keys of a mechanical keyboard",
                    value: sculptName
                )
            }
            .yapSettingRow("studio_row_sculpt")

            DisclosureGroup {
                seam("Gap Between Keys", "The space from one key to the next", \.keyGap, YapKeyLayoutOptions.keyGapRange, usual: 6) { "\(Self.points($0))" }
                seam("Corner Radius", "How round the corners of the keys are", \.cornerRadius, YapSeamTuning.cornerRadiusRange, usual: variant.cornerRadius) { "\(Self.points($0))" }
                seam("Frost & Tint", "How much of the theme’s color covers the glass behind the keys", \.frostTint, 0...1, usual: 0.5) { "\(Int(($0 * 100).rounded()))%" }
                Button("Use the Theme’s Own") { session.change { $0.craft.seams = YapSeamTuning() } }
                    .disabled(craft.seams == YapSeamTuning())
            } label: {
                YapStudioValueRow(
                    title: "Seams & Corners", note: "Key spacing, corner roundness and background tint",
                    value: craft.seams == YapSeamTuning() ? "Theme’s Own" : "Custom"
                )
            }
            .yapSettingRow("studio_seams")

            Toggle(isOn: Binding(get: { craft.patinaEnabled }, set: { session.setPatina($0) })) {
                YapStudioLabel(
                    title: "Patina", note: "Keycap wear: the keys you press most slowly take on a polished shine, like a well-loved keyboard"
                )
            }
            .yapSettingRow("studio_patina")
            if craft.patinaEnabled {
                Button("Start Over with New Keycaps") {
                    YapHaptics.light()
                    session.polishKeys()
                }
                .disabled(session.wear.patina.counts.isEmpty)
            }
        } header: {
            Text("Keycaps")
        } footer: {
            if craft.patinaEnabled {
                Text(session.wear.patina.counts.isEmpty
                    ? "The preview shows keys after months of typing. Yours start out new. Only how often each key is pressed is counted, on this iPhone, and never in a password field."
                    : "Only how often each key is pressed is counted, on this iPhone, and never in a password field.")
            }
        }
    }

    private var profileNote: String {
        let what: String
        switch craft.profile {
        case nil: what = "as the theme has it"
        case .flatGlass: what = "smooth and flat, like the iPhone’s own keys"
        case .sculptedBevel: what = "raised keys with sloped edges"
        case .pbtDish: what = "thick plastic keys with a hollow top and a front wall"
        case .hairline: what = "flat keys with a thin outline"
        case .machinedMetal: what = "milled metal with a bright cut edge"
        case .lacquerGloss: what = "a dome under deep gloss, with light on top"
        }
        return "The shape of every key: \(what)."
    }

    private var sculptName: String {
        switch craft.rowSculpt {
        case .flat: return "Flat"
        case .cherry: return "Cherry"
        default: return "Custom"
        }
    }

    private func sculpt(_ title: String, _ row: WritableKeyPath<YapRowSculpt, Double>) -> some View {
        YapStudioSlider(
            title: title, value: "\(Int(craft.rowSculpt[keyPath: row].rounded()))°",
            position: session.binding((\YapKeyboardCustomization.craft.rowSculpt).appending(path: row), isContinuous: true),
            range: YapRowSculpt.range, onEnd: session.flush
        )
    }

    private func seam(
        _ title: String, _ note: String, _ value: WritableKeyPath<YapSeamTuning, Double?>, _ range: ClosedRange<Double>, usual: Double,
        text: (Double) -> String
    ) -> some View {
        YapStudioSlider(
            title: title, note: note, value: craft.seams[keyPath: value].map(text) ?? "Theme’s Own",
            position: Binding(
                get: { craft.seams[keyPath: value] ?? usual },
                set: { position in session.change(isContinuous: true) { $0.craft.seams[keyPath: value] = position } }
            ),
            range: range, onEnd: session.flush
        )
    }

    private static func points(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(0...1)))) pt"
    }

    // MARK: - Legends

    private var isGraduated: Bool { craft.legendStyle == .graduatedBlank }

    private var legendSection: some View {
        Section {
            YapStudioStrip(
                title: "Legend Pack", note: "The typeface of the letters on the keys", options: YapLegendFontPack.orNone,
                selection: session.binding(\.craft.legendFont), name: { $0?.studioTitle ?? "Theme’s Own" }
            ) { pack in
                // R is where the faces differ most.
                YapStudioKeyTile(look: legible { $0.legendFont = pack }, letters: ["r"])
            }
            .yapSettingRow("studio_legend_pack")

            YapStudioStrip(
                title: "Legend Position", note: "Where on each key its letter is printed", options: [nil, .centered, .cherryTopLeft, .bottomCenter, .sidePrint],
                selection: Binding(
                    get: { isGraduated ? .centered : craft.legendStyle },
                    set: { style in session.change { $0.craft.legendStyle = style } }
                ),
                name: { $0?.studioTitle ?? "Theme’s Own" }
            ) { style in
                // A side print needs a front wall to be on.
                YapStudioKeyTile(look: legible {
                    $0.legendStyle = style ?? .centered
                    if style == .sidePrint, $0.profile?.hasFrontWall != true { $0.profile = .pbtDish }
                })
            }
            .yapSettingRow("studio_legend_position")

            YapStudioPicker("Letter Case", YapLegendCaseBehavior.orNone, selection: session.binding(\.craft.caseBehavior),
                            note: "Whether the keys show capitals or small letters. What you type stays the same.") {
                $0?.studioTitle ?? "Theme’s Own"
            }
            .yapSettingRow("studio_letter_case")

            YapStudioPicker("Sub-Legends", YapSubLegendDensity.orNone, selection: session.binding(\.craft.subLegends),
                            note: "Prints a small number or symbol in the corner of the letter keys. For looks: 123 still types them.") {
                $0?.studioTitle ?? "Theme’s Own"
            }
            .yapSettingRow("studio_sub_legends")

            Toggle(isOn: Binding(
                get: { isGraduated },
                set: { isOn in session.change { $0.craft.legendStyle = isOn ? .graduatedBlank : nil } }
            )) {
                YapStudioLabel(
                    title: "Graduated Blank", note: "Fades each letter off its key as you get better at hitting it, to teach you to type by touch"
                )
            }
            .yapSettingRow("studio_graduated_blank")
        } header: {
            Text("Letters on the Keys")
        } footer: {
            Text(legendNote)
        }
    }

    private var legendNote: String {
        let profile = craft.profile ?? YapKeycapProfile.allCases.first { $0.surface == variant.surface } ?? .flatGlass
        if craft.legendStyle == .sidePrint, !profile.hasFrontWall {
            return "Side Print needs a keycap with a front wall. On \(profile.studioTitle) the letters sit along the near edge instead; choose PBT Dish or Sculpted Bevel for the real thing."
        }
        return "“Legend” is the keyboard maker’s word for what is printed on a key. Choosing a position prints letters on the blank themes too."
    }

    /// The look for a tile that is about its legend, which a blank theme would not show.
    private func legible(_ edit: (inout YapKeycapCraftConfig) -> Void) -> YapStudioLook {
        look {
            if $0.customization.craft.legendStyle == nil || isGraduated { $0.customization.craft.legendStyle = .centered }
            edit(&$0.customization.craft)
        }
    }

    // MARK: - Artisans and accents

    private var accentSection: some View {
        Section {
            artisan(.return)
                .yapSettingRow("studio_artisans")
            artisan(.space)
            artisan(.mic)

            accent("Action Key", .returnKey)
                .yapSettingRow("studio_accents")
            accent("Space Bar", .space)
            accent("Delete Key", .delete)
        } header: {
            Text("Artisans & Accents")
        } footer: {
            Text("An artisan turns one key into brass, resin or a camera’s steel shutter button. An accent changes the color of one key and leaves the rest of the theme alone. All seven function keys can be styled under Theme.")
        }
    }

    private func artisan(_ slot: YapArtisanSlot) -> some View {
        YapStudioPicker("Artisan \(slot.studioTitle)", YapArtisanMaterial.allCases, selection: Binding(
            get: { craft.artisans[slot] },
            set: { material in session.change { $0.craft.artisans[slot] = material } }
        ), name: \.studioTitle)
    }

    /// One of the function keys, which are kept in one place and all listed under Theme.
    private func accent(_ title: String, _ key: YapFunctionKey) -> some View {
        let style = craft.functionKeys[key]
        let now = variant.keycap(key, style: style, increaseContrast: false)?.fill ?? variant.finish(for: key).fill
        return HStack {
            ColorPicker(title, selection: Binding(
                get: { Color(uiColor: UIColor(now.opacity(1))) },
                set: { picked in
                    guard let tint = YapAccentTint(picked) else { return }
                    session.change(isContinuous: true) { $0.craft.functionKeys[key].color = .custom(hex: tint.hex) }
                }
            ), supportsOpacity: false)
            if !style.isMatchTheme {
                Button {
                    session.change { $0.craft.functionKeys.reset(key) }
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Use the theme’s color for the \(title)")
            }
        }
    }

    // MARK: - Light and ink

    private var lightSection: some View {
        Section {
            YapStudioPicker("Reactive Ink", YapReactiveInk.allCases, selection: session.binding(\.craft.reactiveInk, showing: .press),
                note: "The key you just tapped glows for a moment", name: \.studioTitle)
                .yapSettingRow("studio_reactive_ink")
            Toggle(isOn: session.binding(\.craft.underglow.isEnabled, showing: .voice)) {
                YapStudioLabel(title: "Underglow", note: "Soft light behind the keys while Yap is listening to you")
            }
                .yapSettingRow("studio_underglow")
            if craft.underglow.isEnabled {
                YapStudioSlider(
                    title: "Glow Strength", value: "\(Int((craft.underglow.intensity * 100).rounded()))%",
                    position: session.binding(\.craft.underglow.intensity, isContinuous: true, showing: .voice), range: 0...1,
                    onEnd: session.flush
                )
            }
        } header: {
            Text("Light & Ink")
        } footer: {
            Text(craft.underglow.isEnabled && !variant.trayIsDark
                ? "Underglow only shows on a dark keyboard. This theme is light just now."
                : "Choose one to see it on the keyboard above. Underglow only shows on a dark keyboard.")
        }
    }

    // MARK: - Space, callouts and the bar

    private var detailSection: some View {
        Section {
            YapStudioPicker("Engraved Spacebar", YapEngravedSpacebar.Mode.allCases, selection: Binding(
                get: { craft.spacebar.mode },
                set: { mode in
                    session.change { $0.craft.spacebar.mode = mode }
                    if mode == .liveVUHairline { session.show(.voice) }
                }
            ), note: "What is printed on Space: nothing, your own words, the language, or a line that moves with your voice", name: \.studioTitle)
                .yapSettingRow("studio_spacebar")
            if craft.spacebar.mode == .customText {
                TextField("Engraving", text: Binding(
                    get: { craft.spacebar.text },
                    set: { text in session.change(isContinuous: true) { $0.craft.spacebar.setText(text) } }
                ), prompt: Text("What to engrave"))
                    .submitLabel(.done)
                    .onSubmit { session.flush() }
            }

            YapStudioStrip(
                title: "Callout Style", note: "The bubble that pops up above a key when you tap it", options: YapKeyCalloutStyle.allCases,
                selection: session.binding(\.craft.callout, showing: .press), tile: CGSize(width: 68, height: 84),
                name: \.studioTitle
            ) { style in
                YapStudioKeyTile(look: legible { $0.callout = style }, letters: ["g", "f", "h"], isPressed: true)
            }
            .yapSettingRow("studio_callout")

            YapStudioPicker("Suggestion Bar", YapSuggestionBarDress.allCases, selection: session.binding(\.craft.suggestionDress),
                note: "How the suggested words above the keys are drawn", name: \.studioTitle)
                .yapSettingRow("studio_suggestion_dress")

            Toggle(isOn: session.binding(\.craft.hapticHoming)) {
                YapStudioLabel(
                    title: "Haptic Homing", note: "Feel a tick as your finger slides over \(homingKeys), so you know where you are without looking"
                )
            }
            .yapSettingRow("studio_haptic_homing")
        } header: {
            Text("Details")
        }
    }

    private var homingKeys: String {
        session.customization.layout.alphaLayout.homingKeys.map { $0.uppercased() }.joined(separator: " and ")
    }
}

extension YapAccentTint {
    /// `nil` for a color with no red, green and blue of its own.
    init?(_ color: Color) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: nil) else { return nil }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        self.init(byte(red) << 16 | byte(green) << 8 | byte(blue))
    }
}

// MARK: - Blank Canvas & Trails

/// Keyboard Studio → Blank Canvas & Trails: what shows where there are no letters, and the
/// trail behind a finger that slides to type.
struct YapStudioCanvasView: View {
    var body: some View {
        YapStudioHost { YapStudioCanvasPage(session: $0) }
    }
}

private struct YapStudioCanvasPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme

    private static let blankThemes: [YapKeyboardThemeID] = [.blank, .glassBlank, .phantomGlass]

    private var look: YapStudioLook { session.look(model: model, isSystemDark: colorScheme == .dark) }
    private var isBlank: Bool {
        session.customization.craft.variant(theme: look.theme, isDark: look.isDark).hidesLetterLegends
    }

    var body: some View {
        YapStudioPage(title: "Blank Canvas & Trails", session: session, showsGlide: true) {
            canvasSection
            trailSection
            physicsSection
        }
        .yapSettingsPage()
    }

    // MARK: Canvas

    private var canvasSection: some View {
        Section {
            YapBlankCanvasStrip(
                look: look, mode: Binding(get: { session.canvas }, set: { session.setCanvas($0) })
            )
            .yapSettingRow("studio_blank_canvas")
            if !isBlank {
                HStack {
                    ForEach(Self.blankThemes) { theme in
                        Button(theme.displayName) {
                            YapHaptics.light()
                            session.setTheme(theme)
                            if session.customization.craft.legendStyle != nil {
                                session.change { $0.craft.legendStyle = nil }
                            }
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .lineLimit(1)
            }
        } header: {
            Text("Blank Canvas")
        } footer: {
            Text(isBlank
                ? "It is faint on purpose, so it never gets in the way of typing."
                : "Only blank themes show this, and yours prints letters. Choose a blank theme above to see it.")
        }
    }

    // MARK: Trail

    private var trailSection: some View {
        Section {
            Button {
                YapHaptics.light()
                session.matchTrailToTheme()
            } label: {
                HStack {
                    YapStudioLabel(title: "Match Theme", note: "Uses the shape and color made for \(look.theme.displayName)")
                    Spacer()
                    if matchesTheme {
                        Image(systemName: "checkmark").foregroundStyle(YapTheme.accent)
                    }
                }
            }
            .accessibilityAddTraits(matchesTheme ? .isSelected : [])
            .accessibilityIdentifier("studio_trail_match_theme")

            YapStudioStrip(
                title: "Swipe Trail Style", note: "The ribbon that follows your finger when you swipe to type", options: Self.shapes,
                selection: Binding(get: { session.drawnTrail.shape }, set: { shape in session.changeTrail { $0.shape = shape } }),
                tile: CGSize(width: 84, height: 56), name: \.title
            ) { shape in
                YapStudioTrailTile(look: {
                    var next = look
                    next.trail.shape = shape
                    return next
                }())
            }
            .yapSettingRow("studio_trail_style")

            Button {
                YapHaptics.light()
                // The color is a choice of its own, and stays.
                session.changeTrail {
                    let color = $0.color
                    $0 = .subtle
                    $0.color = color
                }
            } label: {
                HStack {
                    YapStudioLabel(title: "Make It Subtle", note: "Switches to a thin, faint trail. Your color stays.")
                    Spacer()
                    if isSubtle {
                        Image(systemName: "checkmark").foregroundStyle(YapTheme.accent)
                    }
                }
            }
            .accessibilityAddTraits(isSubtle ? .isSelected : [])
            .yapSettingRow("studio_trail_subtle")

            SwipeTrailColorRow(
                color: Binding(get: { model.keyboardPreferences.glideTrailColor }, set: { session.setTrailColor($0) }),
                variant: YapKeyboardTheme.variant(look.theme, isDark: look.isDark), isGlideOn: model.keyboardPreferences.glideTyping,
                themeColor: session.trailFollowsTheme ? YapKeyboardTheme.signatureTrail(for: look.theme).color : .themeAccent
            )
        } header: {
            Text("Swipe Trail")
        } footer: {
            Text("For a quiet trail that never glows, choose Hairline, Mist, Whisper Dots, Key Wake or Graphite.")
        }
    }

    /// The quiet ones first.
    private static let shapes = YapGlideTrailShape.allCases.filter(\.isMinimal) + YapGlideTrailShape.allCases.filter { !$0.isMinimal }

    private var matchesTheme: Bool {
        session.trailFollowsTheme && model.keyboardPreferences.glideTrailColor == .themeAccent
    }

    private var isSubtle: Bool {
        let trail = session.drawnTrail, subtle = YapGlideTrailStyle.subtle
        return trail.shape == subtle.shape && trail.physics == subtle.physics && trail.width == subtle.width
    }

    // MARK: Physics

    private var physicsSection: some View {
        Section {
            Picker("Trail Width", selection: Binding(
                get: { session.drawnTrail.width }, set: { width in session.changeTrail { $0.width = width } }
            )) {
                ForEach(YapGlideTrailWidth.allCases) { Text($0.title).tag($0) }
            }
            slider("Opacity", "How solid the trail looks", \.opacity, YapGlideTrailPhysics.opacityRange) { "\(Int(($0 * 100).rounded()))%" }
                .yapSettingRow("studio_trail_physics")
            slider("Decay", "How long it stays before it fades away", \.decaySeconds, YapGlideTrailPhysics.decayRange) { "\(Int(($0 * 1_000).rounded())) ms" }
            slider("Taper", "How much it thins out toward its tail", \.taper, YapGlideTrailPhysics.taperRange) { "\(Int(($0 * 100).rounded()))%" }
            Toggle(isOn: session.binding(\.craft.glideTrailNodes)) {
                YapStudioLabel(title: "Glide Trail Nodes", note: "After a swipe, a ring opens on each letter Yap read from it")
            }
            .yapSettingRow("studio_trail_nodes")
        } header: {
            Text("How the Trail Looks and Fades")
        }
    }

    private func slider(
        _ title: String, _ note: String, _ value: WritableKeyPath<YapGlideTrailPhysics, Double>, _ range: ClosedRange<Double>,
        text: (Double) -> String
    ) -> some View {
        YapStudioSlider(
            title: title, note: note, value: text(session.drawnTrail.physics[keyPath: value]),
            position: Binding(
                get: { session.drawnTrail.physics[keyPath: value] },
                set: { position in session.changeTrail(isContinuous: true) { $0.physics[keyPath: value] = position } }
            ),
            range: range, onEnd: session.flush
        )
    }
}
