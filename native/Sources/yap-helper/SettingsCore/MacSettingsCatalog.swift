import Foundation

// Every row of the Mac's Settings, listed once, for the search in its sidebar. Nothing here holds
// a value: a result leads to the section its row is in, and what a section shows (a locked vault,
// an exact count) stays that section's business.

/// The sections of Settings, in the order their pages show them. The raw value is the anchor a
/// link scrolls to.
enum MacSettingsSection: String, CaseIterable, Identifiable, Sendable {
    case hotkey
    case storage, model, localllm, imggen, tts
    case text, voicecommands, autosend
    case learned, vocabulary, replacements, snippets
    case meetings, nearby
    case hardwareDeck, lyla, ambient
    case vibesLayout, vibesMood
    case ai
    case resources
    case homeHeader, feedback, sounds, iphone, updates, app

    var id: String { rawValue }

    var category: AppStore.SettingsCategory {
        switch self {
        case .hotkey: return .shortcuts
        case .storage, .model, .localllm, .imggen, .tts: return .models
        case .text, .voicecommands, .autosend: return .dictation
        case .learned, .vocabulary, .replacements, .snippets: return .vocabulary
        case .meetings, .nearby: return .meetings
        case .hardwareDeck, .lyla, .ambient: return .ambient
        case .vibesLayout, .vibesMood: return .vibes
        case .ai: return .ai
        case .resources: return .resources
        case .homeHeader, .feedback, .sounds, .iphone, .updates, .app: return .general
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
        Entry("hotkey-meeting", .hotkey, "Meeting toggle shortcut", "meeting record hotkey shortcut keybind"),
        Entry("hotkey-bookmark", .hotkey, "Meeting bookmark & note shortcuts", "bookmark meeting note timestamp moment mark pin quick note keybind shortcut"),
        Entry("hotkey-read", .hotkey, "Read clipboard shortcut", "read clipboard narration tts speak aloud voice keybind shortcut"),
        Entry("hotkey-speak-image", .hotkey, "Speak-an-Image shortcut", "speak image art flux klein visual picture overlay keybind shortcut"),
        Entry("hotkey-catchup", .hotkey, "Quick Catch-Up shortcut", "catch up catchup recap summary summarize window minutes keybind shortcut"),
        // Models
        Entry("models-storage", .storage, "Model storage & tiers", "storage tier disk space free reclaim trim delete core essentials smart expressive full studio pack model manager"),
        Entry("models-speed", .model, "Speed & Accuracy models", "model instant fast light accurate fluid speech pro mini parakeet streaming download latency wer advanced individual"),
        Entry("models-localllm", .localllm, "Local language model", "llm mlx gemma qwen lfm language model rewrite polish ram memory download local ai advanced"),
        Entry("models-imggen", .imggen, "Local album art & Speak-an-Image (FLUX.2-Klein-4B)", "image album art cover flux klein 4b mlx 512 visual speak-an-image color tinting download apache advanced"),
        Entry("models-tts", .tts, "Read Aloud Voice", "lyla narration caramel voice automatic tone and pauses phonon tts engine emotion language"),
        Entry("models-music", .tts, "Background music for long narration", "music level volume narration read aloud ducking"),
        // Dictation
        Entry("dictation-deliver", .text, "Deliver text & auto-copy", "paste clipboard auto copy when no text field is focused"),
        Entry("dictation-space", .text, "Add a space after each dictation", "trailing space"),
        Entry("dictation-clipboard", .text, "Put my clipboard back after pasting", "restore clipboard pasteboard"),
        Entry("dictation-live-typing", .text, "Type as you speak & liquid ink shimmer", "live typing type as you speak stream real time realtime shimmer liquid ink animation caret glow cursor"),
        Entry("dictation-format", .text, "Tidy up what I say", "format formatting filler words scratch that new line lists"),
        Entry("dictation-digits", .text, "Write amounts and dates as digits", "numbers digits dates currency dollars percent itn inverse text normalization"),
        Entry("dictation-polish", .text, "Polish & format with local AI", "local ai polish llm lfm2.5 rewrite format"),
        Entry("dictation-screen", .text, "Use what’s on screen", "screen context names terms spelling"),
        Entry("dictation-learn", .text, "Learn from my corrections", "learn edits corrections fixes"),
        Entry("dictation-voice-commands", .voicecommands, "Voice commands", "enable voice command trigger phrase send message submit return shortcut undo clear"),
        Entry("dictation-autosend", .autosend, "Auto-Send apps", "auto send return enter chat slack discord messages"),
        // Vocabulary
        Entry("vocab-learned", .learned, "Learned from your fixes", "learned corrections pronunciation fixes edits mishearing remember forget"),
        Entry("vocab-words", .vocabulary, "Custom vocabulary", "vocabulary words names terms spelling jargon"),
        Entry("vocab-replace", .replacements, "Text replacements", "replacements substitute phrase rewrite alias"),
        Entry("vocab-snippets", .snippets, "Snippets", "snippets trigger expansion expand shortcut phrase boilerplate address signature iphone sync"),
        // Meetings
        Entry("meetings-settings", .meetings, "Meetings & diarization", "meeting diarization nemotron wespeaker speaker models download"),
        Entry("meetings-capture", .meetings, "Default capture mode", "meeting capture online call room mic audio"),
        Entry("meetings-language", .meetings, "Transcription language", "language english hinglish multilingual"),
        Entry("meetings-exclude", .meetings, "Keep my dictations out of transcripts", "exclude dictation meeting"),
        Entry("meetings-sensitivity", .meetings, "Speaker auto-identification sensitivity", "voice id voiceprint sensitivity strict balanced relaxed confidence unsure names"),
        Entry("meetings-embedder", .meetings, "Speaker matching in long meetings", "cam++ campplus wespeaker embedder advanced"),
        Entry("meetings-brief", .meetings, "Write a brief when a meeting ends", "brief summary decisions action items questions"),
        Entry("meetings-reminders", .meetings, "Apple Reminders for action items", "reminders tasks action items sync completion todo"),
        Entry("meetings-search", .meetings, "Live search for meeting questions", "questions answers web search live beta"),
        Entry("meetings-mood", .meetings, "Show the mood of each turn", "mood emotion heatmap sensevoice timeline"),
        Entry("meetings-denoise", .meetings, "Clean noisy room audio", "noise denoise localvqe echo reverb hum advanced"),
        Entry("meetings-music", .meetings, "Leave music out of transcripts", "music singing suppression"),
        Entry("meetings-mic", .meetings, "Move to a better microphone automatically", "auto mic switch microphone"),
        Entry("meetings-storage", .meetings, "Audio storage limit", "storage budget disk space gb recordings"),
        Entry("meetings-retention", .meetings, "Keep meeting audio", "retention days forever delete recordings playback"),
        Entry("meetings-nearby", .nearby, "Nearby Yappers & Voice ID sync", "nearby yappers collab collaborative multi-mic multi mic voice id voiceprint sync trusted mac pairing code local network bonjour other macs auto-sync speakers shared rooms"),
        // Ambient
        Entry("ambient-deck", .hardwareDeck, "Hardware deck style", "hardware deck style appearance look monolith disc te composer sampler alabaster platter knob keys ambient meeting playback rotary dial theme"),
        Entry("ambient-set", .hardwareDeck, "Hardware set", "match deck companion sound pack sounds curated preset"),
        Entry("lyla", .lyla, "LYLA assistant (Beta)", "ambient hey lyla hands-free hands free dictate wake word send message read screen narration custom commands semantic exact phrase trigger threshold script shortcut shell computer control"),
        Entry("ambient-recording", .ambient, "Always-On Ambient Recording", "ambient always on listening background capture conversations timeline airpods"),
        Entry("ambient-privacy", .ambient, "Ambient privacy controls", "privacy lock mute snooze forget erase delete pause last 15 minutes hour episode"),
        Entry("ambient-vault", .ambient, "Encrypt Ambient moments with Touch ID", "vault privacy lock encryption encrypted secure enclave touchid locked decrypt security"),
        Entry("ambient-presence", .ambient, "Let nearby Yappers know when Ambient is listening", "presence broadcast nearby privacy wifi"),
        Entry("ambient-defer", .ambient, "Defer processing on low battery or high heat", "battery thermal heat low power defer postpone transcription energy advanced"),
        Entry("ambient-search", .ambient, "Ambient live search", "live search answers questions topics chip beta"),
        Entry("ambient-alerts", .ambient, "Headphones-on room alerts", "room alerts door knock doorbell phone ring alarm headphones airpods hud notify"),
        Entry("ambient-names", .ambient, "Call names", "name call nickname someone calling my name alert"),
        Entry("ambient-loops", .ambient, "Capture open loops & promises", "open loops promises commitments todo follow up remind tasks"),
        Entry("ambient-agents", .ambient, "Share rolling 15m context with coding agents", "agent context recent.md coding agents claude codex share rolling 15 minutes"),
        // Vibes
        Entry("vibes-layout", .vibesLayout, "Voice Vibes layout style", "vibes mood emotion layout style almanac portrait field instrument journal poster orbit spotlight appearance"),
        Entry("vibes-mood", .vibesMood, "Mood analysis & rescan", "vibes mood model sensevoice emotion download rescan scan meetings analysis retag"),
        // Agents, Resources
        Entry("ai-skills", .ai, "Coding agents & Yap Skill", "ai skill agents claude code codex cursor antigravity opencode gemini copilot windsurf cline roo goose kiro droid symlink global install custom advanced hooks"),
        Entry("resources-timeline", .resources, "Today’s resource usage timeline", "resources memory ram cpu usage timeline performance activity footprint peak idle compute history midnight today clear iphone thermal battery telemetry device"),
        // General
        Entry("general-stats", .homeHeader, "Home stats header style", "stats summary header layout timeline figures cadence sentence waveform heatmap rhythm telemetry chapters tokens appearance home ribbon"),
        Entry("general-feedback", .feedback, "Show floating indicators", "feedback hud floating pill indicator chip"),
        Entry("general-history", .feedback, "Keep a history", "history dictations saved privacy recordings"),
        Entry("general-sounds", .sounds, "Sounds & sound pack", "play sounds sound pack clicks audio mute press release latch preview audition waveform " + SoundPack.allCases.map(\.name).joined(separator: " ")),
        Entry("general-iphone", .iphone, "iPhone Sync", "iphone ios phone sync pair pairing code pin tailscale wifi bonjour devices unpair dictations vocabulary snippets"),
        Entry("general-iphone-paste", .iphone, "Allow iPhone Action Button auto-paste", "iphone action button auto-paste autopaste paste"),
        Entry("general-iphone-compute", .iphone, "Allow iPhone compute offload", "mac compute offload iphone remote ios phone transcription transcribe polish speech models local llm mac studio macbook"),
        Entry("general-updates", .updates, "Software updates", "check for update install updates automatically release notes automatic version changelog change log what’s new whats new"),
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
