import SwiftUI
import YapCore

// Translation, where it shows: the line under a turn, the switch beside a transcript, the chip
// under the microphone, and the rows in Settings. The work is `YapOfflineTranslationService`'s.

// MARK: - Under A Turn

/// What was said, in the reader's language, under the turn it belongs to. The turn itself is
/// never touched, and while subtitles are off it is drawn exactly as it was.
private struct YapSubtitleModifier: ViewModifier {
    let turn: YapTranscriptTurn
    let size: CGFloat
    let ink: Color
    let inset: CGFloat

    @ObservedObject private var translation = YapOfflineTranslationService.shared

    private struct Wanted: Equatable {
        let turn: UUID
        let text: String
        let settings: YapSubtitleSettings
        let round: Int
    }

    func body(content: Content) -> some View {
        if translation.subtitles.isEnabled {
            VStack(alignment: .leading, spacing: 3) {
                content
                switch translation.line(for: turn) {
                case .subtitle(let subtitle)?:
                    Text(subtitle.translatedText)
                        .font(.yap(size, relativeTo: .subheadline))
                        .foregroundStyle(ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, inset)
                        .environment(\.locale, Locale(identifier: subtitle.targetLanguage.tag))
                        .accessibilityLabel("Translation: \(subtitle.translatedText)")
                        .accessibilityIdentifier("turn_subtitle")
                case let line?:
                    Text(line.note ?? "")
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(ink.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, inset)
                        .accessibilityIdentifier("turn_subtitle_missing_pack")
                case nil:
                    EmptyView()
                }
            }
            .task(id: Wanted(turn: turn.id, text: turn.text, settings: translation.subtitles, round: translation.round)) {
                await translation.makeLine(for: turn)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Subtitles for `turn` under this view, when they are on.
    func yapSubtitle(for turn: YapTranscriptTurn, size: CGFloat = 14.5, ink: Color = .secondary, inset: CGFloat = 0) -> some View {
        modifier(YapSubtitleModifier(turn: turn, size: size, ink: ink, inset: inset))
    }
}

// MARK: - Beside A Transcript

/// One tap turns subtitles on or off; holding it chooses the language.
struct YapSubtitleToggle: View {
    var showsTitle = false
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    private var isOn: Bool { translation.subtitles.isEnabled }

    var body: some View {
        Menu {
            Picker("Subtitles In", selection: $translation.subtitles.target) {
                YapTranslationLanguageChoices()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "captions.bubble.fill" : "captions.bubble")
                    .imageScale(.medium)
                if showsTitle {
                    Text(isOn ? "Subtitles · \(translation.subtitles.target.badge)" : "Subtitles")
                        .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.25))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isOn ? Color.primary : Color.secondary)
            .padding(.horizontal, showsTitle ? 11 : 0)
            .frame(minWidth: 36, minHeight: showsTitle ? 30 : 36)
            .background {
                if showsTitle { Capsule().fill(YapEditorialPalette.control) }
            }
            .contentShape(Rectangle())
        } primaryAction: {
            YapHaptics.light()
            translation.subtitles.isEnabled.toggle()
        }
        .accessibilityLabel("Offline Subtitles")
        .accessibilityValue(isOn ? "On, in \(translation.subtitles.target.displayName())" : "Off")
        .accessibilityIdentifier("subtitles_toggle")
    }
}

/// The languages Apple translates, for a picker.
struct YapTranslationLanguageChoices: View {
    var body: some View {
        ForEach(YapTranslationLanguage.offered, id: \.self) { language in
            Text(language.displayName()).tag(language)
        }
    }
}

// MARK: - Under The Microphone

/// "HI → EN · Offline" while dictations are translated, and a tap to change it.
struct YapDictationTranslationPill: View {
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    var body: some View {
        let settings = translation.dictation
        Button {
            YapHaptics.light()
            translation.dictation.isEnabled.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "translate")
                    .imageScale(.small)
                Text(settings.isEnabled
                    ? settings.badge(from: settings.source ?? translation.lastHeard)
                    : "Translate to \(settings.target.displayName())")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.25))
            .foregroundStyle(settings.isEnabled ? Color.primary : Color.secondary)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(YapEditorialPalette.control, in: Capsule())
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(settings.isEnabled
            ? "Dictations are translated to \(settings.target.displayName()), offline"
            : "Dictations are not translated")
        .accessibilityHint("Double tap to change")
        .accessibilityIdentifier("dictate_translation_pill")
    }
}

// MARK: - In Settings

/// Whether the packs for a target are on this iPhone, and the one button that downloads any.
struct YapTranslationPackRow: View {
    /// `nil`: any language, so the button asks which.
    let source: YapTranslationLanguage?
    let target: YapTranslationLanguage

    @ObservedObject private var translation = YapOfflineTranslationService.shared
    @State private var download: YapTranslationPackDownload.Pair?

    private var statuses: [YapTranslationLanguage: YapTranslationPackStatus] { translation.packs[target] ?? [:] }

    private var downloadable: [YapTranslationLanguage] {
        YapTranslationLanguage.offered.filter { statuses[$0] == .downloadable && (source == nil || source == $0) }
    }

    var body: some View {
        LabeledContent("Offline Packs", value: summary)
            .accessibilityIdentifier("translation_pack_status")
            // On this one row, and not on both: each would ask and download by itself.
            .modifier(YapTranslationPackDownload(pair: $download) { await translation.refreshPacks(to: target) })
            .task(id: target) { await translation.refreshPacks(to: target) }
        if !downloadable.isEmpty {
            Menu("Download Offline Language Pack…") {
                ForEach(downloadable, id: \.self) { language in
                    Button("\(language.displayName()) → \(target.displayName())") {
                        download = .init(source: language, target: target)
                    }
                }
            }
            .accessibilityIdentifier("translation_pack_download")
        }
    }

    private var summary: String {
        guard YapAppleOfflineTranslator.isSupported else { return "Needs iOS 18" }
        if let source {
            if source == target { return "Same language" }
            switch statuses[source] {
            case .installed: return "Installed"
            case .downloadable: return "Not installed"
            case .unsupported: return "Not offered by Apple"
            case .unavailable: return "Unavailable"
            case nil: return "Checking…"
            }
        }
        if statuses.isEmpty { return "Checking…" }
        if statuses.values.allSatisfy({ $0 == .unavailable }) { return "Unavailable" }
        let ready = statuses.values.filter { $0 == .installed }.count
        return ready == 0 ? "None installed" : "\(ready) installed"
    }
}

/// The rows under "Translate My Dictations".
struct YapDictationTranslationRows: View {
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    var body: some View {
        if translation.dictation.isEnabled {
            Picker("I Speak", selection: $translation.dictation.source) {
                Text("Detect Automatically").tag(YapTranslationLanguage?.none)
                ForEach(YapTranslationLanguage.offered, id: \.self) { language in
                    Text(language.displayName()).tag(Optional(language))
                }
            }
            .accessibilityIdentifier("dictation_translation_source")
            Picker("Paste In", selection: $translation.dictation.target) {
                YapTranslationLanguageChoices()
            }
            .accessibilityIdentifier("dictation_translation_target")
            YapTranslationPackRow(source: translation.dictation.source, target: translation.dictation.target)
        }
    }
}

/// The rows under "Offline Subtitles".
struct YapSubtitleRows: View {
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    var body: some View {
        if translation.subtitles.isEnabled {
            Picker("Subtitles In", selection: $translation.subtitles.target) {
                YapTranslationLanguageChoices()
            }
            .accessibilityIdentifier("subtitles_target")
            YapTranslationPackRow(source: nil, target: translation.subtitles.target)
        }
    }
}
