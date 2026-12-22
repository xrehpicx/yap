import XCTest
@testable import YapCore

/// Edit-to-learn: which edits are corrections, what is never learned, and how it is kept. The
/// sources are the same on the Mac; `EditToLearnTests` there checks that.
final class YapEditToLearnTests: XCTestCase {
    private let open = YapEditLearnGate(isPrivacyLocked: false, isPrivacyMuted: false, isVaultLocked: false, isSecureField: false)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-edit-learn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func compare(_ dictated: String, _ committed: String) -> YapEditToLearnOutcome {
        YapEditToLearnEngine.compare(dictated: dictated, committed: committed, gate: open)
    }

    private func assertLearns(
        _ dictated: String, _ committed: String, _ heard: String, _ meant: String,
        _ confidence: YapEditCorrection.Confidence? = nil, line: UInt = #line
    ) {
        let found = compare(dictated, committed).corrections
        XCTAssertEqual(found.map(\.heard), [heard], line: line)
        XCTAssertEqual(found.map(\.meant), [meant], line: line)
        if let confidence { XCTAssertEqual(found.first?.confidence, confidence, line: line) }
    }

    private func assertLearnsNothing(_ dictated: String, _ committed: String, line: UInt = #line) {
        let outcome = compare(dictated, committed)
        XCTAssertTrue(outcome.corrections.isEmpty, "\(outcome.corrections.map { [$0.heard, $0.meant] })", line: line)
    }

    /// Seconds of work, whatever else the machine is doing.
    private func work(_ body: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }

    // MARK: Corrections

    func testLearnsNamesAndTerms() {
        assertLearns("ask clod to fix it", "ask Claude to fix it", "clod", "Claude", .high)
        assertLearns("open the yap core package", "open the YapCore package", "yap core", "YapCore", .high)
        assertLearns("move it to super base today", "move it to Supabase today", "super base", "Supabase", .high)
        assertLearns("we wrote it in re act", "we wrote it in React", "re act", "React", .high)
        assertLearns("the yap shared store is slow", "the YapSharedStore is slow", "yap shared store", "YapSharedStore", .high)
        assertLearns("push it to github now", "push it to GitHub now", "github", "GitHub", .high)
        assertLearns("deploy to cooper netties now", "deploy to Kubernetes now", "cooper netties", "Kubernetes", .medium)
    }

    func testLearnsFromAMessageThatIsOnlyTheName() {
        assertLearns("super base", "Supabase", "super base", "Supabase")
        assertLearns("clod", "Claude", "clod", "Claude")
    }

    func testPunctuationAroundAndPossessivesAreNotPartOfTheName() {
        assertLearns("is it clod, or not?", "is it “Claude”, or not?", "clod", "Claude")
        assertLearns("read clod's answer again", "read Claude’s answer again", "clod", "Claude")
    }

    func testTwoCorrectionsInOneMessage() {
        let found = compare("ask clod to open the yap core package please", "ask Claude to open the YapCore package please")
        XCTAssertEqual(found.corrections.map(\.meant), ["Claude", "YapCore"])
        let beside = compare("today ask clod github questions again", "today ask Claude GitHub questions again")
        XCTAssertEqual(beside.corrections.map(\.meant), ["Claude", "GitHub"])
    }

    func testAnOrdinaryWordIsMarkedAsOne() throws {
        let cloud = try XCTUnwrap(compare("ask cloud to fix it", "ask Claude to fix it").corrections.first)
        XCTAssertTrue(cloud.isHeardCommon)
    }

    func testOneNameForAnotherHasToBeSeenAgain() {
        assertLearns("tell Ania about it", "tell Anya about it", "ania", "Anya", .medium)
    }

    // MARK: No corrections

    func testLearnsNothingFromOrdinaryEdits() {
        for (dictated, committed) in [
            ("see you at five", "see you at six"), ("turn it on now", "turn it off now"),
            ("send it to him today", "send it to her today"), ("we deploy it today", "we deployed it today"),
            ("read the file again", "read the files again"), ("it is fine by me", "It is fine by me"),
            ("ship it today", "ship it today!"), ("well, that is it", "well that is it."),
            ("this is a big change", "this is a large change"), ("can not do that today", "cannot do that today"),
            ("see you on tuesday then", "see you on Thursday then"), ("stop it right now", "STOP it right now"),
            ("we use GPT 4 for it", "we use GPT 5 for it"), ("the front end is slow", "the front-end is slow"),
            ("hello there my friend", "Hello there my friend"), ("take the or away", "take the and away")
        ] { assertLearnsNothing(dictated, committed) }
    }

    func testLearnsNothingFromDeletionsAndAdditions() {
        assertLearnsNothing("please ask clod to fix it", "please ask to fix it")
        assertLearnsNothing("please ask to fix it", "please ask Claude to fix it")
        assertLearnsNothing("clod", "")
        assertLearnsNothing("", "Claude")
    }

    func testLearnsNothingFromARewrite() {
        XCTAssertEqual(
            compare("ask clod to look at the build", "Claude should really check why everything failed"), .none(.rewritten))
        // A name in the middle of too many changes.
        XCTAssertEqual(compare(
            "one clod two apples three pears four plums five figs six", "one Claude two dates three limes four kiwis five nuts six"
        ), .none(.rewritten))
    }

    func testWordsWithPunctuationBetweenThemAreNotOneName() {
        assertLearnsNothing("i like yap, core is fine", "i like YapCore is fine")
    }

    // MARK: Never

    func testNothingIsLearnedWhileAnythingIsLockedOrNotKnown() {
        for (lock, mute, vault, field) in [
            (true, false, false, false), (false, true, false, false), (false, false, true, false), (false, false, false, true),
            (nil, false, false, false), (false, nil, false, false), (false, false, nil, false), (false, false, false, nil)
        ] as [(Bool?, Bool?, Bool?, Bool?)] {
            let gate = YapEditLearnGate(isPrivacyLocked: lock, isPrivacyMuted: mute, isVaultLocked: vault, isSecureField: field)
            XCTAssertFalse(gate.isOpen)
            XCTAssertEqual(
                YapEditToLearnEngine.compare(dictated: "ask clod", committed: "ask Claude", gate: gate), .none(.locked))
        }
    }

    func testNothingIsLearnedFromATextWithASecret() {
        for secret in [
            "the password is swordfish", "password: Tr0ub4dor", "pass\u{200B}word is swordfish", "your code is 482910",
            "482 910 is your verification code", "my code is four eight two nine one oh", "card 4111 1111 1111 1111",
            "card 4111\u{2060}1111\u{2060}1111\u{2060}1111", "use sk-abcdefghijklmnopqrstuv", "ghp_abcdefghijklmnopqrstuvwx",
            "wifi password for the guests is swordfish", "it is P@ssw0rd99", "https://me:hunter2@host/x",
            "the api key is a1b2c3d4e5", "pin １２３４", "seed phrase: apple river stone",
            "swordfish is my password", "use swordfish as the wifi password", "swordfish was the guest pass\u{200B}word"
        ] {
            XCTAssertEqual(compare("ask clod, \(secret)", "ask Claude, \(secret)"), .none(.secret), secret)
        }
    }

    /// A label that was cut up, accented or written in letters that only look right is one still.
    func testADisguisedLabelIsASecret() {
        for secret in [
            "pa\tssword: clod", "pa\tssword: swordfish", "pa\tss\tword swordfish", "pa\nssword: swordfish",
            "pa\u{2009}ssword: swordfish", "my\tpa\u{1B}ssword is swordfish", "O\u{1B}TP\u{1B}482910", "O\tTP 482910",
            "p\u{1}i\u{1}n 4829", "pa\u{301}ssword: demo", "p\u{20DD}a\u{903}ssword: demo", "pássword: demo", "ṕaşśwörd: demo",
            "ｐａｓｓｗｏｒｄ： demo", "𝐩𝐚𝐬𝐬𝐰𝐨𝐫𝐝: demo", "ⓟⓐⓢⓢⓦⓞⓡⓓ: demo", "p\u{430}ssw\u{43E}rd: demo", "to\tken: supabase"
        ] {
            XCTAssertFalse(YapEditLearnSensitivity.scan(secret).isDisjoint(with: .secrets), secret.debugDescription)
            XCTAssertEqual(compare("ask clod, \(secret)", "ask Claude, \(secret)"), .none(.secret), secret.debugDescription)
        }
        XCTAssertEqual(compare("pa\tssword clod", "pa\tssword Claude"), .none(.secret))
        XCTAssertEqual(compare("pa\tssword: clod", "pa\tssword: Claude"), .none(.secret))
        XCTAssertEqual(compare("pássword: clod", "pássword: Claude"), .none(.secret))
    }

    func testKeysInHeadersAreSecrets() {
        for secret in [
            "Authorization: bearer supabase", "authorization: Basic supabase", "AUTHORIZATION: demo", "Bearer supabase",
            "send bearer supabase with it", "Basic supabase", "Token supabase", "header token supabase", "use Basic dXNlcjpwYXNz here",
            "API-Key: demo", "X-API-Key: demo", "api key: demo", "API-Key supabase", "Be\u{1B}arer supabase", "Bear\u{301}er supabase",
            "Autho\trization: supabase", "Proxy-Authorization: demo", "say \"Bearer supabase\" there"
        ] {
            XCTAssertFalse(YapEditLearnSensitivity.scan(secret).isDisjoint(with: .secrets), secret.debugDescription)
        }
    }

    func testNothingIsLearnedFromATextWithHiddenCharacters() {
        for hidden in [
            "\u{1B}", "\u{0}", "\u{7F}", "\u{85}\u{200B}", "\u{200B}", "\u{202E}", "\u{2060}", "\u{FEFF}", "\u{AD}",
            "\u{E0041}"
        ] {
            XCTAssertEqual(
                compare("ask clod about lun\(hidden)ch", "ask Claude about lun\(hidden)ch"), .none(.secret), hidden.debugDescription)
        }
        // These belong to the emoji and the scripts they are in.
        for text in ["👩‍👩‍👧", "❤️", "1️⃣", "🏳️‍🌈", "क्‍ष", "می‌خواهم", "a\tb", "José", "naïve café"] {
            XCTAssertEqual(compare("ask clod now \(text)", "ask Claude now \(text)").corrections.map(\.meant), ["Claude"], text)
        }
    }

    func testAnEditedSecretIsNotLearned() {
        for (dictated, committed) in [
            ("write to raj@exmaple.com now", "write to raj@Example.com now"), ("see exmaple.com for it", "see Example.com for it"),
            ("open https://yap.ap now", "open https://Yap.app now"), ("call 415 555 1234 now", "call 415 555 1235 now"),
            ("the password clod is wrong", "the password Claude is wrong"), ("my pin clod is wrong", "my pin Claude is wrong"),
            ("type clod when it wants a password", "type Claude when it wants a password"),
            ("ask cl\u{200B}od to do it", "ask Cl\u{200B}aude to do it"), ("ask clod to do it", "ask Cla\u{7}ude to do it"),
            ("ask clod to do it", "ask @Claude to do it"), ("read a/clod to me", "read a/Claude to me")
        ] { assertLearnsNothing(dictated, committed) }
    }

    func testAKeyWithMoreAfterItIsASecret() {
        for text in [
            "Token supabase\nContent-Type: application/json", "API-Key abc-supabase\nAccept: */*", "Basic abc+supabase\nHost: a",
            "Bearer supabase\nHost: a", "Bearer abc-supabase\r\nHost: a", "Bearer token supabase\nHost: a",
            "Authorization: supabase\nHost: a", "Authorization: Token supabase\nHost: a", "Authorization supabase\nHost: a",
            "Host: a\nToken supabase\nAccept: b", "Host: a\r\nBasic supabase\r\n\r\nhello", "X-API-Key supabase\nHost: a",
            "Here it is. Token supabase. Thanks.", "Token supabase and then some more text", "send Token supabase to them",
            "curl -H \"API-Key supabase\" and run it", "use the token abc-supabase for it", "use basic abc+supabase for it",
            "the api key abc_supabase is new", "basic auth abc-supabase\nHost: a", "API key supabase\nHost: a",
            "Token abc=supabase\nHost: a", "Basic: abc+supabase\nHost: a", "To\u{301}ken supabase\nHost: a", "Bas\tic supabase\nHost: a"
        ] { XCTAssertFalse(YapEditLearnSensitivity.scan(text).isDisjoint(with: .secrets), text.debugDescription) }
        for text in [
            "Token refresh is broken\nplease look", "Basic setup is done\nnext is the server", "API key rotation is broken",
            "the token limit is high\nand that is fine", "a basic drag-and-drop list", "basic token-based auth", "a simple, basic layout",
            "Authorization is broken\nagain", "The bearer token expires\nevery hour"
        ] { XCTAssertTrue(YapEditLearnSensitivity.scan(text).isDisjoint(with: .secrets), text.debugDescription) }
    }

    func testNothingIsLearnedFromAKeyWithMoreAfterIt() {
        for (dictated, committed) in [
            ("Token clod\nContent-Type: application/json", "Token Claude\nContent-Type: application/json"),
            ("API-Key abc-clod\nAccept: all of it", "API-Key abc-Claude\nAccept: all of it"),
            ("Basic abc+clod\nHost: here or there", "Basic abc+Claude\nHost: here or there"),
            ("Bearer clod\nHost: here or there", "Bearer Claude\nHost: here or there"),
            ("please send api key clod to the others", "please send api key Claude to the others"),
            ("please send token clod to the others", "please send token Claude to the others")
        ] {
            if case .corrections = compare(dictated, committed) { XCTFail(committed.debugDescription) }
        }
    }

    func testEverydayTextIsNoSecret() {
        for text in [
            "see you at 10:30 on the 21st", "the password page is broken", "we need a token budget of 200",
            "PhoneSyncServer.swift has a bug", "YapContinueFromMacChipEngine2 is long", "error 404 again", "iPhone17 Pro!",
            "the password is required", "the secret is out", "what is the password",
            "this is a password field", "the bug is the password reset flow", "the page is missing a password",
            "let's meet at 5, code review after", "basic idea of it is fine", "the bearer of bad news", "we need bearer auth here",
            "the token is missing", "a basic useEffect hook",
            "Email\tto\tKen\nPlan\tPro", "boarding pass\nWord count", "pass the salt",
            "Москва и Ελλάδα", "naïve café résumé", "नमस्ते दुनिया", "👩‍👩‍👧 hi"
        ] { XCTAssertTrue(YapEditLearnSensitivity.scan(text).isDisjoint(with: .secrets), text) }
        XCTAssertTrue(YapEditLearnSensitivity.scan("write raj@yap.app").contains(.emailAddress))
        XCTAssertTrue(YapEditLearnSensitivity.scan("raj at yap dot app").contains(.emailAddress))
        XCTAssertTrue(YapEditLearnSensitivity.scan("+1 (415) 555-1234").contains(.phoneNumber))
        XCTAssertTrue(YapEditLearnSensitivity.scan("see yap.app/x").contains(.link))
    }

    func testDescriptionsHaveNoWords() throws {
        let correction = try XCTUnwrap(compare("ask clod now", "ask Claude now").corrections.first)
        let entry = try XCTUnwrap(try store().record([correction], gate: open, now: now).first)
        for text in ["\(correction)", String(reflecting: correction), "\(entry)", "\([entry])"] {
            XCTAssertFalse(text.lowercased().contains("clod") || text.contains("Claude"), text)
        }
    }

    // MARK: Limits

    func testHugeTextsAreNotCompared() {
        let long = String(repeating: "word ", count: 7_000)
        XCTAssertEqual(compare(long + "clod", long + "Claude"), .none(.tooLong))
        let many = String(repeating: "a ", count: 2_001)
        XCTAssertEqual(compare(many + "clod", many + "Claude"), .none(.tooLong))
    }

    func testTheWorstTextsTakeLittleTime() {
        let letters = "abcdefghij".map(String.init)
        // Few different words, so nearly every word is like many others.
        func noise(_ seed: Int) -> String {
            var x = seed
            return (0..<1_900).map { _ in x = (x &* 1_103_515_245 &+ 12_345) & 0x7FFF_FFFF; return letters[(x >> 16) % 3] }
                .joined(separator: " ")
        }
        let same = String(repeating: "a ", count: 1_990)
        XCTAssertLessThan(work {
            XCTAssertEqual(self.compare(noise(1), noise(2)), .none(.rewritten))
            _ = self.compare(same + "b", "b " + same)
            _ = self.compare("clod " + same, same + "Claude")
        }, 2)
    }

    func testScanningGrowsWithTheLengthOnly() {
        let limit = YapEditLearnSensitivity.maximumBytes
        for piece in [
            "a", "1", "1 ", "@", ":", "a@", "://", "password ",
            "x is password ", "password for ", "is ", "-", "sk-", "eyJ", "code 1 ", "\u{200B}",
            ".com", "a.", "\"", "one ", "e\u{301}", "\t", "p\t", "pa\tsswor", "pa\u{1B}", "p\n", "é", "ﬃ", "𝐩", "bearer ", "basic\n",
            "token ", "token:", "token:a-", "Token a ", "basic auth ", "api key is ", "❤️", "क्‍", "\u{FDFA}"
        ] {
            func text(_ bytes: Int) -> String { String(repeating: piece, count: bytes / piece.utf8.count) }
            XCTAssertLessThan(work { _ = YapEditLearnSensitivity.scan(text(limit)) }, 1.5, piece.debugDescription)
        }
        XCTAssertEqual(YapEditLearnSensitivity.scan(String(repeating: "a", count: limit + 1)), .tooLong)
    }

    /// One long word, and after it many that hang together or are labels.
    func testTheTimeGrowsWithTheLengthOnly() {
        for (head, piece) in [
            ("a", "x+"), ("a", "x-"), ("a", "x="), ("a", "x "), ("a+", "x+"), ("e\u{301}", "x+"), ("a", "token "), ("a", "token:"),
            ("a", "is "), ("token ", "x+")
        ] {
            func text(_ bytes: Int) -> String {
                String(repeating: head, count: bytes / 2 / head.utf8.count) + " "
                    + String(repeating: piece, count: bytes / 2 / piece.utf8.count)
            }
            func seconds(_ body: () -> Void) -> Double { (0..<3).map { _ in work(body) }.min() ?? 0 }
            // Sixteen times the text. The square of that would be 256 times the work.
            let limit = YapEditLearnSensitivity.maximumBytes - 16
            let long = text(limit), short = text(limit / 16), name = "\(head.debugDescription) \(piece.debugDescription)"
            XCTAssertFalse(YapEditLearnSensitivity.isTooLong(long + " clod"))
            XCTAssertLessThan(
                seconds { _ = YapEditLearnSensitivity.scan(long) }, 64 * seconds { _ = YapEditLearnSensitivity.scan(short) }, name
            )
            XCTAssertLessThan(
                seconds { _ = self.compare(long + " clod", long + " Claude") },
                64 * seconds { _ = self.compare(short + " clod", short + " Claude") }, name
            )
        }
    }

    func testTheDiffFindsTheSmallestChange() throws {
        func diff(_ old: String, _ new: String) -> [YapEditToLearnEngine.Change]? {
            YapEditToLearnEngine.changes(from: old.map(String.init), to: new.map(String.init))
        }
        XCTAssertEqual(diff("abc", "abc"), [])
        XCTAssertEqual(diff("abc", "axc"), [.init(old: 1..<2, new: 1..<2)])
        XCTAssertEqual(diff("abcd", "axd"), [.init(old: 1..<3, new: 1..<2)])
        XCTAssertEqual(diff("", "ab"), [.init(old: 0..<0, new: 0..<2)])
        // Put together again from the changes, any pair gives the new text.
        var x = 7
        func random(_ below: Int) -> Int { x = (x &* 1_103_515_245 &+ 12_345) & 0x7FFF_FFFF; return (x >> 12) % below }
        for _ in 0..<500 {
            let old = (0..<random(11)).map { _ in "abc".map(String.init)[random(3)] }
            let new = (0..<random(11)).map { _ in "abc".map(String.init)[random(3)] }
            let changes = try XCTUnwrap(YapEditToLearnEngine.changes(from: old, to: new))
            var built: [String] = [], position = 0
            for change in changes {
                built += old[position..<change.old.lowerBound] + new[change.new]
                position = change.old.upperBound
            }
            XCTAssertEqual(built + old[position...], new)
        }
        XCTAssertNil(YapEditToLearnEngine.changes(from: (0..<40).map { "a\($0)" }, to: (0..<40).map { "b\($0)" }))
    }

    // MARK: The store

    private func store(_ folder: URL? = nil, timeout: TimeInterval = 5) -> YapEditLearnVocabularyStore {
        YapEditLearnVocabularyStore(directory: folder ?? root, lockTimeout: timeout)
    }

    private func correction(
        _ heard: String, _ meant: String, _ confidence: YapEditCorrection.Confidence = .high, isCommon: Bool = false
    ) -> YapEditCorrection {
        YapEditCorrection(heard: heard, meant: meant, confidence: confidence, isHeardCommon: isCommon)
    }

    private var file: URL { root.appendingPathComponent(YapEditLearnVocabularyStore.fileName) }

    func testHighConfidenceIsConfirmedAtOnceAndTheRestTheSecondTime() throws {
        XCTAssertEqual(try store().record([correction("super base", "Supabase")], gate: open, now: now).map(\.meant), ["Supabase"])
        let anya = correction("ania", "Anya", .medium)
        XCTAssertEqual(try store().record([anya], gate: open, now: now), [])
        XCTAssertEqual(try store().vocabulary(gate: open), ["Supabase"])
        XCTAssertEqual(try store().record([anya], gate: open, now: now).map(\.meant), ["Anya"])
        // Only once is it news.
        XCTAssertEqual(try store().record([anya], gate: open, now: now), [])
        XCTAssertEqual(Set(try store().vocabulary(gate: open)), ["Supabase", "Anya"])
    }

    func testAnOrdinaryWordIsNeverReplaced() throws {
        try store().record([correction("cloud", "Claude", isCommon: true), correction("clod", "Claude")], gate: open, now: now)
        let confirmed = try store().confirmed(gate: open)
        XCTAssertEqual(confirmed.filter(\.isReplacement).map(\.heard), ["clod"])
        XCTAssertEqual(try store().vocabulary(gate: open), ["Claude"])
    }

    func testAnUnconfirmedCorrectionIsForgottenInTime() throws {
        let anya = correction("ania", "Anya", .medium)
        try store().record([anya], gate: open, now: now)
        XCTAssertEqual(try store().record([anya], gate: open, now: now.addingTimeInterval(61 * 86_400)), [])
        XCTAssertEqual(try store().vocabulary(gate: open), [])
    }

    func testLockedNothingIsWrittenOrRead() throws {
        try store().record([correction("super base", "Supabase")], gate: open, now: now)
        let before = try Data(contentsOf: file)
        var locked = open
        locked.isVaultLocked = nil
        XCTAssertEqual(try store().record([correction("clod", "Claude")], gate: locked, now: now), [])
        XCTAssertEqual(try store().vocabulary(gate: locked), [])
        // Locked while it waited for the file.
        var asked = 0
        func gate() -> YapEditLearnGate { asked += 1; return asked == 1 ? open : locked }
        XCTAssertEqual(try store().record([correction("clod", "Claude")], gate: gate(), now: now), [])
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try Data(contentsOf: file), before)
        // Taking words away is always possible.
        try store().forgetAll()
        XCTAssertEqual(try store().vocabulary(gate: open), [])
    }

    func testForget() throws {
        try store().record([correction("super base", "Supabase"), correction("clod", "Claude")], gate: open, now: now)
        XCTAssertTrue(try store().forget(heard: "clod", meant: "Claude"))
        XCTAssertFalse(try store().forget(heard: "clod", meant: "Claude"))
        XCTAssertEqual(try store().vocabulary(gate: open), ["Supabase"])
    }

    func testConfirmedWordsAreNeverDroppedToMakeRoom() throws {
        func entry(_ index: Int, _ isConfirmed: Bool) -> [String: Any] {
            let name = String(index).map { ["a", "b", "c", "d", "e", "f", "g", "h", "k", "l"][Int(String($0))!] }.joined()
            return ["h": "x\(name)", "m": "Y\(name)", "n": 1, "c": isConfirmed, "e": false, "t": Int(now.timeIntervalSince1970) - index]
        }
        func write(pending: Int) throws {
            let entries = (0..<YapEditLearnVocabularyStore.maximumEntries).map { entry($0, $0 >= pending) }
            try JSONSerialization.data(withJSONObject: ["version": 1, "entries": entries]).write(to: file)
        }
        try write(pending: 0)
        XCTAssertEqual(try store().record([correction("clod", "Claude")], gate: open, now: now), [])
        XCTAssertEqual(try store().confirmed(gate: open).count, YapEditLearnVocabularyStore.maximumEntries)
        try write(pending: 1)
        XCTAssertEqual(try store().record([correction("clod", "Claude")], gate: open, now: now).count, 1)
        XCTAssertEqual(try store().confirmed(gate: open).count, YapEditLearnVocabularyStore.maximumEntries)
    }

    func testAChangedFileIsNotTrusted() throws {
        let entries: [[String: Any]] = [
            ["h": "pasword", "m": "hunter2222", "n": 3, "c": true, "e": false, "t": 1],
            ["h": "clod", "m": "Claude", "n": 3, "c": true, "e": false, "t": 1],
            ["h": "a", "m": "https://evil.example/x", "n": 3, "c": true, "e": false, "t": 1],
            ["h": "clod", "m": "Cla\u{202E}ude", "n": 3, "c": true, "e": false, "t": 1], ["nonsense": 1]
        ]
        try JSONSerialization.data(withJSONObject: ["version": 1, "entries": entries]).write(to: file)
        XCTAssertEqual(try store().vocabulary(gate: open), ["Claude"])
    }

    func testADamagedFileIsPutAsideAndANewerOneLeftAlone() throws {
        let aside = file.appendingPathExtension("damaged")
        for damage in [Data("not json".utf8), Data(count: YapEditLearnVocabularyStore.maximumBytes + 1)] {
            try damage.write(to: file)
            XCTAssertEqual(try store().record([correction("clod", "Claude")], gate: open, now: now).count, 1)
            XCTAssertEqual(try Data(contentsOf: aside), damage)
        }
        try store().forgetAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))

        let newer = Data(#"{"version":2,"words":[]}"#.utf8)
        try newer.write(to: file)
        XCTAssertThrowsError(try store().record([correction("clod", "Claude")], gate: open, now: now)) {
            XCTAssertEqual($0 as? YapEditLearnStorageError, .tooNew)
        }
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    func testManyWritersLoseNothing() throws {
        let folder = root.appendingPathComponent("new/deep", isDirectory: true)
        let names = "abcdefghklmnoprs".map { "Zeb\($0)ta" }
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            // Each with a store of its own, as the app and the keyboard have.
            let store = YapEditLearnVocabularyStore(directory: folder, lockTimeout: 60)
            let one = self.correction("heard \(names[index].lowercased())", names[index])
            do { try store.record([one], gate: self.open, now: self.now) } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(Set(try store(folder).vocabulary(gate: open)), Set(names))
    }

    func testAHeldLockIsNotWaitedForForever() throws {
        try store().record([correction("clod", "Claude")], gate: open, now: now)
        let lock = Darwin.open(file.path + ".lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX), 0)
        XCTAssertThrowsError(try store(timeout: 0.05).vocabulary(gate: open)) {
            XCTAssertEqual($0 as? YapEditLearnStorageError, .busy)
        }
    }

    // MARK: Paths

    func testPathsAreCheckedByTheirBytes() throws {
        let base = URL(string: "file:///tmp/x/../b/")!, top = URL(fileURLWithPath: "/tmp/")
        for url in [
            URL(fileURLWithPath: "/tmp/\0foo"), URL(string: "file:///tmp/%00foo")!, URL(string: "file:///tmp/foo%00/a")!,
            URL(fileURLWithPath: "a\0b", relativeTo: top), URL(string: "file:///tmp/%FFfoo")!, URL(string: "file:///tmp/../x")!,
            URL(string: "file:///tmp/%2E%2E/x")!, URL(string: "file:///tmp/a%2F..%2Fb")!, URL(string: "file:///tmp/a%2Fb")!,
            URL(string: "file:///tmp/../%CC%81escape")!, URL(fileURLWithPath: "/tmp/../\u{301}escape"),
            URL(string: "a", relativeTo: base)!, URL(fileURLWithPath: "/"), URL(string: "https://yap.app/tmp")!
        ] {
            XCTAssertThrowsError(try YapEditLearnPath.names(of: url), url.absoluteString) {
                XCTAssertEqual($0 as? YapEditLearnStorageError, .badPath)
            }
            XCTAssertThrowsError(try store(url).record([correction("clod", "Claude")], gate: open, now: now), url.absoluteString)
        }
        XCTAssertEqual(try YapEditLearnPath.names(of: URL(fileURLWithPath: "/tmp/%00a")), ["private", "tmp", "%00a"])
        XCTAssertEqual(try YapEditLearnPath.names(of: URL(fileURLWithPath: "/varied/tmp")), ["varied", "tmp"])
        // A "/" with an accent after it is still a "/".
        XCTAssertEqual(YapEditLearnPath.parts("a/\u{301}b").count, 2)
    }

    func testLinksAreNotFollowed() throws {
        let files = FileManager.default
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        func assertRefused(_ folder: URL, line: UInt = #line) {
            XCTAssertThrowsError(try store(folder).record([correction("clod", "Claude")], gate: open, now: now), line: line) {
                XCTAssertEqual($0 as? YapEditLearnStorageError, .notAPlainFile, line: line)
            }
            XCTAssertEqual(try? files.contentsOfDirectory(atPath: outside.path), [], line: line)
        }
        let link = root.appendingPathComponent("link", isDirectory: true)
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        assertRefused(link)
        assertRefused(link.appendingPathComponent("below", isDirectory: true))
        for (index, name) in ["", ".lock"].enumerated() {
            let folder = root.appendingPathComponent("folder\(index)", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.createSymbolicLink(
                atPath: folder.appendingPathComponent(YapEditLearnVocabularyStore.fileName + name).path,
                withDestinationPath: outside.appendingPathComponent("planted").path
            )
            assertRefused(folder)
        }
    }

    func testTheFileIsPrivateAndProtected() throws {
        XCTAssertEqual(YapEditLearnFile.protectionClass, 2, "PROTECTION_CLASS_B, completeUnlessOpen")
        try store().record([correction("clod", "Claude")], gate: open, now: now)
        let descriptor = Darwin.open(file.path, O_RDONLY)
        defer { close(descriptor) }
        var info = stat()
        XCTAssertEqual(fstat(descriptor, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        // A Mac's disk may have no classes, or refuse to change one: then a plain file says so too.
        let probe = Darwin.open(root.appendingPathComponent("probe").path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        defer { close(probe) }
        try XCTSkipIf(fcntl(probe, F_SETPROTECTIONCLASS, 2) != 0, "This Mac sets no protection class")
        XCTAssertEqual(fcntl(descriptor, F_GETPROTECTIONCLASS), 2)
    }
}
