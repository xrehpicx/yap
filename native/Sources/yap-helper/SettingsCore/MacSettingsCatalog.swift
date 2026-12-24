import Foundation

// Every row of the Mac's Settings, listed once, for the search in its sidebar. Nothing here holds
// a value: a result leads to the section its row is in, and what a section shows (a locked vault,
// an exact count) stays that section's business.

/// The sections of Settings, in the order their pages show them: a page draws its sections from
/// this list, so what it shows and what search finds cannot drift apart. The raw value is the
/// anchor a link scrolls to, so it stays the same when a section moves to another page.
enum MacSettingsSection: String, CaseIterable, Identifiable, Sendable {
    // Shortcuts
    case hotkey, meetingShortcuts, actionShortcuts, hardwareTriggers
    // Dictation
    case text, cleanup, translation, accuracy, voicecommands, autosend
    // Vocabulary
    case learned, vocabulary, replacements, snippets
    // Meetings
    case meetings, recordedApps, meetingSpeakers, meetingNotes, vibesMood, meetingStorage, meetingSurfaces, meetingAdvanced
    // Ambient
    case ambient, subtitles, trace, ambientPrivacy, ambientNotices, ambientPower
    // Read Aloud & LYLA
    case tts, lyla
    // iPhone & Nearby
    case iphone, computeServers, nearby, spaces
    // Agents
    case ai, agentContext
    // Appearance & Sound
    case hardwareDeck, sounds, homeHeader, vibesLayout, feedback
    // Models
    case storage, model, localllm, imggen, resources
    // General
    case updates, history, privacyLock, app

    var id: String { rawValue }

    var category: AppStore.SettingsCategory {
        switch self {
        case .hotkey, .meetingShortcuts, .actionShortcuts, .hardwareTriggers: return .shortcuts
        case .text, .cleanup, .translation, .accuracy, .voicecommands, .autosend: return .dictation
        case .learned, .vocabulary, .replacements, .snippets: return .vocabulary
        case .meetings, .recordedApps, .meetingSpeakers, .meetingNotes, .vibesMood, .meetingStorage, .meetingSurfaces, .meetingAdvanced: return .meetings
        case .ambient, .subtitles, .trace, .ambientPrivacy, .ambientNotices, .ambientPower: return .ambient
        case .tts, .lyla: return .voice
        case .iphone, .computeServers, .nearby, .spaces: return .devices
        case .ai, .agentContext: return .agents
        case .hardwareDeck, .sounds, .homeHeader, .vibesLayout, .feedback: return .appearance
        case .storage, .model, .localllm, .imggen, .resources: return .models
        case .updates, .history, .privacyLock, .app: return .general
        }
    }

    /// Where a link leads. Section names come first, then the names older links use, then the
    /// pages' own names, which lead to the top of the page.
    static func forAnchor(_ anchor: String) -> MacSettingsSection? {
        if let section = MacSettingsSection(rawValue: anchor) { return section }
        switch anchor {
        case "vibes": return .vibesLayout
        case "usage", "performance", "telemetry": return .resources
        case "phonesync": return .iphone
        case "skills": return .ai
        case "home": return .homeHeader
        default:
            guard let page = AppStore.SettingsCategory(rawValue: anchor) else { return nil }
            return allCases.first { $0.category == page }
        }
    }

    /// The folded part of its page this section is in, if it is in one.
    var disclosure: MacSettingsDisclosure? {
        switch self {
        case .meetingAdvanced: return .meetingAdvanced
        case .model, .localllm, .imggen: return .individualModels
        default: return nil
        }
    }

    /// The section to show in this one's place. While Ambient is off its other sections have
    /// nothing to set, so a link or a search for one leads to the switch that turns it on.
    func shown(ambientEnabled: Bool) -> MacSettingsSection {
        switch self {
        case .ambientPrivacy, .ambientNotices, .ambientPower: return ambientEnabled ? self : .ambient
        default: return self
        }
    }
}

/// The parts of a page that stay folded until they are opened, or a link leads inside.
enum MacSettingsDisclosure: CaseIterable, Sendable {
    case meetingAdvanced
    case individualModels

    /// What has to be open for `anchor` to have a place to scroll to.
    static func holding(anchor: String?) -> MacSettingsDisclosure? {
        anchor.flatMap(MacSettingsSection.forAnchor)?.disclosure
    }

    var sections: [MacSettingsSection] { MacSettingsSection.allCases.filter { $0.disclosure == self } }

    var title: String {
        switch self {
        case .meetingAdvanced: return "Advanced"
        case .individualModels: return "Individual Models"
        }
    }

    var detail: String {
        switch self {
        case .meetingAdvanced: return "Speaker matching in long meetings, room noise cleanup, and music"
        case .individualModels: return "Fine-grained controls for dictation, the local language model, and album art"
        }
    }
}

enum MacSettingsCatalog {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let section: MacSettingsSection
        let title: String
        /// Other words people look for it by.
        let keywords: String

        var category: AppStore.SettingsCategory { section.category }

        init(_ id: String, _ section: MacSettingsSection, _ title: String, _ keywords: String) {
            self.id = id
            self.section = section
            self.title = title
            self.keywords = keywords
        }
    }

    static let entries: [Entry] = [
        // Shortcuts
        Entry("hotkey-key", .hotkey, "Dictation key & presets", "hotkey shortcut fn option command space f18 trigger hold toggle hands-free double-tap"),
        Entry("hotkey-meeting", .meetingShortcuts, "Meeting toggle shortcut", "meeting record hotkey shortcut keybind"),
        Entry("hotkey-bookmark", .meetingShortcuts, "Meeting bookmark & note shortcuts", "bookmark meeting note timestamp moment mark pin quick note keybind shortcut"),
        Entry("hotkey-read", .actionShortcuts, "Read clipboard shortcut", "read clipboard narration tts speak aloud voice keybind shortcut"),
        Entry("hotkey-speak-image", .actionShortcuts, "Speak-an-Image shortcut", "speak image art flux klein visual picture overlay keybind shortcut"),
        Entry("hotkey-catchup", .actionShortcuts, "Quick Catch-Up shortcut", "catch up catchup recap summary summarize window minutes keybind shortcut"),
        Entry("catchup-apple-intelligence", .actionShortcuts, "Use Apple Intelligence", "catch up catchup recap summary summarize foundation models system language model on device local ai opt out engine"),
        Entry("hotkey-rewrite", .actionShortcuts, "Rewrite Selection shortcut", "rewrite selection selected text polish improve local ai preview replace keybind shortcut"),
        Entry("hotkey-scan", .actionShortcuts, "Scan to Cursor shortcut", "scan text camera ocr continuity camera iphone paper insert cursor caret keybind shortcut"),
        Entry("hardware-triggers", .hardwareTriggers, "Foot pedals, clickers & MIDI", "foot pedal clicker footswitch midi controller knob dial jog stream deck hardware button usb hid trigger push to talk presenter"),
        Entry("hardware-hid", .hardwareTriggers, "Listen to USB pedals and dials", "usb hid device pedal dial deck input monitoring keyboard keypad"),
        // Dictation
        Entry("dictation-deliver", .text, "Deliver text & auto-copy", "paste clipboard auto copy when no text field is focused"),
        Entry("dictation-live-typing", .text, "Type as you speak & liquid ink shimmer", "live typing type as you speak stream real time realtime shimmer liquid ink animation caret glow cursor"),
        Entry("dictation-caret-pill", .text, "Anchor Pill at Text Caret", "caret capsule pill indicator position cursor follow bottom of screen provisional words preview hud"),
        Entry("dictation-space", .text, "Add a space after each dictation", "trailing space"),
        Entry("dictation-clipboard", .text, "Put my clipboard back after pasting", "restore clipboard pasteboard"),
        Entry("dictation-format", .cleanup, "Tidy up what I say", "format formatting filler words scratch that new line lists"),
        Entry("dictation-digits", .cleanup, "Write amounts and dates as digits", "numbers digits dates currency dollars percent itn inverse text normalization"),
        Entry("dictation-polish", .cleanup, "Polish & format with local AI", "local ai polish llm lfm2.5 rewrite format"),
        Entry("dictation-system-model", .cleanup, "Use Apple Intelligence until it’s ready", "apple intelligence foundation models system language model bridge polish cold loading download local ai"),
        Entry("dictation-translate", .translation, "Translate my dictations", "translation translate language offline pack hindi spanish french english canary bilingual speak paste"),
        Entry("dictation-screen", .accuracy, "Use what’s on screen", "screen context names terms spelling"),
        Entry("dictation-learn", .accuracy, "Learn from my corrections", "learn edits corrections fixes"),
        Entry("dictation-voice-commands", .voicecommands, "Voice commands", "enable voice command trigger phrase send message submit return shortcut undo clear"),
        Entry("dictation-autosend", .autosend, "Auto-Send apps", "auto send return enter chat slack discord messages"),
        // Vocabulary
        Entry("vocab-learned", .learned, "Learned from your fixes", "learned corrections pronunciation fixes edits mishearing remember forget"),
        Entry("vocab-words", .vocabulary, "Custom vocabulary", "vocabulary words names terms spelling jargon"),
        Entry("vocab-replace", .replacements, "Text replacements", "replacements substitute phrase rewrite alias"),
        Entry("vocab-snippets", .snippets, "Snippets", "snippets trigger expansion expand shortcut phrase boilerplate address signature iphone sync"),
        // Meetings
        Entry("meetings-capture", .meetings, "Default capture mode", "meeting capture online call room mic audio"),
        Entry("meetings-language", .meetings, "Transcription language", "language english hinglish multilingual"),
        Entry("meetings-exclude", .meetings, "Keep my dictations out of transcripts", "exclude dictation meeting"),
        Entry("meetings-mic", .meetings, "Move to a better microphone automatically", "auto mic switch microphone"),
        Entry("meetings-stem", .meetings, "AirPods Stem Pinch", "airpods stem squeeze pinch mute mark moment double headphones"),
        Entry("recording-calls", .recordedApps, "Record only the call during a call", "process audio tap profile zoom teams facetime browser meet system audio call only other sounds music"),
        Entry("recording-apps", .recordedApps, "Apps left out of recordings", "exclude app excluded apps mute while recording silence spotify system audio slides privacy"),
        Entry("meetings-settings", .meetingSpeakers, "Meetings & diarization", "meeting diarization nemotron wespeaker speaker models download"),
        Entry("meetings-sensitivity", .meetingSpeakers, "Speaker auto-identification sensitivity", "voice id voiceprint sensitivity strict balanced relaxed confidence unsure names"),
        Entry("meetings-brief", .meetingNotes, "Write a brief when a meeting ends", "brief summary decisions action items questions"),
        Entry("meetings-reminders", .meetingNotes, "Apple Reminders for action items", "reminders tasks action items sync completion todo"),
        Entry("meetings-search", .meetingNotes, "Live search for meeting questions", "questions answers web search live beta"),
        Entry("meetings-mood", .vibesMood, "Show the mood of each turn", "mood emotion heatmap sensevoice timeline"),
        Entry("vibes-mood", .vibesMood, "Mood analysis & rescan", "vibes mood model sensevoice emotion download rescan scan meetings analysis retag"),
        Entry("meetings-storage", .meetingStorage, "Audio storage limit", "storage budget disk space gb recordings"),
        Entry("meetings-retention", .meetingStorage, "Keep meeting audio", "retention days forever delete recordings playback"),
        Entry("meetings-spotlight", .meetingSurfaces, "Show meetings in Spotlight", "spotlight search index macos find titles siri shortcuts"),
        Entry("meetings-folder", .meetingSurfaces, "Keep copies in a Yap Meetings folder", "finder folder mirror copy export markdown files m4a quick look plain"),
        Entry("meetings-embedder", .meetingAdvanced, "Speaker matching in long meetings", "cam++ campplus wespeaker embedder advanced"),
        Entry("meetings-denoise", .meetingAdvanced, "Clean noisy room audio", "noise denoise localvqe echo reverb hum advanced"),
        Entry("meetings-music", .meetingAdvanced, "Leave music out of transcripts", "music singing suppression"),
        // Ambient
        Entry("ambient-recording", .ambient, "Always-On Ambient Recording", "ambient always on listening background capture conversations timeline airpods"),
        Entry("ambient-subtitles", .subtitles, "Offline subtitles", "bilingual subtitles translation translate language captions foreign meetings pack"),
        Entry("ambient-trace", .trace, "Ambient Trace", "activity trace recall app window document title topic website exclude strict timeline what was i doing"),
        Entry("ambient-trace-places", .trace, "Named places & this Mac’s desk", "places location where office home neighbourhood neighborhood arrive leave desk"),
        Entry("ambient-trace-keep", .trace, "Keep or forget trace", "retention days session forget delete erase history activity places"),
        Entry("ambient-privacy", .ambientPrivacy, "Ambient privacy controls", "privacy lock mute snooze forget erase delete pause last 15 minutes hour episode"),
        Entry("ambient-vault", .ambientPrivacy, "Encrypt Ambient moments with Touch ID", "vault privacy lock encryption encrypted secure enclave touchid locked decrypt security"),
        Entry("ambient-presence", .ambientPrivacy, "Let nearby Yappers know when Ambient is listening", "presence broadcast nearby privacy wifi"),
        Entry("ambient-alerts", .ambientNotices, "Headphones-on room alerts", "room alerts door knock doorbell phone ring alarm headphones airpods hud notify"),
        Entry("ambient-names", .ambientNotices, "Call names", "name call nickname someone calling my name alert"),
        Entry("ambient-loops", .ambientNotices, "Capture open loops & promises", "open loops promises commitments todo follow up remind tasks"),
        Entry("ambient-search", .ambientNotices, "Ambient live search", "live search answers questions topics chip beta"),
        Entry("ambient-defer", .ambientPower, "Defer processing on low battery or high heat", "battery thermal heat low power defer postpone transcription energy advanced"),
        // Read Aloud & LYLA
        Entry("models-tts", .tts, "Read Aloud Voice", "model lyla narration caramel voice automatic tone and pauses phonon tts engine emotion language"),
        Entry("models-music", .tts, "Background music for long narration", "model music level volume narration read aloud ducking"),
        Entry("models-personal-voice", .tts, "Read Aloud in my Personal Voice", "personal voice own voice read back accessibility speech narration"),
        Entry("lyla", .lyla, "LYLA assistant (Beta)", "ambient hey lyla hands-free hands free dictate wake word send message read screen narration custom commands semantic exact phrase trigger threshold script shortcut shell computer control"),
        // iPhone & Nearby
        Entry("general-iphone", .iphone, "iPhone Sync", "iphone ios phone sync pair pairing code pin tailscale wifi bonjour devices unpair dictations vocabulary snippets sync history revert undo"),
        Entry("general-iphone-paste", .iphone, "Allow iPhone Action Button auto-paste", "iphone action button auto-paste autopaste paste"),
        Entry("general-iphone-compute", .iphone, "Allow iPhone compute offload", "mac compute offload iphone remote ios phone transcription transcribe polish speech models local llm mac studio macbook"),
        Entry("compute-servers", .computeServers, "Linux compute servers", "linux server gpu nvidia docker self-hosted ollama vllm llama yap server compute offload pair pairing code titles briefs"),
        Entry("meetings-nearby", .nearby, "Nearby Yappers & Voice ID sync", "meetings nearby yappers collab collaborative multi-mic multi mic voice id voiceprint sync trusted mac pairing code local network bonjour other macs auto-sync speakers shared rooms"),
        Entry("spaces-host", .spaces, "Host Spaces & Dimensions", "host spaces dimensions ar room pins 3d scan splat share nearby group public"),
        Entry("spaces-table", .spaces, "Table", "table session dinner together transcript nearby people chime who said what"),
        // Agents
        Entry("ai-skills", .ai, "Coding agents & Yap Skill", "ai skill agents claude code codex cursor antigravity opencode gemini copilot windsurf cline roo goose kiro droid symlink global install custom advanced hooks"),
        Entry("ambient-agents", .agentContext, "Share rolling 15m context with coding agents", "ambient agent context recent.md coding agents claude codex share rolling 15 minutes"),
        // Appearance & Sound
        Entry("ambient-deck", .hardwareDeck, "Hardware deck style", "hardware deck style appearance look monolith disc te composer sampler alabaster platter knob keys ambient meeting playback rotary dial theme"),
        Entry("ambient-set", .hardwareDeck, "Hardware set", "match deck companion sound pack sounds curated preset"),
        Entry("general-sounds", .sounds, "Sounds & sound pack", "play sounds sound pack clicks audio mute press release latch preview audition waveform " + SoundPack.allCases.map(\.name).joined(separator: " ")),
        Entry("general-stats", .homeHeader, "Home stats header style", "stats summary header layout timeline figures cadence sentence waveform heatmap rhythm telemetry chapters tokens appearance home ribbon"),
        Entry("vibes-layout", .vibesLayout, "Voice Vibes layout style", "vibes mood emotion layout style almanac portrait field instrument journal poster orbit spotlight appearance"),
        Entry("general-feedback", .feedback, "Show floating indicators", "feedback hud floating pill indicator chip"),
        Entry("general-trackpad", .feedback, "Trackpad feedback & Force Click", "trackpad haptic haptics force touch force click detents tap scrub bookmark"),
        // Models
        Entry("models-storage", .storage, "Model storage & tiers", "storage tier disk space free reclaim trim delete core essentials smart expressive full studio pack model manager"),
        Entry("models-speed", .model, "Speed & Accuracy models", "model instant fast light accurate fluid speech pro mini parakeet streaming download latency wer advanced individual"),
        Entry("models-localllm", .localllm, "Local language model", "llm mlx gemma qwen lfm language model rewrite polish ram memory download local ai advanced"),
        Entry("models-imggen", .imggen, "Local album art & Speak-an-Image (FLUX.2-Klein-4B)", "image album art cover flux klein 4b mlx 512 visual speak-an-image color tinting download apache advanced"),
        Entry("resources-timeline", .resources, "Today’s resource usage timeline", "resources memory ram cpu usage timeline performance activity footprint peak idle compute history midnight today clear iphone thermal battery telemetry device"),
        // General
        Entry("general-updates", .updates, "Software updates", "check for update install updates automatically release notes automatic version changelog change log what’s new whats new"),
        Entry("general-history", .history, "Keep a history", "history dictations saved privacy recordings"),
        Entry("general-ghost", .history, "Ghost Mode", "ghost bluetooth nearby announce do not record me stop recording people around privacy"),
        Entry("privacy-lock", .privacyLock, "Privacy Lock", "privacy lock locked mute vault what is blocked allow linux servers while locked strict"),
        Entry("general-app", .app, "App, login & files", "start login config json log data folder walkthrough onboarding"),
    ]

    // MARK: - Search

    private struct Indexed {
        let entry: Entry
        let title: [String]
        let compactTitle: String
        let keywords: [String]
        let page: [String]
    }

    private static let index: [Indexed] = entries.map { entry in
        let title = tokens(entry.title)
        return Indexed(
            entry: entry, title: title, compactTitle: title.joined(), keywords: tokens(entry.keywords),
            page: tokens(entry.category.title))
    }

    /// The words of `text`, without case, accents or punctuation.
    private static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// The rows that answer `query`, best first, ranked much as on the iPhone. Every word has to be
    /// found: in the title, the keywords or the page's name, whole or as the start of a word.
    /// Between equals the order of the pages decides.
    static func search(_ query: String) -> [Entry] {
        let words = tokens(query)
        guard !words.isEmpty else { return [] }
        return index.enumerated()
            .compactMap { offset, row in score(row, words).map { (offset: offset, score: $0, entry: row.entry) } }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
            .map(\.entry)
    }

    /// The sections those rows are in, best first, each once.
    static func sections(of found: [Entry]) -> [MacSettingsSection] {
        var seen: Set<MacSettingsSection> = []
        return found.map(\.section).filter { seen.insert($0).inserted }
    }

    private static func score(_ row: Indexed, _ words: [String]) -> Int? {
        var total = 0
        for word in words {
            if row.title.contains(word) {
                total += 100
            } else if row.keywords.contains(word) {
                total += 90
            } else if row.title.contains(where: { $0.hasPrefix(word) }) || row.compactTitle.hasPrefix(word) {
                total += 60
            } else if row.keywords.contains(where: { $0.hasPrefix(word) }) {
                total += 40
            } else if row.page.contains(where: { $0.hasPrefix(word) }) {
                total += 20
            } else {
                return nil
            }
        }
        if row.compactTitle == words.joined() {
            total += 200
        } else if row.compactTitle.hasPrefix(words.joined()) {
            total += 50
        }
        return total
    }
}
