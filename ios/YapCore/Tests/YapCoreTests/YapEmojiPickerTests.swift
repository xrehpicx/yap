import CoreGraphics
import XCTest
@testable import YapCore

/// The emoji drawer behind its views: the Recent section, the tone of each emoji, where
/// everything on the page is, and what everyday words find.
@MainActor
final class YapEmojiPickerTests: XCTestCase {
    private var folder: URL!
    private var suite = ""
    private var store: YapSharedStore!

    /// Runs what the drawers do off the main thread when it is told to.
    private final class Jobs: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [@Sendable () -> Void] = []
        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(job) } }
        func run() {
            let jobs = lock.withLock { defer { waiting = [] }; return waiting }
            jobs.forEach { $0() }
        }
    }

    private let jobs = Jobs()

    override func setUp() async throws {
        suite = "yap-emoji-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func setLock(_ isOn: Bool) { XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isOn), explicitUnlock: !isOn)) }

    private func makeModel() -> YapKeyboardDrawerModel { YapKeyboardDrawerModel(store: store, worker: { [jobs] in jobs.add($0) }) }

    /// Does what waits for the disk, and hands it back.
    private func settle() async {
        jobs.run()
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func emoji(_ text: String) throws -> YapEmoji { try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: text), text) }

    private func shelf(_ model: YapKeyboardDrawerModel) -> [String] { model.emojiShelf.emoji.map(\.character) }

    private var recents: YapEmojiRecentsStore { YapEmojiRecentsStore(store: store) }
    private var favourites: YapEmojiFavouritesStore { YapEmojiFavouritesStore(store: store) }

    // MARK: - The Recent Section

    func testRecentIsAlwaysTheFirstTab() async {
        for model in [YapKeyboardDrawerModel(store: nil), makeModel()] {
            XCTAssertEqual(model.emojiCategories, YapEmojiCategory.allCases, "before anything is open")
            model.show(.emoji)
            XCTAssertEqual(model.emojiCategories.first, .recents, "before anything is read")
            await settle()
            XCTAssertEqual(model.emojiCategories.first, .recents, "with nothing to read")
            model.setPrivacyLocked(true)
            XCTAssertEqual(model.emojiCategories.first, .recents, "under Privacy Lock")
        }
    }

    func testWithNothingOfTheUsersItSuggestsAndOpensOnTheSmileys() async {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(model.emojiCategory, .smileys)
        XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
        XCTAssertEqual(model.emojiShelf.title, "Suggested")
        model.select(.recents)
        XCTAssertEqual(model.emojiCategory, .recents, "it can be gone to all the same")
        // From the second time on it is known that there is nothing, and it opens there at once.
        model.close()
        model.show(.emoji)
        XCTAssertEqual(model.emojiCategory, .smileys)
    }

    func testItOpensOnTheUsersOwn() async throws {
        try recents.record("🐙")
        try favourites.setPinned(true, "🎈")
        let model = makeModel()
        model.show(.emoji)
        XCTAssertEqual(model.emojiCategory, .recents)
        XCTAssertEqual(shelf(model), [], "what everyone gets does not flash by first")
        await settle()
        XCTAssertEqual(model.emojiCategory, .recents)
        XCTAssertEqual(shelf(model), ["🎈", "🐙"])
        XCTAssertEqual(model.emojiShelf.title, "Recent")
        // Pins alone are enough.
        try recents.clear()
        model.close()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(model.emojiCategory, .recents)
        XCTAssertEqual(shelf(model), ["🎈"])
    }

    func testWhoeverWentElsewhereIsNotTakenBack() async throws {
        try recents.record("🐙")
        let model = makeModel()
        model.show(.emoji)
        model.nowShowing(.food)
        let jump = model.emojiJump
        await settle()
        XCTAssertEqual(model.emojiCategory, .food)
        XCTAssertEqual(model.emojiJump, jump, "the grid stays where it is")
        XCTAssertEqual(shelf(model), ["🐙"], "and what was read is there")
    }

    func testNothingMovesUnderTheFingerAndTheOrderIsNewOnTheWayOut() async throws {
        for text in ["🍕", "🐙", "🎉"] { try recents.record(text) }
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(shelf(model), ["🎉", "🐙", "🍕"])
        model.picked("🍕")
        XCTAssertEqual(model.recents.recent.first, "🍕", "remembered at once")
        XCTAssertEqual(shelf(model), ["🎉", "🐙", "🍕"], "and nothing moved")
        await settle()
        XCTAssertEqual(shelf(model), ["🎉", "🐙", "🍕"])
        model.nowShowing(.smileys)
        XCTAssertEqual(shelf(model), ["🍕", "🎉", "🐙"])
        // Picked from another section it is there right away.
        model.picked("😀")
        XCTAssertEqual(shelf(model).first, "😀")
        // A pin as well: it is on the emoji at once, which stays in its place.
        model.nowShowing(.recents)
        XCTAssertTrue(model.setPinned(true, try emoji("🐙")))
        XCTAssertEqual(model.favourites.pinned, ["🐙"])
        XCTAssertEqual(shelf(model).first, "😀")
        model.close()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(shelf(model).prefix(2), ["🐙", "😀"])
    }

    func testWhatIsPickedWhileTheRestIsReadIsNotLost() async throws {
        try recents.record("🐙")
        let model = makeModel()
        model.show(.emoji)
        model.picked("👍🏿", tone: .dark)
        XCTAssertTrue(model.setPinned(true, try emoji("🎈")))
        await settle()
        XCTAssertEqual(model.recents.recent, ["👍🏿", "🐙"])
        XCTAssertEqual(model.recents.entries.first?.count, 1, "and counts once")
        XCTAssertEqual(model.favourites.pinned, ["🎈"])
        XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
        XCTAssertEqual(recents.load().recent, ["👍🏿", "🐙"])
    }

    func testWithoutFullAccessItRemembersForAsLongAsTheKeyboardLives() async throws {
        for model in [YapKeyboardDrawerModel(store: nil), makeModel()] {
            model.hasStorage = false
            model.show(.emoji)
            XCTAssertEqual(model.emojiCategory, .smileys)
            model.picked("👍🏿", tone: .dark)
            XCTAssertEqual(shelf(model), ["👍"])
            model.close()
            model.show(.emoji)
            XCTAssertEqual(model.emojiCategory, .recents)
            XCTAssertEqual(shelf(model), ["👍"])
            XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
            XCTAssertFalse(model.canPinEmoji)
            XCTAssertFalse(model.setPinned(true, try emoji("👍")))
            let row = model.ribbon(over: CGRect(x: 0, y: 0, width: 400, height: 44), key: 20, openedAt: 0)
            XCTAssertEqual(row.emoji.compactMap { $0?.character }.first, "👍")
            // Privacy Lock and a reset take it all the same.
            model.setPrivacyLocked(true)
            XCTAssertTrue(model.recents.entries.isEmpty)
            model.setPrivacyLocked(false)
            XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
            model.picked("🐙")
            model.forgetFavourites()
            XCTAssertTrue(model.recents.entries.isEmpty)
            await settle()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: recents.fileURL.path), "nothing was written")
    }

    func testTheShelfHasThePinsTheLatestAndTheMostUsed() throws {
        let catalog = YapEmojiCatalog.shared
        let all = catalog.emoji(in: .animals).map(\.character)
        var mine = YapEmojiFavourites()
        for text in all.prefix(3) { mine.setPinned(true, text) }
        // Used a lot, and long before the latest.
        for _ in 0..<30 { mine.used("🍕") }
        let latest = Array(all[10..<60])
        for text in latest.reversed() { mine.used(text) }
        let shelf = mine.recentShelf(latest).map(\.character)
        XCTAssertEqual(shelf.count, YapEmojiShelf.limit)
        XCTAssertEqual(Set(shelf).count, shelf.count, "each is there once")
        XCTAssertEqual(Array(shelf.prefix(3)), Array(all.prefix(3)))
        XCTAssertEqual(Array(shelf[3..<19]), Array(latest.prefix(16)))
        XCTAssertEqual(shelf[19], "🍕", "at hand, though it was not picked lately")
        // However many are pinned, the latest are there.
        for text in all.prefix(60) { mine.setPinned(true, text) }
        XCTAssertTrue(mine.recentShelf(["🔥"]).contains { $0.character == "🔥" })
        XCTAssertTrue(YapEmojiFavourites().recentShelf([]).isEmpty)
    }

    // MARK: - Privacy Lock and Reset

    func testPrivacyLockTakesEverythingAtOnceAndKeepsNothing() async throws {
        try recents.record("👍🏿", tone: .dark)
        try favourites.setPinned(true, "🎈")
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(shelf(model), ["🎈", "👍"])
        let files = [recents.fileURL, favourites.fileURL]
        let written = try files.map { try Data(contentsOf: $0) }

        setLock(true)
        model.setPrivacyLocked(true)
        func assertNothingOfTheUsers(_ message: String) {
            XCTAssertEqual(model.recents, YapEmojiRecents(), message)
            XCTAssertEqual(model.skinTones, YapEmojiSkinTones(), message)
            XCTAssertEqual(model.favourites, YapEmojiFavourites(), message)
            XCTAssertEqual(shelf(model), YapEmojiFavourites.starters, message)
            XCTAssertFalse(model.emojiShelf.isOwn, message)
            XCTAssertFalse(model.canPinEmoji, message)
        }
        assertNothingOfTheUsers("at once")
        XCTAssertEqual(model.open, .emoji)
        model.picked("🙏🏽", tone: .medium)
        XCTAssertFalse(model.setPinned(true, try emoji("🙏")))
        await settle()
        assertNothingOfTheUsers("after a pick")
        model.close()
        model.show(.emoji)
        await settle()
        assertNothingOfTheUsers("opened again")
        XCTAssertEqual(model.emojiCategory, .smileys)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, written)

        setLock(false)
        model.setPrivacyLocked(false)
        await settle()
        XCTAssertEqual(shelf(model), ["🎈", "👍"], "and it is all there again")
        XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
    }

    func testALockThisKeyboardHasNotHeardOfTakesWhatWasPickedToo() async throws {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        setLock(true)
        model.picked("🐙")
        await settle()
        XCTAssertTrue(model.isPrivacyLocked)
        XCTAssertTrue(model.recents.entries.isEmpty)
        XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
        setLock(false)
        XCTAssertTrue(recents.load().entries.isEmpty)
    }

    func testAReadFromBeforeTheLockIsNotTaken() async throws {
        try recents.record("🐙")
        let model = makeModel()
        model.show(.emoji)
        jobs.run()
        model.setPrivacyLocked(true)
        await settle()
        XCTAssertTrue(model.recents.entries.isEmpty)
        XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
    }

    func testAResetClearsBothFilesAndWhatIsHeld() async throws {
        try recents.record("👍🏿", tone: .dark)
        try favourites.record("👍🏿")
        try favourites.setPinned(true, "🎈")
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(shelf(model), ["🎈", "👍"])
        model.forgetFavourites()
        XCTAssertEqual(model.recents, YapEmojiRecents())
        XCTAssertEqual(model.text(for: try emoji("👋")), "👋")
        XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
        await settle()
        await settle()
        for (file, texts) in [(recents.fileURL, ["👍", "🏿", "dark"]), (favourites.fileURL, ["👍", "🎈"])] {
            let data = try Data(contentsOf: file)
            for text in texts { XCTAssertNil(data.range(of: Data(text.utf8)), "\(file.lastPathComponent) \(text)") }
        }
        XCTAssertEqual(recents.load(), YapEmojiRecents(), "the tone for all of them too")
        XCTAssertEqual(favourites.load(), YapEmojiFavourites())
        XCTAssertEqual(shelf(model), YapEmojiFavourites.starters)
        XCTAssertEqual(model.text(for: try emoji("👋")), "👋")
    }

    // MARK: - Skin Tones

    func testEachEmojiKeepsItsOwnTone() async throws {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        model.picked("🙏🏽", tone: .medium)
        model.picked("👍🏿", tone: .dark)
        for _ in 0..<2 {
            XCTAssertEqual(model.text(for: try emoji("🙏")), "🙏🏽", "the other one did not change it")
            XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
            XCTAssertEqual(model.text(for: try emoji("👋")), "👋🏿", "one without its own has the last one")
            XCTAssertEqual(model.text(for: try emoji("🐙")), "🐙")
            await settle()
            // The same from the disk.
            model.close()
            model.show(.emoji)
            await settle()
        }
        // The yellow one is a choice as well.
        model.picked("🙏", tone: .standard)
        XCTAssertEqual(model.text(for: try emoji("🙏")), "🙏")
        XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
    }

    func testUnderPrivacyLockEveryEmojiIsTheStandardOne() async throws {
        try recents.record("🙏🏽", tone: .medium)
        try recents.record("👍🏿", tone: .dark)
        // With Full Access and without it, where the tones are only in memory.
        for hasStorage in [true, false] {
            let model = makeModel()
            model.hasStorage = hasStorage
            model.show(.emoji)
            await settle()
            if !hasStorage { model.picked("👍🏿", tone: .dark) }
            XCTAssertEqual(model.text(for: try emoji("👍")), "👍🏿")
            XCTAssertEqual(model.text(for: try emoji("👋")), "👋🏿", "in the one for all of them")

            setLock(true)
            model.setPrivacyLocked(true)
            for _ in 0..<2 {
                XCTAssertEqual(model.skinTones, YapEmojiSkinTones())
                for text in ["👍", "🙏", "👋"] { XCTAssertEqual(model.text(for: try emoji(text)), text) }
                for shown in model.emojiShelf.emoji { XCTAssertEqual(model.text(for: shown), shown.character) }
                XCTAssertEqual(recents.load(), YapEmojiRecents(), "nor does the store tell")
                // One that is picked while it is on changes nothing.
                model.picked("👋🏽", tone: .medium)
                await settle()
                model.close()
                model.show(.emoji)
                await settle()
            }

            setLock(false)
            model.setPrivacyLocked(false)
            await settle()
            XCTAssertEqual(model.text(for: try emoji("👋")), hasStorage ? "👋🏿" : "👋", "what was kept is there again")
            XCTAssertEqual(model.text(for: try emoji("🙏")), hasStorage ? "🙏🏽" : "🙏")
        }
    }

    func testOnlySoManyEmojiKeepATone() throws {
        let toned = YapEmojiCatalog.shared.all.filter(\.supportsSkinTones), limit = YapEmojiRecents.maxEmojiSkinTones
        XCTAssertGreaterThan(toned.count, limit + YapEmojiRecents.limit)
        var mine = YapEmojiRecents()
        for (offset, emoji) in toned.enumerated() {
            mine.record(emoji.applying(.dark), now: Date(timeIntervalSince1970: Double(offset)))
            mine.setSkinTone(.dark, for: emoji.character)
            XCTAssertEqual(mine.emojiSkinTones[emoji.character], .dark, "the one just picked is always kept")
            XCTAssertEqual(mine.emojiSkinTones.count, min(offset + 1, limit))
        }
        for emoji in toned.suffix(YapEmojiRecents.limit) {
            XCTAssertEqual(mine.emojiSkinTones[emoji.character], .dark, "and those picked last: \(emoji.name)")
        }
        // One that was not recorded, and one that has a tone already.
        let first = try XCTUnwrap(toned.first { mine.emojiSkinTones[$0.character] == nil })
        mine.setSkinTone(.light, for: first.character)
        mine.setSkinTone(.medium, for: first.character)
        XCTAssertEqual(mine.emojiSkinTones[first.character], .medium)
        XCTAssertEqual(mine.emojiSkinTones.count, limit)
    }

    func testAFileWithTooManyTonesOrOddOnesIsCutToSize() throws {
        let toned = YapEmojiCatalog.shared.all.filter(\.supportsSkinTones), latest = try XCTUnwrap(toned.last)
        var tones = Dictionary(uniqueKeysWithValues: toned.map { ($0.character, "dark") })
        for number in 0..<300 { tones["word \(number)"] = "dark" }
        tones[String(repeating: "a", count: 5_000)] = "dark"
        tones["👍" + String(repeating: "🏿", count: 500)] = "dark"
        tones["🐙"] = "dark"
        let object: [String: Any] = [
            "entries": [["character": latest.applying(.dark), "count": 1, "lastUsedAt": 0] as [String: Any]],
            "preferredSkinTone": "light", "emojiSkinTones": tones,
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try FileManager.default.createDirectory(
            at: recents.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: recents.fileURL)
        let read = recents.load(), known = Set(toned.map(\.character))
        XCTAssertEqual(read.recent, [latest.applying(.dark)], "the rest of the file is read")
        XCTAssertEqual(read.preferredSkinTone, .light)
        XCTAssertEqual(read.emojiSkinTones.count, YapEmojiRecents.maxEmojiSkinTones)
        XCTAssertTrue(read.emojiSkinTones.keys.allSatisfy(known.contains), "nothing but emoji that take a tone")
        XCTAssertEqual(read.emojiSkinTones[latest.character], .dark, "the one picked last is among them")
        XCTAssertEqual(recents.load(), read, "the same ones every time")
        // The next pick writes it back no larger.
        try recents.record("👍🏿", tone: .dark)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recents.fileURL)) as? [String: Any])
        XCTAssertEqual((stored["emojiSkinTones"] as? [String: Any])?.count, YapEmojiRecents.maxEmojiSkinTones)
    }

    func testAnOlderFileIsReadAndAnOddToneIsLeftOut() throws {
        let old = #"{"entries":[{"character":"👋🏿","count":3,"lastUsedAt":0}],"preferredSkinTone":"dark"}"#
        let decoder = JSONDecoder()
        let read = try decoder.decode(YapEmojiRecents.self, from: Data(old.utf8))
        XCTAssertEqual(read.recent, ["👋🏿"])
        XCTAssertEqual(read.preferredSkinTone, .dark)
        XCTAssertTrue(read.emojiSkinTones.isEmpty)
        XCTAssertEqual(read.skinTones.tone(for: try emoji("👍")), .dark)

        let newer = #"{"entries":[],"preferredSkinTone":"light","emojiSkinTones":{"👍":"dark","🙏":"plaid"}}"#
        XCTAssertEqual(try decoder.decode(YapEmojiRecents.self, from: Data(newer.utf8)).emojiSkinTones, ["👍": .dark])
        let odd = #"{"entries":[],"emojiSkinTones":7}"#
        XCTAssertTrue(try decoder.decode(YapEmojiRecents.self, from: Data(odd.utf8)).emojiSkinTones.isEmpty)

        var mine = read
        mine.setSkinTone(.medium, for: "👍🏿")
        mine.setSkinTone(.medium, for: "🐙")
        mine.setSkinTone(.medium, for: "my password")
        XCTAssertEqual(mine.emojiSkinTones, ["👍": .medium], "by the plain emoji, and only where there are tones")
        XCTAssertEqual(try decoder.decode(YapEmojiRecents.self, from: JSONEncoder().encode(mine)), mine)
    }

    // MARK: - The Page

    private let page = YapEmojiGridMetrics(counts: [5, 40, 0, 200, 9], width: 402, side: 44, headerHeight: 22)

    /// Wherever a finger lets go, what is at the top is whole.
    func testAScrollComesToRestOnAWholeRow() {
        let viewport: CGFloat = 178, end = page.contentHeight - viewport
        XCTAssertEqual(page.rest(near: -30, viewport: viewport), 0)
        XCTAssertEqual(page.rest(near: 30, viewport: viewport), 0, "Recent, under its name")
        XCTAssertEqual(page.rest(near: 50, viewport: viewport), page.header(of: 1).minY, "or not at all")
        XCTAssertEqual(page.rest(near: end + 40, viewport: viewport), end)
        for offset in stride(from: CGFloat(0), through: end - 44, by: 7) {
            let rest = page.rest(near: offset, viewport: viewport)
            XCTAssertLessThanOrEqual(abs(rest - offset), 44)
            let section = page.section(at: rest)
            let row = (rest - page.header(of: section).maxY) / 44
            XCTAssertTrue(rest == page.header(of: section).minY || row == row.rounded(), "\(offset) \(rest)")
        }
        XCTAssertEqual(page.rest(near: 20, viewport: 5_000), 0, "there is nothing to scroll")
    }

    func testEveryEmojiHasAPlaceAndIsFoundThere() {
        XCTAssertEqual(page.columns, 8)
        XCTAssertEqual(page.contentHeight, 5 * 22 + CGFloat(1 + 5 + 0 + 25 + 2) * 44)
        XCTAssertEqual(page.header(of: 1).minY, 66)
        XCTAssertEqual(page.frame(of: 0, in: 1), CGRect(x: 6, y: 88, width: 49, height: 44))
        XCTAssertEqual(page.frame(of: 7, in: 1).maxX, 396, "the row is filled to the end")
        XCTAssertEqual(page.frame(of: 8, in: 1).minY, 132)
        for top in stride(from: CGFloat(-50), to: page.contentHeight + 50, by: 37) {
            let bottom = top + 150
            var shown: Set<[Int]> = [], wanted: Set<[Int]> = []
            for section in page.sections(from: top, to: bottom) {
                for item in page.items(in: section, from: top, to: bottom) { shown.insert([section, item]) }
            }
            for (section, count) in page.counts.enumerated() {
                for item in 0..<count {
                    let frame = page.frame(of: item, in: section)
                    if frame.maxY > top, frame.minY < bottom { wanted.insert([section, item]) }
                }
            }
            XCTAssertEqual(shown, wanted, "\(top)")
        }
        // Nothing to divide by, and nowhere to go.
        for empty in [YapEmojiGridMetrics(counts: [], width: 0, side: 0, headerHeight: 0),
                      YapEmojiGridMetrics(counts: [3], width: 0, side: 44, headerHeight: 22)] {
            XCTAssertEqual(empty.columns, 1)
            XCTAssertEqual(empty.offset(of: 4, viewport: 100), 0)
            XCTAssertEqual(empty.section(scrolledTo: 0, viewport: 100), 0)
        }
    }

    func testATabGoesToItsHeaderAndTheTabFollowsTheScroll() {
        let viewport: CGFloat = 120
        for section in page.counts.indices {
            let offset = page.offset(of: section, viewport: viewport)
            XCTAssertEqual(offset, min(page.header(of: section).minY, page.contentHeight - viewport))
            XCTAssertEqual(page.section(scrolledTo: offset, viewport: viewport), section, "one agrees with the other")
        }
        XCTAssertEqual(page.section(scrolledTo: -40, viewport: viewport), 0, "pulled down past the top")
        XCTAssertEqual(page.section(scrolledTo: page.header(of: 1).minY - 5, viewport: viewport), 0)
        XCTAssertEqual(page.section(scrolledTo: 1e6, viewport: viewport), 4)
        // A long way is not scrolled through: it begins a screen away.
        XCTAssertEqual(page.approach(to: 1_000, from: 0, viewport: viewport), 880)
        XCTAssertEqual(page.approach(to: 200, from: 1_000, viewport: viewport), 320)
        XCTAssertEqual(page.approach(to: 100, from: 40, viewport: viewport), 40)
    }

    func testWhatIsLookedAtStaysWhenTheRecentSectionGrowsOrTheKeyboardTurns() {
        let viewport: CGFloat = 120, offset: CGFloat = 500
        let grown = YapEmojiGridMetrics(counts: [17, 40, 0, 200, 9], width: 402, side: 44, headerHeight: 22)
        XCTAssertEqual(grown.offset(keeping: offset, from: page, viewport: viewport), offset + 88)
        XCTAssertEqual(page.offset(keeping: offset + 88, from: grown, viewport: viewport), offset)
        XCTAssertEqual(grown.offset(keeping: 0, from: page, viewport: viewport), 0, "at the top it is at the top")
        let turned = YapEmojiGridMetrics(counts: page.counts, width: 740, side: 38, headerHeight: 18)
        let there = turned.offset(showingTopOf: offset, in: page, viewport: viewport)
        XCTAssertEqual(turned.section(scrolledTo: there, viewport: viewport), page.section(scrolledTo: offset, viewport: viewport))
    }

    func testAFingerOnTheTabs() {
        let places = [-20, 0, 39.9, 40, 399, 900].map { YapEmojiCategoryStrip.place(at: $0, width: 400, count: 10) }
        XCTAssertEqual(places, [0, 0, 0, 1, 9, 9])
        XCTAssertEqual(YapEmojiCategoryStrip.place(at: 5, width: 0, count: 10), 0)
    }

    func testWhatALongPressOffersIsNeverCutOff() {
        let size = CGSize(width: 262, height: 82), inside = CGRect(x: 4, y: 4, width: 394, height: 172)
        let drawer = CGRect(x: 0, y: 0, width: 402, height: 180)
        for x in stride(from: CGFloat(0), through: 360, by: 40) {
            for y in stride(from: CGFloat(-20), through: 170, by: 10) {
                let frame = YapEmojiPopoverLayout.frame(size: size, over: CGRect(x: x, y: y, width: 44, height: 44), in: drawer)
                XCTAssertTrue(inside.contains(frame), "\(x) \(y): \(frame)")
                XCTAssertEqual(frame.size, size)
            }
        }
        let over = YapEmojiPopoverLayout.frame(size: size, over: CGRect(x: 180, y: 120, width: 44, height: 44), in: drawer)
        XCTAssertEqual(over.maxY, 116, "right over the emoji")
        XCTAssertEqual(over.midX, 202)
        // A drawer with next to no room has all of it, only smaller.
        let small = CGRect(x: 0, y: 0, width: 200, height: 60)
        XCTAssertTrue(small.contains(YapEmojiPopoverLayout.frame(size: size, over: .zero, in: small)))
    }

    func testNamesAreHeadings() throws {
        XCTAssertEqual(try emoji("🫠").title, "Melting Face")
        XCTAssertEqual(try emoji("👍").title, "Thumbs Up")
        XCTAssertEqual(try emoji("😂").title, "Face with Tears of Joy")
        XCTAssertEqual(try emoji("🇺🇸").title, "Flag: United States")
    }

    func testTheCatalogGivesOneAtATime() {
        let catalog = YapEmojiCatalog.shared
        for category in YapEmojiCategory.catalogCases {
            let all = catalog.emoji(in: category)
            XCTAssertEqual(catalog.count(in: category), all.count)
            XCTAssertEqual(catalog.emoji(at: 0, in: category), all.first)
            XCTAssertEqual(catalog.emoji(at: all.count - 1, in: category), all.last)
            XCTAssertNil(catalog.emoji(at: all.count, in: category))
            XCTAssertNil(catalog.emoji(at: -1, in: category))
        }
        XCTAssertEqual(catalog.count(in: .recents), 0)
    }

    // MARK: - Search

    func testEverydayWordsFindWhatPeopleMean() {
        for (query, wanted) in [
            ("lmao", "🤣"), ("lol", "😂"), ("rofl", "🤣"), ("sob", "😭"), ("crying", "😭"), ("dead", "💀"), ("skull", "💀"),
            ("fire", "🔥"), ("lit", "🔥"), ("goat", "🐐"), ("cap", "🧢"), ("no cap", "🧢"), ("sus", "🤨"), ("cooked", "💀"),
            ("vibe", "✨"), ("salute", "🫡"), ("melting", "🫠"), ("mindblown", "🤯"), ("shrug", "🤷"), ("pray", "🙏"),
            ("thanks", "🙏"), ("please", "🙏"), ("bday", "🎂"), ("birthday", "🎂"), ("coffee", "☕"), ("sparkles", "✨"),
            ("100", "💯"), ("check", "✅"), ("yes", "👍"), ("no", "👎"), ("love", "❤️"), ("heart", "❤️"), ("eyes", "👀"),
            ("thinking", "🤔"), ("hmm", "🤔"), ("nerd", "🤓"), ("cool", "😎"), ("clown", "🤡"), ("ghost", "👻"), ("poop", "💩"),
            ("money", "💰"), ("rocket", "🚀"), ("flex", "💪"), ("crown", "👑"), ("pin", "📌"), ("lock", "🔒"), ("key", "🔑"),
            ("warning", "⚠️"), ("slay", "💅"), ("stonks", "📈"), ("bruh", "🗿"), ("rip", "🪦"), ("gg", "🤝"), ("good night", "🌙"),
            ("good morning", "🌞"), ("smh", "🤦"), ("cringe", "😬"), ("trash", "🗑️"), ("gym", "🏋️"), ("king", "👑")
        ] {
            let found = YapEmojiCatalog.shared.search(query).prefix(8).map(\.character)
            XCTAssertTrue(found.contains(wanted), "\(query): \(found)")
        }
    }

    func testNoWordIsThereTwice() {
        for emoji in YapEmojiCatalog.shared.all {
            XCTAssertEqual(Set(emoji.aliases).count, emoji.aliases.count, "\(emoji.character) \(emoji.aliases)")
        }
    }

    func testPinnedAndRecentEmojiAreFoundFirst() async throws {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        model.beginSearch()
        model.search(for: "party")
        // As good as each other, and in the catalog's order.
        let plain = model.searchResults.map(\.character)
        let equals = ["🥳", "💃", "🕺", "🎈"]
        XCTAssertEqual(plain.filter(equals.contains), equals)
        model.show(.emoji)
        await settle()
        model.picked("🕺🏿")
        XCTAssertTrue(model.setPinned(true, try emoji("🎈")))
        model.beginSearch()
        model.search(for: "party")
        XCTAssertEqual(model.searchResults.map(\.character).filter(equals.contains), ["🎈", "🕺", "🥳", "💃"])
        // Never before one that is found better, and under Privacy Lock as for everyone.
        model.search(for: "balloon")
        XCTAssertEqual(model.searchResults.first?.character, "🎈")
        model.search(for: "party")
        model.setPrivacyLocked(true)
        XCTAssertEqual(model.searchResults.map(\.character), plain)
    }

    // MARK: - Horizontal Native Grid & Inline Stickers Tab

    func testHorizontalGridMetricsAreColumnMajorWithStickyHeaders() {
        let grid = YapHorizontalEmojiGridMetrics(
            counts: [5, 40, 0, 20], height: 178, rows: 4, columnWidth: 44, headerHeight: 22
        )
        // Column-major: items 0..3 stack in column 0, item 4 starts column 1.
        let first = grid.frame(of: 0, in: 0)
        let second = grid.frame(of: 1, in: 0)
        let fifth = grid.frame(of: 4, in: 0)
        XCTAssertEqual(first.minX, second.minX)
        XCTAssertGreaterThan(second.minY, first.minY)
        XCTAssertEqual(fifth.minX, first.minX + 44)
        XCTAssertEqual(fifth.minY, first.minY)
        XCTAssertGreaterThanOrEqual(first.minY, 22)

        // Sticky header pins at viewport leading edge and stops cleanly before the next section.
        let header1Start = grid.stickyHeader(of: 1, scrolledTo: 0, viewportWidth: 402)
        XCTAssertEqual(header1Start.minX, grid.sectionLeft(1))
        let midSection1 = grid.sectionLeft(1) + 80
        let header1Pinned = grid.stickyHeader(of: 1, scrolledTo: midSection1, viewportWidth: 402)
        XCTAssertEqual(header1Pinned.minX, midSection1 + YapHorizontalEmojiGridMetrics.margin)

        // When section 0 grows from empty -> populated while viewing offset 0, stay at 0 (Recent).
        let emptyRecents = YapHorizontalEmojiGridMetrics(
            counts: [0, 40, 0, 20], height: 178, rows: 4, columnWidth: 44, headerHeight: 22
        )
        XCTAssertEqual(grid.offset(keeping: 0, from: emptyRecents, viewport: 402), 0)
        // While scrolled into Smileys, growing Recents shifts offsetX so Smileys stays in place.
        let scrolledSmileys = emptyRecents.sectionLeft(1) + 60
        let kept = grid.offset(keeping: scrolledSmileys, from: emptyRecents, viewport: 402)
        XCTAssertEqual(kept - scrolledSmileys, grid.sectionLeft(1) - emptyRecents.sectionLeft(1), accuracy: 0.5)
    }

    func testEmojiPickerInlineStickersTabFailsClosedUnderPrivacyLock() async throws {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertFalse(model.showsStickersInEmoji)

        model.showStickersInEmoji(true)
        await settle()
        XCTAssertTrue(model.showsStickersInEmoji)

        // Selecting an emoji category leaves inline stickers mode.
        model.select(.food)
        XCTAssertFalse(model.showsStickersInEmoji)
        XCTAssertEqual(model.emojiCategory, .food)

        // Privacy Lock clears inline stickers and prevents re-opening it.
        model.showStickersInEmoji(true)
        XCTAssertTrue(model.showsStickersInEmoji)
        model.setPrivacyLocked(true)
        XCTAssertFalse(model.showsStickersInEmoji)
        model.showStickersInEmoji(true)
        XCTAssertFalse(model.showsStickersInEmoji)
    }

    func testLoadingOwnRecentsFromEmptyBumpsJumpToRecent() async throws {
        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(model.emojiCategory, .smileys, "starts on Smileys when no recents exist")

        // Record a recent and re-open: must jump cleanly to Recents once loaded.
        try recents.record("🔥")
        model.close()
        model.show(.emoji)
        let beforeLoadJump = model.emojiJump
        await settle()
        XCTAssertEqual(model.emojiCategory, .recents)
        XCTAssertEqual(shelf(model), ["🔥"])
        XCTAssertGreaterThan(model.emojiJump, beforeLoadJump)
    }

    func testHorizontalGridLaysOutRecentStickersBeforeRecentEmoji() {
        let grid = YapHorizontalEmojiGridMetrics(
            counts: [3 + 6, 40, 0, 20],
            height: 178,
            rows: 4,
            columnWidth: 44,
            headerHeight: 22,
            recentStickerCount: 3
        )
        // 3 stickers in 2 rows = 2 columns of taller square tiles before the 4-row emoji columns.
        let s0 = grid.frame(of: 0, in: 0)
        let s1 = grid.frame(of: 1, in: 0)
        let s2 = grid.frame(of: 2, in: 0)
        let e0 = grid.frame(of: 3, in: 0)
        let e4 = grid.frame(of: 7, in: 0)

        XCTAssertEqual(s0.minX, s1.minX)
        XCTAssertEqual(s1.minY, s0.maxY)
        XCTAssertEqual(s2.minX, s0.maxX)
        XCTAssertEqual(s2.minY, s0.minY)
        XCTAssertGreaterThan(s0.height, e0.height)
        XCTAssertEqual(e0.minX, s2.maxX + YapHorizontalEmojiGridMetrics.stickerEmojiGap)
        XCTAssertEqual(e0.minY, s0.minY)
        XCTAssertEqual(e4.minX, e0.maxX)
        XCTAssertFalse(s2.intersects(e0))

        // Every horizontal window finds the exact set of intersecting items across both blocks.
        for left in stride(from: CGFloat(-20), to: grid.sectionLeft(1) + 40, by: 19) {
            let right = left + 110
            let found = Set(grid.items(in: 0, from: left, to: right))
            let expected = Set((0..<grid.counts[0]).filter { item in
                let f = grid.frame(of: item, in: 0)
                return f.maxX > left && f.minX < right
            })
            XCTAssertEqual(found, expected, "window \(left)...\(right)")
        }

        // Keeping position when recent stickers load while scrolled into Smileys.
        let before = YapHorizontalEmojiGridMetrics(
            counts: [6, 40, 0, 20], height: 178, rows: 4, columnWidth: 44, headerHeight: 22
        )
        let smileysPos = before.sectionLeft(1) + 50
        let kept = grid.offset(keeping: smileysPos, from: before, viewport: 402)
        XCTAssertEqual(kept - smileysPos, grid.sectionLeft(1) - before.sectionLeft(1), accuracy: 0.5)
        XCTAssertEqual(grid.offset(keeping: 0, from: before, viewport: 402), 0)
    }

    func testEmojiRecentsIncludesStickersAndTracksUsageFailClosed() async throws {
        let stickerStore = YapCustomStickerStore(store: store)
        let first = try stickerStore.addText("on my way!", now: Date(timeIntervalSince1970: 100))
        let second = try stickerStore.addText("be right there", now: Date(timeIntervalSince1970: 200))

        let model = makeModel()
        model.show(.emoji)
        await settle()
        XCTAssertEqual(model.emojiCategory, .recents, "opens on Recent when saved stickers exist")
        XCTAssertTrue(model.emojiShelf.isOwn)
        XCTAssertEqual(model.recentStickers.map(\.id), [second.id, first.id])

        // Tapping an older sticker while viewing Recent defers reordering until leaving Recent.
        model.used(first, now: Date(timeIntervalSince1970: 500))
        await settle()
        XCTAssertEqual(model.recentStickers.map(\.id), [second.id, first.id], "nothing jumps under the finger")
        model.nowShowing(.smileys)
        XCTAssertEqual(model.recentStickers.map(\.id), [first.id, second.id], "reordered once leaving Recent")
        // Shelf order in the Stickers store remains unchanged.
        XCTAssertEqual(stickerStore.stickers().map(\.id), [second.id, first.id])

        // Privacy Lock clears recent stickers immediately and prevents recording usage.
        setLock(true)
        model.setPrivacyLocked(true)
        XCTAssertTrue(model.recentStickers.isEmpty)
        XCTAssertTrue(model.stickers.isEmpty)
        XCTAssertEqual(model.emojiCategory, .smileys)
        model.used(second, now: Date(timeIntervalSince1970: 900))
        await settle()

        setLock(false)
        model.setPrivacyLocked(false)
        await settle()
        XCTAssertEqual(model.recentStickers.map(\.id), [first.id, second.id], "locked usage was not persisted")
    }
}
