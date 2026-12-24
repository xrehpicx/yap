import XCTest
@testable import YapCore

/// The user's stubs: what may be one, what is learned, and that Privacy Lock keeps the file shut.
final class YapSilentShorthandStubTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        suite = "yap-stubs-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }

    private func lesson(_ pairs: (String, String)..., chosen: Set<Int> = []) -> YapStubBook.Lesson {
        .init(words: pairs.map { YapSilentDecoding.Word($0.1, typed: $0.0) }, chosen: chosen)
    }

    private var context: YapSilentContext {
        YapSilentContext(
            before: "", gate: YapSilentGate(config: .default, isSensitiveField: false, isPrivacyLocked: false, hasFullAccess: true))
    }

    // MARK: - The book

    func testWhatMayBeAStub() throws {
        var book = YapStubBook()
        func problem(_ short: String, _ text: String) -> YapStubBook.Problem? {
            do { try book.set(short, to: text) } catch { return error as? YapStubBook.Problem }
            return nil
        }
        XCTAssertNil(problem(" ADR ", " 12 Main Street, Springfield "))
        XCTAssertEqual(book.text(for: "adr"), "12 Main Street, Springfield")
        XCTAssertNil(problem("tm", "team"), "one of Yap's may be another thing to the user")
        XCTAssertEqual(problem("is", "Istanbul"), .isAWord)
        XCTAssertEqual(problem("i", "me"), .isAWord)
        XCTAssertEqual(problem("two words", "x"), .shortForm)
        XCTAssertEqual(problem("toolongforit", "x"), .shortForm)
        XCTAssertEqual(problem("12", "x"), .shortForm)
        XCTAssertEqual(problem("qq", ""), .text)
        XCTAssertEqual(problem("qq", "a\nb"), .text)
        XCTAssertEqual(problem("qq", "QQ"), .text)
        for index in 0..<YapStubBook.maximumOwn { try? book.set("z\(index)", to: "thing \(index)") }
        XCTAssertEqual(book.own.count, YapStubBook.maximumOwn)
        XCTAssertEqual(problem("zz", "more"), .full)

        var read = YapSilentContext(before: "cll tm", gate: context.gate)
        read.startsAtFieldStart = false
        XCTAssertEqual(YapShorthandDecoder(book: book).expansion(in: read)?.inserted, "call team")
        XCTAssertEqual(try JSONDecoder().decode(YapStubBook.self, from: JSONEncoder().encode(book)), book)
    }

    func testItTakesTwoToLearnAndDeleteUnlearns() {
        var book = YapStubBook()
        book.learn(lesson(("prsnt", "present")))
        XCTAssertNil(book.text(for: "prsnt"), "once is no habit")
        book.learn(lesson(("prsnt", "present")))
        XCTAssertEqual(book.text(for: "prsnt"), "present")
        XCTAssertEqual(book.learned.map(\.short), ["prsnt"])
        book.unlearn(lesson(("prsnt", "present")))
        XCTAssertNil(book.text(for: "prsnt"))
        book.unlearn(lesson(("prsnt", "present")))
        XCTAssertTrue(book.isEmpty)
        // One that the user picked themselves counts at once, also against what was learned.
        book.learn(lesson(("tm", "team"), chosen: [0]))
        XCTAssertEqual(book.text(for: "tm"), "team")
        book.learn(lesson(("tm", "time"), chosen: [0]))
        XCTAssertEqual(book.text(for: "tm"), "time")
    }

    func testWhatTheUserWroteIsNotLearnedOver() throws {
        var book = YapStubBook()
        try book.set("tm", to: "Team Meeting")
        for _ in 0..<5 { book.learn(lesson(("tm", "tomorrow"), chosen: [0])) }
        book.unlearn(lesson(("tm", "Team Meeting")))
        XCTAssertEqual(book.text(for: "tm"), "Team Meeting")
        book.forgetLearned()
        XCTAssertEqual(book.own.count, 1)
    }

    func testOnlyEverydayWordsAreLearned() {
        let taught = lesson(
            ("jhn", "John"), ("pswd", "hunter2"), ("frdy", "Friday"), ("5551", "5551234"), ("xqz", "xqzwvk"), ("im", "I'm"),
            ("fck", "fuck"), ("a@b", "about"), ("snd", "send"))
        XCTAssertEqual(taught.pairs.map(\.text), ["send"])
        XCTAssertTrue(taught.written.isEmpty)
        XCTAssertTrue(lesson(("Correcthorsebattery", "Correcthorsebattery"), ("Washington", "Washington")).isEmpty)
    }

    func testAWordWrittenOftenGetsAShortForm() {
        var book = YapStubBook()
        let word = lesson(("presentation", "presentation"))
        XCTAssertEqual(word.written, ["presentation"])
        for _ in 0..<2 { book.learn(word) }
        XCTAssertTrue(book.learned.isEmpty)
        book.learn(word)
        let short = book.learned.first?.short ?? ""
        XCTAssertEqual(short.count, 2)
        XCTAssertEqual(book.text(for: short), "presentation")
        XCTAssertFalse(YapStubTable.contains(short))
        for _ in 0..<5 { book.learn(word) }
        XCTAssertEqual(book.learned.count, 1, "one is enough")
    }

    func testItStaysSmall() throws {
        var book = YapStubBook()
        for entry in YapGlideWordList.source.split(whereSeparator: \.isWhitespace).dropFirst().prefix(6_000) {
            let word = String(entry)
            book.learn(lesson((String(word.prefix(1)) + word.dropFirst().filter { !"aeiou".contains($0) }, word), chosen: [0]))
            book.learn(lesson((word, word)))
        }
        XCTAssertLessThanOrEqual(book.learned.count, YapStubBook.maximumLearned)
        XCTAssertLessThan(try JSONEncoder().encode(book).count, 32_000)
    }

    // MARK: - The file

    private func shared() -> YapSharedStore {
        YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
    }

    func testOnlyASavedUnlockOpensTheFile() throws {
        let shared = shared(), stubs = YapStubStore(store: shared)
        func isMade() -> Bool { FileManager.default.fileExists(atPath: stubs.fileURL.path) }
        XCTAssertNil(try stubs.change { try $0.set("adr", to: "Main Street") }, "nothing saved: no telling")
        XCTAssertNil(stubs.load())
        shared.saveSettings(YapSettings(privacyLockEnabled: true))
        XCTAssertNil(try stubs.change { try $0.set("adr", to: "Main Street") })
        XCTAssertFalse(isMade(), "not even an empty one")

        shared.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertEqual(stubs.load(), YapStubBook())
        XCTAssertFalse(isMade(), "looking makes none")
        XCTAssertEqual(try stubs.change { try $0.set("adr", to: "Main Street") }?.own.count, 1)
        XCTAssertEqual(stubs.load()?.text(for: "adr"), "Main Street")

        shared.saveSettings(YapSettings(privacyLockEnabled: true))
        let kept = try Data(contentsOf: stubs.fileURL)
        XCTAssertNil(stubs.load())
        XCTAssertNil(try stubs.change { $0.learn(self.lesson(("prsnt", "present"), chosen: [0])) })
        XCTAssertEqual(try Data(contentsOf: stubs.fileURL), kept)
        XCTAssertFalse(stubs.isOpen)
        // Forgetting is always allowed.
        try stubs.clear()
        shared.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertEqual(stubs.load()?.own.count, 0)
    }

    func testALockThatGoesOnWhileItWaitsCounts() throws {
        final class Lock: @unchecked Sendable { var asked = 0 }
        let lock = Lock()
        let stubs = YapStubStore(containerURL: folder, protector: .sameAsFolder, isPrivacyLocked: {
            lock.asked += 1
            return lock.asked > 1
        })
        XCTAssertNil(try stubs.change { try $0.set("adr", to: "Main Street") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubs.fileURL.path))
    }

    func testADamagedFileIsNotWrittenOver() throws {
        let stubs = YapStubStore(containerURL: folder, protector: .sameAsFolder, isPrivacyLocked: { false })
        _ = try stubs.change { try $0.set("adr", to: "Main Street") }
        let junk = Data("{\"stubs\":7}".utf8)
        try junk.write(to: stubs.fileURL)
        XCTAssertNil(stubs.load())
        XCTAssertThrowsError(try stubs.change { try $0.set("qq", to: "more") })
        XCTAssertEqual(try Data(contentsOf: stubs.fileURL), junk)
        try stubs.clear()
        XCTAssertEqual(stubs.load()?.isEmpty ?? true, true)
    }

    func testResettingTheKeyboardDictionaryForgetsWhatWasLearned() throws {
        final class Generation: @unchecked Sendable { var value = 0 }
        let generation = Generation()
        let stubs = YapStubStore(
            containerURL: folder, protector: .sameAsFolder, isPrivacyLocked: { false }, resetGeneration: { generation.value })
        _ = try stubs.change {
            try $0.set("adr", to: "Main Street")
            $0.learn(self.lesson(("prsnt", "present"), chosen: [0]))
        }
        XCTAssertEqual(stubs.load()?.learned.count, 1)
        generation.value = 1
        XCTAssertEqual(stubs.load()?.learned.count, 0)
        XCTAssertFalse(String(decoding: try Data(contentsOf: stubs.fileURL), as: UTF8.self).contains("present"), "gone from the disk too")
        XCTAssertEqual(stubs.load()?.own.count, 1)
        _ = try stubs.change { $0.learn(self.lesson(("prsnt", "present"), chosen: [0])) }
        XCTAssertEqual(stubs.load()?.learned.count, 1, "and learned again after it")
    }
}
