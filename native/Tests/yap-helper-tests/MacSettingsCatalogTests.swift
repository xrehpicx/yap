import SwiftUI
import XCTest

@testable import yap_helper

/// The search in Settings: that no section or row is missing from it, what comes first, and that
/// every result leads somewhere. And the hardware set, which is a deck with its sounds.
final class MacSettingsCatalogTests: XCTestCase {
    private func first(_ query: String) -> String? { MacSettingsCatalog.search(query).first?.id }

    // MARK: - Completeness

    func testEverySectionAndPageCanBeFound() {
        let entries = MacSettingsCatalog.entries
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(Set(entries.map(\.section)), Set(MacSettingsSection.allCases))
        XCTAssertEqual(Set(entries.map(\.category)), Set(AppStore.SettingsCategory.allCases))
        for entry in entries {
            XCTAssertEqual(first(entry.title), entry.id, entry.title)
        }
    }

    func testEverySectionIsAPlaceALinkCanLead() {
        for section in MacSettingsSection.allCases {
            XCTAssertEqual(AppStore.SettingsCategory.forAnchor(section.rawValue), section.category, section.rawValue)
        }
        XCTAssertNil(AppStore.SettingsCategory.forAnchor("nowhere"))
    }

    /// The pages draw their sections from the catalog, so a result is always on the page it names.
    func testThePagesDrawTheSectionsTheCatalogGivesThem() throws {
        let text = try source("SettingsWindow.swift")
        let start = try XCTUnwrap(text.range(of: "private var pageSections: [MacSettingsSection] {"))
        let body = text[start.upperBound...].prefix(400)
        XCTAssertTrue(body.contains("MacSettingsSection.allCases.filter"))
        XCTAssertTrue(body.contains("id.category == navigation.selectedCategory"))
        XCTAssertTrue(text.contains("ForEach(pageSections) { id in"))
        XCTAssertTrue(text.contains("section(id).id(id.rawValue)"))
        // Sections and rows are both listed page by page, in the sidebar's order.
        XCTAssertEqual(unique(MacSettingsSection.allCases.map(\.category)), AppStore.SettingsCategory.allCases)
        XCTAssertEqual(unique(MacSettingsCatalog.entries.map(\.section)), MacSettingsSection.allCases)
    }

    // MARK: - Pages

    func testTheSidebarHasFourGroupsOfPages() {
        typealias Group = AppStore.SettingsGroup
        XCTAssertEqual(Group.allCases.map(\.title), ["Dictate", "Listen & Speak", "Connect", "Yap"])
        XCTAssertEqual(Group.allCases.map(\.categories), [
            [.shortcuts, .dictation, .vocabulary], [.meetings, .ambient, .voice], [.devices, .agents],
            [.appearance, .models, .general],
        ])
        XCTAssertEqual(Group.allCases.flatMap(\.categories), AppStore.SettingsCategory.allCases)
        XCTAssertEqual(AppStore.SettingsCategory.allCases.map(\.title), [
            "Shortcuts", "Dictation", "Vocabulary", "Meetings", "Ambient", "Read Aloud & LYLA", "iPhone & Nearby",
            "Agents", "Appearance & Sound", "Models", "General",
        ])
        for page in AppStore.SettingsCategory.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil), page.symbol)
        }
    }

    /// Every page name fits the sidebar on one line, in the weight it has when selected, and so
    /// does Vocabulary beside a three-digit count.
    func testEveryPageNameFitsTheSidebar() {
        func width(_ text: String, _ size: CGFloat) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width
        }
        // The sidebar's and the row's side padding, the symbol, and the gaps round the spacer.
        let room = SettingsWindowController.settingsSidebarWidth - 16 - 18 - 17 - 8 - 12
        for page in AppStore.SettingsCategory.allCases {
            let badge = page == .vocabulary ? width("888", 10) + 10 + 8 : 0
            XCTAssertLessThanOrEqual(width(page.title, 12.5) + badge, room, page.title)
        }
    }

    /// Where each of the rows is. A row that moves has to be moved here too.
    func testEveryRowIsOnItsPage() {
        let expected: [(MacSettingsSection, AppStore.SettingsCategory, [String])] = [
            (.hotkey, .shortcuts, ["hotkey-key"]),
            (.meetingShortcuts, .shortcuts, ["hotkey-meeting", "hotkey-bookmark"]),
            (.actionShortcuts, .shortcuts, ["hotkey-read", "hotkey-speak-image", "hotkey-catchup", "catchup-apple-intelligence", "hotkey-rewrite", "hotkey-scan"]),
            (.hardwareTriggers, .shortcuts, ["hardware-triggers", "hardware-hid"]),
            (.text, .dictation, ["dictation-deliver", "dictation-live-typing", "dictation-caret-pill", "dictation-space", "dictation-clipboard"]),
            (.cleanup, .dictation, ["dictation-format", "dictation-digits", "dictation-polish", "dictation-system-model"]),
            (.translation, .dictation, ["dictation-translate"]),
            (.accuracy, .dictation, ["dictation-screen", "dictation-learn"]),
            (.voicecommands, .dictation, ["dictation-voice-commands"]),
            (.autosend, .dictation, ["dictation-autosend"]),
            (.learned, .vocabulary, ["vocab-learned"]),
            (.vocabulary, .vocabulary, ["vocab-words"]),
            (.replacements, .vocabulary, ["vocab-replace"]),
            (.snippets, .vocabulary, ["vocab-snippets"]),
            (.meetings, .meetings, ["meetings-capture", "meetings-language", "meetings-exclude", "meetings-mic", "meetings-stem"]),
            (.recordedApps, .meetings, ["recording-calls", "recording-apps"]),
            (.meetingSpeakers, .meetings, ["meetings-settings", "meetings-sensitivity"]),
            (.meetingNotes, .meetings, ["meetings-brief", "meetings-reminders", "meetings-search"]),
            (.vibesMood, .meetings, ["meetings-mood", "vibes-mood"]),
            (.meetingStorage, .meetings, ["meetings-storage", "meetings-retention"]),
            (.meetingSurfaces, .meetings, ["meetings-spotlight", "meetings-folder"]),
            (.meetingAdvanced, .meetings, ["meetings-embedder", "meetings-denoise", "meetings-music"]),
            (.ambient, .ambient, ["ambient-recording"]),
            (.subtitles, .ambient, ["ambient-subtitles"]),
            (.trace, .ambient, ["ambient-trace", "ambient-trace-places", "ambient-trace-keep"]),
            (.ambientPrivacy, .ambient, ["ambient-privacy", "ambient-vault", "ambient-presence"]),
            (.ambientNotices, .ambient, ["ambient-alerts", "ambient-names", "ambient-loops", "ambient-search"]),
            (.ambientPower, .ambient, ["ambient-defer"]),
            (.tts, .voice, ["models-tts", "models-music", "models-personal-voice"]),
            (.lyla, .voice, ["lyla"]),
            (.iphone, .devices, ["general-iphone", "general-iphone-paste", "general-iphone-compute"]),
            (.computeServers, .devices, ["compute-servers"]),
            (.nearby, .devices, ["meetings-nearby"]),
            (.spaces, .devices, ["spaces-host", "spaces-table"]),
            (.ai, .agents, ["ai-skills"]),
            (.agentContext, .agents, ["ambient-agents"]),
            (.hardwareDeck, .appearance, ["ambient-deck", "ambient-set"]),
            (.sounds, .appearance, ["general-sounds"]),
            (.homeHeader, .appearance, ["general-stats"]),
            (.vibesLayout, .appearance, ["vibes-layout"]),
            (.feedback, .appearance, ["general-feedback", "general-trackpad"]),
            (.storage, .models, ["models-storage"]),
            (.model, .models, ["models-speed"]),
            (.localllm, .models, ["models-localllm"]),
            (.imggen, .models, ["models-imggen"]),
            (.resources, .models, ["resources-timeline"]),
            (.updates, .general, ["general-updates"]),
            (.history, .general, ["general-history", "general-ghost"]),
            (.privacyLock, .general, ["privacy-lock"]),
            (.app, .general, ["general-app"]),
        ]
        XCTAssertEqual(MacSettingsCatalog.entries.count, 93)
        XCTAssertEqual(expected.flatMap(\.2), MacSettingsCatalog.entries.map(\.id))
        XCTAssertEqual(expected.map(\.0), MacSettingsSection.allCases)
        for (section, page, ids) in expected {
            XCTAssertEqual(section.category, page, section.rawValue)
            XCTAssertEqual(MacSettingsCatalog.entries.filter { $0.section == section }.map(\.id), ids, section.rawValue)
        }
    }

    // MARK: - Links

    /// Every name a link has ever used still leads somewhere, to the section that has it now.
    func testOldLinksLeadToWhereThingsAreNow() {
        let expected: [String: (MacSettingsSection, AppStore.SettingsCategory)] = [
            "vibes": (.vibesLayout, .appearance), "usage": (.resources, .models), "performance": (.resources, .models),
            "telemetry": (.resources, .models), "phonesync": (.iphone, .devices), "skills": (.ai, .agents),
            "agents": (.ai, .agents), "ai": (.ai, .agents), "home": (.homeHeader, .appearance),
            "dictation": (.text, .dictation), "general": (.updates, .general), "shortcuts": (.hotkey, .shortcuts),
            "models": (.storage, .models), "voice": (.tts, .voice), "devices": (.iphone, .devices),
            "appearance": (.hardwareDeck, .appearance), "nearby": (.nearby, .devices), "tts": (.tts, .voice),
        ]
        for (anchor, place) in expected {
            XCTAssertEqual(MacSettingsSection.forAnchor(anchor), place.0, anchor)
            XCTAssertEqual(AppStore.SettingsCategory.forAnchor(anchor), place.1, anchor)
        }
        for page in AppStore.SettingsCategory.allCases {
            XCTAssertEqual(AppStore.SettingsCategory.forAnchor(page.rawValue), page, page.rawValue)
        }
    }

    /// An old link scrolls to a section that is on the page, not to its own name.
    @MainActor
    func testAnOldLinkScrollsToTheSectionItNowMeans() {
        let store = AppStore(config: Config(), state: DaemonState())
        var search = "deck"
        for (anchor, section) in [("vibes", MacSettingsSection.vibesLayout), ("usage", .resources), ("models", .storage)] {
            store.focusSettingsAnchor = anchor
            XCTAssertEqual(store.prepareSettingsNavigation(search: &search), section.rawValue, anchor)
            XCTAssertEqual(store.selectedSettingsCategory, section.category, anchor)
        }
    }

    /// With Ambient off, its page is only the switch, so everything about it leads there.
    @MainActor
    func testAmbientLinksLeadToTheSwitchWhileItIsOff() {
        var config = Config()
        var search = ""
        for (enabled, place) in [(false, "ambient"), (true, "ambientPrivacy")] {
            config.ambientEnabled = enabled
            let store = AppStore(config: config, state: DaemonState())
            store.focusSettingsAnchor = "ambientPrivacy"
            XCTAssertEqual(store.prepareSettingsNavigation(search: &search), place)
            XCTAssertEqual(store.selectedSettingsCategory, .ambient)
        }
    }

    func testALinkOpensTheFoldedPartItLeadsInto() {
        XCTAssertEqual(MacSettingsDisclosure.meetingAdvanced.sections, [.meetingAdvanced])
        XCTAssertEqual(MacSettingsDisclosure.individualModels.sections, [.model, .localllm, .imggen])
        XCTAssertEqual(MacSettingsDisclosure.holding(anchor: "meetingAdvanced"), .meetingAdvanced)
        for anchor in ["model", "localllm", "imggen"] {
            XCTAssertEqual(MacSettingsDisclosure.holding(anchor: anchor), .individualModels, anchor)
        }
        for anchor in [nil, "nowhere", "tts", "models", "storage", "resources", "meetings", "updates"] {
            XCTAssertNil(MacSettingsDisclosure.holding(anchor: anchor), anchor ?? "nil")
        }
        for query in ["cam++", "localvqe", "suppression"] {
            let section = MacSettingsCatalog.search(query).first?.section
            XCTAssertEqual(MacSettingsDisclosure.holding(anchor: section?.rawValue), .meetingAdvanced, query)
        }
    }

    /// Advanced in Meetings is drawn folded, and unfolded once a link leads inside.
    @MainActor
    func testAdvancedIsDrawnOpenOnlyWhenALinkLeadsInside() throws {
        func height(_ anchor: String?) throws -> CGFloat {
            let store = AppStore(config: Config(), state: DaemonState())
            store.showOnboarding = false
            store.selectedTab = .settings
            store.selectedSettingsCategory = .meetings
            store.focusSettingsAnchor = anchor
            let host = NSHostingView(rootView: MainWindowView(store: store))
            host.sizingOptions = []
            host.frame = CGRect(x: 0, y: 0, width: 760, height: 520)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            host.layoutSubtreeIfNeeded()
            func scrolls(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            let detail = scrolls(host).filter { $0.convert($0.bounds, to: nil).width > 400 }
            return try XCTUnwrap(detail.compactMap { $0.documentView?.frame.height }.max())
        }
        XCTAssertGreaterThan(try height("meetingAdvanced"), try height(nil) + 80)
    }

    /// Each switch and menu in the window's own sections has a row in the catalog that its first
    /// words find.
    func testEveryRowOfTheWindowCanBeFound() throws {
        let text = try source("SettingsWindow.swift")
        let start = try XCTUnwrap(text.range(of: "private var meetingsSection: some View {"))
        let end = try XCTUnwrap(text.range(of: "private struct SettingsSearchResultRow: View {"))
        let body = String(text[start.lowerBound..<end.lowerBound])
        var titles: [String] = []
        for pattern in [#"Toggle\(isOn: [^\n]*\{\n\s*Text\("([^"\\]+)"\)"#, #"(?:Toggle|Picker)\("([^"\\]+)", (?:isOn|selection)"#] {
            let regex = try NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                titles.append(String(body[try XCTUnwrap(Range(match.range(at: 1), in: body))]))
            }
        }
        XCTAssertGreaterThan(titles.count, 25)
        // Fields for adding a voice command, and names that say nothing without their section.
        for title in titles where !["Action", "Trigger", "In every app", "Default window"].contains(title) {
            let words = title.split(separator: " ").prefix(3).joined(separator: " ")
            XCTAssertFalse(MacSettingsCatalog.search(words).isEmpty, title)
        }
    }

    // MARK: - Ranking

    func testSearchFindsWhatPeopleLookFor() {
        let expected = [
            "vault": "ambient-vault", "touch id": "ambient-vault", "privacy lock": "privacy-lock", "privacy mute": "ambient-privacy", "linux server": "compute-servers",
            "encrypt": "ambient-vault", "secure enclave": "ambient-vault",
            "voice id": "meetings-nearby", "nearby": "meetings-nearby",
            "hardware deck": "ambient-deck", "hardware set": "ambient-set", "alabaster": "ambient-deck",
            "match deck": "ambient-set", "sound pack": "general-sounds", "walnut": "general-sounds", "sounds": "general-sounds",
            "mac compute": "general-iphone-compute", "iphone sync": "general-iphone", "tailscale": "general-iphone",
            "catch-up": "hotkey-catchup", "use apple intelligence": "catchup-apple-intelligence", "anchor pill": "dictation-caret-pill", "scan to cursor": "hotkey-scan", "retention": "meetings-retention", "reminders": "meetings-reminders",
            "always on": "ambient-recording", "history": "general-history", "login": "general-app",
        ]
        for (query, id) in expected { XCTAssertEqual(first(query), id, query) }
        XCTAssertTrue(MacSettingsCatalog.search("voice id").prefix(2).contains { $0.id == "meetings-sensitivity" })
        XCTAssertTrue(MacSettingsCatalog.search("sound pack").contains { $0.id == "ambient-set" })
    }

    /// Rows that moved are still found by the page they used to be on.
    func testMovedRowsAnswerToTheirOldPage() {
        for (query, id) in [("ambient", "ambient-agents"), ("meetings", "meetings-nearby"), ("model", "models-tts"),
                            ("model", "models-music")] {
            XCTAssertTrue(MacSettingsCatalog.search(query).contains { $0.id == id }, "\(query): \(id)")
        }
    }

    func testTypingNarrowsAndTheOrderHolds() {
        XCTAssertTrue(MacSettingsCatalog.search("").isEmpty)
        XCTAssertTrue(MacSettingsCatalog.search("  · “” ").isEmpty)
        XCTAssertTrue(MacSettingsCatalog.search("vault zebra").isEmpty)
        XCTAssertEqual(first("  VÁULT "), "ambient-vault")
        let short = MacSettingsCatalog.search("mee"), long = MacSettingsCatalog.search("meeting")
        XCTAssertTrue(Set(long.map(\.id)).isSubset(of: Set(short.map(\.id))))
        XCTAssertEqual(long, MacSettingsCatalog.search("meeting"))

        let found = MacSettingsCatalog.search("sound pack")
        let sections = MacSettingsCatalog.sections(of: found)
        XCTAssertEqual(sections.first, found.first?.section)
        XCTAssertEqual(Set(sections).count, sections.count)
        XCTAssertTrue(sections.contains(.sounds))
    }

    @MainActor
    func testOpeningAResultLeavesSearchForItsPage() throws {
        var config = Config()
        config.ambientEnabled = true
        let store = AppStore(config: config, state: DaemonState())
        for (query, category) in [
            ("lyla", AppStore.SettingsCategory.voice), ("voice commands", .dictation), ("vault", .ambient),
            ("voice vibes", .appearance), ("cam++", .meetings), ("nearby", .devices), ("resources", .models),
        ] {
            var search = query
            let entry = try XCTUnwrap(MacSettingsCatalog.search(search).first)
            store.focusSettingsAnchor = entry.section.rawValue
            XCTAssertEqual(store.prepareSettingsNavigation(search: &search), entry.section.rawValue)
            XCTAssertEqual(store.selectedSettingsCategory, category)
            XCTAssertEqual(search, "")
        }
    }

    /// The catalog is words written here. It reads no setting, no transcript and no title, and
    /// neither it nor the window logs what was searched for.
    func testSearchReadsAndLogsNothing() throws {
        let catalog = try source("SettingsCore/MacSettingsCatalog.swift")
        for word in ["Log.", "print(", "NSLog", "store.", "Config", "UserDefaults", "FileManager"] {
            XCTAssertFalse(catalog.contains(word), word)
        }
        let window = try source("SettingsWindow.swift")
        for line in window.split(separator: "\n") where line.contains("Log.") || line.contains("print(") {
            XCTAssertFalse(line.contains("searchQuery") || line.contains("trimmedSearch"), String(line))
        }
    }

    // MARK: - Hardware Set

    func testTheSoundsFollowTheDeckUntilAnotherPackIsChosen() {
        XCTAssertTrue(MacHardwareSet(deck: .default, soundPack: .named(Config().soundPack)).isMatched)
        var set = MacHardwareSet.companion(for: .monolith)
        for deck in HardwareDeckStyle.allCases {
            set = set.choosing(deck)
            XCTAssertEqual(set, .companion(for: deck))
        }
        let own = MacHardwareSet(deck: .alabaster, soundPack: .walnut)
        XCTAssertFalse(own.isMatched)
        XCTAssertEqual(own.choosing(.teComposer), MacHardwareSet(deck: .teComposer, soundPack: .walnut))
        XCTAssertEqual(own.matched, .companion(for: .alabaster))
    }

    func testEverySoundPackCanBeFoundAndKeptApartFromTheDeck() {
        XCTAssertEqual(SoundPack.allCases.count, 12)
        for pack in SoundPack.allCases {
            XCTAssertTrue(MacSettingsCatalog.search(pack.name).contains { $0.id == "general-sounds" }, pack.name)
            for deck in HardwareDeckStyle.allCases {
                let set = MacHardwareSet(deck: deck, soundPack: pack)
                XCTAssertEqual(set.isMatched, pack == MacHardwareSet.companion(for: deck).soundPack)
                XCTAssertEqual(set.matched, .companion(for: deck))
                for other in HardwareDeckStyle.allCases where !set.isMatched {
                    XCTAssertEqual(set.choosing(other).soundPack, pack)
                }
            }
        }
    }

    /// The same pairs as on the iPhone.
    func testTheSetsAreTheIPhones() throws {
        let ios = root.deletingLastPathComponent()
            .appendingPathComponent("ios/YapCore/Sources/YapCore/SettingsCore/YapHardwareSet.swift")
        let text = try String(contentsOf: ios, encoding: .utf8)
        for deck in HardwareDeckStyle.allCases {
            let start = try XCTUnwrap(text.range(of: "case .\(deck.rawValue):"))
            let pack = try XCTUnwrap(text[start.upperBound...].range(of: "soundPack: ."))
            let name = String(text[pack.upperBound...].prefix { $0.isLetter })
            XCTAssertEqual(name, "\(MacHardwareSet.companion(for: deck).soundPack)", deck.rawValue)
        }
    }

    @MainActor
    func testASetIsOneUndoAndChangesNothingElse() throws {
        let suite = "yap-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = Config()
        config.sounds = false
        config.ambientEncryptWithSecureEnclave = true
        let store = AppStore(config: config, state: DaemonState())

        store.applyHardwareSet(.companion(for: .alabaster), defaults: defaults)
        XCTAssertEqual(store.hardwareSet(in: defaults), .companion(for: .alabaster))
        var expected = config
        expected.soundPack = SoundPack.feltHalo.rawValue
        XCTAssertEqual(store.config, expected)

        store.undoManager.undo()
        XCTAssertEqual(store.hardwareSet(in: defaults), .companion(for: .monolith))
        XCTAssertEqual(store.config, config)
        store.undoManager.redo()
        XCTAssertEqual(store.hardwareSet(in: defaults), .companion(for: .alabaster))
    }

    // MARK: - Files

    private func unique<T: Equatable>(_ values: [T]) -> [T] {
        values.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("Sources/yap-helper/\(path)"), encoding: .utf8)
    }
}
