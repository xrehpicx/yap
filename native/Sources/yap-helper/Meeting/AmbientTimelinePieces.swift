import AppKit
import SwiftUI

// MARK: - Preview state

/// Deterministic state for off-screen renders of the Ambient Timeline (see `AppStore.ambientPreview`).
struct AmbientTimelinePreview {
    struct Playback {
        var sessionId: String
        var duration: Double
        var currentTime: Double
        /// The recording's loudness, oldest first, for the waveform.
        var bins: [Float] = []
    }

    var docs: [String: MeetingTranscriptDocument] = [:]
    var savedItems: [AmbientSavedItem] = []
    var expandedId: String? = nil
    var showsSaved = false
    /// Non-nil opens the search field with this query.
    var searchQuery: String? = nil
    var playback: Playback? = nil
    /// Optional synthetic cover PNG for deterministic off-screen preview renders.
    var coverImageURL: URL? = nil
    var coverCaptionLine: String? = nil
    /// Photos from a paired iPhone, so a preview shows them without reading `SyncedMedia`.
    var syncedPhotos: [AmbientSyncedPhoto] = []
    /// Thumbnails for those photos by photo id, so a preview never decodes a file either.
    var photoImages: [String: NSImage] = [:]
    /// Files dropped, snapped or grabbed on this Mac, so a preview shows them without reading disk.
    var localAttachments: [AmbientLocalAttachment] = []
    /// Thumbnails for those attachments by attachment id.
    var attachmentImages: [String: NSImage] = [:]
    /// How many attachments the Ambient Vault is said to withhold in this preview.
    var withheldAttachments = 0
    /// Fixed state for the hardware deck beside the timeline. Nil hides nothing: the deck then
    /// reads the store as the running app does.
    var deck: AmbientDeckPreview? = nil
    /// Which layout to draw, whatever is kept in `UserDefaults`.
    var layout: AmbientLayoutMode = .deck
    /// What the timeline layout shows, and the picture or meeting open in its inspector.
    var ledgerKind: AmbientLedgerKind = .all
    var ledgerPick: String? = nil
}

/// A request to open a moment and start playing at one transcript time (a saved quote, a scrubber tap).
struct AmbientPlayRequest: Equatable {
    var sessionId: String
    var transcriptTime: Double
    var segmentId: String?
    var nonce = UUID()
}

/// Where an Open Loop (or any other entry point) wants the Ambient tab to land: one moment,
/// optionally a time inside it, and whether to open the focused conversation reader.
struct AmbientJumpTarget: Equatable {
    let id = UUID()
    let sessionId: String
    let timestampSeconds: Double?
    let openFocusedView: Bool
    /// Whether it plays from that time. When not, the playhead goes there and waits.
    var autoplay = true
    /// The very turn, when it is known. Without it the one nearest to the time is marked.
    var segmentId: String? = nil
}

/// Where the Ambient tab is to land when no moment was meant: a day, and a picture on it.
struct AmbientDayJump: Equatable {
    let id = UUID()
    let date: Date
    /// `DeckVisual.id`.
    var visualID: String? = nil
    /// The moment it was kept with.
    var sessionID: String? = nil
}

/// Owns the timeline's audio player without republishing its 30 Hz clock to the whole page:
/// only the expanded drawer observes `player`.
final class AmbientPlayback: ObservableObject {
    let player = MeetingAudioPlayer()
}

// MARK: - Formatting

enum AmbientFormat {
    /// `0:42`, `3:42`, `1:02:07`: the moment clock without the zero-padded minutes of `MeetingFormatting.clock`.
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// `45s`, `4m`, `1h 12m`.
    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m" }
        let h = m / 60
        let rem = m % 60
        return rem == 0 ? "\(h)h" : "\(h)h \(rem)m"
    }

    /// `45s`, `3m 10s`, `1h 2m`: a chapter's length, to the second under an hour.
    static func preciseDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let m = s / 60, rem = s % 60
        if m < 60 { return rem == 0 ? "\(m)m" : "\(m)m \(rem)s" }
        return duration(seconds)
    }

    /// `Today`, `Yesterday`, or `Mon, Dec 7`.
    static func relativeDay(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return shortDay.string(from: date)
    }

    static let shortDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE, MMM d"
        return f
    }()

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    /// `10:34`: the now-pill's clock, without AM/PM.
    static let pillTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        return f
    }()

    static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE"
        return f
    }()

    static let year: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy"
        return f
    }()

    /// `MacBook Pro Mic` from a route reason like `Default input (MacBook Pro Microphone)` or
    /// `Built-in mic (keeping AirPods in high-quality audio)`: just the mic that is listening.
    static func compactRoute(_ reason: String) -> String {
        var name = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = name.firstIndex(of: "("), name.hasSuffix(")") {
            let head = name[..<open].trimmingCharacters(in: .whitespaces)
            let inner = String(name[name.index(after: open)..<name.index(before: name.endIndex)])
            let wrapsDeviceName = ["Default input", "External mic", "Bluetooth mic active in call"].contains(head)
            name = wrapsDeviceName ? inner : head
        }
        return name.replacingOccurrences(of: "Microphone", with: "Mic")
    }

    /// Monochrome outline glyph for a sound, so a row of them reads as quiet margin marks.
    static func soundSymbol(_ filled: String) -> String {
        switch filled {
        case "hands.clap.fill": return "hands.clap"
        case "bell.badge.fill": return "bell"
        case "phone.and.waveform.fill": return "phone"
        case "pawprint.fill": return "pawprint"
        case "cloud.rain.fill": return "cloud.rain"
        case "car.fill": return "car"
        case "drop.fill": return "drop"
        default: return filled
        }
    }
}

// MARK: - Speakers

/// One consistent colour per speaker across Meetings and the Ambient Timeline: a saved profile
/// colour first, the caret orange for you, then a stable hash of the name (or the slot for an
/// unnamed `Speaker N`).
enum MeetingSpeakerPalette {
    static let colors: [Color] = [
        Palette.accent,
        Color(red: 0.28, green: 0.58, blue: 0.96),
        Color(red: 0.22, green: 0.74, blue: 0.50),
        Color(red: 0.68, green: 0.46, blue: 0.94),
        Color(red: 0.92, green: 0.60, blue: 0.18),
        Color(red: 0.88, green: 0.36, blue: 0.58),
        Color(red: 0.20, green: 0.70, blue: 0.76),
    ]

    static func color(
        forLabel label: String,
        fallbackIndex: Int,
        isYou: Bool,
        profiles: [SpeakerVoiceprintStore.Entry]
    ) -> Color {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let configured = profiles.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame })?.colorHex,
           let custom = color(fromHex: configured)
        {
            return custom
        }
        if isYou { return Palette.accent }
        let lower = trimmed.lowercased()
        if lower.isEmpty || lower.hasPrefix("speaker ") || lower == "remote" || lower == "remote (live)" || lower == "room (live)" {
            return colors[(fallbackIndex + 1) % colors.count]
        }
        let hash = abs(lower.utf8.reduce(0) { ($0 &* 31) &+ Int($1) })
        return colors[hash % colors.count]
    }

    static func color(fromHex hex: String) -> Color? {
        guard let norm = SpeakerVoiceprintStore.normalizedHex(hex) else { return nil }
        guard let value = UInt32(String(norm.dropFirst()), radix: 16) else { return nil }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0)
    }

    /// The speaker colour tuned for small text: pulled toward ink on paper so 11 pt names stay
    /// legible. The caret orange that means "you" is left exactly as it is.
    static func textColor(_ color: Color, isYou: Bool = false, scheme: ColorScheme) -> Color {
        if isYou && color == Palette.accent { return color }
        let base = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        let mixed = scheme == .dark
            ? base.blended(withFraction: 0.12, of: .white)
            : base.blended(withFraction: 0.32, of: .black)
        return Color(nsColor: mixed ?? base)
    }
}

/// A speaker of one ambient moment, as shown in the meta line and on each turn.
struct AmbientSpeakerInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let isUnnamed: Bool
    let isYou: Bool
    /// Seconds this speaker talks in the moment (what a Voice ID would be made from).
    let seconds: Double
    /// Slot in the transcript's speaker list, for a stable fallback colour.
    let index: Int
    /// True when the transcript already carries a voice embedding for this speaker.
    let hasEmbedding: Bool
    /// The unsure voiceprint guess behind `name`, while it is still unconfirmed (`Mayank ?`).
    var suggestion: SpeakerMatchSuggestion? = nil
    /// `Speaker 3`: what "Mark as Unknown" reverts this speaker to.
    var placeholderLabel: String = ""

    var isUnsure: Bool { suggestion != nil }

    /// Speakers who actually say something, longest-speaking first.
    static func list(for doc: MeetingTranscriptDocument) -> [AmbientSpeakerInfo] {
        var seconds: [String: Double] = [:]
        var order: [String] = []
        for seg in doc.segments where !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if seconds[seg.speakerId] == nil { order.append(seg.speakerId) }
            seconds[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
        }
        let slots = Dictionary(doc.speakers.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        return order.enumerated().map { firstSeen, id in
            let speaker = doc.speakers.first { $0.id == id }
            let name = doc.resolvedLabel(for: id)
            let suggestion = doc.activeSuggestion(for: id)
            return AmbientSpeakerInfo(
                id: id,
                name: name,
                isUnnamed: VibeAnalytics.isUnlabeledSpeakerName(name),
                isYou: speaker?.isYou ?? (id == "YOU"),
                seconds: seconds[id] ?? 0,
                index: slots[id] ?? firstSeen,
                hasEmbedding: !(speaker?.embedding ?? []).isEmpty,
                suggestion: suggestion,
                placeholderLabel: suggestion == nil ? "" : doc.placeholderLabel(for: id))
        }
        .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.index < $1.index }
    }
}

/// How a moment row lists its speakers: an explicit count once there are two or more voices
/// (or any unnamed one), up to three names, and past three only two names plus `+N`.
enum AmbientSpeakerSummary {
    static func plan(_ speakers: [AmbientSpeakerInfo]) -> (countLabel: String?, shown: [AmbientSpeakerInfo], overflow: Int) {
        let n = speakers.count
        guard n > 0 else { return (nil, [], 0) }
        let showCount = n >= 2 || speakers.contains(where: \.isUnnamed)
        let label = showCount ? (n == 1 ? "1 speaker" : "\(n) speakers") : nil
        let shown = n > 3 ? Array(speakers.prefix(2)) : speakers
        return (label, shown, n - shown.count)
    }
}

/// A dotted rule under an unnamed speaker: "this is a placeholder, click to name it".
struct DottedUnderline: View {
    var color: Color = .secondary

    var body: some View {
        GeometryReader { geo in
            Path { p in
                p.move(to: CGPoint(x: 0.5, y: 0.5))
                p.addLine(to: CGPoint(x: max(0.5, geo.size.width - 0.5), y: 0.5))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.01, 2.6]))
        }
        .frame(height: 1)
        .allowsHitTesting(false)
    }
}

/// A speaker name as an inline text token. Unnamed speakers carry a dotted underline; an unsure
/// voiceprint guess reads `Mayank ?` on the same dotted rule. When `interactive`, a click opens
/// the popover anchored right on the name (confirm / switch / mark unknown / rename).
struct AmbientSpeakerToken: View {
    let speaker: AmbientSpeakerInfo
    let sessionId: String
    let directory: URL
    let store: AppStore
    var font: Font = .system(size: 10).monospacedDigit()
    var color: Color = .secondary
    var interactive = true
    var turn: (id: String, time: String)? = nil
    var unlockedDoc: MeetingTranscriptDocument? = nil
    var unlockedAudioData: Data? = nil
    var unlockedSession: UnlockedAmbientSession? = nil
    var onRequestUnlock: (() -> Void)? = nil

    @State private var renaming = false
    @State private var hovering = false

    var body: some View {
        if interactive {
            Button { renaming = true } label: { label }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(Self.tooltip(for: speaker))
                .accessibilityLabel(Self.accessibilityLabel(for: speaker))
                .accessibilityHint(speaker.isUnsure ? "Opens confirm or change" : "Opens rename")
                .popover(isPresented: $renaming, arrowEdge: .bottom) {
                    AmbientSpeakerRenamePopover(
                        speaker: speaker,
                        directory: directory,
                        profiles: store.speakerProfiles,
                        onCommit: { name, isMe, saveVoiceID in
                            renaming = false
                            store.onRenameAmbientSpeaker?(sessionId, speaker.id, name, isMe, saveVoiceID)
                        },
                        onConfirm: { name, addSample in
                            renaming = false
                            store.onConfirmAmbientSpeaker?(sessionId, speaker.id, name, addSample)
                        },
                        onMarkUnknown: {
                            renaming = false
                            store.onMarkAmbientSpeakerUnknown?(sessionId, speaker.id)
                        },
                        onCancel: { renaming = false },
                        turn: turn,
                        onReview: { review in
                            renaming = false
                            store.onReviewSpeakerTurns?(sessionId, speaker.id, review)
                        },
                        unlockedDoc: unlockedDoc,
                        unlockedAudioData: unlockedAudioData,
                        unlockedSession: unlockedSession,
                        onRequestUnlock: onRequestUnlock
                    )
                }
        } else {
            label
        }
    }

    static func tooltip(for speaker: AmbientSpeakerInfo) -> String {
        if let guess = speaker.suggestion {
            return "Assumed \(guess.assumedName) · \(guess.confidencePercent)% match — click to confirm or change"
        }
        return speaker.isUnnamed ? "Name this speaker" : "Rename \(speaker.name)"
    }

    static func accessibilityLabel(for speaker: AmbientSpeakerInfo) -> String {
        if let guess = speaker.suggestion {
            return "\(guess.assumedName), assumed, \(guess.confidencePercent) percent match"
        }
        return speaker.isUnnamed ? "\(speaker.name), unnamed speaker" : speaker.name
    }

    private var label: some View {
        UnsureSpeakerName(name: speaker.name, isUnsure: speaker.isUnsure, font: font, color: color)
            .opacity(hovering ? 0.7 : 1)
            .overlay(alignment: .bottom) {
                // Hung below the text so named and unnamed rows keep the same height.
                if speaker.isUnnamed || speaker.isUnsure { DottedUnderline(color: color).offset(y: 2) }
            }
            .contentShape(Rectangle())
    }
}

/// `Mayank ?`: a name with the quiet question mark of an unconfirmed voiceprint guess. The mark
/// never truncates, so a long name still shows that it is a guess.
struct UnsureSpeakerName: View {
    let name: String
    let isUnsure: Bool
    var font: Font
    var color: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(name)
                .lineLimit(1)
            if isUnsure {
                Text("?")
                    .opacity(0.62)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
        }
        .font(font)
        .foregroundStyle(color)
    }
}

// MARK: - Inline rename popover

/// Names a voice without leaving the timeline. For an unsure `Mayank ?` guess it leads with the
/// three 1-click answers (confirm, switch to the runner-up, mark as unknown) and keeps the name
/// field below for anyone else. Ambient audio is far-field, so a brand-new name saves no Voice ID
/// unless asked; confirming someone already enrolled adds this clip to their Voice ID by default.
struct AmbientSpeakerRenamePopover: View {
    let speaker: AmbientSpeakerInfo
    let directory: URL
    let profiles: [SpeakerVoiceprintStore.Entry]
    /// Preview/test override for "is there a voice centroid to enroll from".
    var voiceprintOverride: Bool? = nil
    /// Always saves voice samples to the person's Voice ID when labeling them.
    var savesVoiceIDForNewNames = true
    let onCommit: (_ name: String, _ isMe: Bool, _ saveVoiceID: Bool) -> Void
    /// 1-click confirm / switch of an unsure guess. Falls back to `onCommit` when nil.
    var onConfirm: ((_ name: String, _ addSampleToVoiceID: Bool) -> Void)? = nil
    /// "Mark as Unknown" for an unsure guess; nil hides the action.
    var onMarkUnknown: (() -> Void)? = nil
    let onCancel: () -> Void
    var turn: (id: String, time: String)? = nil
    var onReview: ((SpeakerTurnReview) -> Void)? = nil
    @State private var excluded = Set<String>()
    private var kept: Set<String> { Set(activeSamples.map(\.id)).subtracting(excluded) }
    private var canReview: Bool {
        onReview != nil && unlockedSession == nil && unlockedAudioData == nil && !isSealedForSamples
            && unlockedDoc?.collab == nil && !activeSamples.contains(where: \.isProvisional)
    }
    private var noneKept: Bool { !excluded.isEmpty && kept.isEmpty }

    /// Preview/test override for the "Hear this voice" clips (skips reading the transcript).
    var voiceSamplesOverride: [AmbientVoiceSample]? = nil
    /// Optional in-memory transcript (e.g. from an already-unlocked AmbientVault moment or live cache).
    var unlockedDoc: MeetingTranscriptDocument? = nil
    /// Optional in-memory decrypted audio data (played from RAM without touching disk).
    var unlockedAudioData: Data? = nil
    /// Optional unlocked AmbientVault session handle (provides `doc` and lazy RAM audio decryption).
    var unlockedSession: UnlockedAmbientSession? = nil
    /// Optional callback to unlock a vault-sealed moment via Touch ID.
    var onRequestUnlock: (() -> Void)? = nil
    /// Preview/test override to show the sealed-vault unlock prompt under "Hear this voice".
    var vaultSealedOverride: Bool = false

    @Environment(\.colorScheme) private var scheme
    @State private var samples: [AmbientVoiceSample] = []
    @State private var samplesAudioURL: URL?
    @State private var samplesAudioURLDuration: Double?
    @State private var samplesAudioData: Data?
    @State private var hasLiveSpoolAudio = false
    @State private var liveClipCache: [String: Data] = [:]
    @State private var isVaultSealed = false
    @State private var unlockingVault = false
    @StateObject private var clips = AmbientClipPlayer()
    @State private var name = ""
    @State private var isMe = false
    @State private var hasCentroid: Bool? = nil
    @FocusState private var nameFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canEnroll: Bool { hasCentroid == true }
    private var selfProfile: SpeakerVoiceprintStore.Entry? { profiles.first(where: \.isSelfProfile) }
    private var guess: SpeakerMatchSuggestion? { speaker.suggestion }
    /// Who the label currently applies to: the typed name, else the assumed one.
    private var targetName: String { trimmed.isEmpty ? (guess?.assumedName ?? "") : trimmed }

    private func profile(named n: String) -> SpeakerVoiceprintStore.Entry? {
        profiles.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }
    }

    private func isEnrolled(_ n: String) -> Bool { profile(named: n)?.hasVoiceprint == true }

    /// Ordinary naming uses the full voice. Reviewed exclusions use the checked clips instead.
    private func savesVoiceID(for _: String) -> Bool {
        true
    }

    private var suggestions: [SpeakerVoiceprintStore.Entry] {
        let q = trimmed.lowercased()
        // The assumed name and the runner-up already have their own 1-click rows.
        let offered = Set([guess?.assumedName, guess?.runnerUpName].compactMap { $0?.lowercased() })
        return profiles
            .filter { entry in
                let lower = entry.name.lowercased()
                guard !lower.isEmpty, lower != q, !offered.contains(lower) else { return false }
                return q.isEmpty || lower.hasPrefix(q) || lower.contains(" " + q)
            }
            .prefix(guess == nil ? 4 : 3)
            .map { $0 }
    }

    private var footer: String {
        if noneKept { return "All previews excluded. No voice samples will be added." }
        if !excluded.isEmpty { return "Only checked clips can be added to Voice ID. Unchecked turns become Unknown." }
        let who = targetName
        let clip = "~\(AmbientFormat.duration(max(1, speaker.seconds)))"
        if !who.isEmpty && isEnrolled(who) {
            return "Adds \(clip) of turns to \(who)’s Voice ID"
        }
        return "Saves voice samples from \(clip) of speech"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if canReview, let onReview {
                if !excluded.isEmpty {
                    let action = excluded.count == 1 ? "Mark unchecked turn as Unknown" : "Mark unchecked turns as Unknown"
                    DecisionRow(title: action, detail: nil, kind: .plain) {
                        onReview(SpeakerTurnReview(excluded: excluded))
                    }
                    .help("Leave the other turns as they are.")
                } else if let turn, !speaker.isUnnamed {
                    DecisionRow(title: "Mark only this turn as Unknown", detail: turn.time, kind: .plain) {
                        onReview(SpeakerTurnReview(excluded: [turn.id]))
                    }
                    .help("Remove this turn’s linked voice sample. Keep every other turn.")
                }
            }
            if let guess {
                Text("Assumed · \(guess.confidencePercent)% match")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if showsSamples {
                    voiceSamples
                    Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                }

                VStack(alignment: .leading, spacing: 2) {
                    DecisionRow(title: "Confirm \(guess.assumedName)", detail: nil, kind: .primary) {
                        confirm(guess.assumedName)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(noneKept)
                    .help("Yes, this is \(guess.assumedName)")

                    if let runnerUp = guess.runnerUpName {
                        DecisionRow(
                            title: "Switch to \(runnerUp)",
                            detail: guess.runnerUpPercent.map { "(\($0)%)" },
                            kind: .plain
                        ) {
                            confirm(runnerUp)
                        }
                        .disabled(noneKept)
                        .help("No, this is \(runnerUp)")
                    }
                    if let onMarkUnknown, excluded.isEmpty {
                        DecisionRow(
                            title: "Mark all turns as Unknown",
                            detail: speaker.placeholderLabel.isEmpty ? nil : "(\(speaker.placeholderLabel))",
                            kind: .plain,
                            action: onMarkUnknown
                        )
                        .help("Nobody I know. Yap stops guessing this voice here.")
                    }
                }
                .padding(.horizontal, -6)

                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            } else {
                Text(speaker.isUnnamed ? "Name this voice" : "Rename speaker")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if showsSamples {
                    voiceSamples
                }
            }

            StablePlaceholderTextField(
                placeholder: guess == nil ? "Who is this?" : "Someone else?",
                text: $name, font: .system(size: 13, weight: .medium))
                .focused($nameFocused)
                .onSubmit(commit)
                .onExitCommand(perform: onCancel)
                .padding(.bottom, 5)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(nameFocused ? Palette.accent.opacity(0.8) : Surface.hairline(scheme))
                        .frame(height: nameFocused ? 1 : 0.5)
                }

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions) { entry in
                        SuggestionRow(entry: entry) {
                            name = entry.name
                            // Picking somebody else for a "Me" also unticks "That's me".
                            if entry.isSelfProfile { isMe = true } else if selfProfile != nil { isMe = false }
                            commit()
                        }
                        .disabled(noneKept)
                    }
                }
            }

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            Toggle("That’s me", isOn: $isMe)
                .onChange(of: isMe) { _, on in
                    if on, trimmed.isEmpty || trimmed == speaker.name, speaker.isUnnamed || guess != nil,
                       let mine = selfProfile?.name
                    {
                        name = mine
                    }
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.system(size: 11.5))

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(footer)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if guess == nil {
                    Button("Save", action: commit)
                        .buttonStyle(TimelineActionStyle(emphasized: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(trimmed.isEmpty || noneKept)
                } else {
                    // Return belongs to Confirm; a typed name saves from the field or here.
                    Button("Save", action: commit)
                        .buttonStyle(TimelineActionStyle(emphasized: !trimmed.isEmpty))
                        .disabled(trimmed.isEmpty || noneKept)
                }
            }
        }
        .padding(14)
        .frame(width: 294, alignment: .leading)
        .background(VibePalette.popoverSurface(scheme))
        .onAppear {
            // An unsure guess keeps the field empty: the assumed name has its own Confirm row.
            name = speaker.isUnnamed || guess != nil ? "" : speaker.name
            isMe = speaker.isYou
            if guess == nil { DispatchQueue.main.async { nameFocused = true } }
        }
        .onDisappear {
            clips.reset()
            samplesAudioData = nil
            liveClipCache = [:]
        }
        .task(id: sampleLoadKey) { await loadSamples() }
        .task {
            if let voiceprintOverride {
                hasCentroid = voiceprintOverride
            } else if speaker.hasEmbedding {
                hasCentroid = true
            } else if let doc = unlockedDoc ?? unlockedSession?.doc {
                hasCentroid = !(doc.speakers.first { $0.id == speaker.id }?.embedding ?? []).isEmpty
            } else {
                let dir = directory
                let id = speaker.id
                hasCentroid = await Task.detached(priority: .userInitiated) {
                    !(MeetingStore.loadSpeakerEmbeddings(in: dir)[id] ?? []).isEmpty
                }.value
            }
        }
    }

    private func commit() {
        guard !trimmed.isEmpty, !noneKept else { return }
        if !excluded.isEmpty {
            onReview?(.init(excluded: excluded, kept: kept, name: trimmed, isMe: isMe))
        } else {
            onCommit(trimmed, isMe, savesVoiceID(for: trimmed))
        }
    }

    // MARK: Hear this voice

    private var sampleLoadKey: String {
        let unlockedId = unlockedSession?.sessionId ?? ""
        let hasData = unlockedAudioData != nil ? 1 : 0
        let hasDoc = unlockedDoc != nil ? 1 : 0
        return "\(directory.path)|\(speaker.id)|\(unlockedId)|\(hasData)|\(hasDoc)"
    }

    private var activeSamples: [AmbientVoiceSample] {
        voiceSamplesOverride ?? samples
    }

    private var isSealedForSamples: Bool {
        vaultSealedOverride || isVaultSealed
    }

    private var showsSamples: Bool {
        if let voiceSamplesOverride {
            return !voiceSamplesOverride.isEmpty
        }
        if isSealedForSamples {
            return true
        }
        return !activeSamples.isEmpty && (samplesAudioURL != nil || samplesAudioData != nil || hasLiveSpoolAudio)
    }

    /// Up to three playable clips of this speaker, or an unlock row when the moment is sealed in AmbientVault.
    private var voiceSamples: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(canReview ? "Hear this voice · Uncheck background clips" : "Hear this voice")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 6)
                .padding(.bottom, 2)
            if isSealedForSamples {
                VaultUnlockSampleRow(isUnlocking: unlockingVault) {
                    unlockVaultForSamples()
                }
            } else {
                ForEach(activeSamples) { sample in
                    HStack(spacing: 2) {
                        if canReview {
                            Toggle("Include clip at \(sample.timeLabel)", isOn: Binding(
                                get: { !excluded.contains(sample.id) },
                                set: { keep in
                                    if keep { excluded.remove(sample.id) } else { excluded.insert(sample.id) }
                                }))
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                                .labelsHidden()
                                .padding(.leading, 6)
                                .help("Uncheck to mark this turn as Unknown when you save or confirm.")
                        }
                        VoiceSampleRow(sample: sample, isPlaying: clips.playingId == sample.id) {
                            toggleSample(sample)
                        }
                        .opacity(excluded.contains(sample.id) ? 0.5 : 1)
                    }
                }
            }
        }
        .padding(.horizontal, -6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice samples")
    }

    private func toggleSample(_ sample: AmbientVoiceSample) {
        if clips.playingId == sample.id {
            clips.stop()
            return
        }
        if let data = samplesAudioData {
            clips.toggle(sample, data: data)
            return
        }
        if let url = samplesAudioURL,
           samplesAudioURLDuration == nil || sample.audioStart < (samplesAudioURLDuration ?? .infinity)
        {
            clips.toggle(sample, url: url)
            return
        }
        guard hasLiveSpoolAudio else { return }
        if let cached = liveClipCache[sample.id] {
            clips.toggleClip(sample, wavData: cached)
            return
        }
        let dir = directory
        let ticket = clips.takeTicket()
        Task.detached(priority: .userInitiated) {
            let wav = AmbientVoiceSamples.extractLiveSpoolClipWAV(in: dir, start: sample.audioStart, end: sample.audioEnd)
            await MainActor.run {
                guard clips.honours(ticket), let wav, !wav.isEmpty else { return }
                liveClipCache[sample.id] = wav
                clips.toggleClip(sample, wavData: wav)
            }
        }
    }

    private func unlockVaultForSamples() {
        if let onRequestUnlock {
            onRequestUnlock()
            return
        }
        guard !unlockingVault else { return }
        unlockingVault = true
        let dir = directory
        let id = speaker.id
        Task.detached(priority: .userInitiated) {
            let unlocked = try? AmbientVault.unlockSession(in: dir, reason: "Unlock moment to hear voice clip")
            let picked = unlocked.map { AmbientVoiceSamples.pick(speakerId: id, in: $0.doc) } ?? []
            let audioData = picked.isEmpty ? nil : unlocked?.decryptAudioData()
            await MainActor.run {
                unlockingVault = false
                if unlocked != nil {
                    isVaultSealed = false
                    samples = picked
                    samplesAudioData = audioData
                    samplesAudioURL = nil
                    samplesAudioURLDuration = nil
                    hasLiveSpoolAudio = false
                }
            }
        }
    }

    /// Reads the transcript (or uses the already-unlocked in-memory document) and locates playback
    /// audio off the main thread: RAM audio for unlocked AmbientVault moments, on-disk playback
    /// audio for regular sessions, or read-only live spool slices for in-progress recordings.
    private func loadSamples() async {
        if let voiceSamplesOverride {
            samples = voiceSamplesOverride
            isVaultSealed = false
            return
        }
        let dir = directory
        let id = speaker.id
        let passedDoc = unlockedDoc
        let passedAudioData = unlockedAudioData
        let passedSession = unlockedSession
        struct LoadedSamples: Sendable {
            let samples: [AmbientVoiceSample]
            let url: URL?
            let urlDuration: Double?
            let audioData: Data?
            let hasLiveSpool: Bool
            let isSealed: Bool
        }
        let loaded = await Task.detached(priority: .userInitiated) { () -> LoadedSamples in
            let hasUnlockedAccess = passedAudioData != nil || passedSession != nil
            if !hasUnlockedAccess, AmbientVault.isSessionEncrypted(in: dir) {
                return LoadedSamples(samples: [], url: nil, urlDuration: nil, audioData: nil, hasLiveSpool: false, isSealed: true)
            }
            guard let doc = passedDoc ?? passedSession?.doc ?? MeetingStore.loadTranscript(in: dir) else {
                return LoadedSamples(samples: [], url: nil, urlDuration: nil, audioData: nil, hasLiveSpool: false, isSealed: false)
            }
            let picked = AmbientVoiceSamples.pick(speakerId: id, in: doc)
            guard !picked.isEmpty else {
                return LoadedSamples(samples: [], url: nil, urlDuration: nil, audioData: nil, hasLiveSpool: false, isSealed: false)
            }
            if let data = passedAudioData, !data.isEmpty {
                return LoadedSamples(samples: picked, url: nil, urlDuration: nil, audioData: data, hasLiveSpool: false, isSealed: false)
            }
            if let session = passedSession {
                let data = session.decryptAudioData()
                return LoadedSamples(samples: picked, url: nil, urlDuration: nil, audioData: data, hasLiveSpool: false, isSealed: false)
            }
            let fm = FileManager.default
            let isLiveLocked = MeetingStore.isSessionLocked(dir)
            let existingURL: URL? = {
                let m4a = dir.appendingPathComponent("audio.m4a")
                if let size = (try? fm.attributesOfItem(atPath: m4a.path)[.size] as? NSNumber)?.intValue, size > 256 {
                    return m4a
                }
                let wav = dir.appendingPathComponent("audio.wav")
                if let size = (try? fm.attributesOfItem(atPath: wav.path)[.size] as? NSNumber)?.intValue, size > 44 {
                    return wav
                }
                return nil
            }()
            let playbackURL: URL? = isLiveLocked ? existingURL : (existingURL ?? MeetingStore.ensurePlaybackAudio(in: dir))
            let urlDuration = playbackURL.flatMap { MeetingStorageTier.audioDurationSeconds(of: $0) }
            let needsLiveSpool = playbackURL == nil
                || (urlDuration != nil && picked.contains { $0.audioStart >= (urlDuration ?? 0) })
            let spoolDur = needsLiveSpool ? AmbientVoiceSamples.spoolDurationSeconds(in: dir) : 0
            let minClipStart = picked.map(\.audioStart).min() ?? .infinity
            let hasLiveSpool = spoolDur > minClipStart
            return LoadedSamples(
                samples: picked,
                url: playbackURL,
                urlDuration: urlDuration,
                audioData: nil,
                hasLiveSpool: hasLiveSpool,
                isSealed: false)
        }.value
        guard !Task.isCancelled else { return }
        samples = loaded.samples
        samplesAudioURL = loaded.url
        samplesAudioURLDuration = loaded.urlDuration
        samplesAudioData = loaded.audioData
        hasLiveSpoolAudio = loaded.hasLiveSpool
        isVaultSealed = loaded.isSealed
    }

    private struct VaultUnlockSampleRow: View {
        let isUnlocking: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(alignment: .center, spacing: 7) {
                    if isUnlocking {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                            .frame(width: 10, height: 10)
                    } else {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(hovering ? Palette.accent : Color.primary.opacity(0.45))
                            .frame(width: 10)
                    }
                    Text(isUnlocking ? "Unlocking moment…" : "Unlock moment to hear clip")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary.opacity(hovering ? 0.92 : 0.72))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(height: 21)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovering ? Color.primary.opacity(0.05) : Color.clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isUnlocking)
            .onHover { hovering = $0 }
            .help("Authenticate with Touch ID to decrypt this moment’s audio in memory")
            .accessibilityLabel("Unlock moment to hear clip")
        }
    }

    /// `▶ 0:09  “The most funniest story I came across…”`: the whole row plays (or stops) the clip.
    private struct VoiceSampleRow: View {
        let sample: AmbientVoiceSample
        let isPlaying: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(isPlaying || hovering ? Palette.accent : Color.primary.opacity(0.45))
                        .frame(width: 10)
                    Text(sample.timeLabel)
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                    Text("“\(sample.text)”")
                        .font(.system(size: 11))
                        .foregroundStyle(isPlaying ? Color.primary : Color.primary.opacity(hovering ? 0.9 : 0.72))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if sample.isOverlap {
                        Text("overlap")
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.quaternary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 21)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isPlaying ? Palette.accent.opacity(0.1) : (hovering ? Color.primary.opacity(0.05) : Color.clear)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(isPlaying ? "Stop" : (sample.isOverlap ? "Hear this voice at \(sample.timeLabel) (overlapping speech)" : "Hear this voice at \(sample.timeLabel)"))
            .accessibilityLabel("\(isPlaying ? "Stop" : "Play") sample at \(sample.timeLabel): \(sample.text)")
        }
    }

    /// 1-click answer for an unsure guess: `person` is the assumed name or the runner-up.
    private func confirm(_ person: String) {
        guard !noneKept else { return }
        if !excluded.isEmpty {
            onReview?(.init(excluded: excluded, kept: kept, name: person, isMe: profile(named: person)?.isSelfProfile == true))
            return
        }
        let addSample = savesVoiceID(for: person)
        if let onConfirm {
            onConfirm(person, addSample)
        } else {
            onCommit(person, profile(named: person)?.isSelfProfile == true, addSample)
        }
    }

    /// One full-width answer row: the primary one sits on a caret-orange wash, the others stay
    /// quiet until hovered.
    private struct DecisionRow: View {
        enum Kind { case primary, plain }

        let title: String
        let detail: String?
        let kind: Kind
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(title)
                        .font(.system(size: 12, weight: kind == .primary ? .semibold : .regular))
                        .foregroundStyle(kind == .primary ? Palette.accent : Color.primary.opacity(hovering ? 1 : 0.85))
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if kind == .primary {
                        Image(systemName: "return")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Palette.accent.opacity(0.7))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: kind == .primary ? 26 : 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fill)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(detail.map { "\(title) \($0)" } ?? title)
        }

        private var fill: Color {
            switch kind {
            case .primary: return Palette.accent.opacity(hovering ? 0.20 : 0.12)
            case .plain: return hovering ? Color.primary.opacity(0.06) : Color.clear
            }
        }
    }

    private struct SuggestionRow: View {
        let entry: SpeakerVoiceprintStore.Entry
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: 11.5))
                        .foregroundStyle(hovering ? Palette.accent : Color.primary.opacity(0.85))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(entry.isSelfProfile ? "you" : (entry.hasVoiceprint ? "Voice ID" : ""))
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}

// MARK: - Day scrubber

/// The day at a glance on one rail: a dotted baseline for quiet time, solid caret-orange spans
/// for ambient speech, ink bars for formal meetings, faint ticks for cues and open loops, and a
/// floating orange now-pill as the rail's only badge.
struct AmbientDayScrubber: View {
    let day: Date
    let items: [AmbientTimelineItem]
    let isLive: Bool
    let scheme: ColorScheme
    var accentColor: Color = Palette.accent
    var secondaryAccentColor: Color? = nil
    var nowPillTextColor: Color = .white
    /// Every picture and file of the day, each pinned above the rail at its minute. Empty draws only
    /// the ones no moment holds, as small dots.
    var pins: [DeckVisual] = []
    var onSelectPin: (DeckVisual) -> Void = { _ in }
    let onSelectMoment: (String) -> Void
    let onSelectMeeting: (String) -> Void

    private static let baselineY: CGFloat = 22
    private static let hitHeight: CGFloat = 17

    private var range: ClosedRange<Date> {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let real = items.filter {
            if case .quiet = $0 { return false }
            return true
        }
        let earliest = real.map(\.start).min()
        let latest = real.map(\.end).max()
        var lower = min(earliest ?? dayStart.addingTimeInterval(8 * 3600), dayStart.addingTimeInterval(8 * 3600))
        lower = cal.dateInterval(of: .hour, for: lower)?.start ?? lower
        var upperBase = latest ?? dayStart.addingTimeInterval(18 * 3600)
        if cal.isDateInToday(day) {
            upperBase = max(upperBase, Date())
        } else {
            upperBase = max(upperBase, dayStart.addingTimeInterval(18 * 3600))
        }
        var upper = (cal.dateInterval(of: .hour, for: upperBase)?.end ?? upperBase)
        upper = min(upper, dayEnd)
        if upper.timeIntervalSince(lower) < 3 * 3600 {
            upper = min(dayEnd, lower.addingTimeInterval(3 * 3600))
        }
        return lower...upper
    }

    var body: some View {
        GeometryReader { geo in
            let r = range
            let span = max(1, r.upperBound.timeIntervalSince(r.lowerBound))
            let width = geo.size.width
            let x: (Date) -> CGFloat = { d in
                CGFloat(min(max(0, d.timeIntervalSince(r.lowerBound) / span), 1)) * width
            }
            let hours = marks(in: r, every: 3600)
            let step = hours.count > 12 ? 3 : (hours.count > 6 ? 2 : 1)
            let ink = Palette.ink(scheme)
            ZStack(alignment: .topLeading) {
                // Quiet: nothing saved, so nothing solid.
                Path { p in
                    p.move(to: CGPoint(x: 0.5, y: Self.baselineY))
                    p.addLine(to: CGPoint(x: max(0.5, width - 0.5), y: Self.baselineY))
                }
                .stroke(ink.opacity(scheme == .dark ? 0.30 : 0.26),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.01, 4]))

                if span <= 4 * 3600 {
                    ForEach(Array(marks(in: r, every: 900).enumerated()), id: \.offset) { _, t in
                        if Int(t.timeIntervalSince(r.lowerBound)) % 3600 != 0 {
                            Rectangle()
                                .fill(Surface.hairline(scheme))
                                .frame(width: 0.5, height: 2.5)
                                .offset(x: x(t), y: Self.baselineY + 2)
                        }
                    }
                }

                ForEach(Array(hours.enumerated()), id: \.offset) { idx, h in
                    let major = idx % step == 0
                    Rectangle()
                        .fill(Surface.hairline(scheme))
                        .frame(width: 0.5, height: major ? 5 : 3)
                        .offset(x: x(h), y: Self.baselineY + 2)
                    if major {
                        Text(Self.hourLabel(h))
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .offset(x: min(x(h) - 6, width - 20), y: Self.baselineY + 8)
                    }
                }

                ForEach(items) { item in
                    mark(item, x: x, width: width, ink: ink)
                }

                ForEach(pins) { visual in
                    pin(visual, at: min(width - 3, max(3, x(visual.capturedAt))), ink: ink)
                }

                if isLive {
                    TabVisibilityReader { isActiveTab, windowOnScreen in
                        if isActiveTab && windowOnScreen {
                            TimelineView(.everyMinute) { ctx in
                                nowPill(at: x(ctx.date), date: ctx.date, width: width)
                            }
                        } else {
                            let now = Date()
                            nowPill(at: x(now), date: now, width: width)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mark(_ item: AmbientTimelineItem, x: (Date) -> CGFloat, width: CGFloat, ink: Color) -> some View {
        switch item {
        case .moment(let m):
            let x0 = x(m.start)
            let w = max(3, x(m.end) - x0)
            let helpLine = m.record.isEncrypted
                ? "\(AmbientFormat.time.string(from: m.start)) · \(AmbientFormat.duration(m.durationSeconds)) · Locked moment"
                : "\(AmbientFormat.time.string(from: m.start)) · \(AmbientFormat.duration(m.durationSeconds)) · \(m.record.previewText)"
            Button { onSelectMoment(m.id) } label: {
                Capsule(style: .continuous)
                    .fill(accentColor)
                    .frame(width: w, height: 3)
                    .frame(width: w + 6, height: Self.hitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpLine)
            .accessibilityLabel("Moment at \(AmbientFormat.time.string(from: m.start))")
            .offset(x: x0 - 3, y: Self.baselineY - Self.hitHeight / 2)
            if !m.record.isEncrypted, !m.openLoops.isEmpty {
                Rectangle()
                    .fill(VibePalette.mood(.surprised, scheme))
                    .frame(width: 1, height: 4)
                    .offset(x: x0 + w / 2, y: Self.baselineY - 8)
                    .allowsHitTesting(false)
            }
        case .meeting(let rec):
            let s = AmbientTimelineStore.meetingSpan(of: rec)
            let x0 = x(s.lowerBound)
            let w = max(3, x(s.upperBound) - x0)
            Button { onSelectMeeting(rec.id) } label: {
                Capsule(style: .continuous)
                    .fill(ink.opacity(scheme == .dark ? 0.50 : 0.42))
                    .frame(width: w, height: 3)
                    .frame(width: w + 6, height: Self.hitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Recorded in meeting · \(rec.title)")
            .accessibilityLabel("Meeting \(rec.title)")
            .offset(x: x0 - 3, y: Self.baselineY - Self.hitHeight / 2)
        case .cue(let c):
            Rectangle()
                .fill(secondaryAccentColor ?? VibePalette.mood(.neutral, scheme))
                .frame(width: 1, height: 5)
                .frame(width: 7, height: 9)
                .contentShape(Rectangle())
                .help("\(AmbientFormat.time.string(from: c.at)) · \(c.title)")
                .offset(x: x(c.at) - 3.5, y: Self.baselineY - 4.5)
        case .photo where !pins.isEmpty, .attachment where !pins.isEmpty:
            EmptyView()
        case .photo(let p):
            // A photo no moment holds: a small dot just above the rail, where it was taken.
            Circle()
                .fill(secondaryAccentColor ?? VibePalette.mood(.neutral, scheme))
                .frame(width: 3, height: 3)
                .frame(width: 7, height: 9)
                .contentShape(Rectangle())
                .help("\(AmbientFormat.time.string(from: p.capturedAt)) · \(p.kindLabel)")
                .accessibilityLabel("\(p.kindLabel) at \(AmbientFormat.time.string(from: p.capturedAt))")
                .offset(x: x(p.capturedAt) - 3.5, y: Self.baselineY - 8.5)
        case .attachment(let a):
            // Something attached on this Mac that no moment holds: the same small dot.
            Circle()
                .fill(secondaryAccentColor ?? VibePalette.mood(.neutral, scheme))
                .frame(width: 3, height: 3)
                .frame(width: 7, height: 9)
                .contentShape(Rectangle())
                .help("\(AmbientFormat.time.string(from: a.capturedAt)) · \(a.kindLabel)")
                .accessibilityLabel("\(a.kindLabel) at \(AmbientFormat.time.string(from: a.capturedAt))")
                .offset(x: x(a.capturedAt) - 3.5, y: Self.baselineY - 8.5)
        case .quiet:
            EmptyView()
        }
    }

    /// A small print on a stem: something was captured at this minute.
    private func pin(_ visual: DeckVisual, at px: CGFloat, ink: Color) -> some View {
        Button { onSelectPin(visual) } label: {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                    .fill(ink.opacity(scheme == .dark ? 0.78 : 0.66))
                    .frame(width: 6, height: 5)
                Rectangle().fill(ink.opacity(0.3)).frame(width: 1, height: 4)
            }
            .frame(width: 10, height: 12, alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(AmbientFormat.time.string(from: visual.capturedAt)) · \(visual.kindLabel)")
        .accessibilityLabel("\(visual.kindLabel) at \(AmbientFormat.time.string(from: visual.capturedAt))")
        .offset(x: px - 5, y: Self.baselineY - 14)
    }

    private func nowPill(at nx: CGFloat, date: Date, width: CGFloat) -> some View {
        let label = AmbientFormat.pillTime.string(from: date)
        let pillWidth = CGFloat(label.count) * 5.6 + 10
        let px = min(max(0, nx - pillWidth / 2), max(0, width - pillWidth))
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(accentColor)
                .frame(width: 1, height: Self.baselineY - 13)
                .offset(x: min(max(0, nx - 0.5), width - 1), y: 15)
            Text(label)
                .onOneLine()
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .foregroundStyle(nowPillTextColor)
                .frame(width: pillWidth, height: 15)
                .background(Capsule(style: .continuous).fill(accentColor))
                .offset(x: px, y: 0)
        }
        .allowsHitTesting(false)
        .accessibilityLabel("Now, \(label)")
    }

    private func marks(in r: ClosedRange<Date>, every step: TimeInterval) -> [Date] {
        var out: [Date] = []
        var t = r.lowerBound
        while t <= r.upperBound {
            out.append(t)
            t = t.addingTimeInterval(step)
        }
        return out
    }

    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "ha"
        f.amSymbol = "a"
        f.pmSymbol = "p"
        return f
    }()

    static func hourLabel(_ d: Date) -> String { hourFormatter.string(from: d) }
}

// MARK: - Unified mood + sound + seek strip

/// One 4 pt strip under a moment's actions: the mood ribbon, tiny sound ticks above it, and the
/// playhead. Click or drag to seek. With no expressive turns it settles into a hairline scrubber.
struct AmbientSeekStrip: View {
    struct Summary {
        let hasMood: Bool
        let muted: [MeetingSegment]

        init(_ segments: [MeetingSegment]) {
            hasMood = MeetingMoodTimeline.expressiveCount(segments) > 0
            muted = segments.filter(\.isPeerMuted)
        }
    }

    let summary: Summary
    let contentKey: String
    let segments: [MeetingSegment]
    let runs: [MeetingSoundRun]
    let clock: AmbientMomentClock
    /// Transcript time of the playhead, or nil when this moment is not loaded.
    let playhead: Double?
    let scheme: ColorScheme
    /// Live scrub (drag in progress).
    let onScrub: (Double) -> Void
    /// Commit: seek there and play.
    let onSeek: (Double) -> Void

    /// Where the drag in progress was last, to tell what it passes.
    @State private var scrubbedTo: Double?

    private static let height: CGFloat = 18
    private static let stripHeight: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let midY = Self.height / 2 + 2
            let ink = Palette.ink(scheme)
            let notKept = clock.audioOffset > 0 ? CGFloat(clock.audioOffset / clock.total) * width : 0
            let headX = playhead.map { CGFloat(clock.fraction($0)) * width }
            ZStack(alignment: .topLeading) {
                if summary.hasMood {
                    MoodRibbonCanvas(
                        contentKey: contentKey,
                        segments: segments,
                        viewStart: clock.base,
                        viewSpan: clock.total,
                        scheme: scheme,
                        trackHeight: Self.stripHeight,
                        tint: .paper
                    )
                    .equatable()
                    .frame(width: width, height: Self.stripHeight)
                    .background(Capsule(style: .continuous).fill(ink.opacity(0.06)))
                    .mask(alignment: .leading) { dimMask(width: width, notKept: notKept, headX: headX) }
                    .offset(y: midY - Self.stripHeight / 2)
                } else {
                    Rectangle()
                        .fill(Surface.hairline(scheme))
                        .frame(width: width, height: 1)
                        .mask(alignment: .leading) { dimMask(width: width, notKept: notKept, headX: nil) }
                        .offset(y: midY - 0.5)
                    if let headX, headX > notKept {
                        Rectangle()
                            .fill(ink.opacity(0.55))
                            .frame(width: headX - notKept, height: 1.5)
                            .offset(x: notKept, y: midY - 0.75)
                    }
                }

                ForEach(runs) { run in
                    Rectangle()
                        .fill(ink.opacity(0.42))
                        .frame(width: 1, height: 3)
                        .offset(x: min(width - 1, CGFloat(clock.fraction(run.start)) * width), y: midY - Self.stripHeight / 2 - 5)
                }

                // Peer-muted silenced stretches: drawn as calm dotted gaps along the seek strip.
                ForEach(summary.muted) { seg in
                    let x0 = CGFloat(clock.fraction(seg.start)) * width
                    let x1 = CGFloat(clock.fraction(seg.end)) * width
                    let spanW = max(6, x1 - x0)
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color(nsColor: .windowBackgroundColor).opacity(0.88))
                            .frame(width: spanW, height: Self.stripHeight + 2)
                        Path { p in
                            p.move(to: CGPoint(x: 0.5, y: Self.stripHeight / 2 + 1))
                            p.addLine(to: CGPoint(x: max(0.5, spanW - 0.5), y: Self.stripHeight / 2 + 1))
                        }
                        .stroke(
                            ink.opacity(scheme == .dark ? 0.35 : 0.30),
                            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [0.01, 3.2])
                        )
                    }
                    .frame(width: spanW, height: Self.stripHeight + 2)
                    .offset(x: min(max(0, x0), max(0, width - spanW)), y: midY - Self.stripHeight / 2 - 1)
                }

                if let headX {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Palette.accent)
                        .frame(width: 2, height: 12)
                        .offset(x: min(width - 2, max(0, headX - 1)), y: midY - 6)
                }
            }
            .frame(width: width, height: Self.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard abs(value.translation.width) > 2 else { return }
                        let next = time(at: value.location.x, width: width)
                        if let scrubbedTo {
                            TrackpadHaptics.shared.scrubbed(
                                from: scrubbedTo, to: next, over: TrackpadDetents(segments: segments, runs: runs))
                        }
                        scrubbedTo = next
                        onScrub(next)
                    }
                    .onEnded { value in
                        scrubbedTo = nil
                        onSeek(time(at: value.location.x, width: width))
                    }
            )
        }
        .frame(height: Self.height)
        .help(clock.audioOffset > 0 ? "Click or drag to seek. The faded start has no audio kept." : "Click or drag to seek")
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(playhead.map { "\(AmbientFormat.clock(clock.display($0))) of \(AmbientFormat.clock(clock.total))" } ?? "Not playing")
    }

    /// Audio that was not kept fades back, and once playing, what is still ahead sits a step quieter.
    private func dimMask(width: CGFloat, notKept: CGFloat, headX: CGFloat?) -> some View {
        let played = max(notKept, min(width, headX ?? width))
        return HStack(spacing: 0) {
            Color.black.opacity(0.3).frame(width: notKept)
            Color.black.frame(width: max(0, played - notKept))
            Color.black.opacity(0.55).frame(width: max(0, width - played))
        }
        .frame(width: width, alignment: .leading)
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        clock.transcriptTime(atFraction: Double(min(width, max(0, x)) / width))
    }
}

// MARK: - Small pieces

/// The orange text caret from Yap's identity, blinking while speech is being captured.
/// Stops its repeating CA animation cleanly whenever hidden, occluded, unfocused, or under Reduce Motion.
struct AmbientCaret: View {
    let animate: Bool
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = true

    var body: some View {
        if !animate {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Palette.accent)
                .frame(width: 2, height: 12)
        } else {
            TabVisibilityReader { isActiveTab, windowOnScreen in
                let shouldAnimate = WindowAnimationGate.shouldAnimate(
                    isActiveTab: isActiveTab,
                    isWindowOnScreen: windowOnScreen,
                    isWindowKey: activeState == .key,
                    reduceMotion: reduceMotion
                )
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Palette.accent)
                    .frame(width: 2, height: 12)
                    .opacity(shouldAnimate ? (on ? 1 : 0.15) : 1)
                    .onAppear { syncAnimation(active: shouldAnimate) }
                    .onChange(of: shouldAnimate) { _, active in syncAnimation(active: active) }
                    .onDisappear { syncAnimation(active: false) }
            }
        }
    }

    private func syncAnimation(active: Bool) {
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { on = true }
        if active {
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                on = false
            }
        }
    }
}

/// The header's bottom hairline. While clips are being transcribed it turns caret-orange, with a
/// brighter stretch sweeping across (a steady line under Reduce Motion or when unfocused/occluded).
struct AmbientHeaderHairline: View {
    let isFinalizing: Bool
    let scheme: ColorScheme
    let animate: Bool
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    var body: some View {
        if !isFinalizing {
            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)
                .accessibilityHidden(true)
        } else {
            TabVisibilityReader { isActiveTab, windowOnScreen in
                let shouldSweep = WindowAnimationGate.shouldAnimate(
                    isActiveTab: animate && isActiveTab,
                    isWindowOnScreen: windowOnScreen,
                    isWindowKey: activeState == .key,
                    reduceMotion: reduceMotion
                )
                GeometryReader { geo in
                    let width = geo.size.width
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Palette.accent.opacity(0.28))
                        Rectangle()
                            .fill(Palette.accent)
                            .frame(width: shouldSweep ? width * 0.22 : width)
                            .opacity(shouldSweep ? 1 : 0.6)
                            .offset(x: shouldSweep ? (sweep ? width : -width * 0.22) : 0)
                    }
                    .clipped()
                }
                .frame(height: 1.5)
                .accessibilityHidden(false)
                .accessibilityLabel("Finalizing clips")
                .onAppear { syncSweep(active: shouldSweep) }
                .onChange(of: shouldSweep) { _, active in syncSweep(active: active) }
                .onDisappear { syncSweep(active: false) }
            }
        }
    }

    private func syncSweep(active: Bool) {
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { sweep = false }
        if active {
            withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                sweep = true
            }
        }
    }
}

/// Plain text actions: no pills or boxes, accent on hover / emphasis.
struct TimelineActionStyle: ButtonStyle {
    var emphasized = false
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        TimelineActionLabel(configuration: configuration, emphasized: emphasized, destructive: destructive)
    }
}

private struct TimelineActionLabel: View {
    let configuration: ButtonStyleConfiguration
    let emphasized: Bool
    let destructive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .labelStyle(.titleAndIcon)
            .onOneLine()
            .foregroundStyle(isEnabled ? color : Color.secondary.opacity(0.4))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }

    private var color: Color {
        if destructive { return hovering ? Color.red : Color.secondary }
        if emphasized || hovering { return Palette.accent }
        return Color.secondary
    }
}

/// `All   Saved 3`: a plain text filter. The selected word is ink with a 1 px underline.
/// The header over the Ambient timeline. With room for it, the date stands in the middle with
/// the status and filter on its left and the actions on its right. In a pane too narrow for
/// that, such as beside a full deck, the date and the actions share the first row and the status
/// and the filter share one below, so nothing in it is ever squeezed.
///
/// One layout rather than two arrangements to pick from: the search field keeps its focus when
/// the header changes between them.
struct AmbientHeaderLayout: Layout {
    enum Part: LayoutValueKey {
        case date, stats, status, filter, actions, chip
        static let defaultValue: Part = .date
    }

    /// Kept clear around the date in the wide arrangement.
    var gap: CGFloat = 10
    /// How far the side columns hang below the top of the date in the wide arrangement.
    var sideTop: CGFloat = 15
    var dateSpacing: CGFloat = 2

    private static let rowGap: CGFloat = 6
    private static let columnSpacing: CGFloat = 5

    struct Placement {
        var part: Part
        var frame: CGRect
    }

    struct Arrangement {
        var isWide: Bool
        var placements: [Placement]
        var height: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 0)).width
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for item in arrange(width: bounds.width, subviews: subviews).placements {
            subviews.first { $0[Part.self] == item.part }?.place(
                at: CGPoint(x: bounds.minX + item.frame.minX, y: bounds.minY + item.frame.minY),
                proposal: ProposedViewSize(item.frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> Arrangement {
        Self.arrange(
            width: width, gap: gap, sideTop: sideTop, dateSpacing: dateSpacing
        ) { part, proposed in
            subviews.first { $0[Part.self] == part }?
                .sizeThatFits(ProposedViewSize(width: proposed, height: nil)) ?? .zero
        }
    }

    /// `measure` gives a part's size for a width: `0` for the least it can do with, `nil` for all it
    /// would like.
    static func arrange(
        width: CGFloat, gap: CGFloat, sideTop: CGFloat, dateSpacing: CGFloat,
        measure: (Part, CGFloat?) -> CGSize
    ) -> Arrangement {
        let date = measure(.date, nil), stats = measure(.stats, nil), filter = measure(.filter, nil)
        let side = (width - max(date.width, stats.width)) / 2 - gap
        let left = max(measure(.status, 0).width, filter.width)
        let right = max(measure(.actions, 0).width, measure(.chip, nil).width)
        var placed: [Placement] = []
        func put(_ part: Part, _ x: CGFloat, _ y: CGFloat, _ size: CGSize) {
            placed.append(Placement(part: part, frame: CGRect(origin: CGPoint(x: x, y: y), size: size)))
        }

        if max(left, right) <= side {
            put(.date, (width - date.width) / 2, 0, date)
            put(.stats, (width - stats.width) / 2, date.height + dateSpacing, stats)
            let status = measure(.status, side), actions = measure(.actions, side)
            put(.status, 0, sideTop, status)
            put(.filter, 0, sideTop + status.height + columnSpacing, filter)
            put(.actions, width - actions.width, sideTop, actions)
            let chip = measure(.chip, side)
            put(.chip, width - chip.width, sideTop + actions.height + columnSpacing, chip)
            let height = placed.map(\.frame.maxY).max() ?? 0
            return Arrangement(isWide: true, placements: placed, height: height)
        }

        let actions = measure(.actions, max(0, width - date.width - gap))
        let top = max(date.height, actions.height)
        put(.date, 0, (top - date.height) / 2, date)
        put(.actions, width - actions.width, (top - actions.height) / 2, actions)
        var y = top + rowGap - 2
        let chip = measure(.chip, width)
        let room = stats.width + (chip.width > 0 ? gap + chip.width : 0)
        let statsLine = CGSize(width: min(stats.width, width), height: stats.height)
        if room <= width {
            let row = max(stats.height, chip.height)
            put(.stats, 0, y + (row - stats.height) / 2, statsLine)
            put(.chip, width - chip.width, y + (row - chip.height) / 2, chip)
            y += row + rowGap
        } else {
            put(.stats, 0, y, statsLine)
            y += stats.height + columnSpacing
            put(.chip, 0, y, chip)
            y += chip.height + rowGap
        }
        let status = measure(.status, max(0, width - filter.width - gap))
        let row = max(status.height, filter.height)
        put(.status, 0, y + (row - status.height) / 2, status)
        put(.filter, width - filter.width, y + (row - filter.height) / 2, filter)
        return Arrangement(isWide: false, placements: placed, height: y + row)
    }
}

struct AmbientFilterToggle: View {
    let title: String
    let count: Int?
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                if let count {
                    Text("\(count)")
                        .font(.system(size: 10).monospacedDigit())
                        .opacity(0.75)
                }
            }
            .foregroundStyle(selected ? Color.primary : (hovering ? Color.primary.opacity(0.8) : Color.secondary))
            .onOneLine()
            .padding(.bottom, 3)
            .overlay(alignment: .bottom) {
                Rectangle().fill(selected ? Color.primary : Color.clear).frame(height: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Compact trailing Play / Stop button for an Ambient event / cue row.
/// Observes `player` (not the 30 Hz clock directly) so idle rows never redraw during playback;
/// only the single actively playing row mounts `AmbientClipProgressRing` on `player.clock`.
struct AmbientCuePlayButton: View {
    let clipId: String
    let title: String
    let isEnabled: Bool
    let disabledTooltip: String
    @ObservedObject var player: MeetingAudioPlayer
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var isPlayingThis: Bool {
        player.activeClipId == clipId && player.isPlaying
    }

    private var isLoadingThis: Bool {
        player.loadingClipId == clipId
    }

    var body: some View {
        Button(action: onToggle) {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .overlay {
                        if isPlayingThis, let range = player.activeClipRange {
                            AmbientClipProgressRing(playhead: player.clock, range: range)
                        } else if isEnabled {
                            Circle()
                                .strokeBorder(
                                    hovering ? Palette.accent.opacity(0.45) : Surface.hairline(scheme),
                                    lineWidth: 0.75
                                )
                        }
                    }

                if isLoadingThis {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.55)
                } else {
                    Image(systemName: isPlayingThis ? "stop.fill" : "play.fill")
                        .font(.system(size: isPlayingThis ? 6.5 : 7.5, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .offset(x: isPlayingThis ? 0 : 0.6)
                }
            }
            .frame(width: 20, height: 20)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled && !isPlayingThis && !isLoadingThis)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel(accessibilityText)
    }

    private var circleFill: Color {
        if isPlayingThis {
            return Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12)
        }
        if !isEnabled {
            return Color.clear
        }
        if hovering {
            return Palette.accent.opacity(scheme == .dark ? 0.14 : 0.10)
        }
        return Surface.wash(scheme).opacity(scheme == .dark ? 0.9 : 0.85)
    }

    private var iconColor: Color {
        if isPlayingThis { return Palette.accent }
        if !isEnabled { return Palette.ink(scheme).opacity(0.22) }
        if hovering { return Palette.accent }
        return Palette.ink(scheme).opacity(scheme == .dark ? 0.65 : 0.56)
    }

    private var helpText: String {
        if isPlayingThis || isLoadingThis { return "Stop" }
        return isEnabled ? "Play this clip" : disabledTooltip
    }

    private var accessibilityText: String {
        if isPlayingThis || isLoadingThis { return "Stop \(title)" }
        return isEnabled ? "Play clip: \(title)" : "\(title), \(disabledTooltip)"
    }
}

/// Thin circular progress arc rendered ONLY on the single cue button currently playing.
private struct AmbientClipProgressRing: View {
    @ObservedObject var playhead: MeetingAudioPlayer.PlayheadClock
    let range: ClosedRange<Double>

    private var progress: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0.01 else { return 0 }
        return min(1, max(0, (playhead.currentTime - range.lowerBound) / span))
    }

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Palette.accent.opacity(0.24), lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Palette.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(0.75)
        }
    }
}
