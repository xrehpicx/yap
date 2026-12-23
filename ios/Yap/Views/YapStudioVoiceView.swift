import AVFoundation
import SwiftUI
import YapCore

/// Keyboard Studio → Sound, Context & Voice: what the keys sound like, how the keyboard suits
/// itself to a field, and what voice and keys do together.
struct YapStudioVoiceView: View {
    var body: some View {
        YapStudioHost { YapStudioVoicePage(session: $0) }
    }
}

private struct YapStudioVoicePage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @StateObject private var speaker = YapStudioKeySpeaker()
    @State private var isConfirmingForget = false

    private var voice: YapKeySwitchVoiceConfig { session.customization.switchVoice }
    private var fields: YapFieldProfileConfig { session.customization.fields }
    private var fusion: YapVoiceFusionConfig { session.customization.fusion }
    private var pack: YapSoundPack { voice.pack ?? model.settings.soundPack }

    var body: some View {
        YapStudioPage(
            title: "Sound, Context & Voice", session: session,
            onPress: { key, deck in speaker.play(key, in: deck, pack: pack, config: voice, model: model) }
        ) {
            switchSection
            feelSection
            contextSection
            nightSection
            voiceSection
            landingSection
        }
        .yapSettingsPage()
        .onDisappear { model.endSoundPreview() }
    }

    // MARK: - Switch voices

    private var switchSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { voice.isEnabled },
                set: { isOn in
                    session.change { $0.switchVoice.isEnabled = isOn }
                    if isOn { audition(.alphas) }
                }
            )) {
                YapStudioLabel(
                    title: "Switch Voices", note: "Plays realistic mechanical key sounds as you type"
                )
            }
            .yapSettingRow("studio_switch_voices")

            if voice.isEnabled {
                YapStudioPicker("Sound Pack", YapSoundPack.orNone, selection: Binding(
                    get: { voice.pack },
                    set: { pack in
                        session.change { $0.switchVoice.pack = pack }
                        audition(.alphas)
                    }
                )) { $0?.displayName ?? "Same as Yap (\(model.settings.soundPack.displayName))" }
                YapStudioSlider(
                    title: "Volume", value: "\(Int((voice.volume * 100).rounded()))%",
                    position: session.binding(\.switchVoice.volume, isContinuous: true), range: 0...1
                ) {
                    session.flush()
                    audition(.alphas)
                }
            }
            NavigationLink {
                YapStudioMixerPage(session: session, speaker: speaker)
            } label: {
                YapStudioValueRow(
                    title: "Zone Mixer", note: "Set the volume and pitch of letters, Space, Return and Delete separately",
                    value: voice.mixer == YapKeyZoneMixer() ? "Standard" : "Custom"
                )
            }
            .disabled(!voice.isEnabled)
            .yapSettingRow("studio_zone_mixer")
        } header: {
            Text("Key Sounds")
        } footer: {
            if voice.isEnabled {
                Text("\(pack.displayName): \(pack.subtitle.lowercased()). Press the keys above to hear it.")
            }
        }
    }

    private func audition(_ zone: YapKeyZone) {
        speaker.play(zone: zone, x: 0, pack: pack, config: session.customization.switchVoice, model: model)
    }

    private var feelSection: some View {
        Section {
            toggle("Recording-Aware Hush", "Mutes key sounds while Yap records a meeting or Ambient is listening", \.switchVoice.hushesWhileRecording)
                .yapSettingRow("studio_hush")
            toggle("Headphones Only", "Plays key sounds only when headphones are connected", \.switchVoice.headphonesOnly)
                .yapSettingRow("studio_headphones_only")
            toggle("Delete Geiger", "Hold Delete and the ticks get faster and higher, like a Geiger counter", \.switchVoice.deleteGeiger)
                .yapSettingRow("studio_delete_geiger")
            toggle("Flow Fade", "Sounds and haptics get softer while you type at a steady pace", \.switchVoice.flowFade)
                .yapSettingRow("studio_flow_fade")
            toggle("Strike Proxy", "Haptics feel stronger when you hit a key harder, judged by how much of your finger lands", \.switchVoice.strikeProxy)
                .yapSettingRow("studio_strike_proxy")
        } header: {
            Text("How Keys Sound and Feel")
        }
    }

    private func toggle(_ title: String, _ note: String, _ path: WritableKeyPath<YapKeyboardCustomization, Bool>) -> some View {
        Toggle(isOn: session.binding(path)) {
            YapStudioLabel(title: title, note: note)
        }
    }

    // MARK: - Context

    private var contextSection: some View {
        Section {
            Group {
                if let active = session.profileOverride {
                    YapStudioOverrideRow(active: active) { session.clearOverride() }
                } else {
                    YapStudioValueRow(
                        title: "Shortcut or Focus Profile", note: "Shows when the Shortcuts app or a Focus has changed your keyboard",
                        value: "None"
                    )
                }
            }
            .yapSettingRow("studio_profile_override")

            toggle("Suit the Field", "Adjusts to where you type: relaxed in chats, no automatic capitals in search boxes", \.fields.returnKeyProfiles)
                .yapSettingRow("studio_field_profiles")

            HStack {
                YapStudioValueRow(
                    title: "Remembered Fields", note: "Yap can use different typing and learning rules for each kind of text box. To set one, touch and hold the smiley above the keys while you are in it.",
                    value: "\(session.rememberedFields)"
                )
                if session.rememberedFields > 0 {
                    Button("Clear", role: .destructive) { isConfirmingForget = true }
                        .buttonStyle(.borderless)
                        .confirmationDialog(
                            "Clear Remembered Fields?", isPresented: $isConfirmingForget, titleVisibility: .visible
                        ) {
                            Button("Clear", role: .destructive) { session.forgetFields() }
                        } message: {
                            Text("What you chose for fields like the ones you type in is forgotten. Your own settings apply everywhere again.")
                        }
                }
            }
            .yapSettingRow("studio_remembered_fields")

            toggle("Meeting-Notes Profile", "While Yap records a meeting, starts lines with bullets and adds a timestamp key beside Space", \.fields.meetingNotesProfile)
                .yapSettingRow("studio_meeting_notes")
            toggle("Learning Indicator", "A small brain beside the smiley: green while Yap learns from what you type, orange when paused. Tap it on the keyboard to pause learning or hide it.", \.fields.showsLearningLamp)
                .yapSettingRow("studio_learning_lamp")
        } header: {
            Text("Where You Are Typing")
        } footer: {
            Text("Yap remembers what kind of text box it is, never what you wrote in it. Password boxes are never remembered.")
        }
    }

    private var nightSection: some View {
        Section {
            Toggle(isOn: session.binding(\.fields.darkroom.isEnabled, showing: .safelight)) {
                YapStudioLabel(
                    title: "Darkroom Safelight", note: "Turns the keyboard deep red at night, to protect your night vision"
                )
            }
            .yapSettingRow("studio_darkroom")
            if fields.darkroom.isEnabled {
                DatePicker("From", selection: time(\.startMinute), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: time(\.endMinute), displayedComponents: .hourAndMinute)
                Toggle("Only on a Dark Keyboard", isOn: session.binding(\.fields.darkroom.requiresDarkAppearance))
            }
        } header: {
            Text("Night")
        }
    }

    private func time(_ minute: WritableKeyPath<YapDarkroomSchedule, Int>) -> Binding<Date> {
        Binding(
            get: {
                let minutes = fields.darkroom[keyPath: minute]
                return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                session.change { $0.fields.darkroom[keyPath: minute] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) }
            }
        )
    }

    // MARK: - Voice and keys

    private var voiceSection: some View {
        Section {
            toggle("Voice Modifiers", "Hold a key while you dictate to change how your words are written", \.fusion.modifiers.isEnabled)
                .yapSettingRow("studio_voice_modifiers")
            if fusion.modifiers.isEnabled {
                ForEach(YapVoiceModifierKey.allCases) { key in
                    YapStudioPicker(key.studioTitle, YapVoiceModifierEffect.allCases, selection: Binding(
                        get: { fusion.modifiers[key] },
                        set: { effect in session.change { $0.fusion.modifiers[key] = effect } }
                    ), note: fusion.modifiers[key].studioNote, name: \.studioTitle)
                }
            }
            toggle("Speak-to-Pick", "Say a suggested word, or “the second one”, to choose it without tapping", \.fusion.speakToPick)
                .yapSettingRow("studio_speak_to_pick")
        } header: {
            Text("Keys Held While Talking")
        } footer: {
            if fusion.modifiers.isEnabled {
                Text("Hold Emoji needs an Emoji key beside Space: add it in Ergonomics, Reed & Layouts. Hold Code is the #+= key, or Ctrl in the Programmer and Terminal rows.")
            }
        }
    }

    private var landingSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                YapStudioValueRow(
                    title: "Tone Dial", note: "How much Yap tidies what you say. Drag the wheel or tap a name.",
                    value: fusion.tone?.title ?? "Follows Dictation"
                )
                .accessibilityHidden(true)
                YapStudioToneDial(tone: session.binding(\.fusion.tone))
            }
            .padding(.vertical, 4)
            .yapSettingRow("studio_tone_dial")
            if fusion.tone != nil {
                Button("Follow Dictation Settings") { session.change { $0.fusion.tone = nil } }
            }

            YapStudioPicker("Dictation Landing", YapLandingStyle.allCases, selection: session.binding(\.fusion.landing),
                            note: "How a finished dictation goes into your text", name: \.studioTitle)
                .yapSettingRow("studio_landing")
            YapStudioPicker("Mic Cap", YapMicCapPersonality.orNone, selection: session.binding(\.fusion.micCap, showing: .voice),
                            note: "How the microphone button above the keys looks") {
                $0?.studioTitle ?? "Microphone"
            }
            .yapSettingRow("studio_mic_cap")
            toggle("Close the Shutter with Privacy Lock", "Turns off the microphone button while Privacy Lock is on", \.fields.closesShutterWhenLocked)
                .yapSettingRow("studio_mic_shutter")
        } header: {
            Text("Dictation")
        } footer: {
            Text("Verbatim keeps every word, Clean drops the ums, Polished rewrites, and Bullets makes a list. To change it while you type, turn on Tone Dial in Command Bar & Gestures → Modules.")
        }
    }
}

extension YapVoiceModifierEffect {
    /// What becomes of the words, by an example.
    var studioNote: String {
        switch self {
        case .titleCase: return "Capitalizes Each Main Word"
        case .literalDigits: return "“four one five” becomes 415"
        case .spokenSymbols: return "“foo dot bar” becomes foo.bar"
        case .emojiNames: return "“thumbs up” becomes 👍"
        case .none: return "Holding it changes nothing"
        }
    }
}

// MARK: - The Mixer

private struct YapStudioMixerPage: View {
    @ObservedObject var session: YapStudioSession
    let speaker: YapStudioKeySpeaker
    @EnvironmentObject private var model: YapAppModel

    private var voice: YapKeySwitchVoiceConfig { session.customization.switchVoice }
    private var pack: YapSoundPack { voice.pack ?? model.settings.soundPack }

    var body: some View {
        YapStudioPage(
            title: "Zone Mixer", session: session,
            onPress: { key, deck in speaker.play(key, in: deck, pack: pack, config: voice, model: model) }
        ) {
            ForEach(YapKeyZone.allCases, id: \.self) { zone in
                Section(zone.studioTitle) {
                    slider("Level", zone, \.gain, YapKeyZoneMix.gainRange) { "\(Int(($0 * 100).rounded()))%" }
                    slider("Pitch", zone, \.pitch, YapKeyZoneMix.pitchRange) {
                        "×\($0.formatted(.number.precision(.fractionLength(2))))"
                    }
                }
            }
            Section {
                Toggle(isOn: session.binding(\.switchVoice.pansStereo)) {
                    YapStudioLabel(title: "Stereo Pan", note: "Keys on the left sound from the left, and keys on the right from the right")
                }
                Toggle(isOn: session.binding(\.switchVoice.humanizesPitch)) {
                    YapStudioLabel(title: "Humanized Pitch", note: "Varies each press a little, so no two sound the same")
                }
                Toggle(isOn: session.binding(\.switchVoice.playsUpStroke)) {
                    YapStudioLabel(title: "Sound on Release", note: "Adds a second, softer sound when you lift your finger")
                }
            }
            Section {
                Button("Standard Mix") { session.change { $0.switchVoice.mixer = YapKeyZoneMixer() } }
                    .disabled(voice.mixer == YapKeyZoneMixer())
            }
        }
    }

    private func slider(
        _ title: String, _ zone: YapKeyZone, _ value: WritableKeyPath<YapKeyZoneMix, Double>, _ range: ClosedRange<Double>,
        text: (Double) -> String
    ) -> some View {
        YapStudioSlider(
            title: title, value: text(voice.mixer[zone][keyPath: value]),
            position: Binding(
                get: { voice.mixer[zone][keyPath: value] },
                set: { position in session.change(isContinuous: true) { $0.switchVoice.mixer[zone][keyPath: value] = position } }
            ),
            range: range
        ) {
            session.flush()
            speaker.play(zone: zone, x: 0, pack: pack, config: session.customization.switchVoice, model: model)
        }
    }
}

/// Plays the strokes `YapKeySwitchAudioEngine` makes, so the mixer can be heard while it is set.
///
/// It keeps out of the way of everything else that uses sound: it plays only while nothing is
/// recording or playing back, and through the session the Sound Pack page previews with, which
/// mixes with other apps.
@MainActor
private final class YapStudioKeySpeaker: ObservableObject {
    private let engine = YapKeySwitchAudioEngine()
    /// The last few, which are still being heard.
    private var players: [AVAudioPlayer] = []

    func play(_ key: YapKeySpec, in deck: YapKeyLayoutSnapshot, pack: YapSoundPack, config: YapKeySwitchVoiceConfig, model: YapAppModel) {
        play(
            zone: YapKeyZone(role: key.role), x: YapKeySwitchAudioEngine.panPosition(of: key, in: deck),
            pack: pack, config: config, model: model
        )
    }

    func play(zone: YapKeyZone, x: Double, pack: YapSoundPack, config: YapKeySwitchVoiceConfig, model: YapAppModel) {
        guard config.isEnabled, isQuiet(model),
              let sound = engine.sound(zone: zone, stroke: .down, pack: pack, config: config, x: x) else { return }
        model.warmSoundPreview()
        guard let player = try? AVAudioPlayer(data: Self.wav(sound), fileTypeHint: AVFileType.wav.rawValue) else { return }
        players.removeAll { !$0.isPlaying }
        if players.count > 5 { players.removeFirst() }
        players.append(player)
        player.play()
    }

    private func isQuiet(_ model: YapAppModel) -> Bool {
        !model.speechService.isEngineWanted && !model.speechService.isSpeakingCatchUp
            && !YapMeetingPlayback.isUsingAudioSession
            && !YapVisualCaptureService.shared.isMicrophoneInUse && !YapVisualCaptureService.shared.isCameraPresented
            && !YapAudioSessionClaims.shared.hasActiveExclusiveOwner
    }

    /// 16-bit stereo.
    private static func wav(_ sound: YapKeySwitchSound) -> Data {
        let rate = UInt32(YapKeySwitchSound.sampleRate)
        let byteCount = UInt32(sound.left.count * 4)
        var data = Data()
        func append<Number: FixedWidthInteger>(_ number: Number) {
            withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(36 + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(2))
        append(rate)
        append(rate * 4)
        append(UInt16(4))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(byteCount)
        for (left, right) in zip(sound.left, sound.right) {
            append(Int16(max(-1, min(1, left)) * 32_767))
            append(Int16(max(-1, min(1, right)) * 32_767))
        }
        return data
    }
}

// MARK: - The Tone Dial

/// The knurled dial, on its side: a drag turns it a notch at a time, with a tap at each.
struct YapStudioToneDial: View {
    @Binding var tone: YapToneDialSetting?

    @State private var dial = YapToneDial()
    @State private var turn: CGFloat = 0
    @State private var isDragging = false

    private var shown: YapToneDialSetting { tone ?? .clean }

    var body: some View {
        VStack(spacing: 8) {
            Canvas { context, size in
                let body = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 10, style: .continuous)
                context.fill(body, with: .linearGradient(
                    Gradient(colors: [Color(uiColor: .systemGray2), Color(uiColor: .systemGray5), Color(uiColor: .systemGray2)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.clip(to: body)
                // Ridges round a drum: close together at its edges, where it turns away.
                let count = 44
                for index in 0..<count {
                    let place = (Double(index) / Double(count) + Double(turn) / 320).truncatingRemainder(dividingBy: 1)
                    let angle = (place < 0 ? place + 1 : place) * .pi
                    let x = size.width / 2 * (1 - cos(angle))
                    let ridge = CGRect(x: x, y: 0, width: 1.5, height: size.height)
                    context.fill(Path(ridge), with: .color(.black.opacity(0.1 + 0.18 * sin(angle))))
                }
                context.fill(Path(CGRect(x: size.width / 2 - 1, y: 0, width: 2, height: size.height)), with: .color(YapTheme.accent))
            }
            .frame(height: 40)
            .contentShape(Rectangle())
            .gesture(drag)

            HStack {
                ForEach(YapToneDialSetting.allCases) { setting in
                    Button(setting.title) {
                        guard tone != setting else { return }
                        YapHaptics.light()
                        tone = setting
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(tone == setting ? .semibold : .regular))
                    .foregroundStyle(tone == setting ? YapTheme.textPrimary : Color(uiColor: .secondaryLabel))
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tone Dial")
        .accessibilityValue(tone?.title ?? "Follows Dictation")
        .accessibilityAdjustableAction { direction in
            let all = YapToneDialSetting.allCases
            guard let index = all.firstIndex(of: shown) else { return }
            let next = direction == .increment ? index + 1 : index - 1
            if all.indices.contains(next) { tone = all[next] }
        }
    }

    /// Along the dial only: up and down still scrolls the page.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                if !isDragging {
                    isDragging = true
                    dial = YapToneDial(setting: shown)
                    dial.beginDrag()
                }
                turn = value.translation.width
                if dial.drag(translation: value.translation.width) > 0 {
                    YapHaptics.light()
                    tone = dial.setting
                }
            }
            .onEnded { _ in
                dial.endDrag()
                isDragging = false
                turn = 0
            }
    }
}
