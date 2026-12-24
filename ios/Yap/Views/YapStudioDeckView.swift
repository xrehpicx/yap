import SwiftUI
import YapCore

/// Keyboard Studio → Ergonomics, Reed & Layouts: how much of the screen is keyboard, which
/// letters are where, and how the keys sit under a thumb.
struct YapStudioErgonomicsView: View {
    var body: some View {
        YapStudioHost { YapStudioErgonomicsPage(session: $0) }
    }
}

private struct YapStudioErgonomicsPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @State private var isCalibrating = false
    @State private var pinnedText = ""

    private var layout: YapKeyLayoutOptions { session.customization.layout }

    var body: some View {
        YapStudioPage(title: "Ergonomics, Reed & Layouts", session: session, followsBlend: true) {
            reedSection
            lettersSection
            reachSection
            rowSection
            dragSection
            spaceSection
        }
        .yapSettingsPage()
        .fullScreenCover(isPresented: $isCalibrating) {
            YapThumbArcCalibratorView(session: session)
        }
    }

    // MARK: - Reed and the blend

    /// Where Reed is on the slider: the middle of its part.
    private static let reedBlend = 0.5

    private var blend: Double { session.customization.fusion.blend(for: model.keyboardPreferences.defaultDeckMode) }
    private var posture: YapVoiceKeyBlend.Posture { YapVoiceKeyBlend.posture(blend) }
    private var isReed: Bool { session.customization.fusion.blend != nil && posture == .reed }

    private var reedSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { isReed },
                set: { isOn in session.change { $0.fusion.blend = isOn ? Self.reedBlend : nil } }
            )) {
                YapStudioLabel(
                    title: "Reed One-Row Mode", note: "Shrinks the keyboard to one compact row, to see more of your app"
                )
            }
            .yapSettingRow("studio_reed")

            VStack(alignment: .leading, spacing: 4) {
                YapStudioValueRow(
                    title: "Voice and Keys", note: "Drag toward the side you use more: a big dictation pad, or all the letters",
                    value: session.customization.fusion.blend == nil ? "Follows Keyboard Mode" : posture.studioTitle
                )
                .accessibilityHidden(true)
                Slider(value: Binding(
                    get: { blend },
                    set: { position in
                        let before = posture
                        session.change(isContinuous: true) { $0.fusion.blend = position }
                        if YapVoiceKeyBlend.posture(position) != before { YapHaptics.light() }
                    }
                ), in: 0...1) { isEditing in
                    if !isEditing { session.flush() }
                }
                .accessibilityLabel("Voice and Keys")
                .accessibilityValue(posture.studioTitle)
                HStack {
                    Text("Voice-Only")
                    Spacer()
                    Text("Reed")
                    Spacer()
                    Text("Full Keyboard")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            .padding(.vertical, 2)
            .yapSettingRow("studio_blend")

            if session.customization.fusion.blend != nil {
                Button("Follow Keyboard Mode") { session.change { $0.fusion.blend = nil } }
            }
        } footer: {
            Text("On the keyboard, pull down on the suggestion bar to shrink to Reed’s row, and pull up for the full keyboard. In passwords, web addresses and codes the full keyboard opens by itself.")
        }
    }

    // MARK: - Letters

    private var lettersSection: some View {
        Section {
            YapStudioPicker("Letter Layout", YapKeyboardAlphaLayout.allCases, selection: session.binding(\.layout.alphaLayout),
                            note: "The order of the letters, such as QWERTY or Dvorak", name: \.title)
                .yapSettingRow("studio_letter_layout")
            YapStudioPicker("Top Row", TopRow.allCases, selection: topRow, note: "An extra row of keys above the letters", name: \.title)
                .yapSettingRow("studio_top_row")
            if topRow.wrappedValue == .pinned {
                TextField("Pinned Keys", text: $pinnedText, prompt: Text("— … → @me"))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onChange(of: pinnedText) { _, text in
                        session.change(isContinuous: true) { $0.layout.extraRows = [.pinned(Self.keys(in: text))] }
                    }
                    .onSubmit { session.flush() }
            }
        } header: {
            Text("Letters")
        } footer: {
            if topRow.wrappedValue == .pinned {
                Text("Up to \(YapExtraKeyRow.maximumPinnedKeys) keys with a space between them. Each types all of its text.")
            } else if layout.alphaLayout == .ortholinear {
                Text("Ortholinear is QWERTY in straight columns, with no stagger from row to row.")
            }
        }
        .onAppear { pinnedText = Self.pinned(in: layout).joined(separator: " ") }
    }

    private enum TopRow: String, CaseIterable {
        case none, number, programmer, terminal, pinned

        var title: String {
            switch self {
            case .none: return "None"
            case .number: return "Number Row"
            case .programmer: return "Programmer Row"
            case .terminal: return "Terminal Row"
            case .pinned: return "Pinned Keys"
            }
        }
    }

    /// The number row is kept with the keyboard's ergonomics and the others with the layout.
    /// Only one of them is up at a time.
    private var topRow: Binding<TopRow> {
        Binding(
            get: {
                switch layout.extraRows.first {
                case .programmer: return .programmer
                case .terminal: return .terminal
                case .pinned: return .pinned
                case nil: return session.showsNumberRow ? .number : .none
                }
            },
            set: { row in
                session.setNumberRow(row == .number)
                session.change {
                    switch row {
                    case .none, .number: $0.layout.extraRows = []
                    case .programmer: $0.layout.extraRows = [.programmer]
                    case .terminal: $0.layout.extraRows = [.terminal]
                    case .pinned: $0.layout.extraRows = [.pinned(Self.keys(in: pinnedText))]
                    }
                }
            }
        )
    }

    private static func pinned(in layout: YapKeyLayoutOptions) -> [String] {
        if case .pinned(let keys)? = layout.extraRows.first { return keys }
        return ["—", "…", "•", "→"]
    }

    private static func keys(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).prefix(YapExtraKeyRow.maximumPinnedKeys)
            .map { String($0.prefix(YapExtraKeyRow.maximumPinnedLength)) }
    }

    // MARK: - Reach

    private var reachSection: some View {
        Section {
            Button {
                isCalibrating = true
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Thumb Arc")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text("Curves the letter rows to follow your thumb. Tap, then sweep your thumb once to set it.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(layout.thumbArc.map { $0.hand == .right ? "Right Thumb" : "Left Thumb" } ?? "Off")
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .yapSettingRow("studio_thumb_arc")

            Toggle(isOn: session.binding(\.layout.splitsDeck)) {
                YapStudioLabel(
                    title: "Split Deck", note: "Moves the keys to the left and right edges for two thumbs, with the microphone between them. Needs a Pro Max, or an iPhone on its side."
                )
            }
            .yapSettingRow("studio_split_deck")

            YapStudioSlider(
                title: "Keyboard Height", note: "Makes every key taller or shorter", value: "\(Int((layout.heightScale * 100).rounded()))%",
                position: session.binding(\.layout.heightScale, isContinuous: true), range: YapKeyLayoutOptions.heightScaleRange,
                onEnd: session.flush
            )
            .yapSettingRow("studio_height")
            YapStudioSlider(
                title: "Chin-Lift", note: "Adds space below the bottom row, so your thumb doesn’t have to bend as far", value: "\(Int(layout.chinLiftPt.rounded())) pt",
                position: session.binding(\.layout.chinLiftPt, isContinuous: true), range: YapKeyLayoutOptions.chinLiftRange,
                onEnd: session.flush
            )
            .yapSettingRow("studio_chin_lift")
            Button("Standard Height") {
                session.change {
                    $0.layout.heightScale = 1
                    $0.layout.chinLiftPt = 0
                }
            }
            .disabled(layout.heightScale == 1 && layout.chinLiftPt == 0)

            NavigationLink {
                YapStudioKeySizePage(session: session)
            } label: {
                let count = layout.keySizeBias.count
                YapStudioValueRow(
                    title: "Key-Size Bias", note: "Gives letters you often miss a bigger touch area. The keys look the same.",
                    value: count == 0 ? "Off" : count == 1 ? "1 key" : "\(count) keys"
                )
            }
            .yapSettingRow("studio_key_size_bias")
        } header: {
            Text("Reach")
        } footer: {
            if layout.splitsDeck, layout.thumbArc != nil {
                Text("While the keys are split, they don’t follow your Thumb Arc.")
            }
        }
    }

    // MARK: - Space

    private var rowSection: some View {
        Section {
            YapStudioPicker("Left of Space", YapBottomRowSlot.orNone, selection: session.binding(\.layout.leftOfSpace)) {
                $0?.studioTitle ?? "None"
            }
            .yapSettingRow("studio_space_slots")
            YapStudioPicker("Right of Space", YapBottomRowSlot.orNone, selection: session.binding(\.layout.rightOfSpace)) {
                $0?.studioTitle ?? "None"
            }
        } header: {
            Text("Beside Space")
        } footer: {
            Text("Adds a key next to the space bar for something you type a lot. Space gets a little narrower.")
        }
    }

    // MARK: - Dragging

    private var preferences: YapKeyboardPreferences { model.keyboardPreferences }

    private var dragSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { preferences.holdSpaceLens },
                set: { isOn in model.updateKeyboardPreferences { $0.holdSpaceLens = isOn } }
            )) {
                YapStudioLabel(
                    title: "Hold-Space Lens",
                    note: "Hold Space, or slide along it, to see your text enlarged above the keys while you move the cursor"
                )
            }
            .disabled(!preferences.spacebarTrackpad)
            .yapSettingRow("studio_hold_space_lens")

            YapStudioPicker(
                "Drag & Scrub Animation", [nil] + YapDragAnimationStyle.allCases.map(Optional.some),
                selection: Binding(
                    get: { preferences.dragAnimationStyle },
                    set: { style in model.updateKeyboardPreferences { $0.dragAnimationStyle = style } }
                ),
                note: Self.dragNote(preferences), name: { $0?.title ?? "Match Theme" }
            )
            .yapSettingRow("studio_drag_animation")
        } header: {
            Text("Space & Delete Drags")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !preferences.spacebarTrackpad {
                    Text("The Lens needs Spacebar Cursor Trackpad, in Keyboard settings.")
                }
                Text("In the Lens, slide sideways to move. Slide higher to go by word, clause or sentence. Rest on a word to pick it up, then slide to move it, or drag it off the top to delete it. Words that glow may be typos: flick to one, then slide up to pick another.")
                Text("The animation shows when you drag left from ⌫ or slide along Space. With Reduce Motion, and in password and code fields, it is always Rule, which never shows your text.")
            }
        }
    }

    /// What the choice looks like, in a line.
    private static func dragNote(_ preferences: YapKeyboardPreferences) -> String {
        if let style = preferences.dragAnimationStyle { return style.detail }
        let theme = preferences.customization.craft.colorway ?? preferences.themeID
        let style = YapDragAnimationStyle.themeDefault(isBlankGlass: theme.isBlankGlass)
        return "\(style.title) with this theme: \(style.detail.prefix(1).lowercased() + style.detail.dropFirst())"
    }

    private var hasRadialKey: Bool { layout.leftOfSpace == .radialPunctuation || layout.rightOfSpace == .radialPunctuation }

    private var spaceSection: some View {
        Section {
            YapStudioRadialEditor(key: session.binding(\.layout.radialKey, isContinuous: true))
                .yapSettingRow("studio_radial_key")
            if !hasRadialKey {
                Button("Put It Right of Space") {
                    YapHaptics.light()
                    session.change { $0.layout.rightOfSpace = .radialPunctuation }
                }
            }
            Button("Usual Marks") { session.change { $0.layout.radialKey = .default } }
                .disabled(layout.radialKey == .default)
        } header: {
            Text("Radial Punctuation Key")
        } footer: {
            Text("One key for nine punctuation marks. Tap it for the mark in the middle, or press, slide toward one of the eight around it and let go. Tap a mark above to change it.")
        }
    }
}

/// The nine marks where they are on the key, each one a field.
private struct YapStudioRadialEditor: View {
    @Binding var key: YapRadialPunctuationKey

    private static let reach: CGFloat = 78
    private static let places = [
        "up", "up and right", "right", "down and right", "down", "down and left", "left", "up and left"
    ]

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(width: 2 * Self.reach + 48, height: 2 * Self.reach + 48)
            ForEach(0..<YapRadialPunctuationKey.sectorCount, id: \.self) { sector in
                let angle = Double(sector) * .pi / 4
                field(Binding(
                    get: { key.marks[sector] },
                    set: { mark in key.setMark(mark, at: sector) }
                ), label: "Mark \(Self.places[sector])")
                .offset(x: Self.reach * sin(angle), y: -Self.reach * cos(angle))
            }
            field(Binding(get: { key.center }, set: { mark in if !mark.isEmpty { key.center = mark } }), label: "Middle mark")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    /// Holds one character: the last one typed.
    private func field(_ mark: Binding<String>, label: String) -> some View {
        TextField(label, text: Binding(
            get: { mark.wrappedValue },
            set: { typed in
                guard let last = typed.last(where: { !$0.isWhitespace }) else { return }
                mark.wrappedValue = String(last)
            }
        ))
        .multilineTextAlignment(.center)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .font(.system(size: 21, weight: .medium))
        .frame(width: 44, height: 44)
        .background(YapTheme.surface, in: Circle())
        .overlay { Circle().strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3) }
        .accessibilityLabel(label)
    }
}

/// Which letters are easier to hit, and by how much.
private struct YapStudioKeySizePage: View {
    @ObservedObject var session: YapStudioSession

    private var bias: [String: Double] { session.customization.layout.keySizeBias }
    /// What the letters this iPhone has seen missed would have.
    private var learned: [String: Double] { YapKeySizeBias.weights(from: session.wear.accuracy) }

    var body: some View {
        YapStudioPage(title: "Key-Size Bias", session: session) {
            Section {
                VStack(spacing: 8) {
                    ForEach(Array(session.customization.layout.alphaLayout.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 4) {
                            ForEach(row.filter { $0.first?.isLetter == true }, id: \.self) { letter in key(letter) }
                        }
                    }
                }
                .padding(.vertical, 6)
            } footer: {
                Text("Tap a letter you often miss to make it easier to hit, tap again for more, and once more to put it back. The keys look the same; only the area that counts as a hit grows.")
            }
            Section {
                Button("Use What You Miss Most") {
                    YapHaptics.light()
                    session.change { $0.layout.keySizeBias = learned }
                }
                .disabled(learned.isEmpty || learned == bias)
                Button("All Keys Equal") { session.change { $0.layout.keySizeBias = [:] } }
                    .disabled(bias.isEmpty)
            } footer: {
                if learned.isEmpty {
                    Text("Yap has not seen enough of your typing yet to say which letters you miss.")
                }
            }
        }
    }

    private func key(_ letter: String) -> some View {
        let weight = bias[letter] ?? 0
        return Button {
            YapHaptics.light()
            session.change { $0.layout.keySizeBias[letter] = weight < 0.4 ? 0.5 : weight < 0.9 ? 1 : nil }
        } label: {
            Text(letter.uppercased())
                .font(.system(size: 16, weight: weight > 0 ? .semibold : .regular))
                .foregroundStyle(YapTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(alignment: .bottom) {
                    GeometryReader { place in
                        YapTheme.accent.opacity(0.3)
                            .frame(height: place.size.height * weight)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .background(Color(uiColor: .tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(letter.uppercased())
        .accessibilityValue(weight == 0 ? "Usual size" : "\(Int((weight * 100).rounded())) percent easier")
    }
}

// MARK: - Command Bar & Gestures

/// Keyboard Studio → Command Bar & Gestures: what is on the bar over the keys and in what
/// order, and what flicks, taps and a held Space do.
struct YapStudioCommandBarView: View {
    var body: some View {
        YapStudioHost { YapStudioCommandBarPage(session: $0) }
    }
}

private struct YapStudioCommandBarPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var bar: YapCommandBarLayout { session.customization.commandBar }
    private var look: YapStudioLook { session.look(model: model, isSystemDark: colorScheme == .dark) }

    var body: some View {
        YapStudioPage(title: "Command Bar & Gestures", session: session) {
            barSection
            gestureSection
        }
        .yapSettingsPage()
    }

    private var barSection: some View {
        Section {
            NavigationLink {
                YapStudioModulesPage(session: session)
            } label: {
                YapStudioValueRow(
                    title: "Modules", note: "Choose which quick tools sit above the keys, beside the suggestions and the microphone",
                    value: "\(bar.slots.filter(\.isOn).count) on"
                )
            }
            .yapSettingRow("studio_modules")

            YapStudioStrip(
                title: "Waveform Instrument", note: "Replaces the bar's live audio bars (and the Voice-Only pad's meter) while you are actively dictating. Hidden at rest.", options: YapWaveformInstrument.orNone,
                selection: session.binding(\.commandBar.waveform, showing: .voice), tile: CGSize(width: 104, height: 52),
                name: { $0?.studioTitle ?? "Waveform" }
            ) { instrument in
                instrumentTile(instrument)
            }
            .yapSettingRow("studio_waveform")

            Toggle(isOn: Binding(
                get: { session.customization.fusion.landing == .proofStrip },
                set: { isOn in session.change { $0.fusion.landing = isOn ? .proofStrip : .allAtOnce } }
            )) {
                YapStudioLabel(
                    title: "Proof Strip", note: "Check a dictation before it goes in: it waits above the keys. Flick it down to insert it, or left to throw it away."
                )
            }
            .yapSettingRow("studio_proof_strip")

            Toggle(isOn: session.binding(\.commandBar.breathes)) {
                YapStudioLabel(
                    title: "Breathing Bar", note: "The suggestion bar gets slimmer and fainter while you type fast, and comes back when you pause"
                )
            }
            .yapSettingRow("studio_breathing_bar")

            NavigationLink {
                YapStudioPillsPage(session: session)
            } label: {
                YapStudioValueRow(
                    title: "Selection Pills", note: "Buttons that appear above the keys when you select text, such as Copy or Bold",
                    value: "\(bar.selectionPills.count)"
                )
            }
            .yapSettingRow("studio_selection_pills")

            NavigationLink {
                YapStudioDrawersPage(session: session)
            } label: {
                YapStudioValueRow(
                    title: "Drawer Tabs", note: "What opens when you tap the smiley above the keys: emoji, clipboard and more",
                    value: bar.drawerTabs.tabs(isPrivacyLocked: false).first.map { "\($0.title) first" } ?? ""
                )
            }
            .yapSettingRow("studio_drawer_tabs")
        } header: {
            Text("Command Bar")
        }
    }

    private func instrumentTile(_ instrument: YapWaveformInstrument?) -> some View {
        let painter = YapStudioPainter(look: look)
        return TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { timeline in
            Canvas { context, size in
                painter.drawInstrument(
                    instrument, in: CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 10), context: &context,
                    time: reduceMotion ? 0.4 : timeline.date.timeIntervalSinceReferenceDate
                )
            }
        }
        .background(painter.trayColor)
        .accessibilityHidden(true)
    }

    private var gestureSection: some View {
        Section {
            NavigationLink {
                YapStudioGesturesPage(session: session)
            } label: {
                let count = YapKeyboardGesture.allCases.filter { session.customization.gestures[$0] != .none }.count
                YapStudioValueRow(
                    title: "Gesture Map", note: "Give flicks on Space, Delete, Return or Shift, and two-finger taps, a job such as Undo or Paste",
                    value: count == 0 ? "Off" : "\(count) set"
                )
            }
            .yapSettingRow("studio_gesture_map")
            NavigationLink {
                YapStudioLeaderPage(session: session)
            } label: {
                YapStudioValueRow(
                    title: "Space-Leader Chords", note: "Hold Space, slide up to a letter and let go to type saved text, such as your email",
                    value: session.customization.spaceLeader.isEnabled ? "On" : "Off"
                )
            }
            .yapSettingRow("studio_space_leader")
        } header: {
            Text("Power Gestures")
        } footer: {
            Text("Nothing changes on your keyboard until you set one of these up.")
        }
    }
}

/// The bar's modules: switched on and off, and dragged into order.
private struct YapStudioModulesPage: View {
    @ObservedObject var session: YapStudioSession

    var body: some View {
        YapStudioPage(title: "Modules", session: session) {
            Section {
                Toggle(isOn: Binding(
                    get: { session.customization.commandBar.showsDrawerKey },
                    set: { isOn in session.change { $0.commandBar.showsDrawerKey = isOn } }
                )) {
                    YapStudioLabel(
                        title: "Emoji & Drawers Button",
                        note: "The smiley button on the left for emoji, kaomoji, clipboard and stickers"
                    )
                }
            }
            Section {
                ForEach(session.customization.commandBar.slots, id: \.module) { slot in
                    Toggle(isOn: Binding(
                        get: { session.customization.commandBar.isOn(slot.module) },
                        set: { isOn in session.change { $0.commandBar.set(slot.module, isOn: isOn) } }
                    )) {
                        YapStudioLabel(title: slot.module.title, note: slot.module.studioNote)
                    }
                }
                .onMove { from, to in
                    let modules = session.customization.commandBar.slots.map(\.module)
                    guard let source = from.first else { return }
                    session.change { $0.commandBar.move(modules[source], to: to > source ? to - 1 : to) }
                }
            } footer: {
                Text("Drag to reorder. If there isn’t room for all of them, some are left out; the microphone always stays. Tape Undo, Math Result and Clipboard Peek only show when there is something to undo, solve or paste.")
            }
        }
        .environment(\.editMode, .constant(.active))
    }
}

private struct YapStudioPillsPage: View {
    @ObservedObject var session: YapStudioSession

    private var pills: [YapSelectionPill] { session.customization.commandBar.selectionPills }

    var body: some View {
        YapStudioPage(title: "Selection Pills", session: session) {
            Section {
                ForEach(pills) { Text($0.studioTitle) }
                    .onMove { from, to in session.change { $0.commandBar.selectionPills.move(fromOffsets: from, toOffset: to) } }
                    .onDelete { offsets in session.change { $0.commandBar.selectionPills.remove(atOffsets: offsets) } }
            } header: {
                Text("On the Bar")
            } footer: {
                Text("What the bar offers while text is selected. Clean Links only shows when there is a link in it.")
            }
            let others = YapSelectionPill.allCases.filter { !pills.contains($0) }
            if !others.isEmpty {
                Section("More") {
                    ForEach(others) { pill in
                        Button {
                            session.change { $0.commandBar.selectionPills.append(pill) }
                        } label: {
                            Label(pill.studioTitle, systemImage: "plus.circle.fill")
                        }
                        .accessibilityHint("Adds it to the bar")
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
    }
}

private struct YapStudioDrawersPage: View {
    @ObservedObject var session: YapStudioSession

    private var tabs: YapDrawerTabLayout { session.customization.commandBar.drawerTabs }

    var body: some View {
        YapStudioPage(title: "Drawer Tabs", session: session) {
            Section {
                ForEach(tabs.all) { drawer in
                    Toggle(isOn: Binding(
                        get: { !tabs.isHidden(drawer) },
                        set: { isOn in session.change { $0.commandBar.drawerTabs.setHidden(!isOn, drawer) } }
                    )) {
                        Label(drawer.title, systemImage: drawer.symbolName)
                    }
                }
                .onMove { from, to in
                    let all = tabs.all
                    guard let source = from.first else { return }
                    session.change { $0.commandBar.drawerTabs.move(all[source], to: to > source ? to - 1 : to) }
                }
            } footer: {
                Text("Drag to reorder. Privacy Lock puts the Clipboard, Notes and Stickers away, and there is always one tab. Notes are never shown in a field for a password or a code.")
            }
        }
        .environment(\.editMode, .constant(.active))
    }
}

/// What each gesture does.
private struct YapStudioGesturesPage: View {
    @ObservedObject var session: YapStudioSession

    private static let groups: [(title: String, gestures: [YapKeyboardGesture])] = [
        ("Space", [.spaceUp, .spaceDown, .spaceDoubleTap]),
        ("Delete", [.deleteUp, .deleteDown]),
        ("Return & Shift", [.returnHold, .returnSlideUp, .shiftFlickUp]),
        ("Two Fingers", [.twoFingerTap, .twoFingerDoubleTap, .twoFingerHold])
    ]

    private var map: YapGestureMapConfig { session.customization.gestures }

    /// Those of Silent & Fast Typing only while they are on there, and one that is set already.
    private func choices(for gesture: YapKeyboardGesture) -> [YapGestureAction] {
        YapGestureAction.allCases.filter { action in
            action.silentFeature.map { session.customization.silent.isOn($0) || map[gesture] == action } ?? true
        }
    }

    /// What “As Usual” comes to where Silent & Fast Typing has the gesture.
    private func note(for gesture: YapKeyboardGesture) -> String? {
        YapGestureResolver.silentDefault(for: gesture, map: map, silent: session.customization.silent)
            .map { "\($0.studioTitle), from Silent & Fast Typing" }
    }

    var body: some View {
        YapStudioPage(title: "Gesture Map", session: session) {
            Section {
                Button("Use the Suggested Gestures") {
                    YapHaptics.light()
                    session.change { $0.gestures = .suggested }
                }
                .disabled(map == .suggested)
                Button("Clear All") { session.change { $0.gestures = YapGestureMapConfig() } }
                    .disabled(map.isEmpty)
            } footer: {
                Text("Choose what each gesture does. “As Usual” leaves the key alone. Suggested: flick up on Delete to take out a sentence and down to bring it back, tap with two fingers to undo, and slide up on Return for a new line where Return sends.")
            }
            ForEach(Self.groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.gestures) { gesture in
                        YapStudioPicker(gesture.studioTitle, choices(for: gesture), selection: Binding(
                            get: { map[gesture] },
                            set: { action in session.change { $0.gestures[gesture] = action } }
                        ), note: note(for: gesture), name: \.studioTitle)
                    }
                }
            }
        }
    }
}

/// Hold Space, slide to a letter, let go.
private struct YapStudioLeaderPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel

    private enum Kind: Hashable {
        case email, address, timestamp, text
        case snippet(UUID)
    }

    private var leader: YapSpaceLeaderConfig { session.customization.spaceLeader }
    private var letters: [String] { leader.bindings.keys.sorted() }
    private var snippets: [YapSnippet] { model.settings.activeSnippets }

    var body: some View {
        YapStudioPage(title: "Space-Leader Chords", session: session) {
            Section {
                Toggle("Space-Leader Chords", isOn: session.binding(\.spaceLeader.isEnabled))
            } footer: {
                Text("Hold Space, slide up to a letter and let go: Yap types what the letter stands for. Sliding along Space still moves the cursor.")
            }
            Section("Letters") {
                ForEach(letters, id: \.self) { letter in row(letter) }
                    .onDelete { offsets in
                        let gone = offsets.map { letters[$0] }
                        session.change { config in gone.forEach { config.spaceLeader.bind($0, to: nil) } }
                    }
                Menu {
                    ForEach("abcdefghijklmnopqrstuvwxyz".map(String.init).filter { leader.bindings[$0] == nil }, id: \.self) { letter in
                        Button(letter.uppercased()) { session.change { $0.spaceLeader.bind(letter, to: .text("")) } }
                    }
                } label: {
                    Label("Add a Letter", systemImage: "plus")
                }
            }
            Section {
                TextField("Email", text: Binding(get: { session.savedEmail }, set: { session.setSavedEmail($0) }), prompt: Text("Email address"))
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Address", text: session.binding(\.spaceLeader.address, isContinuous: true), prompt: Text("Postal address"), axis: .vertical)
                    .textContentType(.fullStreetAddress)
                    .lineLimit(1...4)
            } header: {
                Text("Yours")
            } footer: {
                Text("What Email and Address type. Kept on this iPhone.")
            }
        }
    }

    private func row(_ letter: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(selection: kind(of: letter)) {
                Text("Email").tag(Kind.email)
                Text("Address").tag(Kind.address)
                Text("Date & Time").tag(Kind.timestamp)
                Text("Text").tag(Kind.text)
                ForEach(snippets) { snippet in
                    Text(snippet.label.isEmpty ? snippet.trigger : snippet.label).tag(Kind.snippet(snippet.id))
                }
                // One that was deleted since still has to be something the picker can show.
                if case .snippet(let id)? = leader.bindings[letter], !snippets.contains(where: { $0.id == id }) {
                    Text("Deleted Snippet").tag(Kind.snippet(id))
                }
            } label: {
                Text(letter.uppercased())
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .frame(width: 30, height: 32)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityLabel("Space, then \(letter.uppercased())")
            }
            if case .text(let text)? = leader.bindings[letter] {
                TextField("Text for \(letter.uppercased())", text: Binding(
                    get: { text },
                    set: { typed in session.change(isContinuous: true) { $0.spaceLeader.bind(letter, to: .text(typed)) } }
                ), prompt: Text("What to type"), axis: .vertical)
                .lineLimit(1...3)
            }
        }
    }

    private func kind(of letter: String) -> Binding<Kind> {
        Binding(
            get: {
                switch leader.bindings[letter] {
                case .email: return .email
                case .address: return .address
                case .timestamp: return .timestamp
                case .snippet(let id): return .snippet(id)
                case .text, nil: return .text
                }
            },
            set: { kind in
                let binding: YapLeaderBinding
                switch kind {
                case .email: binding = .email
                case .address: binding = .address
                case .timestamp: binding = .timestamp
                case .text: binding = .text("")
                case .snippet(let id): binding = .snippet(id)
                }
                session.change { $0.spaceLeader.bind(letter, to: binding) }
            }
        )
    }
}

extension YapCommandBarModule {
    /// What it does on the bar.
    var studioNote: String {
        switch self {
        case .mic: return "Hold to talk, or tap for hands-free"
        case .suggestions: return "The words Yap thinks you want next"
        case .tapeUndo: return "Takes back your last edit. Hold it for Redo."
        case .cursorNudge: return "Two arrows that move the cursor one character"
        case .snippets: return "Your saved text, one tap away"
        case .catchUp: return "A recap of what was just said around you"
        case .toneDial: return "Drag to change how much a dictation is tidied"
        case .mathResult: return "Type a sum and tap its answer"
        case .clipboardPeek: return "Shows what you copied last. Tap to paste it."
        case .pocket: return "Your Pocket drafts, while there are any. Needs Pocket Drafts on."
        case .reply: return "Answers a message you copied. Needs the Reply Pad on."
        }
    }
}
