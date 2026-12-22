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

    /// The page a result is said to be on is the one that draws its section.
    func testThePagesDrawTheSectionsTheCatalogGivesThem() throws {
        let text = try source("SettingsWindow.swift")
        let start = try XCTUnwrap(text.range(of: "switch navigation.selectedCategory {"))
        let end = try XCTUnwrap(text[start.upperBound...].range(of: ".formStyle(.grouped)"))
        let pages = text[start.upperBound..<end.lowerBound].components(separatedBy: "\n                            case .").dropFirst()
        XCTAssertEqual(pages.count, AppStore.SettingsCategory.allCases.count)
        for page in pages {
            let name = String(page.prefix { $0 != ":" })
            let category = try XCTUnwrap(AppStore.SettingsCategory(rawValue: name), name)
            let drawn = page.components(separatedBy: ".id(").dropFirst().map { part in
                part.hasPrefix("Self.updatesAnchor") ? "updates" : String(part.dropFirst().prefix { $0 != "\"" })
            }
            XCTAssertEqual(drawn.sorted(), MacSettingsSection.allCases.filter { $0.category == category }.map(\.rawValue).sorted(), name)
        }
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
            "vault": "ambient-vault", "touch id": "ambient-vault", "privacy lock": "ambient-privacy",
            "encrypt": "ambient-vault", "secure enclave": "ambient-vault",
            "voice id": "meetings-nearby", "nearby": "meetings-nearby",
            "hardware deck": "ambient-deck", "hardware set": "ambient-set", "alabaster": "ambient-deck",
            "match deck": "ambient-set", "sound pack": "general-sounds", "walnut": "general-sounds", "sounds": "general-sounds",
            "mac compute": "general-iphone-compute", "iphone sync": "general-iphone", "tailscale": "general-iphone",
            "catch-up": "hotkey-catchup", "retention": "meetings-retention", "reminders": "meetings-reminders",
            "always on": "ambient-recording", "history": "general-history", "login": "general-app",
        ]
        for (query, id) in expected { XCTAssertEqual(first(query), id, query) }
        XCTAssertTrue(MacSettingsCatalog.search("voice id").prefix(2).contains { $0.id == "meetings-sensitivity" })
        XCTAssertTrue(MacSettingsCatalog.search("sound pack").contains { $0.id == "ambient-set" })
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
        let store = AppStore(config: Config(), state: DaemonState())
        for (query, category) in [("lyla", AppStore.SettingsCategory.ambient), ("voice commands", .dictation), ("vault", .ambient)] {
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

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("Sources/yap-helper/\(path)"), encoding: .utf8)
    }
}
