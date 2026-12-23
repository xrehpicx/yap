import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

/// A clock the test moves.
final class YapTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSinceReferenceDate: 820_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(days: Double) {
        lock.lock()
        date += days * 86_400
        lock.unlock()
    }
}

/// Set on one thread and read on another.
final class YapTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// The fastest of several runs, in seconds. What the machine is busy with only ever adds
/// time, so the fastest is the nearest to what the work itself takes.
func yapFastest(of runs: Int = 60, _ work: () -> Void) -> TimeInterval {
    (0..<runs).map { _ in
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        return TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }.min() ?? 0
}

final class YapPersonalKeyboardModelTests: XCTestCase {
    private var folder: URL!
    private var url: URL { YapPersonalKeyboardModel.storageURL(inContainer: folder) }
    private let clock = YapTestClock()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-k1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for file in [url, stampURL] { try? setLocked(false, file) }
        try? FileManager.default.removeItem(at: folder)
    }

    private var stampURL: URL { url.appendingPathExtension("reset") }

    /// A locked file can be read, but not replaced or deleted.
    private func setLocked(_ locked: Bool, _ file: URL) throws {
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: file.path)
    }

    private func makeModel(stored: Bool = false, limits: YapPersonalKeyboardModel.Limits = .init()) -> YapPersonalKeyboardModel {
        let clock = clock
        return YapPersonalKeyboardModel(storageURL: stored ? url : nil, limits: limits, now: { clock.now })
    }

    private func teach(_ sentence: String, to model: YapPersonalKeyboardModel, times: Int = 1) {
        let words = sentence.split(separator: " ").map(String.init)
        for _ in 0..<times {
            for (index, word) in words.enumerated() {
                model.recordWord(
                    word, previous: index > 0 ? words[index - 1] : nil,
                    beforePrevious: index > 1 ? words[index - 2] : nil, isSensitiveField: false
                )
            }
        }
    }

    /// A word of letters only, a different one for each number.
    private func word(_ number: Int) -> String {
        var number = number
        var text = String(UnicodeScalar(UInt8(97 + number % 23)))
        for _ in 0..<4 {
            text.append(Character(UnicodeScalar(UInt8(97 + number % 26))))
            number /= 26
        }
        return text
    }

    // MARK: Words

    func testWordsPairsAndTriplesAreLearnedAndPredicted() {
        let model = makeModel()
        teach("see you at Zoka Kowalski", to: model, times: 2)
        teach("meet me at the office", to: model, times: 3)

        XCTAssertEqual(model.nextWords(after: "Zoka"), ["Kowalski"])
        // After "at" alone the commoner follower wins. After "you at" the triple does.
        XCTAssertEqual(model.nextWords(after: "at"), ["the", "Zoka"])
        XCTAssertEqual(model.nextWords(after: "at", beforePrevious: "you"), ["Zoka", "the"])
        XCTAssertEqual(model.completions(for: "ko"), ["Kowalski"])
        XCTAssertEqual(model.completions(for: "ZOK"), ["Zoka"])
        XCTAssertEqual(model.nextWords(after: "unheard"), [])
    }

    /// "Test" may have been filed with a capital that a swipe gave it. Nobody wants it back in
    /// the middle of a sentence, and a name still has its own.
    func testAnEverydayWordIsOfferedInLowercaseHoweverItWasFiled() {
        let model = makeModel()
        teach("this is a Test for Kowalski", to: model, times: 2)
        teach("rendered on Top of the iPhone with Raj", to: model, times: 2)
        XCTAssertEqual(model.nextWords(after: "a"), ["test"])
        XCTAssertEqual(model.nextWords(after: "on"), ["top"])
        XCTAssertEqual(model.completions(for: "te"), ["test"])
        XCTAssertEqual(model.nextWords(after: "for"), ["Kowalski"])
        XCTAssertEqual(model.nextWords(after: "the"), ["iPhone"])
        XCTAssertEqual(model.nextWords(after: "with"), ["Raj"])
        let words = model.frequentWords(limit: 20)
        XCTAssertTrue(Set(words).isSuperset(of: ["test", "top", "Kowalski", "iPhone", "Raj"]), "\(words)")
        XCTAssertFalse(words.contains("Test") || words.contains("Top"))
    }

    func testAWordTypedOnceIsNeverShownBack() {
        let model = makeModel()
        teach("dear Persephone", to: model)
        XCTAssertGreaterThan(model.weight(of: "persephone"), 0)
        XCTAssertEqual(model.nextWords(after: "dear"), [])
        XCTAssertEqual(model.completions(for: "pers"), [])
        XCTAssertEqual(model.frequentWords(limit: 10), [])
    }

    func testRecentWordsOutweighOldOnes() {
        let model = makeModel()
        teach("call Alice", to: model, times: 6)
        clock.advance(days: 90)
        XCTAssertEqual(model.weight(of: "alice"), 6.0 / 8, accuracy: 0.05, "three half-lives")
        teach("call Bob", to: model, times: 3)
        XCTAssertEqual(model.nextWords(after: "call"), ["Bob"])
        // A clock set back neither ages nor grows anything.
        let before = model.weight(of: "bob")
        clock.advance(days: -400)
        XCTAssertEqual(model.weight(of: "bob"), before, accuracy: 0.001)
    }

    func testOnlyWordsAreLearned() {
        let model = makeModel()
        for text in ["", "hunter2", "a@b.com", "4242424242424242", "pass word", "it$", "--", "'", "x.y",
                     String(repeating: "a", count: 33), "🔥"] {
            XCTAssertFalse(model.recordWord(text, isSensitiveField: false), text)
        }
        XCTAssertEqual(model.counts.unigrams, 0)
        for text in ["don’t", "well-known", "Zoë", "ÉCOLE", "I"] {
            XCTAssertTrue(model.recordWord(text, isSensitiveField: false), text)
        }
        XCTAssertGreaterThan(model.weight(of: "DON'T"), 0)
        XCTAssertGreaterThan(model.weight(of: "école"), 0)
        XCTAssertGreaterThan(model.weight(of: "zoe\u{308}"), 0, "the same letter, written in two parts")
    }

    func testCapitalsAreKeptWhereTheyMeanSomething() {
        let model = makeModel()
        model.recordWord("Hello", keepsSpelling: true, isSensitiveField: false)
        model.recordWord("Hello", keepsSpelling: true, isSensitiveField: false)
        XCTAssertEqual(model.completions(for: "hel"), ["hello"])
        for _ in 0..<2 { model.recordWord("GitHub", isSensitiveField: false) }
        model.recordWord("Github", keepsSpelling: true, isSensitiveField: false)
        XCTAssertEqual(model.completions(for: "git"), ["GitHub"])
        for _ in 0..<2 { model.recordWord("i", keepsSpelling: true, isSensitiveField: false) }
        XCTAssertEqual(model.frequentWords(limit: 3).last, "I")
    }

    // MARK: Privacy

    /// Every way there is to teach the model something.
    private func teachEverything(_ model: YapPersonalKeyboardModel, isSensitiveField: Bool) {
        for _ in 0..<3 {
            model.recordWord("secret", previous: "my", beforePrevious: "is", isSensitiveField: isSensitiveField)
            model.recordSwipeCorrection(predicted: "pit", intended: "put", isSensitiveField: isSensitiveField)
            model.recordTouch(YapThumbDrift(dx: 0.2, dy: 0.1), for: "a", isSensitiveField: isSensitiveField)
            model.recordRefusedCorrection(of: "teh", isSensitiveField: isSensitiveField)
            model.recordEmoji("🔥", after: "secret", isSensitiveField: isSensitiveField)
        }
        model.adoptVocabulary([YapVocabularyTerm(text: "Supabase", count: 4)], isSensitiveField: isSensitiveField)
    }

    private func assertEmpty(_ model: YapPersonalKeyboardModel, _ message: String, line: UInt = #line) {
        model.isLearningEnabled = true
        model.isPrivacyLocked = false
        XCTAssertEqual(model.counts.unigrams, 0, message, line: line)
        XCTAssertEqual(model.counts.bigrams, 0, message, line: line)
        XCTAssertTrue(model.thumbDrift.isNeutral, message, line: line)
        XCTAssertFalse(model.isAllowlisted("teh"), message, line: line)
        XCTAssertEqual(model.emoji(after: "secret"), [], message, line: line)
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]), [], message, line: line)
        XCTAssertEqual(try model.flush(), false, message, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), message, line: line)
    }

    func testNothingIsLearnedInASensitiveFieldOrWhileLockedOrSwitchedOff() {
        let model = makeModel(stored: true)
        teachEverything(model, isSensitiveField: true)
        assertEmpty(model, "a sensitive field")

        model.isPrivacyLocked = true
        teachEverything(model, isSensitiveField: false)
        assertEmpty(model, "Privacy Lock")

        model.isLearningEnabled = false
        teachEverything(model, isSensitiveField: false)
        assertEmpty(model, "learning switched off")

        // And the same calls do teach it something where they are allowed to.
        teachEverything(model, isSensitiveField: false)
        XCTAssertEqual(model.counts.unigrams, 2)
        XCTAssertTrue(model.isAllowlisted("teh"))
        XCTAssertFalse(model.thumbDrift.isNeutral)
        XCTAssertEqual(try model.flush(), true)
    }

    func testNothingLearnedIsShownWhileLockedOrSwitchedOff() {
        for hide in [\YapPersonalKeyboardModel.isPrivacyLocked, \.isLearningEnabled] {
            let model = makeModel()
            teach("call Priya", to: model, times: 4)
            teachEverything(model, isSensitiveField: false)
            model[keyPath: hide].toggle()
            XCTAssertEqual(model.nextWords(after: "call"), [])
            XCTAssertEqual(model.completions(for: "pri"), [])
            XCTAssertEqual(model.frequentWords(limit: 9), [])
            XCTAssertEqual(model.allowlistedWords, [])
            XCTAssertEqual(model.emoji(after: "secret"), [])
            XCTAssertEqual(model.weight(of: "priya"), 0)
            XCTAssertEqual(model.glideBoosts(for: ["priya"], after: "call"), [0])
            XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]), [])
            // Switched off, a word the user stopped Yap correcting stays that way: it shows
            // nothing. Privacy Lock forgets that too.
            let isKept = hide == \.isLearningEnabled
            XCTAssertEqual(model.isAllowlisted("teh"), isKept)
            model[keyPath: hide].toggle()
            XCTAssertEqual(model.nextWords(after: "call"), isKept ? ["Priya"] : [])
        }
    }

    func testPrivacyLockWipesWhatWasLearnedBeforeIt() {
        let model = makeModel()
        for _ in 0..<3 { model.recordWord("xylotest", previous: "my", isSensitiveField: false) }
        model.recordWord("my", isSensitiveField: false)
        for _ in 0..<3 { model.recordWord("xylotest", previous: "my", isSensitiveField: false) }
        teachEverything(model, isSensitiveField: false)
        XCTAssertTrue(model.frequentWords(limit: 200).contains("xylotest"))
        XCTAssertEqual(model.nextWords(after: "my").first, "xylotest")
        XCTAssertGreaterThan(model.glideBoosts(for: ["xylotest"], after: "my")[0], 0)
        XCTAssertFalse(model.glideCorrections(forPredicted: ["pit"]).isEmpty)

        model.isPrivacyLocked = true
        // Gone while it is on, not only hidden.
        XCTAssertTrue(model.counts == (0, 0, 0))
        XCTAssertTrue(model.thumbDrift.isNeutral)
        model.isPrivacyLocked = false
        XCTAssertTrue(model.counts == (0, 0, 0))
        XCTAssertEqual(model.frequentWords(limit: 200), [])
        XCTAssertEqual(model.completions(for: "xyl"), [])
        XCTAssertEqual(model.nextWords(after: "my"), [])
        XCTAssertEqual(model.weight(of: "xylotest"), 0)
        XCTAssertEqual(model.glideBoosts(for: ["xylotest", "secret", "put"], after: "my"), [0, 0, 0])
        assertEmpty(model, "after Privacy Lock")

        // It learns again from here, from nothing.
        model.recordWord("xylotest", isSensitiveField: false)
        XCTAssertEqual(model.weight(of: "xylotest"), 1, accuracy: 0.01)
    }

    /// A model with a file: nothing is read back while locked, and what little is known
    /// after the lock is added to the file, not written over it.
    func testPrivacyLockLeavesTheSavedFileWholeAndUnread() throws {
        let model = makeModel(stored: true)
        teach("hello world", to: model, times: 3)
        try model.flush()
        let saved = try Data(contentsOf: url)
        teach("unsaved", to: model, times: 3)

        model.isPrivacyLocked = true
        model.refresh()
        XCTAssertFalse(try model.flush())
        XCTAssertEqual(model.counts.unigrams, 0)
        XCTAssertEqual(try Data(contentsOf: url), saved)
        let lockedFromTheStart = YapPersonalKeyboardModel(storageURL: url, isPrivacyLocked: true, now: { [clock] in clock.now })
        XCTAssertEqual(lockedFromTheStart.counts.unigrams, 0)

        model.isPrivacyLocked = false
        teach("again", to: model)
        XCTAssertEqual(model.counts.unigrams, 1)
        XCTAssertTrue(try model.flush())
        for one in [model, makeModel(stored: true)] {
            XCTAssertEqual(one.counts.unigrams, 3)
            XCTAssertEqual(one.nextWords(after: "hello"), ["world"])
            XCTAssertEqual(one.weight(of: "unsaved"), 0)
        }
    }

    func testResetWipesMemoryAndDisk() throws {
        let model = makeModel(stored: true)
        teachEverything(model, isSensitiveField: false)
        try model.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // It works while locked, too.
        model.isPrivacyLocked = true
        XCTAssertTrue(model.resetAllLearnedData())
        assertEmpty(model, "after a reset")
        assertEmpty(makeModel(stored: true), "read again")
        // Nothing the user typed is left in the folder.
        for file in try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("secret"))
        }
    }

    func testAResetInOneProcessIsNotUndoneByAnother() throws {
        let app = makeModel(stored: true)
        let keyboard = makeModel(stored: true)
        teach("hello world", to: keyboard, times: 2)
        try keyboard.flush()
        teach("one more word", to: keyboard)
        XCTAssertTrue(app.resetAllLearnedData())
        XCTAssertFalse(try keyboard.flush(), "what it knew from before the reset is not written back")
        XCTAssertEqual(keyboard.counts.unigrams, 0)
        teach("after the reset", to: keyboard)
        XCTAssertTrue(try keyboard.flush())
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 3)
    }

    func testAResetWhoseStampCannotBeWrittenFailsAndKeepsTheFile() throws {
        let app = makeModel(stored: true)
        XCTAssertTrue(app.resetAllLearnedData(), "leaves a stamp to lock")
        let keyboard = makeModel(stored: true)
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        app.refresh()
        XCTAssertEqual(app.counts.unigrams, 2)
        teach("more secrets", to: keyboard)
        let saved = try Data(contentsOf: url)

        try setLocked(true, stampURL)
        XCTAssertFalse(app.resetAllLearnedData())
        XCTAssertEqual(try Data(contentsOf: url), saved, "deleting it would only look like a reset")
        XCTAssertEqual(app.counts.unigrams, 0)

        // The keyboard has not heard of the reset, and saves. The app does not read that back,
        // nor write over it.
        XCTAssertTrue(try keyboard.flush())
        app.refresh()
        XCTAssertEqual(app.counts.unigrams, 0)
        teach("fresh", to: app)
        XCTAssertThrowsError(try app.flush())
        XCTAssertEqual(app.counts.unigrams, 1, "still there to be saved later")

        // Once the stamp can be written, the reset completes by itself and holds everywhere.
        try setLocked(false, stampURL)
        teach("yet more", to: keyboard)
        XCTAssertTrue(try app.flush())
        XCTAssertFalse(try keyboard.flush())
        XCTAssertEqual(makeModel(stored: true).frequentWords(limit: 9), [])
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 1)
        XCTAssertEqual(makeModel(stored: true).weight(of: "fresh"), 1, accuracy: 0.01)
    }

    func testAFailedResetCanBeTriedAgain() throws {
        let model = makeModel(stored: true)
        XCTAssertTrue(model.resetAllLearnedData())
        teach("secret", to: model)
        try model.flush()
        try setLocked(true, stampURL)
        XCTAssertFalse(model.resetAllLearnedData())
        XCTAssertFalse(model.resetAllLearnedData())
        try setLocked(false, stampURL)
        XCTAssertTrue(model.resetAllLearnedData())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAStampThatCannotBeReadIsNotTakenForNoReset() throws {
        let model = makeModel(stored: true)
        teach("secret", to: model)
        try model.flush()
        // A folder in its place can be neither read nor replaced.
        try FileManager.default.createDirectory(at: stampURL, withIntermediateDirectories: false)
        XCTAssertFalse(model.resetAllLearnedData())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let other = makeModel(stored: true)
        XCTAssertEqual(other.counts.unigrams, 0)
        teach("word", to: other)
        XCTAssertThrowsError(try other.flush()) { XCTAssertTrue($0 is YapPersonalKeyboardModel.StorageError) }
    }

    func testADamagedStampLoadsAndSavesNothing() throws {
        let keyboard = makeModel(stored: true)
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        let saved = try Data(contentsOf: url)
        teach("more secrets", to: keyboard)

        let valid = UUID().uuidString
        for damaged in ["corrupted", "", "1", "1:\(valid)", valid + "\n", " " + valid, valid + valid, String(valid.dropLast()),
                        "{\(valid)}", "abcdef01" + valid.dropFirst(8), "00000000-0000-0000-0000-000000000000"] {
            try Data(damaged.utf8).write(to: stampURL)
            let other = makeModel(stored: true)
            XCTAssertEqual(other.counts.unigrams, 0, "loaded with the stamp \(damaged)")
            other.refresh()
            XCTAssertEqual(other.counts.unigrams, 0, "refreshed with the stamp \(damaged)")
            teach("word", to: other)
            for model in [other, keyboard] {
                XCTAssertThrowsError(try model.flush(), "saved with the stamp \(damaged)") {
                    XCTAssertTrue($0 is YapPersonalKeyboardModel.StorageError)
                }
            }
            XCTAssertEqual(try Data(contentsOf: url), saved)
            XCTAssertEqual(try Data(contentsOf: stampURL), Data(damaged.utf8))
        }
    }

    func testAResetReplacesADamagedStampAndHoldsEverywhere() throws {
        let app = makeModel(stored: true)
        for _ in 0..<3 { XCTAssertTrue(app.resetAllLearnedData()) }
        let keyboard = makeModel(stored: true)
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        teach("more secrets", to: keyboard)

        try Data("corrupted".utf8).write(to: stampURL)
        // This one never saw the three resets.
        let fresh = makeModel(stored: true)
        XCTAssertTrue(fresh.resetAllLearnedData())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try keyboard.flush(), "what it knew from before the reset is not written back")
        XCTAssertEqual(keyboard.counts.unigrams, 0)

        teach("after", to: keyboard)
        XCTAssertTrue(try keyboard.flush())
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 1)
        XCTAssertTrue(app.resetAllLearnedData(), "and so does the next reset")
        XCTAssertFalse(try keyboard.flush())
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 0)
    }

    /// The clock stands still throughout, so nothing here can rest on one reset being later
    /// than another.
    func testAResetOverADamagedStampAtTheSameInstantIsNeverUndone() throws {
        let keyboard = makeModel(stored: true)
        // Each round, the keyboard already holds a stamp made at this same instant.
        for round in 0..<5 {
            teach("secret words", to: keyboard, times: 2)
            XCTAssertTrue(try keyboard.flush())
            teach("more secrets", to: keyboard)
            try Data("corrupted".utf8).write(to: stampURL)
            // A new instance, which knows nothing of the resets before it.
            XCTAssertTrue(makeModel(stored: true).resetAllLearnedData())

            if round.isMultiple(of: 2) { keyboard.refresh() }
            XCTAssertFalse(try keyboard.flush(), "round \(round)")
            assertEmpty(keyboard, "the keyboard in round \(round)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            assertEmpty(makeModel(stored: true), "read again in round \(round)")
        }
        teach("after", to: keyboard)
        XCTAssertTrue(try keyboard.flush())
        let app = makeModel(stored: true)
        XCTAssertEqual(app.frequentWords(limit: 9), keyboard.frequentWords(limit: 9))
        XCTAssertEqual(app.counts.unigrams, 1)
    }

    func testEveryResetLeavesADifferentStamp() throws {
        let models = [makeModel(stored: true), makeModel(stored: true)]
        var stamps: Set<String> = []
        for number in 0..<20 {
            XCTAssertTrue(models[number % 2].resetAllLearnedData())
            let stamp = try String(contentsOf: stampURL, encoding: .utf8)
            XCTAssertNotNil(UUID(uuidString: stamp))
            stamps.insert(stamp)
        }
        XCTAssertEqual(stamps.count, 20)
    }

    func testModelsThatShareAStampAddToEachOther() throws {
        XCTAssertTrue(makeModel(stored: true).resetAllLearnedData())
        let app = makeModel(stored: true)
        let keyboard = makeModel(stored: true)
        teach("alpha", to: app)
        teach("bravo", to: keyboard)
        XCTAssertTrue(try app.flush())
        XCTAssertTrue(try keyboard.flush())
        app.refresh()
        for model in [app, keyboard, makeModel(stored: true)] {
            XCTAssertEqual(model.counts.unigrams, 2)
            XCTAssertEqual(model.weight(of: "alpha"), 1, accuracy: 0.01)
            XCTAssertEqual(model.weight(of: "bravo"), 1, accuracy: 0.01)
        }
    }

    func testAResetThatCannotDeleteTheFileSaysSoAndTheFileCountsForNothing() throws {
        let app = makeModel(stored: true)
        let keyboard = makeModel(stored: true)
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        teach("more", to: keyboard)
        try setLocked(true, url)
        XCTAssertFalse(app.resetAllLearnedData())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 0)
        XCTAssertFalse(try keyboard.flush())
        XCTAssertEqual(keyboard.counts.unigrams, 0)

        try setLocked(false, url)
        XCTAssertTrue(app.resetAllLearnedData())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Two processes at once

    private var lockURL: URL { url.appendingPathExtension("lock") }

    private func assertNothingOnDisk(says word: String, line: UInt = #line) throws {
        for file in try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            XCTAssertNil(try Data(contentsOf: file).range(of: Data(word.utf8)), file.lastPathComponent, line: line)
        }
    }

    #if os(macOS)
    /// Another process that holds the lock until it is told to let go.
    private func holdLockInAnotherProcess() throws -> () -> Void {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [
            "-e", "use Fcntl ':flock'; open(F, '<', $ARGV[0]) or die; flock(F, LOCK_EX) or die; $| = 1; print 'held'; <STDIN>;",
            lockURL.path
        ]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 4), Data("held".utf8))
        return {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
    }

    /// The other process resets the model while this one is about to save.
    func testASaveWaitsForAResetInAnotherProcessAndIsThenDropped() throws {
        let keyboard = makeModel(stored: true)
        keyboard.fileLockTimeout = 60
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        teach("more secrets", to: keyboard)
        let saved = try Data(contentsOf: url)

        let letGo = try holdLockInAnotherProcess()
        let done = expectation(description: "the save returned")
        let returned = YapTestFlag()
        DispatchQueue.global().async {
            XCTAssertEqual(try? keyboard.flush(), false, "what it knew from before the reset is not written back")
            returned.set()
            done.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(returned.isSet, "it waits while the lock is held")
        XCTAssertEqual(try Data(contentsOf: url), saved)
        // What a reset does, in the order it does it.
        try Data(UUID().uuidString.utf8).write(to: stampURL, options: .atomic)
        try FileManager.default.removeItem(at: url)
        letGo()
        wait(for: [done], timeout: 60)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(keyboard.counts.unigrams, 0)
        try assertNothingOnDisk(says: "secret")
    }

    func testAnotherProcessThatKeepsTheLockStopsSavesAndResets() throws {
        let keyboard = makeModel(stored: true)
        let app = makeModel(stored: true)
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        teach("more secrets", to: keyboard)
        let saved = try Data(contentsOf: url)
        for model in [keyboard, app] { model.fileLockTimeout = 0.05 }

        let letGo = try holdLockInAnotherProcess()
        XCTAssertThrowsError(try keyboard.flush()) {
            guard case YapPersonalKeyboardModel.StorageError.busy = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(app.resetAllLearnedData(), "it could not be done, and says so")
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stampURL.path))
        letGo()

        // The reset is still owed, and is done as soon as it can be.
        for model in [keyboard, app] { model.fileLockTimeout = 60 }
        app.refresh()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try keyboard.flush())
        try assertNothingOnDisk(says: "secret")
    }
    #endif

    /// A reset and a save that follows it, against a save of what was known before: whichever
    /// comes first, the old words are gone and the new one is there.
    func testAResetRacingASaveAlwaysWins() throws {
        for round in 0..<60 {
            let keyboard = makeModel(stored: true)
            let app = makeModel(stored: true)
            for model in [keyboard, app] { model.fileLockTimeout = 60 }
            // Enough of it that a save takes a while.
            for number in 0..<300 { keyboard.recordWord(word(number), isSensitiveField: false) }
            teach("secret", to: keyboard)
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    _ = try? keyboard.flush()
                } else {
                    XCTAssertTrue(app.resetAllLearnedData())
                    teach("after", to: app)
                    XCTAssertEqual(try? app.flush(), true)
                }
            }
            try assertNothingOnDisk(says: "secret")
            let again = makeModel(stored: true)
            XCTAssertEqual(again.counts.unigrams, 1, "round \(round)")
            XCTAssertEqual(again.weight(of: "after"), 1, accuracy: 0.01, "round \(round)")
            keyboard.refresh()
            XCTAssertEqual(keyboard.weight(of: "secret"), 0)
            XCTAssertTrue(app.resetAllLearnedData())
        }
    }

    func testASymbolicLinkInPlaceOfAFileStopsEverything() throws {
        let keyboard = makeModel(stored: true)
        XCTAssertTrue(keyboard.resetAllLearnedData())
        teach("secret words", to: keyboard, times: 2)
        try keyboard.flush()
        let folderURL = url.deletingLastPathComponent()
        let elsewhere = folder.appendingPathComponent("elsewhere")

        for place in [lockURL, stampURL, url, folderURL] {
            teach("more secrets", to: keyboard)
            // The very same thing is at the other end of the link: only the link is wrong.
            try FileManager.default.moveItem(at: place, to: elsewhere)
            try FileManager.default.createSymbolicLink(at: place, withDestinationURL: elsewhere)
            let name = place.lastPathComponent
            let saved = try Data(contentsOf: url)
            let stamp = try Data(contentsOf: stampURL)

            let other = makeModel(stored: true)
            XCTAssertEqual(other.counts.unigrams, 0, "loaded through \(name)")
            XCTAssertFalse(other.resetAllLearnedData(), "reset through \(name)")
            XCTAssertThrowsError(try keyboard.flush(), "saved through \(name)") {
                guard case YapPersonalKeyboardModel.StorageError.unreadable = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try Data(contentsOf: url), saved, name)
            XCTAssertEqual(try Data(contentsOf: stampURL), stamp, name)

            try FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: elsewhere, to: place)
            XCTAssertTrue(try keyboard.flush(), "nothing was lost to \(name)")
        }
    }

    /// The link is above the learning folder, in the container's own place or higher up.
    func testASymbolicLinkAnywhereAboveTheFolderStopsEverything() throws {
        let files = FileManager.default
        for isDangling in [false, true] {
            for below in ["", "deeper", "deeper/still"] {
                let name = "\(isDangling ? "dangling" : "live") link, container below it: '\(below)'"
                let root = folder.appendingPathComponent(UUID().uuidString)
                let real = root.appendingPathComponent("real")
                let link = root.appendingPathComponent("container")
                try files.createDirectory(at: isDangling ? root : real, withIntermediateDirectories: true)
                try files.createSymbolicLink(at: link, withDestinationURL: real)

                let container = below.isEmpty ? link : link.appendingPathComponent(below)
                let model = YapPersonalKeyboardModel(
                    storageURL: YapPersonalKeyboardModel.storageURL(inContainer: container)
                )
                teach("secret", to: model)
                XCTAssertThrowsError(try model.flush(), name) {
                    guard case YapPersonalKeyboardModel.StorageError.unreadable = $0 else { return XCTFail("\($0)") }
                }
                model.refresh()
                XCTAssertEqual(model.weight(of: "secret"), 1, accuracy: 0.01, name)
                XCTAssertFalse(model.resetAllLearnedData(), name)

                XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).sorted(),
                               isDangling ? ["container"] : ["container", "real"], name)
                if !isDangling {
                    XCTAssertEqual(try files.contentsOfDirectory(atPath: real.path), [], name)
                }
            }
        }
    }

    /// A model that is really there is not read, saved over or reset through a link above it.
    func testASavedModelIsOutOfReachThroughALinkAboveIt() throws {
        let real = folder.appendingPathComponent("real")
        let link = folder.appendingPathComponent("container")
        let realURL = YapPersonalKeyboardModel.storageURL(inContainer: real)
        let owner = YapPersonalKeyboardModel(storageURL: realURL)
        teach("secret", to: owner)
        XCTAssertTrue(try owner.flush(), "missing folders are still made")
        let saved = try Data(contentsOf: realURL)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let other = YapPersonalKeyboardModel(storageURL: YapPersonalKeyboardModel.storageURL(inContainer: link))
        XCTAssertEqual(other.counts.unigrams, 0)
        teach("more", to: other)
        XCTAssertThrowsError(try other.flush())
        XCTAssertFalse(other.resetAllLearnedData())
        XCTAssertEqual(try Data(contentsOf: realURL), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realURL.appendingPathExtension("reset").path))
    }

    /// `/tmp` and `/var` are links the system puts there itself. Nothing else gets that pass.
    func testOnlyTheSystemsOwnLinksAreAllowed() throws {
        let name = "yap-k1-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(name)") }
        func model(in path: String) -> YapPersonalKeyboardModel {
            YapPersonalKeyboardModel(
                storageURL: YapPersonalKeyboardModel.storageURL(inContainer: URL(fileURLWithPath: path))
            )
        }
        let short = model(in: "/tmp/\(name)")
        teach("word", to: short)
        XCTAssertTrue(try short.flush())
        XCTAssertEqual(model(in: "/private/tmp/\(name)").counts.unigrams, 1)

        // The test's own folder is under `/var`. Neither name counts further down a path.
        for system in ["var", "tmp"] {
            let link = folder.appendingPathComponent(system)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/private/tmp/\(name)")
            XCTAssertEqual(model(in: link.path).counts.unigrams, 0)
            XCTAssertFalse(model(in: link.path).resetAllLearnedData())
        }
        // Nor does a name that only starts the same. This must fail rather than land in `/private`.
        XCTAssertFalse(model(in: "/tmpfoo-\(name)").resetAllLearnedData())
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/private/tmpfoo-\(name)"))
    }

    func testALockFileThatIsAPipeDoesNotHang() throws {
        let keyboard = makeModel(stored: true)
        teach("word", to: keyboard)
        try FileManager.default.removeItem(at: lockURL)
        XCTAssertEqual(mkfifo(lockURL.path, 0o600), 0)
        XCTAssertThrowsError(try keyboard.flush())
        try FileManager.default.removeItem(at: lockURL)
        XCTAssertTrue(try keyboard.flush())
    }

    // MARK: Disk

    func testWhatWasLearnedSurvivesARestart() throws {
        let model = makeModel(stored: true)
        teach("see you at Zoë's", to: model, times: 2)
        teach("see you at Zoka Kowalski", to: model, times: 3)
        teachEverything(model, isSensitiveField: false)
        XCTAssertTrue(try model.flush())
        XCTAssertFalse(try model.flush(), "nothing has changed since")

        let again = makeModel(stored: true)
        XCTAssertTrue(again.counts == model.counts)
        XCTAssertEqual(again.nextWords(after: "at", beforePrevious: "you"), ["Zoka", "Zoë's"])
        XCTAssertEqual(again.thumbDrift, model.thumbDrift)
        XCTAssertEqual(again.allowlistedWords, ["teh"])
        XCTAssertEqual(again.emoji(after: "secret"), ["🔥"])
        XCTAssertEqual(
            again.glideCorrections(forPredicted: ["pit"]).map(\.intended), ["put"]
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        }
        XCTAssertEqual(
            try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true
        )
    }

    func testTheSameLearningAlwaysGivesTheSameFile() throws {
        var files: [Data] = []
        for _ in 0..<2 {
            let model = makeModel(stored: true)
            teach("the same words in the same order", to: model, times: 3)
            teachEverything(model, isSensitiveField: false)
            try model.flush()
            files.append(try Data(contentsOf: url))
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertEqual(files[0], files[1])
    }

    func testADamagedFileIsReadAsNothingAndWrittenOver() throws {
        let model = makeModel(stored: true)
        teach("some words to keep", to: model, times: 2)
        try model.flush()
        let good = try Data(contentsOf: url)
        var damaged: [Data] = [Data(), Data("not a model".utf8), good + [0]]
        for length in stride(from: 0, to: good.count, by: 7) { damaged.append(good.prefix(length)) }
        for offset in stride(from: 0, to: good.count, by: 5) {
            var copy = good
            copy[offset] ^= 0x5A
            damaged.append(copy)
        }
        for data in damaged {
            try data.write(to: url)
            XCTAssertEqual(makeModel(stored: true).counts.unigrams, 0)
        }
        let after = makeModel(stored: true)
        teach("fresh", to: after)
        XCTAssertTrue(try after.flush())
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 1)
    }

    func testAnUnreadableFileIsNeverWrittenOver() throws {
        let model = makeModel(stored: true)
        teach("precious words", to: model, times: 2)
        try model.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: url.path), "running as root")
        let locked = makeModel(stored: true)
        teach("new", to: locked)
        XCTAssertThrowsError(try locked.flush())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertTrue(try locked.flush(), "and once it can be read, both are kept")
        XCTAssertEqual(makeModel(stored: true).counts.unigrams, 3)
    }

    func testTwoProcessesKeepEachOthersWords() throws {
        let app = makeModel(stored: true)
        let keyboard = makeModel(stored: true)
        teach("call Priya", to: keyboard, times: 3)
        try keyboard.flush()
        app.adoptVocabulary([YapVocabularyTerm(text: "Supabase", count: 4)], isSensitiveField: false)
        try app.flush()
        keyboard.refresh()
        XCTAssertEqual(keyboard.completions(for: "supa"), ["Supabase"])
        XCTAssertEqual(keyboard.weight(of: "priya"), 3, accuracy: 0.01, "counted once")
        XCTAssertEqual(app.nextWords(after: "call"), ["Priya"])
    }

    // MARK: Size and speed

    /// A model with every table at its limit.
    private func fullModel(stored: Bool = false) -> YapPersonalKeyboardModel {
        let model = makeModel(stored: stored)
        var random: UInt64 = 7
        func next(_ bound: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(random >> 33) % bound
        }
        for number in 0..<10_000 { model.recordWord(word(number), isSensitiveField: false) }
        for _ in 0..<28_000 {
            model.recordWord(
                word(next(9_000)), previous: word(next(300)), beforePrevious: word(next(300)), isSensitiveField: false
            )
        }
        for number in 0..<600 {
            model.recordSwipeCorrection(predicted: word(number), intended: word(number + 1), isSensitiveField: false)
            model.recordEmoji("🔥", after: word(number), isSensitiveField: false)
        }
        for number in 0..<1_100 { model.recordRefusedCorrection(of: word(number), isSensitiveField: false) }
        return model
    }

    func testTheTablesStayBounded() throws {
        let model = fullModel(stored: true)
        for number in 10_000..<12_500 {
            model.recordWord(word(number), previous: word(number - 1), beforePrevious: word(number - 2), isSensitiveField: false)
        }
        let counts = model.counts
        XCTAssertLessThanOrEqual(counts.unigrams, 10_000)
        XCTAssertLessThanOrEqual(counts.bigrams, 25_000)
        XCTAssertLessThanOrEqual(counts.trigrams, 15_000)
        XCTAssertGreaterThan(counts.unigrams, 9_000)
        XCTAssertGreaterThan(counts.bigrams, 20_000)
        XCTAssertLessThan(model.approximateByteCount, 1_500_000)
        try model.flush()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(size, 1_500_000)
        XCTAssertTrue(makeModel(stored: true).counts == counts)
        print("Personal model, full: \(counts), \(model.approximateByteCount) bytes in memory, \(size) on disk")
    }

    func testLimitsStayInRangeHoweverTheyAreSet() {
        typealias Limits = YapPersonalKeyboardModel.Limits
        let fields: [(name: String, path: WritableKeyPath<Limits, Int>, range: ClosedRange<Int>)] = [
            ("unigrams", \.unigrams, 4...10_000), ("bigrams", \.bigrams, 1...25_000),
            ("trigrams", \.trigrams, 1...15_000), ("swipes", \.swipeCorrections, 1...512),
            ("refusals", \.refusals, 1...1_000), ("emoji", \.emoji, 1...512)
        ]
        for value in [Int.max, 1_000_000, 100, 0, -1, Int.min] {
            let made = Limits(
                unigrams: value, bigrams: value, trigrams: value, swipeCorrections: value, refusals: value, emoji: value
            )
            for (name, path, range) in fields {
                let expected = min(max(value, range.lowerBound), range.upperBound)
                XCTAssertEqual(made[keyPath: path], expected, "\(name) made with \(value)")
                var set = Limits()
                XCTAssertEqual(set[keyPath: path], range.upperBound, name)
                set[keyPath: path] = value
                XCTAssertEqual(set[keyPath: path], expected, "\(name) set to \(value)")
            }
        }
    }

    func testNoTableTakesAnUnboundedCapacity() {
        for capacity in [Int.max, 0, -1, Int.min] {
            let isLarge = capacity > 0
            XCTAssertEqual(YapWeightTable<UInt32>(capacity: capacity).capacity, isLarge ? 50_000 : 1)
            XCTAssertEqual(YapWeightTable<UInt64>(capacity: capacity).capacity, isLarge ? 50_000 : 1)
            XCTAssertEqual(YapWeightedStrings(capacity: capacity).capacity, isLarge ? 2_000 : 1)
            XCTAssertEqual(YapPersonalVocabulary(capacity: capacity).capacity, isLarge ? 60_000 : 4)
        }
    }

    func testAModelWithExtremeLimitsStaysBoundedAndWorks() throws {
        for value in [Int.max, 0, Int.min] {
            let limits = YapPersonalKeyboardModel.Limits(
                unigrams: value, bigrams: value, trigrams: value, swipeCorrections: value, refusals: value, emoji: value
            )
            let model = makeModel(stored: true, limits: limits)
            for number in 0..<11_000 {
                model.recordWord(word(number), previous: word(number / 2), beforePrevious: word(number / 3), isSensitiveField: false)
            }
            XCTAssertLessThanOrEqual(model.counts.unigrams, limits.unigrams)
            XCTAssertLessThanOrEqual(model.counts.bigrams, limits.bigrams)
            XCTAssertLessThanOrEqual(model.counts.trigrams, limits.trigrams)
            XCTAssertGreaterThan(model.counts.unigrams, 0)
            XCTAssertLessThan(model.approximateByteCount, 1_500_000)
            try model.flush()
            XCTAssertTrue(makeModel(stored: true, limits: limits).counts == model.counts)
            XCTAssertTrue(model.resetAllLearnedData())
        }
    }

    func testTheWordsThatCountLeastGoFirst() {
        var limits = YapPersonalKeyboardModel.Limits()
        limits.unigrams = 40
        limits.bigrams = 60
        limits.trigrams = 40
        let model = makeModel(limits: limits)
        teach("keep these words", to: model, times: 5)
        for number in 0..<400 {
            model.recordWord(word(number), previous: number > 0 ? word(number - 1) : nil, isSensitiveField: false)
        }
        XCTAssertLessThanOrEqual(model.counts.unigrams, 40)
        XCTAssertLessThanOrEqual(model.counts.bigrams, 60)
        // Words have been renumbered many times over, and the pairs still name the same ones.
        XCTAssertEqual(model.nextWords(after: "keep"), ["these"])
        XCTAssertEqual(model.nextWords(after: "these", beforePrevious: "keep"), ["words"])
        XCTAssertEqual(model.weight(of: "words"), 5, accuracy: 0.01)
    }

    func testAFullModelAnswersInUnderAMillisecond() {
        let model = fullModel()
        let common = word(12)
        let timings = [
            "next words": yapFastest { _ = model.nextWords(after: common, beforePrevious: common) },
            "completions": yapFastest { _ = model.completions(for: String(common.prefix(2))) },
            "allowlist": yapFastest { _ = model.isAllowlisted("qabcd") },
            "weight": yapFastest { _ = model.weight(of: common) },
            "record": yapFastest { model.recordWord(common, previous: common, beforePrevious: common, isSensitiveField: false) }
        ]
        for (name, seconds) in timings {
            print("Personal model, full: \(name) \(Int(seconds * 1e6)) µs")
            XCTAssertLessThan(seconds, 0.001, name)
        }
    }

    func testTheModelCanBeUsedFromSeveralThreads() {
        let model = makeModel(stored: true)
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            model.recordWord(self.word(index % 50), previous: self.word(index % 7), isSensitiveField: false)
            _ = model.nextWords(after: self.word(index % 7))
            if index % 40 == 0 { _ = try? model.flush() }
        }
        XCTAssertEqual(model.counts.unigrams, 50)
        let total = (0..<50).reduce(0) { $0 + model.weight(of: word($1)) }
        XCTAssertEqual(total, 400, accuracy: 0.5)
    }

    // MARK: Corrections, refusals, emoji

    func testASwipeCorrectionTheOtherWayRoundCancelsOut() {
        let model = makeModel()
        model.recordSwipeCorrection(predicted: "pit", intended: "put", isSensitiveField: false)
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]).map(\.intended), ["put"])
        model.recordSwipeCorrection(predicted: "put", intended: "pit", isSensitiveField: false)
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit", "put"]), [])
        model.recordSwipeCorrection(predicted: "put", intended: "pit", isSensitiveField: false)
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit", "put"]).map(\.intended), ["pit"])
        XCTAssertFalse(model.recordSwipeCorrection(predicted: "Put", intended: "put", isSensitiveField: false))
    }

    func testAWordIsAllowlistedAfterTwoRefusalsForGood() {
        let model = makeModel()
        XCTAssertFalse(model.recordRefusedCorrection(of: "Kubectl", isSensitiveField: false))
        XCTAssertFalse(model.isAllowlisted("kubectl"))
        clock.advance(days: 60)
        XCTAssertTrue(model.recordRefusedCorrection(of: "kubectl", isSensitiveField: false))
        clock.advance(days: 900)
        XCTAssertTrue(model.isAllowlisted("KUBECTL"))
        model.removeFromAllowlist("Kubectl")
        XCTAssertFalse(model.isAllowlisted("kubectl"))
    }

    func testEmojiPutAfterAWordTwiceIsOffered() {
        let model = makeModel()
        let engine = YapEmojiPredictionEngine()
        model.recordEmoji("🛹", after: "Friday", isSensitiveField: false)
        XCTAssertEqual(engine.predictions(for: "friday", model: model), [])
        model.recordEmoji("🛹", after: "friday", isSensitiveField: false)
        XCTAssertEqual(engine.predictions(for: "friday", model: model), ["🛹"])
        for _ in 0..<2 { model.recordEmoji("🧯", after: "fire", isSensitiveField: false) }
        XCTAssertEqual(engine.predictions(for: "fire", model: model, limit: 2), ["🧯", "🔥"])
        XCTAssertFalse(model.recordEmoji("ab", after: "fire", isSensitiveField: false))
        XCTAssertFalse(model.recordEmoji("x", after: "fire", isSensitiveField: false))
    }

    // MARK: Thumb drift

    func testDriftIsClampedAndIgnoresStrayTaps() {
        let model = makeModel()
        for _ in 0..<5_000 {
            model.recordTouch(YapThumbDrift(dx: 0.7, dy: -0.7), for: "g", isSensitiveField: false)
        }
        let drift = model.thumbDrift.drift(for: "G")
        XCTAssertEqual(drift.dx, 0.25, accuracy: 1e-6)
        XCTAssertEqual(drift.dy, -0.25, accuracy: 1e-6)
        XCTAssertEqual(model.thumbDrift.drift(for: "h"), .zero)

        for stray in [YapThumbDrift(dx: 3, dy: 0), YapThumbDrift(dx: 0, dy: -0.8), YapThumbDrift(dx: .nan, dy: 0),
                      YapThumbDrift(dx: .infinity, dy: 0)] {
            XCTAssertFalse(model.recordTouch(stray, for: "h", isSensitiveField: false))
        }
        XCTAssertFalse(model.recordTouch(YapThumbDrift(dx: 0.1, dy: 0), for: "é", isSensitiveField: false))
        XCTAssertEqual(model.thumbDrift.drift(for: "h"), .zero)
        // One touch moves the average by a twentieth of the way.
        model.recordTouch(YapThumbDrift(dx: 0.2, dy: 0), for: "h", isSensitiveField: false)
        XCTAssertEqual(model.thumbDrift.drift(for: "h").dx, 0.01, accuracy: 1e-6)
        // And a file cannot say otherwise.
        XCTAssertEqual(YapThumbDriftProfile(values: [Float](repeating: 9, count: 52))?.drift(for: "a").dx, 0.25)
        XCTAssertNil(YapThumbDriftProfile(values: [Float](repeating: .nan, count: 52)))
    }

    private func profile(_ letter: Character, dx: Double, dy: Double = 0) -> YapThumbDriftProfile {
        var profile = YapThumbDriftProfile()
        for _ in 0..<400 { profile.record(YapThumbDrift(dx: dx, dy: dy), for: letter) }
        return profile
    }

    func testDriftMovesTheLineBetweenTwoKeysAndNeverTheirMiddles() throws {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let g = try XCTUnwrap(snapshot.key(typing: "g"))
        let h = try XCTUnwrap(snapshot.key(typing: "h"))
        // Just inside "h", where a thumb that lands right of "g" ends up.
        let point = CGPoint(x: h.hitFrame.minX + 1, y: h.visualFrame.midY)
        // "x" before the cursor: neither letter is likelier after it by much.
        var context = YapAdaptiveHitboxContext(previousCharacter: "x")
        XCTAssertEqual(YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: snapshot, context: context).key?.id, h.id)
        context.thumbDrift = profile("g", dx: 0.3)
        XCTAssertEqual(YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: snapshot, context: context).key?.id, g.id)

        // With every letter pushed as far as it goes, the middle of each is still its own.
        var worst = YapThumbDriftProfile()
        for _ in 0..<400 {
            for letter in "abcdefghijklmnopqrstuvwxyz" { worst.record(YapThumbDrift(dx: 0.7, dy: 0.7), for: letter) }
        }
        context.thumbDrift = worst
        for key in snapshot.keys where key.isLetter {
            for corner in [CGPoint(x: 0.27, y: 0.27), CGPoint(x: 0.73, y: 0.73), CGPoint(x: 0.5, y: 0.5)] {
                let inside = CGPoint(
                    x: key.visualFrame.minX + key.visualFrame.width * corner.x,
                    y: key.visualFrame.minY + key.visualFrame.height * corner.y
                )
                XCTAssertEqual(
                    YapAdaptiveHitboxEngine.resolveTouchDown(at: inside, in: snapshot, context: context).key?.id, key.id
                )
            }
        }
        // A password field is plain geometry, whatever was learned.
        context.isSecure = true
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: snapshot, context: context).reason, .geometric
        )
    }

    func testDriftMovesTheGlideKeysByAShareOfTheirPitch() throws {
        let geometry = YapGlideKeyboardGeometry.standard()
        XCTAssertEqual(geometry.adapted(by: .neutral), geometry)
        let adapted = geometry.adapted(by: profile("a", dx: 0.2, dy: -0.1))
        XCTAssertEqual(adapted.centers[0].x - geometry.centers[0].x, 0.2 * geometry.keyPitch, accuracy: 0.01)
        XCTAssertEqual(adapted.centers[0].y - geometry.centers[0].y, -0.1 * geometry.keyPitch, accuracy: 0.01)
        XCTAssertEqual(Array(adapted.centers.dropFirst()), Array(geometry.centers.dropFirst()))

        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let key = try XCTUnwrap(snapshot.key(typing: "a"))
        let touch = CGPoint(x: key.visualFrame.midX + geometry.keyPitch / 4, y: key.visualFrame.midY)
        let drift = try XCTUnwrap(YapThumbDrift(touch: touch, on: key, in: snapshot))
        XCTAssertEqual(drift.dx, 0.25, accuracy: 0.001)
        XCTAssertEqual(drift.dy, 0, accuracy: 0.001)
    }

    // MARK: Decoder

    /// Between "put" and "pit": the finger goes over the line between "u" and "i".
    private func ambiguousPath(on geometry: YapGlideKeyboardGeometry) -> [CGPoint] {
        let put = geometry.idealPath(for: "put")
        let pit = geometry.idealPath(for: "pit")
        let middle = CGPoint(x: (put[1].x + pit[1].x) / 2, y: put[1].y)
        return YapGlideSynthesizer.densify([put[0], middle, put[2]], spacing: 4)
    }

    func testACorrectionFlipsWhatTheNextSwipeIsReadAs() throws {
        let geometry = YapGlideKeyboardGeometry.standard()
        let path = ambiguousPath(on: geometry)
        let model = makeModel()
        let decoder = YapGlideDecoder.personal(model: model)
        let before = decoder.decode(path: path, geometry: geometry)
        XCTAssertEqual(before, YapGlideDecoder().decode(path: path, geometry: geometry), "nothing learned, nothing changed")
        let predicted = before[0].word
        let intended = before[1].word

        // The same decoder, with no word list read again: it is a closed loop.
        model.recordSwipeCorrection(predicted: predicted, intended: intended, isSensitiveField: false)
        XCTAssertEqual(decoder.decode(path: path, geometry: geometry).map(\.word).prefix(2), [intended, predicted])

        // Put right again, it reads as it did.
        model.recordSwipeCorrection(predicted: intended, intended: predicted, isSensitiveField: false)
        XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, predicted)

        model.recordSwipeCorrection(predicted: predicted, intended: intended, isSensitiveField: false)
        XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, intended)
        model.isPrivacyLocked = true
        XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, predicted)
    }

    func testCorrectionsNeverBringInAWordThePathDoesNotFit() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let model = makeModel()
        for _ in 0..<50 {
            model.recordSwipeCorrection(predicted: "hello", intended: "world", isSensitiveField: false)
            model.recordWord("world", previous: "hello", isSensitiveField: false)
        }
        let path = YapGlideSynthesizer.exact("hello", on: geometry)
        let words = YapGlideDecoder.personal(model: model).decode(path: path, geometry: geometry, previousWord: "hello")
        XCTAssertEqual(words.first?.word, "hello")
        XCTAssertFalse(words.map(\.word).contains("world"))
    }

    func testAPersonalModelDoesNotSpoilOrdinarySwipes() {
        // A user who types all of these, and has corrected a few: tidy swipes still read right.
        let geometry = YapGlideKeyboardGeometry.standard()
        let model = makeModel()
        let words = ["thanks", "meeting", "tomorrow", "coffee", "please", "morning", "because", "really", "weekend", "phone"]
        for word in words { for _ in 0..<5 { model.recordWord(word, isSensitiveField: false) } }
        for _ in 0..<3 { model.recordSwipeCorrection(predicted: "pit", intended: "put", isSensitiveField: false) }
        let decoder = YapGlideDecoder.personal(model: model)
        for (seed, word) in words.enumerated() {
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: UInt64(seed))
            XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, word)
        }
    }

    func testNamesAndOwnWordsCanBeSwiped() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let vocabulary = YapSupplementaryVocabulary(
            lexicon: [
                YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!"),
                YapSupplementaryLexiconEntry(userInput: "Anoushka", documentText: "Anoushka")
            ],
            contactNames: ["Siobhán O'Brien", "Anoushka Rao", "+1 555 0100"]
        )
        XCTAssertEqual(vocabulary.names, ["Anoushka", "Siobhán", "O'Brien", "Rao"])
        XCTAssertEqual(vocabulary.shortcuts, ["omw": "On my way!"])
        XCTAssertEqual(vocabulary.glideLexicon?.count, 4)

        let model = makeModel()
        for _ in 0..<2 { model.recordWord("Kubernetes", isSensitiveField: false) }
        let decoder = YapGlideDecoder.personal(terms: vocabulary.names, model: model)
        for name in ["Anoushka", "Siobhán", "Kubernetes"] {
            let path = YapGlideSynthesizer.exact(name, on: geometry)
            XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, name)
        }
        // The same entries drive text replacement in the bar.
        let corrector = YapKeyboardCorrectorEngine(spellChecker: MockSpellChecker(), lexicon: vocabulary.entries)
        XCTAssertEqual(corrector.autoCorrection(in: YapCorrectorContext(contextBefore: "omw"))?.replacement, "On my way!")
    }

    func testPersonalScoringAddsLittleToADecode() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let path = YapGlideSynthesizer.human("tomorrow", on: geometry, seed: 3)
        let plain = YapGlideDecoder()
        let personal = YapGlideDecoder.personal(model: fullModel())
        let base = yapFastest(of: 30) { _ = plain.decode(path: path, geometry: geometry) }
        let own = yapFastest(of: 30) { _ = personal.decode(path: path, geometry: geometry) }
        print("Glide decode: \(Int(base * 1e6)) µs plain, \(Int(own * 1e6)) µs with a full personal model")
        XCTAssertLessThan(own - base, 0.005, "an unoptimized build")
    }

    // MARK: Voice

    func testDictationsGiveUpTheirNamesAndTermsAndNothingElse() {
        let dictations = [
            "Tell Priyanka that Supabase is down. Yesterday was fine.",
            "Ask Priyanka about the iPhone build, code 4821, or mail me at raj@example.com.",
            "the kubelet restarted, so I drained the kubelet and the kubelet came back",
            "Zanzibar sounds nice"
        ]
        let terms = YapVocabularyBridge.distill(dictations)
        XCTAssertEqual(terms.map(\.text).sorted(), ["Priyanka", "Supabase", "iPhone", "kubelet"])
        XCTAssertEqual(terms.first { $0.text == "Priyanka" }?.count, 2)
        XCTAssertEqual(YapVocabularyBridge.distill(dictations, limit: 1).count, 1)
        XCTAssertEqual(YapVocabularyBridge.distill([]), [])
    }

    func testDictationsAreOnlyLearnedFromOnceTheUserOptsIn() {
        let model = makeModel()
        let dictations = ["We met Priyanka at the office with Priyanka and Oluwaseun"]
        XCTAssertEqual(YapVocabularyBridge.learn(from: dictations, into: model, isOptedIn: false), 0)
        model.isPrivacyLocked = true
        XCTAssertEqual(YapVocabularyBridge.learn(from: dictations, into: model, isOptedIn: true), 0)
        model.isPrivacyLocked = false
        XCTAssertEqual(model.counts.unigrams, 0)
        XCTAssertEqual(YapVocabularyBridge.learn(from: dictations, into: model, isOptedIn: true), 2)
        XCTAssertEqual(YapVocabularyBridge.learn(from: dictations, into: model, isOptedIn: true), 0, "the same again")
        XCTAssertEqual(model.completions(for: "olu"), ["Oluwaseun"])
    }

    // MARK: Emoji table

    func testTheEmojiTableIsWholeAndHasTheCommonWords() {
        XCTAssertGreaterThanOrEqual(YapEmojiPredictionEngine.entryCount, 250)
        for (word, emoji) in YapEmojiPredictionEngine.table {
            XCTAssertFalse(emoji.isEmpty, word)
            XCTAssertEqual(word, word.lowercased())
            for one in emoji {
                XCTAssertEqual(one.count, 1, "\(word): \(one)")
                XCTAssertTrue(one.first.map(YapTextClass.isEmoji) ?? false, "\(word): \(one)")
            }
        }
        let engine = YapEmojiPredictionEngine()
        let expected = [
            "fire": "🔥", "haha": "😂", "LOL": "😂", "Thanks": "🙏", "congrats": "🎉", "love": "❤️",
            "coffee": "☕️", "rocket": "🚀", "ship": "🚀", "yes": "👍", "ok": "👍"
        ]
        for (word, emoji) in expected { XCTAssertEqual(engine.predictions(for: word).first, emoji, word) }
        XCTAssertEqual(engine.predictions(forTextBeforeCursor: "so happy birthday ").first, "🎂")
        XCTAssertEqual(engine.predictions(forTextBeforeCursor: "you're welcome").first, "😊")
        for text in ["", "   ", "fire.", "#fire", "3fire", "qwxz", "fire 4"] {
            XCTAssertEqual(engine.predictions(forTextBeforeCursor: text), [], text)
        }
        XCTAssertLessThan(yapFastest { _ = engine.predictions(forTextBeforeCursor: "well that was a great party ") }, 0.001)
    }
}
