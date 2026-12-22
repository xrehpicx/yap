import XCTest
@testable import YapCore

// The same tests run in both packages, against the two copies of the engines. Only the import
// above and the name of the class differ.

final class YapFableFB1Tests: XCTestCase {
    private let badTimes: [Double] = [.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude]
    private let locked = YapFablePrivacy(privacyLocked: true, privacyMuted: false, vaultLocked: false)
    private let vaulted = YapFablePrivacy(privacyLocked: false, privacyMuted: false, vaultLocked: true)
    private let muted = YapFablePrivacy(privacyLocked: false, privacyMuted: true, vaultLocked: false)
    private var closed: [YapFablePrivacy] { [locked, vaulted, muted, .unknown] }

    // MARK: - Shared

    func testPrivacyIsOnlyOpenWhenEverythingIsKnownToBeOff() {
        let answers: [Bool?] = [nil, true, false]
        for lock in answers {
            for mute in answers {
                for vault in answers {
                    let privacy = YapFablePrivacy(privacyLocked: lock, privacyMuted: mute, vaultLocked: vault)
                    XCTAssertEqual(privacy.isOpen, lock == false && mute == false && vault == false)
                    XCTAssertEqual(privacy.hidesContent, lock != false || vault != false)
                    XCTAssertEqual(privacy.silencesMicrophone, mute != false)
                }
            }
        }
    }

    func testTheTwoCopiesAreTheSameAndImportOnlyFoundation() throws {
        var root = URL(fileURLWithPath: #filePath)
        let paths = ["ios/YapCore/Sources/YapCore/FableR3", "native/Sources/yap-helper/FableR3"]
        let files = FileManager.default
        repeat { root.deleteLastPathComponent() } while root.path != "/"
            && !paths.allSatisfy { files.fileExists(atPath: root.appendingPathComponent($0).path) }
        guard root.path != "/" else { throw XCTSkip("Only one of the packages is here") }

        let names = try paths.map { try files.contentsOfDirectory(atPath: root.appendingPathComponent($0).path).sorted() }
        XCTAssertEqual(names[0], names[1])
        XCTAssertEqual(names[0].count, 7)
        for name in names[0] {
            let copies = try paths.map { try Data(contentsOf: root.appendingPathComponent($0).appendingPathComponent(name)) }
            XCTAssertEqual(copies[0], copies[1], "\(name) differs")
            let source = String(decoding: copies[0], as: UTF8.self)
            let imports = source.split(separator: "\n").filter { $0.hasPrefix("import ") || $0.contains(" import ") }
            XCTAssertEqual(imports, ["import Foundation"], name)
            for call in ["print(", "NSLog(", "Logger(", "os_log(", "Log."] {
                XCTAssertFalse(source.contains(call), "\(name) logs")
            }
        }
    }

    // MARK: - Second Click

    /// A toggle take that was started at 100 and stopped at 103.
    private func stopped(_ privacy: YapFablePrivacy = .open) -> YapSecondClickEngine {
        var engine = YapSecondClickEngine(style: .toggle, privacy: privacy)
        XCTAssertEqual(engine.press(at: 100), [.start(take: 1)])
        XCTAssertEqual(engine.release(at: 100.08), [])
        XCTAssertNil(engine.nextWake)
        let actions = engine.press(at: 103)
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(engine.release(at: 103.08), [])
        return engine
    }

    func testOneClickCommitsWithoutSendingWhenTheWindowCloses() throws {
        var engine = stopped()
        XCTAssertTrue(engine.needsMicrophone)
        let wake = try XCTUnwrap(engine.nextWake)
        XCTAssertEqual(wake, 103.45, accuracy: 1e-9)
        XCTAssertEqual(engine.tick(at: 103.4), [])
        XCTAssertEqual(engine.tick(at: wake), [.commit(take: 1, audioEndsAt: 103, send: false)])
        XCTAssertEqual(engine.tick(at: wake), [])
        XCTAssertFalse(engine.needsMicrophone)
        XCTAssertNil(engine.nextWake)
    }

    func testAQuickSecondClickSendsTheSameTakeOnce() {
        var engine = stopped()
        XCTAssertEqual(engine.press(at: 103.3), [])
        XCTAssertEqual(engine.release(at: 103.4), [.commit(take: 1, audioEndsAt: 103, send: true)])
        XCTAssertEqual(engine.tick(at: 104), [])
        // A third click is one too many, not a new take.
        XCTAssertEqual(engine.press(at: 103.44), [])
        XCTAssertEqual(engine.release(at: 103.45), [])
        XCTAssertEqual(engine.press(at: 105), [.start(take: 2)])
    }

    func testTheWindowIncludesItsLastInstant() {
        var inside = stopped()
        XCTAssertEqual(inside.press(at: 103.45), [])
        XCTAssertEqual(inside.release(at: 103.5), [.commit(take: 1, audioEndsAt: 103, send: true)])

        var outside = stopped()
        XCTAssertEqual(outside.press(at: 103.451), [
            .commit(take: 1, audioEndsAt: 103, send: false), .start(take: 2),
        ])
    }

    func testHoldingTheSecondClickCarriesOnWithNothingLost() throws {
        var engine = stopped()
        XCTAssertEqual(engine.press(at: 103.2), [])
        // The window's own end does not cut off a press that is still down.
        let wake = try XCTUnwrap(engine.nextWake)
        XCTAssertEqual(wake, 103.45, accuracy: 1e-9)
        XCTAssertEqual(engine.tick(at: wake), [.extend(take: 1, audioFrom: 103)])
        XCTAssertNil(engine.nextWake)
        // Letting go is another stop, with a window of its own.
        XCTAssertEqual(engine.release(at: 110), [.openWindow(take: 1, audioEndsAt: 110, closesAt: 110 + 0.45)])
        XCTAssertEqual(engine.press(at: 110.2), [])
        XCTAssertEqual(engine.release(at: 110.3), [.commit(take: 1, audioEndsAt: 110, send: true)])
    }

    func testAHoldIsAHoldEvenWhenItsTimerNeverFired() {
        var engine = stopped()
        XCTAssertEqual(engine.press(at: 103.2), [])
        XCTAssertEqual(engine.release(at: 106), [
            .extend(take: 1, audioFrom: 103),
            .openWindow(take: 1, audioEndsAt: 106, closesAt: 106 + 0.45),
        ])
        XCTAssertEqual(engine.activeTake, 1)
    }

    func testAClickThatArrivesAfterItsWindowClosedStartsNothing() {
        var engine = stopped()
        XCTAssertEqual(engine.tick(at: 103.6), [.commit(take: 1, audioEndsAt: 103, send: false)])
        XCTAssertEqual(engine.press(at: 103.3), [])
        XCTAssertEqual(engine.release(at: 103.35), [])
        XCTAssertNil(engine.activeTake)
        XCTAssertEqual(engine.press(at: 103.7), [.start(take: 2)])
    }

    func testHoldToTalk() {
        var engine = YapSecondClickEngine(style: .hold, privacy: .open)
        XCTAssertEqual(engine.press(at: 10), [.start(take: 1)])
        XCTAssertEqual(engine.press(at: 10.5, isRepeat: true), [])
        XCTAssertEqual(engine.release(at: 12), [.openWindow(take: 1, audioEndsAt: 12, closesAt: 12.45)])
        XCTAssertEqual(engine.press(at: 12.2), [])
        XCTAssertEqual(engine.release(at: 12.3), [.commit(take: 1, audioEndsAt: 12, send: true)])
        // The key is down to talk: this is speech, not a click too many.
        XCTAssertEqual(engine.press(at: 12.4), [.start(take: 2)])
        XCTAssertEqual(engine.release(at: 14), [.openWindow(take: 2, audioEndsAt: 14, closesAt: 14.45)])
    }

    func testAQuickTapInHoldStyleLeavesTheNextPressToHandsFree() {
        var engine = YapSecondClickEngine(style: .hold, privacy: .open)
        XCTAssertEqual(engine.press(at: 10), [.start(take: 1)])
        XCTAssertEqual(engine.release(at: 10.1), [.commit(take: 1, audioEndsAt: 10.1, send: false)])
        XCTAssertEqual(engine.press(at: 10.3), [.start(take: 2)])
    }

    func testAMissedReleaseDoesNotLeaveTheMicrophoneOn() {
        var toggle = YapSecondClickEngine(style: .toggle, privacy: .open)
        XCTAssertEqual(toggle.press(at: 1), [.start(take: 1)])
        XCTAssertEqual(toggle.press(at: 5), [.openWindow(take: 1, audioEndsAt: 5, closesAt: 5.45)])

        var hold = YapSecondClickEngine(style: .hold, privacy: .open)
        XCTAssertEqual(hold.press(at: 1), [.start(take: 1)])
        XCTAssertEqual(hold.press(at: 5), [.openWindow(take: 1, audioEndsAt: 5, closesAt: 5.45)])
        XCTAssertEqual(hold.tick(at: 5.25), [.extend(take: 1, audioFrom: 5)])
    }

    func testABrokenTimeEndsTheTakeAndNeverSends() {
        for bad in badTimes {
            var idle = YapSecondClickEngine(style: .toggle, privacy: .open)
            XCTAssertEqual(idle.press(at: bad), [])
            XCTAssertNil(idle.activeTake)

            var recording = YapSecondClickEngine(style: .toggle, privacy: .open)
            _ = recording.press(at: 1)
            XCTAssertEqual(recording.release(at: bad), [])
            XCTAssertEqual(recording.press(at: bad), [.commit(take: 1, audioEndsAt: nil, send: false)])

            var held = YapSecondClickEngine(style: .hold, privacy: .open)
            _ = held.press(at: 1)
            XCTAssertEqual(held.release(at: bad), [.commit(take: 1, audioEndsAt: nil, send: false)])

            var window = stopped()
            XCTAssertEqual(window.tick(at: bad), [])
            XCTAssertEqual(window.press(at: bad), [.commit(take: 1, audioEndsAt: 103, send: false)])

            var second = stopped()
            _ = second.press(at: 103.2)
            XCTAssertEqual(second.release(at: bad), [.commit(take: 1, audioEndsAt: 103, send: false)])
        }
    }

    func testAnEventFromBeforeTheStopIsNotASecondClick() {
        var engine = stopped()
        XCTAssertEqual(engine.press(at: 102), [])
        XCTAssertEqual(engine.release(at: 102.1), [])
        XCTAssertEqual(engine.tick(at: 103.5), [.commit(take: 1, audioEndsAt: 103, send: false)])
    }

    func testMuteStopsTheMicrophoneAtOnceInEveryPhase() {
        for privacy in [muted, .unknown] {
            var fresh = YapSecondClickEngine(style: .toggle, privacy: privacy)
            XCTAssertEqual(fresh.press(at: 1), [])
            XCTAssertFalse(fresh.needsMicrophone)

            var recording = YapSecondClickEngine(style: .hold, privacy: .open)
            _ = recording.press(at: 1)
            XCTAssertEqual(recording.setPrivacy(privacy), [.cancel(take: 1)])
            XCTAssertEqual(recording.release(at: 3), [])

            var window = stopped()
            XCTAssertEqual(window.setPrivacy(privacy), [.cancel(take: 1)])
            XCTAssertEqual(window.tick(at: 104), [])

            var second = stopped()
            _ = second.press(at: 103.2)
            XCTAssertEqual(second.setPrivacy(privacy), [.cancel(take: 1)])
            XCTAssertEqual(second.release(at: 103.3), [])
        }
    }

    func testUnderALockNothingIsKeptOpenOrSent() {
        for privacy in [locked, vaulted] {
            var engine = YapSecondClickEngine(style: .toggle, privacy: privacy)
            XCTAssertEqual(engine.press(at: 1), [.start(take: 1)])
            _ = engine.release(at: 1.1)
            XCTAssertEqual(engine.press(at: 3), [.commit(take: 1, audioEndsAt: 3, send: false)])
            _ = engine.release(at: 3.1)
            // A double click from habit is not another take.
            XCTAssertEqual(engine.press(at: 3.2), [])
            XCTAssertFalse(engine.needsMicrophone)

            var window = stopped()
            XCTAssertEqual(window.setPrivacy(privacy), [.commit(take: 1, audioEndsAt: 103, send: false)])
            var second = stopped()
            _ = second.press(at: 103.2)
            XCTAssertEqual(second.setPrivacy(privacy), [.commit(take: 1, audioEndsAt: 103, send: false)])
            XCTAssertEqual(second.release(at: 103.3), [])
        }
    }

    func testCancelEndsTheTakeOnce() {
        var engine = stopped()
        XCTAssertEqual(engine.cancel(), [.cancel(take: 1)])
        XCTAssertEqual(engine.cancel(), [])
        XCTAssertNil(engine.nextWake)
    }

    func testTimingIsAlwaysUsable() {
        XCTAssertEqual(YapSecondClickTiming(window: .nan, holdThreshold: .nan), .standard)
        XCTAssertEqual(YapSecondClickTiming(window: .infinity).window, 0.6)
        XCTAssertEqual(YapSecondClickTiming(window: -.infinity).window, 0.1)
    }

    /// Whatever happens in whatever order, every take starts once and ends once, one at a time.
    func testEveryTakeStartsOnceAndEndsOnce() {
        var seed: UInt64 = 7
        func random(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (seed >> 33) % bound
        }
        for round in 0..<400 {
            var engine = YapSecondClickEngine(style: round % 2 == 0 ? .toggle : .hold, privacy: .open)
            var time = 50.0
            var open: Int?
            var last = 0
            for _ in 0..<80 {
                time += Double(random(400)) / 1000
                let at = random(25) == 0 ? badTimes[Int(random(5))] : time - (random(10) == 0 ? 0.3 : 0)
                let actions: [YapSecondClickAction]
                switch random(12) {
                case 0...4: actions = engine.press(at: at)
                case 5...8: actions = engine.release(at: at)
                case 9: actions = engine.tick(at: at)
                case 10: actions = engine.setPrivacy([.open, .open, locked, muted][Int(random(4))])
                default: actions = random(4) == 0 ? engine.cancel() : engine.tick(at: engine.nextWake ?? at)
                }
                for action in actions {
                    switch action {
                    case .start(let take):
                        XCTAssertNil(open)
                        XCTAssertEqual(take, last + 1)
                        XCTAssertFalse(engine.privacy.silencesMicrophone)
                        open = take
                        last = take
                    case .openWindow(let take, _, _), .extend(let take, _):
                        XCTAssertEqual(take, open)
                        XCTAssertFalse(engine.privacy.hidesContent)
                    case .commit(let take, _, let send):
                        XCTAssertEqual(take, open)
                        XCTAssertFalse(send && !engine.privacy.isOpen)
                        open = nil
                    case .cancel(let take):
                        XCTAssertEqual(take, open)
                        open = nil
                    }
                }
                XCTAssertEqual(engine.activeTake, open)
            }
        }
    }

    // MARK: - Light Touch

    private func touch(_ text: String, names: [(String, String)] = [], language: String? = "en-US") -> String {
        YapLightTouch(names: names.map { YapLightTouchName(heard: $0.0, written: $0.1) }, languageCode: language)
            .polish(text).text
    }

    func testCasualTextComesBackByteForByte() {
        let texts = [
            "", " ", "um", "um um", "yeah nah not today", "omw.  be there in 5\n\n", "lol ok\tsee u @ 7:30pm",
            "honestly? same", "she had had enough", "i think that that is fine", "very very good", "no no no",
            "uh huh", "uh oh", "uh uh", "uh, uh, not me", "The The are playing", "vitamin a a day", "he he funny",
            "what I thought of of course", "so do I I think", "got an A- and a B", "the UM building", "is it? um.",
            "the, the thing", "pre- and postwar", "no- november", "one- one two", "cafe\u{301} 👩‍👩‍👧 \r\nok",
        ]
        for text in texts {
            XCTAssertEqual(Array(touch(text).utf8), Array(text.utf8), text)
        }
    }

    func testClearStumblesGo() {
        let cases = [
            ("so um yeah i'm late", "so yeah i'm late"),
            ("i was, um, thinking", "i was, thinking"),
            ("Um, hello there", "Hello there"),
            ("in the the end", "in the end"),
            ("The the end", "The end"),
            ("the um the thing", "the thing"),
            ("the the the thing", "the thing"),
            ("I I think so", "I think so"),
            ("wh- what now", "what now"),
            ("I- I'm not sure", "I'm not sure"),
            ("first line\num second line", "first line\nsecond line"),
            ("  uh hi  ", "  hi  "),
        ]
        for (said, written) in cases { XCTAssertEqual(touch(said), written) }
        let result = YapLightTouch(languageCode: "en").polish("um so the the end")
        XCTAssertEqual(result.removedStumbles, 2)
        XCTAssertEqual(result.correctedNames, 0)
    }

    func testACapitalOnlyMovesOnToAPlainWord() {
        let technical = [
            "https://example.com/a", "example.com", "/usr/bin/env", "./run.sh", "../up", "~/notes", "usr/bin",
            "--dry-run", "-v", "foo@example.com", "foo_bar", "foo.bar", "fooBar", "`foo`", "std::move", "a->b",
            "main()", "#tag", "@name", "3pm", "x = 5", "git commit --amend", "const x",
        ]
        for text in technical {
            XCTAssertEqual(touch("Um, " + text), text)
            XCTAssertEqual(touch("Erm, erm, " + text), text)
        }
        XCTAssertEqual(touch("Um, hello there"), "Hello there")
        XCTAssertEqual(touch("Erm, erm, élan matters"), "Élan matters")
        XCTAssertEqual(touch("Um, don't go"), "Don't go")
        XCTAssertEqual(touch("Um, wh- what now"), "What now")
    }

    func testAStumbleInsideCodeOrAQuotationIsAName() {
        let texts = [
            "let um = 1", "var um", "const um = 2", "func um", "def um", "val um", "int um", "string um",
            "for um in list", "return um", "import um", "from um import x", "um = 1", "um += 1", "um == uh1",
            "um : Int", "um (x)", "um .count", "um [0]", "um ; ls", "x = um", "ls | um", "um && ls", "--name um",
            "um.count", "um()", "um;", "`um`", "`let x um y`", "```\nso um yes\n```", "f(a, um, b)", "[a, um, b]",
            "\"so um yes\"", "“so um yes”", "'so um yes'", "`the the`", "let er = 1", "let uh = um",
        ]
        for text in texts { XCTAssertEqual(touch(text), text) }
        // The same words around it, in a sentence.
        XCTAssertEqual(touch("don't um worry"), "don't worry")
        XCTAssertEqual(touch("ok (well um yes)"), "ok (well yes)")
        XCTAssertEqual(touch("run `um` and um wait"), "run `um` and wait")
        XCTAssertEqual(touch("he said \"um ok\" and um left"), "he said \"um ok\" and left")
        XCTAssertEqual(touch("um :) hi"), ":) hi")
    }

    func testANameInCodeIsNotCorrected() {
        let names = [("cloud", "Claude")]
        for text in ["cloud = 3", "let x = cloud", "--name cloud", "`run cloud now`", "f(a, cloud, b)"] {
            XCTAssertEqual(touch(text, names: names), text)
        }
    }

    func testACommandStaysAsItIsTyped() {
        let names = [("cloud", "Claude"), ("status", "Stratus")]
        XCTAssertEqual(touch("Um, git status"), "git status")
        XCTAssertEqual(touch("git add um"), "git add um")
        let commands = [
            "git status", "git add um", "git add cloud", "git commit -m um", "git checkout um cloud", "git push the the",
            "cd um", "ls um", "npm run um", "pnpm run cloud", "yarn add um", "cargo build um", "swift test um",
            "xcodebuild test", "docker run um", "kubectl get um", "ssh cloud", "curl example.com um", "grep um cloud",
            "rg um foo.txt", "sed um", "awk um", "python foo.py um", "python3 um", "node um.js cloud", "ruby um",
            "go build um", "go get example.com/x um", "make build um", "brew install um", "cat um", "cat um foo.txt",
            "rm um", "rm -rf um", "cp um uh.txt", "mv um cloud", "mkdir um", "chmod +x um", "chown um cloud", "sudo rm um",
            "echo um", "echo hello um", "env um", "export um", "tar um", "zip um", "unzip um", "pytest um", "jest um",
            "gh pr um", "git add . && git commit um", "ls | grep um", "git commit \\\n  um", "git commit -m \"ok. cloud um\"",
        ]
        for text in commands {
            XCTAssertEqual(touch(text, names: names), text)
            XCTAssertEqual(touch("Um, " + text, names: names), text)
        }
        for text in ["run git add um", "ok then git add um", "first, git add um", "$ git add um", "\"git add cloud\"", "Git add um"] {
            XCTAssertEqual(touch(text, names: names), text)
        }
        XCTAssertEqual(touch("Um, ls"), "ls")
    }

    func testASentenceThatNamesAProgramIsStillASentence() {
        let names = [("cloud", "Claude"), ("git hub", "GitHub"), ("swift ui", "SwiftUI")]
        let cases = [
            ("Um, go home", "Go home"), ("Um, go test it um now", "Go test it now"), ("Um, make sure it works", "Make sure it works"),
            ("Um, cat is asleep", "Cat is asleep"), ("Um, swift action is needed", "Swift action is needed"),
            ("make um dinner", "make dinner"), ("git is um slow", "git is slow"), ("git um keeps failing", "git keeps failing"),
            ("the git um history", "the git history"), ("docker won't um start", "docker won't start"),
            ("git push. um ask cloud", "git push. ask Claude"), ("git push\num ask cloud", "git push\nask Claude"),
            ("he said \"git add um\" and um left", "he said \"git add um\" and left"),
            ("Um, git hub is um down", "GitHub is down"), ("swift ui um rocks", "SwiftUI rocks"),
            ("in that case um yes", "in that case yes"), ("let me um think", "let me think"), ("let cloud do it", "let Claude do it"),
        ]
        for (said, written) in cases { XCTAssertEqual(touch(said, names: names), written) }
    }

    func testADeclaredNameStaysAsItIsTyped() {
        let names = [("cloud", "Claude"), ("string", "Sting")]
        let statements = [
            "let cloud: String = value", "var cloud: String", "const cloud: string = um", "func cloud(um: Int)", "func cloud",
            "case cloud: return um", "case cloud, um:", "param cloud: um", "def cloud(um):", "val cloud: String = um",
            "let cloud = um", "let cloud : String = um", "let cloud, um", "let cloud)", "var um, cloud", "let (um, cloud) = pair",
            "cloud: String = um", "from cloud import um", "let um: Int = 1", "if let cloud = um", "guard let cloud: String = um",
        ]
        for text in statements {
            XCTAssertEqual(touch(text, names: names), text)
            XCTAssertEqual(touch("Um, " + text, names: names).lowercased(), text.lowercased())
        }
        XCTAssertEqual(touch("Um, let cloud: String = value", names: names), "let cloud: String = value")
        XCTAssertEqual(touch("Um, if let cloud = um", names: names), "if let cloud = um")
    }

    func testStumblesAreOnlyRemovedInEnglish() {
        for language in ["de", "pt-BR", "", nil] {
            XCTAssertEqual(touch("wir treffen uns um 5", language: language), "wir treffen uns um 5")
        }
        XCTAssertEqual(touch("um cloud code", names: [("cloud code", "Claude Code")], language: "de"), "um Claude Code")
    }

    func testMisheardNamesAreCorrectedAndCasingIsNot() {
        let names = [("cloud code", "Claude Code"), ("cloud", "Claude"), ("mayank", "Mayank"), ("shavon", "Siobhán")]
        XCTAssertEqual(touch("ask cloud code, or cloud's team", names: names), "ask Claude Code, or Claude's team")
        XCTAssertEqual(touch("(cloud) \"shavon!\"", names: names), "(Claude) \"Siobhán!\"")
        XCTAssertEqual(touch("mayank said ok", names: names), "mayank said ok")
        // Not a name in a sentence, not the same word, and not said together.
        for text in ["#cloud", "--cloud", "/cloud/run", "a@cloud.com", "clouds", "`cloud`"] {
            XCTAssertEqual(touch(text, names: names), text)
        }
        XCTAssertEqual(touch("cloud, code", names: [("cloud code", "Claude Code")]), "cloud, code")
        XCTAssertEqual(touch("cloud\ncode", names: [("cloud code", "Claude Code")]), "cloud\ncode")
    }

    func testANameNeverTouchesANegationOrANumber() {
        let names = [
            ("not", "Knott"), ("nora", "No Ra"), ("won", "one"), ("gpt for", "GPT 4"), ("two", "Tu"),
            ("don't", "Dawn"), ("bad", "Line\nBreak"), ("", "Empty"), ("empty", ""),
        ]
        let text = "not nora won gpt for two don't bad empty"
        XCTAssertEqual(touch(text, names: names), text)
        // Heard one way and written two: neither, whatever the order.
        XCTAssertEqual(touch("ask jon", names: [("jon", "Joan"), ("jon", "John"), ("jon", "Joan")]), "ask jon")
    }

    func testKeepsMeaningSeesPolarityNumbersAndSigns() {
        func keeps(_ a: String, _ b: String) -> Bool { YapLightTouch.keepsMeaning(original: a, edited: b) }
        XCTAssertTrue(keeps("um i can't do 5", "I can't do 5."))
        XCTAssertFalse(keeps("i can't do 5", "i can do 5"))
        XCTAssertFalse(keeps("i can’t", "i can"))
        XCTAssertFalse(keeps("it is fine", "it is not fine"))
        XCTAssertFalse(keeps("from 5 to 7", "from 7 to 5"))
        XCTAssertFalse(keeps("it's -5", "it's 5"))
        XCTAssertFalse(keeps("5% off", "5 off"))
        XCTAssertFalse(keeps("twenty-five", "twenty five hundred"))
    }

    func testLightTouchReadsALongTextOnce() {
        let names = YapLightTouch(names: [YapLightTouchName(heard: "cloud code", written: "Claude Code")], languageCode: "en")
        func seconds(_ count: Int) -> Double {
            let text = String(repeating: "um the the cloud code wh- what not 5 ", count: count)
            // This thread's own work, which a busy machine does not stretch.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            XCTAssertEqual(names.polish(text).correctedNames, count)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        }
        _ = seconds(100)
        let small = (0..<3).map { _ in seconds(500) }.min() ?? 0
        let large = (0..<3).map { _ in seconds(4_000) }.min() ?? 0
        // Eight times the text. Reading it over and over would take sixty-four times as long.
        XCTAssertLessThan(large, max(small, 0.001) * 32)
        XCTAssertEqual(touch(String(repeating: "a", count: 200_000)).utf8.count, 200_000)
    }

    func testPrivateTypesNeverPrintWhatTheyHold() {
        let name = YapLightTouchName(heard: "sekrit", written: "Sekrit Person")
        let light = YapLightTouch(names: [name], languageCode: "en")
        var volume = YapMatchMyVolume(privacy: .open)
        volume.observe(decibels: -43.21, as: .voice, at: 1)
        let values: [Any] = [name, light, light.polish("um sekrit"), volume, [name], Optional(volume) as Any]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.lowercased().contains("sekrit"), text)
                XCTAssertFalse(text.contains("43.2"), text)
            }
        }
    }

    // MARK: - Match My Volume

    private func answer(voice: Double? = nil, room: Double? = nil, privacy: YapFablePrivacy = .open) -> YapMatchedVolume {
        var volume = YapMatchMyVolume(privacy: privacy)
        if let voice { volume.observe(decibels: voice, as: .voice, at: 10) }
        if let room { volume.observe(decibels: room, as: .room, at: 10) }
        return volume.volume(isSilenced: false, at: 11)
    }

    func testAWhisperIsAnsweredSoftlyAndALoudPlaceAudibly() {
        let usual = answer()
        let whisper = answer(voice: -55, room: -65)
        XCTAssertLessThan(whisper.sounds, 0.06)
        XCTAssertGreaterThan(whisper.sounds, 0)
        XCTAssertGreaterThan(whisper.spokenBrief, whisper.sounds)
        XCTAssertLessThan(whisper.spokenBrief, usual.spokenBrief)
        XCTAssertEqual(answer(voice: -10).sounds, 1, accuracy: 1e-9)
        // Whispering where it is loud.
        XCTAssertEqual(answer(voice: -55, room: -20).sounds, 1, accuracy: 1e-9)
        XCTAssertEqual(answer(voice: -30).sounds, usual.sounds, accuracy: 1e-9)
    }

    func testLouderIsNeverAnsweredMoreSoftly() {
        for room in stride(from: -90.0, through: 0, by: 15) {
            var last = 0.0
            for voice in stride(from: -70.0, through: 6, by: 0.5) {
                let gain = answer(voice: voice, room: room)
                XCTAssertGreaterThanOrEqual(gain.sounds, last)
                XCTAssertTrue((0...1).contains(gain.sounds) && (0...1).contains(gain.spokenBrief))
                last = gain.sounds
            }
        }
    }

    func testBrokenReadingsAreRefusedAndSilenceIsNot() {
        var volume = YapMatchMyVolume(privacy: .open)
        for reading in [YapVolumeReading.voice, .room] {
            for rms in [Double.nan, .infinity, -.infinity, -0.1] {
                XCTAssertFalse(volume.observe(rms: rms, as: reading, at: 1))
            }
            for decibels in [Double.nan, .infinity] {
                XCTAssertFalse(volume.observe(decibels: decibels, as: reading, at: 1))
            }
            for time in badTimes { XCTAssertFalse(volume.observe(decibels: -20, as: reading, at: time)) }
        }
        XCTAssertFalse(volume.observe(rms: 0, as: .voice, at: 1))
        XCTAssertFalse(volume.hasReading)
        XCTAssertTrue(volume.observe(rms: 0, as: .room, at: 1))
        XCTAssertTrue(volume.observe(decibels: -.infinity, as: .room, at: 2))
        XCTAssertTrue(volume.observe(rms: .greatestFiniteMagnitude, as: .voice, at: 1))
        XCTAssertTrue(volume.observe(rms: .leastNonzeroMagnitude, as: .room, at: 3))
        for time in badTimes + [1, 5] {
            let gain = volume.volume(isSilenced: false, at: time)
            XCTAssertTrue(gain.sounds.isFinite && gain.sounds > 0 && gain.sounds <= 1)
            XCTAssertTrue(gain.spokenBrief.isFinite && gain.spokenBrief <= 1)
        }
    }

    func testSilentIsSilentHoweverLoudItIs() {
        var volume = YapMatchMyVolume(privacy: .open)
        volume.observe(decibels: 0, as: .voice, at: 1)
        volume.observe(decibels: 0, as: .room, at: 1)
        XCTAssertEqual(volume.volume(isSilenced: true, at: 1), .silent)
    }

    func testAReadingFadesAndOneSyllableChangesLittle() {
        var volume = YapMatchMyVolume(privacy: .open)
        volume.observe(decibels: -55, as: .voice, at: 10)
        let whisper = volume.volume(isSilenced: false, at: 10)
        volume.observe(decibels: -10, as: .voice, at: 10.05)
        XCTAssertLessThan(volume.volume(isSilenced: false, at: 10.05).sounds, whisper.sounds * 2)
        // The clock does not run back, and a reading from the past changes nothing.
        XCTAssertFalse(volume.observe(decibels: -10, as: .voice, at: 9))
        XCTAssertEqual(volume.volume(isSilenced: false, at: 100), answer())
    }

    func testNoLevelIsKeptUnderALockOrMute() {
        for privacy in closed {
            var volume = YapMatchMyVolume(privacy: .open)
            volume.observe(decibels: -55, as: .voice, at: 10)
            volume.setPrivacy(privacy)
            XCTAssertFalse(volume.hasReading)
            XCTAssertFalse(volume.observe(decibels: -55, as: .voice, at: 11))
            XCTAssertFalse(volume.observe(rms: 0.5, as: .room, at: 11))
            XCTAssertEqual(volume.volume(isSilenced: false, at: 11).sounds, answer().sounds)
            XCTAssertEqual(volume.volume(isSilenced: false, at: 11).spokenBrief == 0, privacy.hidesContent)
            // Opening up again brings nothing back.
            volume.setPrivacy(.open)
            XCTAssertFalse(volume.hasReading)
        }
        XCTAssertFalse((YapMatchMyVolume(privacy: .open) as Any) is Encodable)
        XCTAssertFalse((YapMatchedVolume.silent as Any) is Encodable)
    }

    // MARK: - The Literal Key

    private func flags(_ policy: YapLiteralTakePolicy) -> [Bool] {
        [
            policy.formatsText, policy.capitalizes, policy.insertsPunctuation, policy.expandsEmoji,
            policy.rewritesRelativeDates, policy.appliesVocabularyAndSnippets, policy.mayLearnVocabulary,
            policy.mayKeepHistorySnippet,
        ]
    }

    func testATapMakesExactlyOneTakeLiteral() {
        var key = YapLiteralKey()
        XCTAssertFalse(key.isActive)
        key.toggleOnce()
        XCTAssertTrue(key.isActive)
        key.beginTake(1)
        XCTAssertTrue(key.isActive)
        XCTAssertFalse(key.isArmed)
        let policy = key.endTake(1, privacy: .open)
        XCTAssertFalse(key.isActive)
        XCTAssertEqual(flags(policy), Array(repeating: false, count: 8))

        key.beginTake(2)
        XCTAssertEqual(flags(key.endTake(2, privacy: .open)), Array(repeating: true, count: 8))
        key.toggleOnce()
        key.toggleOnce()
        XCTAssertFalse(key.isActive)
    }

    func testALiteralTakeIsWrittenByteForByteAndNeverFormatted() {
        let said = "  git push --force-with-lease tomorrow :smile: cafe\u{301}\r\n"
        let written = YapLiteralTakePolicy.literal.text(recognized: said) { _ in
            XCTFail("A literal take was formatted")
            return ""
        }
        XCTAssertEqual(Array(written.utf8), Array(said.utf8))

        var key = YapLiteralKey()
        key.beginTake(1)
        XCTAssertEqual(key.endTake(1, privacy: .open).text(recognized: "a") { $0.uppercased() }, "A")
    }

    func testHoldingTheKeyCoversTheWholeTakeAndEndsWithIt() {
        var key = YapLiteralKey()
        key.beginTake(1)
        key.keyDown()
        key.keyUp()
        XCTAssertTrue(key.isActive)
        XCTAssertTrue(key.endTake(1, privacy: .open).isLiteral)
        XCTAssertFalse(key.isActive)

        key.keyDown()
        for take in 2...3 {
            key.beginTake(take)
            XCTAssertTrue(key.endTake(take, privacy: .open).isLiteral)
        }
        key.keyUp()
        key.beginTake(4)
        XCTAssertFalse(key.endTake(4, privacy: .open).isLiteral)
    }

    func testATakeItCannotVouchForIsLiteral() {
        var key = YapLiteralKey()
        XCTAssertEqual(key.endTake(9, privacy: .open), .literal)
        key.toggleOnce()
        key.beginTake(1)
        key.beginTake(1)
        XCTAssertTrue(key.endTake(1, privacy: .open).isLiteral)
        XCTAssertTrue(key.endTake(1, privacy: .open).isLiteral)
        key.beginTake(2)
        key.beginTake(3)
        XCTAssertTrue(key.endTake(2, privacy: .open).isLiteral)
        XCTAssertFalse(key.endTake(3, privacy: .open).isLiteral)
    }

    func testResetLetsGoOfTheKeyButNotOfTheTake() {
        var key = YapLiteralKey()
        key.keyDown()
        key.beginTake(1)
        key.reset()
        XCTAssertTrue(key.endTake(1, privacy: .open).isLiteral)
        key.beginTake(2)
        XCTAssertFalse(key.endTake(2, privacy: .open).isLiteral)
    }

    func testNothingIsLearnedOrKeptUnderALockOrMute() {
        for privacy in closed {
            var key = YapLiteralKey()
            key.beginTake(1)
            let policy = key.endTake(1, privacy: privacy)
            XCTAssertTrue(policy.formatsText)
            XCTAssertFalse(policy.mayLearnVocabulary)
            XCTAssertFalse(policy.mayKeepHistorySnippet)
        }
    }

    // MARK: - Step Out

    private func session(_ privacy: YapFablePrivacy = .open) -> YapStepOut {
        var session = YapStepOut(privacy: privacy)
        session.beginSession()
        return session
    }

    func testNothingIsTheUsersWhileTheyAreOut() {
        var step = session()
        XCTAssertEqual(step.stepOut(.phoneCall, at: 100), YapStepOutMarker(kind: .steppedOut, at: 100, reason: .phoneCall))
        XCTAssertEqual(step.presence, .out(since: 100))
        XCTAssertNil(step.stepOut(.breakTime, at: 120))
        XCTAssertFalse(step.mayAttributeToUser(from: 130, to: 131))
        XCTAssertEqual(
            step.stepBack(at: 160), YapStepOutMarker(kind: .returned(awayFor: 60), at: 160, reason: .phoneCall))
        XCTAssertNil(step.stepBack(at: 170))
        XCTAssertEqual(step.presence, .present)
        XCTAssertEqual(step.timeline.map(\.at), [100, 160])

        XCTAssertTrue(step.mayAttributeToUser(from: 90, to: 100))
        XCTAssertFalse(step.mayAttributeToUser(from: 90, to: 100.5))
        XCTAssertFalse(step.mayAttributeToUser(from: 90, to: 200))
        XCTAssertFalse(step.mayAttributeToUser(from: 110, to: 110))
        XCTAssertFalse(step.mayAttributeToUser(from: 159, to: 161))
        XCTAssertTrue(step.mayAttributeToUser(from: 160, to: 170))
    }

    func testManyStepsOutAreAllRemembered() {
        var step = session()
        for index in 0..<200 {
            step.stepOut(at: Double(index) * 10 + 5)
            step.stepBack(at: Double(index) * 10 + 8)
        }
        for index in 0..<200 {
            let start = Double(index) * 10
            XCTAssertTrue(step.mayAttributeToUser(from: start, to: start + 5))
            XCTAssertFalse(step.mayAttributeToUser(from: start + 6, to: start + 7))
            XCTAssertTrue(step.mayAttributeToUser(from: start + 8, to: start + 10))
        }
    }

    func testTenThousandCyclesStayBoundedAndForgetNothingThatWasWithheld() {
        let cycles = 10_000
        var step = session()
        for index in 0..<cycles {
            let start = Double(index) * 10
            step.stepOut(.phoneCall, at: start + 1)
            step.stepBack(at: start + 3)
            step.setPrivacy(closed[index % closed.count], at: start + 5)
            step.setPrivacy(.open, at: start + 7)
            XCTAssertLessThanOrEqual(step.storedSpans, 2 * YapStepOut.maxSpans)
            XCTAssertLessThanOrEqual(step.timeline.count, YapStepOut.maxMarkers)
        }
        for index in 0..<cycles {
            let start = Double(index) * 10
            XCTAssertFalse(step.mayAttributeToUser(from: start + 1.5, to: start + 2))
            XCTAssertFalse(step.mayAttributeToUser(from: start + 5.5, to: start + 6))
        }
        // What was forgotten is withheld altogether. What is remembered is still exact.
        XCTAssertFalse(step.mayAttributeToUser(from: 0, to: 0.5))
        XCTAssertFalse(step.mayAttributeToUser(from: 8, to: 9))
        let last = Double(cycles - 1) * 10
        XCTAssertTrue(step.mayAttributeToUser(from: last + 3, to: last + 5))
        XCTAssertTrue(step.mayAttributeToUser(from: last + 8, to: last + 9))
        XCTAssertEqual(step.timeline.first?.kind, .steppedOut)
        XCTAssertEqual(step.timeline.last?.kind, .returned(awayFor: 2))
    }

    func testStretchesThatTouchAreOne() {
        var step = session()
        for index in 0..<1_000 {
            step.setPrivacy(muted, at: Double(index))
            step.setPrivacy(.open, at: Double(index + 1))
        }
        XCTAssertEqual(step.storedSpans, 1)
        XCTAssertFalse(step.mayAttributeToUser(from: 0, to: 1))
        XCTAssertTrue(step.mayAttributeToUser(from: 1_000, to: 1_001))
    }

    func testALiftFromBeforeTheLockLiftsNothing() {
        for privacy in closed {
            var step = session()
            step.setPrivacy(privacy, at: 20)
            step.setPrivacy(.open, at: 10)
            XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
            // Nor does it once something newer has moved the clock on.
            step.stepOut(at: 30)
            step.stepBack(at: 40)
            step.setPrivacy(.open, at: 19)
            XCTAssertFalse(step.mayAttributeToUser(from: 41, to: 42))
            step.setPrivacy(.open, at: 50)
            XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
            XCTAssertTrue(step.mayAttributeToUser(from: 51, to: 52))
        }
        // An old mute does not take a newer lock's place.
        var step = session()
        step.setPrivacy(locked, at: 20)
        step.stepOut(at: 25)
        step.setPrivacy(muted, at: 10)
        XCTAssertTrue(step.timeline.isEmpty)
    }

    func testALockHeardOfLateCountsFromWhenItHappened() {
        for privacy in closed {
            var step = session()
            step.setPrivacy(muted, at: 40)
            step.setPrivacy(.open, at: 50)
            step.setPrivacy(privacy, at: 10)
            step.setPrivacy(.open, at: 45)
            XCTAssertFalse(step.mayAttributeToUser(from: 60, to: 61))
            step.setPrivacy(.open, at: 70)
            XCTAssertTrue(step.mayAttributeToUser(from: 5, to: 10))
            XCTAssertFalse(step.mayAttributeToUser(from: 15, to: 16))
            XCTAssertFalse(step.mayAttributeToUser(from: 60, to: 61))
            XCTAssertTrue(step.mayAttributeToUser(from: 70, to: 71))

            var ended = session()
            ended.endSession(at: 100)
            ended.setPrivacy(privacy, at: 60)
            ended.setPrivacy(.open, at: 110)
            XCTAssertTrue(ended.mayAttributeToUser(from: 50, to: 60))
            XCTAssertFalse(ended.mayAttributeToUser(from: 70, to: 71))
        }
    }

    func testOldNewsNeverBringsTheUserBack() {
        var step = session()
        step.stepOut(at: 10)
        step.stepBack(at: 20)
        step.stepOut(at: 15)
        XCTAssertNil(step.stepBack(at: 12))
        XCTAssertNil(step.stepBack(at: 19))
        XCTAssertEqual(step.presence, .out(since: 10))
        XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
        XCTAssertNotNil(step.stepBack(at: 30))
        XCTAssertEqual(step.presence, .present)
        XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
        XCTAssertTrue(step.mayAttributeToUser(from: 31, to: 32))

        // Said twice: the later one is the newest, and the earlier one is when they left.
        var twice = session()
        twice.stepOut(at: 30)
        XCTAssertNil(twice.stepOut(at: 50))
        XCTAssertNil(twice.stepBack(at: 40))
        XCTAssertNil(twice.stepOut(at: 25))
        XCTAssertNil(twice.stepBack(at: 49))
        XCTAssertEqual(twice.presence, .out(since: 25))
        XCTAssertNotNil(twice.stepBack(at: 50))
        XCTAssertFalse(twice.mayAttributeToUser(from: 26, to: 27))
        XCTAssertEqual(twice.timeline.count, 2)
    }

    func testAnOldLiftAfterAnOldLockLiftsNothing() {
        for privacy in closed {
            var step = session()
            step.setPrivacy(privacy, at: 10)
            step.setPrivacy(.open, at: 20)
            step.setPrivacy(privacy, at: 15)
            step.setPrivacy(.open, at: 12)
            XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
            step.setPrivacy(.open, at: 19)
            XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
            step.setPrivacy(.open, at: 30)
            XCTAssertFalse(step.mayAttributeToUser(from: 21, to: 22))
            XCTAssertTrue(step.mayAttributeToUser(from: 31, to: 32))
        }
    }

    func testAReturnFromBeforeTheyLeftDoesNotBringThemBack() {
        var step = session()
        step.stepOut(at: 30)
        XCTAssertNil(step.stepBack(at: 25))
        XCTAssertEqual(step.presence, .out(since: 30))
    }

    func testTheSessionEndsTheStepOut() {
        var step = session()
        step.stepOut(.breakTime, at: 50)
        step.endSession(at: 80)
        XCTAssertEqual(step.timeline.last, YapStepOutMarker(kind: .endedWhileOut(awayFor: 30), at: 80, reason: .breakTime))
        XCTAssertEqual(step.presence, .noSession)
        XCTAssertNil(step.stepBack(at: 90))
        XCTAssertNil(step.stepOut(at: 90))
        // Speakers are told apart afterwards.
        XCTAssertTrue(step.mayAttributeToUser(from: 10, to: 40))
        XCTAssertFalse(step.mayAttributeToUser(from: 60, to: 70))
        XCTAssertFalse(step.mayAttributeToUser(from: 85, to: 86))
        step.beginSession()
        XCTAssertTrue(step.timeline.isEmpty)
        XCTAssertTrue(step.mayAttributeToUser(from: 60, to: 70))
    }

    func testALockWithholdsAttributionForGood() {
        for privacy in closed {
            var step = session()
            step.setPrivacy(privacy, at: 100)
            XCTAssertFalse(step.mayAttributeToUser(from: 10, to: 20))
            step.setPrivacy(.open, at: 200)
            XCTAssertTrue(step.mayAttributeToUser(from: 10, to: 20))
            XCTAssertFalse(step.mayAttributeToUser(from: 150, to: 151))
            XCTAssertTrue(step.mayAttributeToUser(from: 200, to: 210))

            var from = session(privacy)
            from.setPrivacy(.open, at: 30)
            XCTAssertFalse(from.mayAttributeToUser(from: 0, to: 5))
        }
    }

    func testComingBackDoesNotLiftALockNorTheOtherWayAround() {
        var step = session()
        step.stepOut(.phoneCall, at: 10)
        step.setPrivacy(locked, at: 20)
        XCTAssertTrue(step.timeline.isEmpty)
        XCTAssertEqual(step.stepBack(at: 30), YapStepOutMarker(kind: .returned(awayFor: 20), at: 30, reason: nil))
        XCTAssertFalse(step.mayAttributeToUser(from: 31, to: 32))
        XCTAssertNil(step.stepOut(.breakTime, at: 40)?.reason)
        step.setPrivacy(.open, at: 50)
        XCTAssertEqual(step.presence, .out(since: 40))
        XCTAssertFalse(step.mayAttributeToUser(from: 51, to: 52))
        step.stepBack(at: 60)
        XCTAssertTrue(step.mayAttributeToUser(from: 61, to: 62))
        XCTAssertEqual(step.timeline.count, 4)
    }

    func testStepOutWithBrokenTimesStaysOnTheSafeSide() {
        for bad in badTimes {
            var step = session()
            XCTAssertFalse(step.mayAttributeToUser(from: bad, to: 5))
            XCTAssertFalse(step.mayAttributeToUser(from: 5, to: bad))
            XCTAssertFalse(step.mayAttributeToUser(from: 5, to: 4))
            step.stepOut(at: 10)
            step.stepBack(at: 20)
            XCTAssertEqual(step.stepOut(at: bad)?.at, 20)
            XCTAssertNil(step.stepBack(at: bad))
            XCTAssertEqual(step.presence, .out(since: 20))
            step.stepBack(at: 30)
            step.setPrivacy(muted, at: 40)
            step.setPrivacy(.open, at: bad)
            XCTAssertFalse(step.mayAttributeToUser(from: 45, to: 46))
            step.setPrivacy(.open, at: 50)
            XCTAssertTrue(step.mayAttributeToUser(from: 51, to: 52))
            step.endSession(at: bad)
            XCTAssertEqual(step.presence, .noSession)
        }
    }

    func testWithoutASessionThereIsNothingToStepOutOf() {
        var step = YapStepOut(privacy: .open)
        XCTAssertNil(step.stepOut(at: 1))
        XCTAssertEqual(step.presence, .noSession)
        XCTAssertFalse(step.mayAttributeToUser(from: 0, to: 1))
    }

    // MARK: - One Light On

    func testPrivacyWinsOverEveryCombination() {
        let activities: [YapLightActivity] = [.off, .paused, .recording]
        for code in 0..<81 {
            let states = [code % 3, code / 3 % 3, code / 9 % 3, code / 27].map { activities[$0] }
            func light(_ privacy: YapFablePrivacy) -> YapOneLight { .decide(privacy: privacy) { states[$0.rawValue] } }
            let here = YapLightSource.allCases.filter { $0 != .pairedMac && states[$0.rawValue] == .recording }

            XCTAssertEqual(light(muted).state, .privacyMuted)
            XCTAssertEqual(light(muted).mustStop, here)
            for privacy in [locked, vaulted, .unknown] { XCTAssertEqual(light(privacy).state, .privacyLocked) }
            XCTAssertEqual(light(.unknown).mustStop, here)
            XCTAssertEqual(light(locked).mustStop, [])
            for privacy in closed + [.open] { XCTAssertEqual(light(privacy).isMicrophoneInUse, !here.isEmpty) }

            let expected: YapOneLight.State
            if let first = states.firstIndex(of: .recording) {
                expected = .recording(YapLightSource.allCases[first])
            } else if let first = states.firstIndex(of: .paused) {
                expected = .paused(YapLightSource.allCases[first])
            } else {
                expected = .off
            }
            XCTAssertEqual(light(.open).state, expected)
        }
        let everything = YapFablePrivacy(privacyLocked: true, privacyMuted: true, vaultLocked: true)
        XCTAssertEqual(YapOneLight.decide(privacy: everything) { _ in .recording }.state, .privacyMuted)
    }

    func testUnderAnyLockTheLabelSaysPrivateAndNothingElse() {
        let answers: [Bool?] = [nil, true, false]
        for lock in answers {
            for mute in answers {
                for vault in answers where lock != false || vault != false {
                    let privacy = YapFablePrivacy(privacyLocked: lock, privacyMuted: mute, vaultLocked: vault)
                    for source in YapLightSource.allCases {
                        for activity in [YapLightActivity.off, .paused, .recording] {
                            let light = YapOneLight.decide(privacy: privacy) { $0 == source ? activity : .off }
                            XCTAssertEqual(light.label, "Private")
                            XCTAssertEqual(light.isMicrophoneInUse, activity == .recording && source != .pairedMac)
                        }
                    }
                }
            }
        }
    }

    func testTheLightChangesOnlyWhenThereIsSomethingToShow() {
        var arbiter = YapOneLightArbiter()
        XCTAssertEqual(arbiter.light.state, .privacyLocked)
        XCTAssertEqual(arbiter.setPrivacy(.open)?.state, .off)
        XCTAssertEqual(arbiter.report(.recording, from: .ambient)?.state, .recording(.ambient))
        XCTAssertNil(arbiter.report(.recording, from: .ambient))
        XCTAssertNil(arbiter.report(.recording, from: .pairedMac))
        XCTAssertEqual(arbiter.report(.recording, from: .dictation)?.state, .recording(.dictation))
        XCTAssertEqual(arbiter.setPrivacy(muted)?.mustStop, [.dictation, .ambient])
        XCTAssertEqual(arbiter.light.label, "Muted, stopping the microphone")
        XCTAssertEqual(arbiter.report(.off, from: .dictation)?.mustStop, [.ambient])
        XCTAssertEqual(arbiter.report(.paused, from: .ambient)?.label, "Microphone muted")
        XCTAssertEqual(arbiter.setPrivacy(.open)?.state, .recording(.pairedMac))
        XCTAssertEqual(arbiter.report(.off, from: .pairedMac)?.state, .paused(.ambient))
        XCTAssertEqual(arbiter.setPrivacy(locked)?.label, "Private")
    }

    func testEveryStateHasItsOwnLabel() {
        var labels = Set<String>()
        for source in YapLightSource.allCases {
            for activity in [YapLightActivity.recording, .paused] {
                labels.insert(YapOneLight.decide(privacy: .open) { $0 == source ? activity : .off }.label)
            }
        }
        for privacy in [.open, muted, locked] { labels.insert(YapOneLight.decide(privacy: privacy) { _ in .off }.label) }
        XCTAssertEqual(labels.count, 11)
    }
}
