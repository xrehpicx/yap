import Darwin
import XCTest

@testable import yap_helper

final class ShadowReplayBenchTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // The temporary folder is behind a link (`/var`), and the bench follows none.
        let real = try XCTUnwrap(realpath(made.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        @discardableResult func next() -> Int { lock.withLock { count += 1; return count } }
    }

    /// A clock that only moves when a transform says so.
    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: UInt64 = 1_000
        var read: UInt64 { lock.withLock { now } }
        func advance(ms: Double) { lock.withLock { now += UInt64(ms * 1_000_000) } }
    }

    private func bench(_ options: ShadowReplayOptions = ShadowReplayOptions()) -> ShadowReplayBench {
        ShadowReplayBench(options: options) { .unlocked }
    }

    private func quick() -> ShadowReplayOptions {
        var options = ShadowReplayOptions()
        options.runsPerCase = 1
        options.warmsUp = false
        return options
    }

    @discardableResult
    private func write(_ text: String, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func item(_ text: String, reference: String? = nil, secrets: [String] = []) -> ShadowReplayCase {
        ShadowReplayCase(input: ShadowReplayInput(text: text), reference: reference, secrets: secrets)
    }

    private func report(
        _ outcome: ShadowReplayOutcome, file: StaticString = #filePath, line: UInt = #line
    ) throws -> ShadowReplayReport {
        guard case .completed(let report) = outcome else {
            XCTFail("expected a report, got \(outcome)", file: file, line: line)
            throw ShadowReplayError.unreadable
        }
        return report
    }

    /// The candidate's report when it answers `output` to `input`, beside an untouched baseline.
    private func compare(
        _ input: String, _ output: String, reference: String? = nil, secrets: [String] = [],
        baseline: String? = nil
    ) async throws -> ShadowReplayReport {
        try report(await bench(quick()).run(
            cases: [item(input, reference: reference, secrets: secrets)],
            baseline: .text { _ in baseline ?? input }, candidate: .text { _ in output }))
    }

    private let same = ShadowReplayTransform.text { $0 }

    // MARK: Privacy

    func testNothingIsReadOrReplayedUnlessEveryLockIsKnownToBeOff() async throws {
        try write(#"{"cases":[{"input":"hello there"}]}"#, "a.fixture.json")
        typealias Lock = ShadowReplayPrivacyState.Lock
        // Mute, vault, Privacy Lock.
        let expected: [(Lock, Lock, Lock, ShadowReplayBlockReason)] = [
            (.on, .off, .off, .privacyMuted), (.off, .on, .off, .vaultLocked), (.off, .off, .on, .privacyLocked),
            (.unknown, .off, .off, .privacyUnknown), (.off, .unknown, .off, .privacyUnknown),
            (.off, .off, .unknown, .privacyUnknown), (.unknown, .unknown, .unknown, .privacyUnknown),
            (.on, .on, .on, .privacyMuted), (.unknown, .on, .on, .privacyLocked), (.unknown, .on, .unknown, .vaultLocked),
            (.on, .unknown, .unknown, .privacyMuted), (.unknown, .unknown, .on, .privacyLocked),
        ]
        XCTAssertNil(ShadowReplayPrivacyState.unlocked.blockReason)
        // Whoever forgets the Privacy Lock has not said that it is off.
        XCTAssertEqual(ShadowReplayPrivacyState(privacyMute: .off, vault: .off).blockReason, .privacyUnknown)
        for (mute, vault, lock, reason) in expected {
            let calls = Counter()
            let spy = ShadowReplayTransform.text { calls.next(); return $0 }
            let bench = ShadowReplayBench { ShadowReplayPrivacyState(privacyMute: mute, vault: vault, privacyLock: lock) }
            let fromFolder = await bench.run(folder: root, baseline: spy, candidate: spy)
            let fromCases = await bench.run(cases: [item("hello")], baseline: spy, candidate: spy)
            // Blocked before the path is even looked at.
            let missing = await bench.run(
                folder: root.appendingPathComponent("missing"), baseline: spy, candidate: spy)
            XCTAssertEqual(fromFolder, .blocked(reason))
            XCTAssertEqual(fromCases, .blocked(reason))
            XCTAssertEqual(missing, .blocked(reason))
            XCTAssertEqual(calls.value, 0)
        }
    }

    func testALockTurnedOnHalfwayThrowsTheRunAway() async throws {
        let applied = Counter()
        let spy = ShadowReplayTransform.text { applied.next(); return $0 }
        var options = quick()
        options.runsPerCase = 2
        let bench = ShadowReplayBench(options: options) {
            applied.value < 3 ? .unlocked : ShadowReplayPrivacyState(privacyMute: .on, vault: .off)
        }
        let outcome = await bench.run(cases: [item("one"), item("two")], baseline: spy, candidate: spy)
        XCTAssertEqual(outcome, .blocked(.privacyMuted))
        XCTAssertEqual(applied.value, 3)

        // Turned on during the very last step: there is still no report.
        let last = Counter()
        let late = ShadowReplayBench(options: quick()) { last.value < 2 ? .unlocked : .unknown }
        let end = await late.run(
            cases: [item("one")], baseline: .text { last.next(); return $0 }, candidate: .text { last.next(); return $0 })
        XCTAssertEqual(end, .blocked(.privacyUnknown))
    }

    func testAskedAgainBeforeEveryFile() async throws {
        try write(#"{"cases":[{"input":"a"}]}"#, "a.fixture.json")
        try write(#"{"cases":[{"input":"b"}]}"#, "b.fixture.json")
        let asked = Counter()
        // Once to begin, once to load, once per file.
        let bench = ShadowReplayBench { asked.next() < 4 ? .unlocked : .unknown }
        let outcome = await bench.run(folder: root, baseline: same, candidate: same)
        XCTAssertEqual(outcome, .blocked(.privacyUnknown))
        XCTAssertEqual(asked.value, 4)
    }

    func testLiveLocksAreUnknownWheneverTheFilesDoNotSay() throws {
        typealias Phase = AmbientRecordingController.Phase
        func status(_ phase: String?, enabled: Bool = true) throws -> Data {
            var state = DaemonState()
            state.ambientEnabled = enabled
            state.ambientPhase = phase
            return try JSONEncoder().encode(state)
        }
        let open = Data(#"{"ambientEncryptWithSecureEnclave": false}"#.utf8)
        func mute(_ data: Data?, alive: Bool = true) -> ShadowReplayPrivacyState.Lock {
            ShadowReplayLivePrivacy.state(config: open, status: data) { _ in alive }.privacyMute
        }
        for phase in [Phase.idleListening, .capturingEpisode(sessionId: "x"), .pausedForManualMeeting, .pausedClamshell] {
            XCTAssertEqual(mute(try status(phase.label)), .off)
            XCTAssertEqual(mute(try status(phase.label), alive: false), .unknown)
            XCTAssertEqual(mute(try status(phase.label, enabled: false)), .unknown)
        }
        XCTAssertEqual(mute(try status(Phase.privacyMuted(until: nil).label)), .on)
        XCTAssertEqual(mute(try status(Phase.privacyMuted(until: Date()).label)), .on)
        for phase in [Phase.sleeping, .off, .finalizing(remainingSlices: 2)] {
            XCTAssertEqual(mute(try status(phase.label)), .unknown)
        }
        XCTAssertEqual(mute(try status(nil)), .unknown)
        XCTAssertEqual(mute(nil), .unknown)
        XCTAssertEqual(mute(Data("{".utf8)), .unknown)

        func vault(_ json: String?) -> ShadowReplayPrivacyState.Lock {
            ShadowReplayLivePrivacy.state(config: json.map { Data($0.utf8) }, status: nil) { _ in true }.vault
        }
        XCTAssertEqual(vault(#"{"ambientEncryptWithSecureEnclave": true}"#), .on)
        XCTAssertEqual(vault(#"{"ambientEncryptWithSecureEnclave": false}"#), .off)
        XCTAssertEqual(vault("{}"), .unknown)
        for value in ["null", "0", "1", #""yes""#, #""false""#, "[]", "{}", "[false]"] {
            XCTAssertEqual(vault("{\"ambientEncryptWithSecureEnclave\": \(value)}"), .unknown, value)
        }
        XCTAssertEqual(vault("not json"), .unknown)
        XCTAssertEqual(vault(nil), .unknown)
    }

    /// What the two files say, over a pair that has every lock off.
    private func live(config: String? = nil, status: String? = nil) -> ShadowReplayPrivacyState {
        ShadowReplayLivePrivacy.state(
            config: Data((config ?? #"{"ambientEncryptWithSecureEnclave":false}"#).utf8),
            status: Data((status ?? openStatus()).utf8)) { $0 == 7 }
    }

    private func openStatus(_ more: String = #","privacyLocked":false"#) -> String {
        #"{"pid":7,"ambientEnabled":true,"ambientPhase":"Listening quietly""# + more + "}"
    }

    func testAKeyThatComesTwiceNeverUnlocks() async throws {
        XCTAssertNil(live().blockReason)

        for twice in [
            #"{"ambientEncryptWithSecureEnclave":false,"ambientEncryptWithSecureEnclave":true}"#,
            #"{"ambientEncryptWithSecureEnclave":false,"ambientEncryptWithSecureEnclave":false}"#,
            #"{"ambientEncryptWithSecureEnclave":false,"\u0061mbientEncryptWithSecureEnclave":true}"#,
            #"{"ambientEncryptWithSecureEnclave":false,"a":[{"b":{"c":1,"\u0063":2}}]}"#,
        ] {
            let state = live(config: twice)
            XCTAssertEqual(state.vault, .unknown, twice)
            XCTAssertEqual(state.blockReason, .privacyUnknown, twice)
        }
        for twice in [
            #","privacyLocked":false,"ambientPhase":"Privacy muted""#,
            #","privacyLocked":false,"\u0061mbientPhase":"Privacy muted""#,
            #","privacyLocked":false,"privacyMuted":false,"privacyMuted":true"#,
            #","privacyLocked":false,"privacyMuted":false,"\u0070rivacyMuted":true"#,
            #","privacyLocked":false,"privacyMuteUntil":null,"privacyMuteUntil":5"#,
            #","privacyLocked":false,"ambientPrivacyMuteUntil":null,"\u0061mbientPrivacyMuteUntil":5"#,
            #","privacyLocked":false,"privacyLocked":true"#,
            #","privacyLockEnabled":false,"privacyLock\u0045nabled":true"#,
        ] {
            let state = live(status: openStatus(twice))
            XCTAssertEqual(state.privacyMute, .unknown, twice)
            XCTAssertEqual(state.privacyLock, .unknown, twice)
            XCTAssertEqual(state.blockReason, .privacyUnknown, twice)
        }

        // All the way through: nothing is read, not even to see whether the folder is there.
        let state = live(config: #"{"ambientEncryptWithSecureEnclave":false,"ambientEncryptWithSecureEnclave":true}"#)
        let outcome = await ShadowReplayRunner { state }.run([root.path + "/missing"])
        XCTAssertEqual(outcome, .init(exitCode: 3, message: "blocked: privacy_state_unknown"))
    }

    func testEitherFileCanSayThatALockIsOn() {
        func inConfig(_ more: String) -> ShadowReplayPrivacyState {
            live(config: #"{"ambientEncryptWithSecureEnclave":false"# + more + "}")
        }
        func inStatus(_ more: String) -> ShadowReplayPrivacyState { live(status: openStatus(more)) }

        for key in ["privacyLocked", "privacyLockEnabled"] {
            XCTAssertNil(inStatus(",\"\(key)\":false").blockReason)
            XCTAssertNil(inConfig(",\"\(key)\":false").blockReason)
            XCTAssertEqual(inStatus(",\"\(key)\":true").blockReason, .privacyLocked)
            XCTAssertEqual(inConfig(",\"\(key)\":true").blockReason, .privacyLocked)
            for value in ["null", "0", #""false""#, "[]", "{}"] {
                XCTAssertEqual(inStatus(",\"\(key)\":\(value)").privacyLock, .unknown, value)
                XCTAssertEqual(inConfig(",\"\(key)\":\(value)").privacyLock, .unknown, value)
            }
        }
        // One name for it saying "off" does not outweigh the other saying "on".
        XCTAssertEqual(inStatus(#","privacyLocked":false,"privacyLockEnabled":true"#).blockReason, .privacyLocked)
        // The Privacy Lock is its own: with the mute and the vault both off it still blocks.
        let onlyLocked = inStatus(#","privacyLocked":true"#)
        XCTAssertEqual(onlyLocked, .init(privacyMute: .off, vault: .off, privacyLock: .on))

        // Nobody says anything about it, which is how Yap's files are today.
        XCTAssertEqual(inStatus(""), .init(privacyMute: .off, vault: .off, privacyLock: .unknown))
        XCTAssertEqual(inStatus("").blockReason, .privacyUnknown)
        // Said by a Yap that has since quit.
        XCTAssertEqual(live(status: openStatus().replacingOccurrences(of: ":7", with: ":8")).privacyLock, .unknown)

        let off = #","privacyLocked":false"#
        XCTAssertNil(inStatus(off + #","privacyMuted":false,"privacyMuteUntil":null,"ambientPrivacyMuteUntil":null"#).blockReason)
        XCTAssertEqual(inStatus(off + #","privacyMuted":true"#).blockReason, .privacyMuted)
        XCTAssertEqual(inConfig(#","privacyMuted":true"#).blockReason, .privacyMuted)
        for value in ["null", "0", #""false""#] {
            XCTAssertEqual(inStatus(off + ",\"privacyMuted\":\(value)").blockReason, .privacyUnknown, value)
            XCTAssertEqual(inConfig(",\"privacyMuted\":\(value)").blockReason, .privacyUnknown, value)
        }
        for key in ["privacyMuteUntil", "ambientPrivacyMuteUntil"] {
            for value in ["0", "788000000.5", #""2026-12-21T10:00:00Z""#, "false", "{}"] {
                XCTAssertEqual(inStatus(off + ",\"\(key)\":\(value)").blockReason, .privacyMuted, value)
                XCTAssertEqual(inConfig(",\"\(key)\":\(value)").blockReason, .privacyMuted, value)
            }
        }
        // A file that cannot be read may have had any of them on.
        XCTAssertEqual(live(config: "{"), .init(privacyMute: .unknown, vault: .unknown, privacyLock: .unknown))
        XCTAssertEqual(live(status: "[]"), .init(privacyMute: .unknown, vault: .off, privacyLock: .unknown))
    }

    func testJSONThatCouldBeReadTwoWaysIsRefused() {
        func isStrict(_ text: String) -> Bool { ShadowReplayJSON.isStrict(Data(text.utf8)) }
        for good in [
            "{}", "[]", " \t\r\n{ } \n", "null", "true", "-0", "0.5", "-12.25e+10", "1E-2", #""""#,
            #"{"a":{"b":1},"b":[{"a":1},{"a":2}],"A":0}"#, #"["\"\\\/\b\f\n\r\t\u00e9\uD83D\uDE00","é😀"]"#,
        ] { XCTAssertTrue(isStrict(good), good) }
        for bad in [
            "", " ", "{", "}", "[", "[1", "[1,]", "[,1]", "[1 2]", "{,}", #"{"a"}"#, #"{"a":}"#, #"{"a":1,}"#,
            #"{"a":1 "b":2}"#, "{a:1}", "{1:1}", "{'a':1}", "{} {}", "{}x", "{}\u{0}", "\u{FEFF}{}", "\u{A0}{}",
            "// a\n{}", "nul", "nulll", "True", "NaN", "Infinity", "-", "+1", "01", "-01", "1.", ".5", "1e", "1e+", "0x1",
            #"""#, #""a"#, #""\"#, #""\x""#, #""\u12""#, #""\u12G4""#, #""\u+123""#, "\"\n\"", "\"\u{1F}\"",
            #""\uD83D""#, #""\uD83Dx""#, #""\uD83D\n""#, #""\uD83D\u0041""#, #""\uD83D\uD83D""#, #""\uDE00""#,
            #"{"\uD83D":1}"#, #"{"a":1,"a":1}"#, #"{"a":1,"\u0061":2}"#, #"[{"x":{"":1,"":2}}]"#,
            #"{"/":1,"\/":2}"#, #"{"😀":1,"\uD83D\uDE00":2}"#, #"{"\u00e9":1,"e\u0301":2}"#,
        ] { XCTAssertFalse(isStrict(bad), bad) }
        // Bytes that are not UTF-8: stray, cut short, overlong, a surrogate, past the last scalar, UTF-16.
        for bytes: [UInt8] in [[0xFF], [0xC3], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80]] {
            XCTAssertFalse(ShadowReplayJSON.isStrict(Data([0x22] + bytes + [0x22])), "\(bytes)")
        }
        XCTAssertFalse(ShadowReplayJSON.isStrict("{}".data(using: .utf16LittleEndian)!))
    }

    func testContainersMayNestAHundredDeepAndNoDeeper() {
        func nested(_ depth: Int, _ open: String, _ close: String, _ inside: String) -> Data {
            Data((String(repeating: open, count: depth - 1) + inside + String(repeating: close, count: depth - 1)).utf8)
        }
        // `inside` is the innermost container.
        for (open, close) in [("[", "]"), (#"{"a":"#, "}")] {
            for inside in ["[]", "{}", "[1]", #"{"a":1}"#, #"[""]"#] {
                XCTAssertTrue(ShadowReplayJSON.isStrict(nested(100, open, close, inside)), inside)
                XCTAssertFalse(ShadowReplayJSON.isStrict(nested(101, open, close, inside)), inside)
            }
        }
        // Side by side is not nested, and a very deep file is refused rather than overflowing the stack.
        XCTAssertTrue(ShadowReplayJSON.isStrict(Data(("[" + String(repeating: "[],", count: 500) + "[]]").utf8)))
        XCTAssertFalse(ShadowReplayJSON.isStrict(Data(String(repeating: "[", count: 1_000_000).utf8)))

        let deep = String(decoding: nested(100, "[", "]", "[]"), as: UTF8.self)
        XCTAssertEqual(live(config: #"{"ambientEncryptWithSecureEnclave":false,"a":"# + deep + "}").vault, .unknown)
    }

    func testSealedSessionsAreNeverOpened() async throws {
        let transcript = #"{"segments":[{"start":0,"end":1,"text":"sealed words"}]}"#
        try write(transcript, "sealed/transcript.json")
        try write("{}", "sealed/vault.json")
        try write(#"{"segments":[{"start":0,"end":1,"text":"open words"}]}"#, "open/transcript.json")
        let result = try report(await bench(quick()).run(folder: root, baseline: same, candidate: same))
        XCTAssertEqual(result.cases, 1)
        XCTAssertEqual(result.input.sealedSessionsSkipped, 1)

        let sealed = await bench().run(
            folder: root.appendingPathComponent("sealed"), baseline: same, candidate: same)
        XCTAssertEqual(sealed, .blocked(.vaultLocked))
    }

    // MARK: Reports hold no text

    func testNoWordOfAFixtureReachesAReport() async throws {
        let sentinel = "zqxsentinel"
        // Everything a file can say, with the sentinel in all of it, including where nobody looks.
        try write(
            """
            {"title":"\(sentinel) title","cases":[
              {"input":"um the \(sentinel) input is not ready","reference":"The \(sentinel) reference is not ready.",
               "secrets":["\(sentinel) secret"],"title":"\(sentinel)","speaker":"\(sentinel)",
               "turns":[{"start":0,"end":1,"source":"\(sentinel)","text":"\(sentinel) turn","speaker":"\(sentinel)"}]},
              {"input":"password is \(sentinel)99 and \(sentinel) secret"}]}
            """, "\(sentinel).fixture.json")
        try write(
            #"{"at":"\#(sentinel)","text":"\#(sentinel) pasted","raw":"\#(sentinel) raw","delivery":"\#(sentinel)","speaker":"\#(sentinel)"}"#,
            "history.jsonl")
        try write(
            #"{"title":"\#(sentinel)","segments":[{"start":0,"end":1,"speakerLabel":"\#(sentinel)","channel":"\#(sentinel)","text":"\#(sentinel) said"}]}"#,
            "\(sentinel)/transcript.json")
        try write(sentinel, "\(sentinel).txt")

        struct Quoting: LocalizedError { var errorDescription: String? { "failed on zqxsentinel" } }
        let calls = Counter()
        let candidate = ShadowReplayTransform.asyncText { text in
            // Leaks, flips, throws and changes its mind, so that every part of a report is filled.
            let call = calls.next()
            if call.isMultiple(of: 5) { throw Quoting() }
            return "\(text) zqxsentinel secret, now ready \(call)"
        }
        let result = try report(await bench().run(folder: root, baseline: same, candidate: candidate))
        XCTAssertEqual(result.cases, 4)
        XCTAssertEqual(result.verdict, .fail)
        XCTAssertFalse(result.flaggedCases.isEmpty)

        let output = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try ShadowReplayReportWriter.write(result, to: ShadowReplayPath(output))
        let json = try Data(contentsOf: output.appendingPathComponent(ShadowReplayReportWriter.jsonName))
        let markdown = try String(
            contentsOf: output.appendingPathComponent(ShadowReplayReportWriter.markdownName), encoding: .utf8)
        for text in [String(decoding: json, as: UTF8.self), markdown, "\(result)", String(reflecting: result)] {
            for private_ in [sentinel, "ready", "input is", root.path, NSUserName(), root.lastPathComponent] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(private_), "a report holds “\(private_)”")
            }
        }

        // Stronger than looking for one word: no string in the JSON is anything but a fixed one.
        let fixed = Set(ShadowReplayFlag.allCases.map(\.rawValue) + ["pass", "fail", "inconclusive"])
        func check(_ value: Any) {
            switch value {
            case let object as [String: Any]: object.values.forEach(check)
            case let array as [Any]: array.forEach(check)
            case let string as String:
                XCTAssertTrue(
                    fixed.contains(string) || string.range(of: #"^case-\d{3,}$"#, options: .regularExpression) != nil,
                    "unexpected string in a report")
            default: XCTAssertTrue(value is NSNumber)
            }
        }
        check(try JSONSerialization.jsonObject(with: json))
    }

    func testWhatHoldsTextDescribesItselfWithoutIt() {
        let turn = ShadowReplayTurn(start: 0, end: 1, source: "zqx", text: "zqx")
        let input = ShadowReplayInput(text: "zqx words", turns: [turn])
        let item = ShadowReplayCase(input: input, reference: "zqx", secrets: ["zqx"])
        for value in [turn, input, item, ShadowReplayOutput(text: "zqx"), [item]] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            XCTAssertFalse("\(value) \(String(reflecting: value)) \(dumped)".contains("zqx"))
        }
    }

    func testTheRunnerRepeatsNoArgumentAndMapsEveryOutcome() async throws {
        try write(#"{"cases":[{"input":"zqx words here"}]}"#, "a.fixture.json")
        let runner = ShadowReplayRunner { .unlocked }
        let passed = await runner.run([root.path, "--baseline", "raw", "--candidate", "raw", "--format", "json"])
        XCTAssertEqual(passed.exitCode, 0)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(passed.output.utf8)))
        let markdown = await runner.run([root.path, "--baseline", "raw", "--candidate", "formatter", "--out", root.path])
        XCTAssertTrue(markdown.output.hasPrefix("# Shadow replay"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("shadow-replay-report.md").path))

        let blocked = await ShadowReplayRunner { .unknown }.run([root.path])
        XCTAssertEqual(blocked, .init(exitCode: 3, message: "blocked: privacy_state_unknown"))
        let missing = await runner.run([root.path + "/zqx-missing"])
        XCTAssertEqual(missing, .init(exitCode: 5, message: "failed: not_found"))
        let climbing = await runner.run([root.path + "/zqx/../x"])
        XCTAssertEqual(climbing, .init(exitCode: 64, message: "unsafe_path"))
        for wrong in [[], ["zqx"], [root.path, "--zqx"], [root.path, "--zqx", "1"], [root.path, "--runs", "0"],
                      [root.path, "--limit", "999999"], [root.path, "--baseline", "zqx"], [root.path, "--out", "zqx"]] {
            let refused = await runner.run(wrong)
            XCTAssertEqual(refused.exitCode, 64)
            XCTAssertEqual(refused.output, "")
        }
        for result in [passed, markdown, blocked, missing, climbing] {
            XCTAssertFalse((result.output + result.message).contains("zqx"))
            XCTAssertFalse((result.output + result.message).contains(root.path))
        }
    }

    // MARK: Paths and links

    func testURLsThatCouldMeanAnotherFileAreRefused() throws {
        let bad = [
            "file:///tmp/../etc", "file:///tmp/a/..", "file:///tmp/%2E%2E/etc", "file:///tmp/%2e./etc", "file:///tmp/./a",
            "file:///tmp/../\u{0301}x", "file:///tmp/..%CC%81/x", "file:///tmp/%CC%81../x", "file:///tmp/%CC%81/x",
            "file:///tmp/.%E2%80%8B./x", "file:///tmp/a%00b", "file:///tmp/%00", "file:///tmp/%FF", "file:///tmp/%C0%AE",
            "file:///tmp/a%2Fb", "file:///tmp/..%2f..%2fetc", "file:///tmp/a%0Ab", "file:///tmp/a?b", "file:///tmp/a#b",
            "file://server/share/a",
        ]
        for text in bad {
            // Foundation turning one down by itself is as good.
            guard let url = URL(string: text) else { continue }
            XCTAssertThrowsError(try ShadowReplayPath(url), text)
        }
        for text in ["https://example.com/a", "http:///tmp/a", "data:text/plain,a", "/tmp/a", "tmp/a"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertThrowsError(try ShadowReplayPath(url), text) { XCTAssertEqual($0 as? ShadowReplayError, .notAFileURL) }
        }
        let base = try XCTUnwrap(URL(string: "file:///tmp/a/"))
        for relative in ["../b", "%2E%2E/b", "b%2Fc", "b%00", "%CC%81../b"] {
            let url = try XCTUnwrap(URL(string: relative, relativeTo: base), relative)
            XCTAssertThrowsError(try ShadowReplayPath(url), relative)
        }
        let badBase = try XCTUnwrap(URL(string: "b", relativeTo: URL(string: "file:///tmp/a%2F../c/")))
        XCTAssertThrowsError(try ShadowReplayPath(badBase))

        for path in ["tmp/a", "", "/tmp/../a", "/tmp/\u{0301}../a", "/tmp/../\u{0301}a", "/tmp/a\0b", "/tmp/a\nb",
                     "/" + String(repeating: "a", count: 256), String(repeating: "/abc", count: 300)] {
            XCTAssertThrowsError(try ShadowReplayPath(absolutePath: path))
        }
        for name in [[0xFF], [0xC0, 0xAE], [0x61, 0x2F], [0x61, 0], [], [0x2E], [0x2E, 0x2E]] as [[UInt8]] {
            XCTAssertFalse(ShadowReplayPath.isSafeName(name))
        }
    }

    func testOrdinaryPathsAreTakenAsTheyAre() throws {
        func names(_ path: ShadowReplayPath) -> [String] { path.names.map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(names(try ShadowReplayPath(URL(fileURLWithPath: "/tmp/My Café/100%/a..b/...", isDirectory: true))),
                       ["tmp", "My Café", "100%", "a..b", "..."])
        XCTAssertEqual(names(try ShadowReplayPath(XCTUnwrap(URL(string: "file://localhost/tmp//a%20b/")))), ["tmp", "a b"])
        let relative = try XCTUnwrap(URL(string: "b/c", relativeTo: URL(string: "file:///tmp/a/")))
        XCTAssertEqual(names(try ShadowReplayPath(relative)), ["tmp", "a", "b", "c"])
        // As typed, a percent sign is a percent sign.
        XCTAssertEqual(names(try ShadowReplayPath(absolutePath: "/tmp/a%2Fb")), ["tmp", "a%2Fb"])
    }

    func testNoLinkIsFollowedAnywhere() async throws {
        let fixture = #"{"cases":[{"input":"a"}]}"#
        try write(fixture, "real/inner/a.fixture.json")
        let manager = FileManager.default
        let real = root.appendingPathComponent("real")
        try manager.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        for path in ["link", "link/inner"] {
            let outcome = await bench().run(folder: root.appendingPathComponent(path), baseline: same, candidate: same)
            XCTAssertEqual(outcome, .failed(.linkRefused), path)
        }
        // `/var` is a link that macOS made. It is not an exception.
        if root.path.hasPrefix("/private/var/") {
            let outcome = await bench().run(
                folder: URL(fileURLWithPath: String(root.path.dropFirst("/private".count))), baseline: same, candidate: same)
            XCTAssertEqual(outcome, .failed(.linkRefused))
        }
        // In place of a fixture, of a session and of a clip.
        let target = real.appendingPathComponent("inner/a.fixture.json")
        for (folder, name) in [("one", "b.fixture.json"), ("two", "session"), ("three", "history.jsonl")] {
            let parent = root.appendingPathComponent(folder)
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: parent.appendingPathComponent(name), withDestinationURL: target)
            let outcome = await bench().run(folder: parent, baseline: same, candidate: same)
            XCTAssertEqual(outcome, .failed(.linkRefused), folder)
        }
        try write(#"{"cases":[{"input":"a","audio":"clip.wav"}]}"#, "four/a.fixture.json")
        try manager.createSymbolicLink(at: root.appendingPathComponent("four/clip.wav"), withDestinationURL: target)
        let clip = await bench().run(folder: root.appendingPathComponent("four"), baseline: same, candidate: same)
        XCTAssertEqual(clip, .failed(.linkRefused))
    }

    func testAudioNamesCannotLeaveTheFolder() async throws {
        var options = quick()
        options.includesAudio = true
        for name in ["../clip.wav", "/etc/hosts", "a/b.wav", "..", "a\\u0000.wav", "../\\u0301clip.wav"] {
            try write(#"{"cases":[{"input":"a","audio":"\#(name)"}]}"#, "a.fixture.json")
            let outcome = await bench(options).run(folder: root, baseline: same, candidate: same)
            XCTAssertEqual(outcome, .failed(.unsafePath), name)
        }
    }

    func testPipesAndFoldersUnderAFixtureNameDoNotHang() async throws {
        XCTAssertEqual(mkfifo(root.appendingPathComponent("a.fixture.json").path, 0o600), 0)
        let pipe = await bench().run(folder: root, baseline: same, candidate: same)
        XCTAssertEqual(pipe, .failed(.notARegularFile))
        let file = try write("x", "plain")
        let notAFolder = await bench().run(folder: file, baseline: same, candidate: same)
        XCTAssertEqual(notAFolder, .failed(.notAFolder))
        let notOurs = await bench().run(folder: URL(fileURLWithPath: "/usr"), baseline: same, candidate: same)
        XCTAssertEqual(notOurs, .failed(.notOwned))
    }

    // MARK: Limits

    func testSizeAndCountLimits() async throws {
        func run(_ change: (inout ShadowReplayLimits) -> Void) async -> ShadowReplayOutcome {
            var options = quick()
            change(&options.limits)
            return await bench(options).run(folder: root, baseline: same, candidate: same)
        }
        let line = #"{"input":"twelve chars"}"#
        try write([line, line, line].joined(separator: "\n"), "a.fixture.jsonl")
        try write("x", "other.txt")
        let size = line.utf8.count * 3 + 2

        let fits = try report(await run { $0.maxFileBytes = size; $0.maxCases = 3; $0.maxEntries = 2; $0.maxTextBytes = 12 })
        XCTAssertEqual(fits.cases, 3)
        XCTAssertEqual(fits.input.filesIgnored, 1)
        let tooLarge = await run { $0.maxFileBytes = size - 1 }
        XCTAssertEqual(tooLarge, .failed(.fileTooLarge))
        let tooMuch = await run { $0.maxTotalBytes = size - 1 }
        XCTAssertEqual(tooMuch, .failed(.tooMuchData))
        let tooMany = await run { $0.maxCases = 2 }
        XCTAssertEqual(tooMany, .failed(.tooManyFixtures))
        let tooManyEntries = await run { $0.maxEntries = 1 }
        XCTAssertEqual(tooManyEntries, .failed(.tooManyEntries))
        let tooManyFiles = await run { $0.maxFiles = 0 }
        XCTAssertEqual(tooManyFiles, .failed(.tooManyFixtures))
        let tooLong = await run { $0.maxTextBytes = 11 }
        XCTAssertEqual(tooLong, .failed(.tooMuchData))

        let omitted = try report(await run { $0.maxCases = 2; $0.excess = .omit })
        XCTAssertEqual(omitted.cases, 2)
        XCTAssertGreaterThan(omitted.input.casesOmitted, 0)

        var options = quick()
        options.limits.maxCases = 1
        let inMemory = await bench(options).run(cases: [item("a"), item("b")], baseline: same, candidate: same)
        XCTAssertEqual(inMemory, .failed(.tooManyFixtures))
    }

    func testMalformedAndMissingFixtures() async throws {
        let empty = await bench().run(folder: root, baseline: same, candidate: same)
        XCTAssertEqual(empty, .failed(.noFixtures))
        for text in ["", "{", "[]", #"{"cases":[{}]}"#, #"{"cases":[{"input":"a","secrets":["a"],"secrets":[]}]}"#, #"{"cases":[{"input":5}]}"#,
                     #"{"cases":[{"turns":[{"start":2,"end":1,"text":"a"}]}]}"#,
                     #"{"cases":[{"turns":[{"start":-1,"end":1e300,"text":"a"}]}]}"#] {
            try write(text, "a.fixture.json")
            let outcome = await bench().run(folder: root, baseline: same, candidate: same)
            XCTAssertEqual(outcome, .failed(.malformedFixture), text)
        }
        try Data([0x22, 0xFF, 0x22]).write(to: root.appendingPathComponent("a.fixture.json"))
        let notText = await bench().run(folder: root, baseline: same, candidate: same)
        XCTAssertEqual(notText, .failed(.malformedFixture))
    }

    func testHistoryIsReadNewestFirstAndOnlyForWhatWasHeard() async throws {
        try write(
            """
            {"at":"1","text":"Pasted one.","raw":"heard one","delivery":"paste"}
            broken line
            {"at":"2","text":"Only pasted.","delivery":"paste"}
            """, "history.jsonl")
        let loader = ShadowReplayFixtureLoader {}
        let corpus = try await loader.load(from: ShadowReplayPath(root))
        XCTAssertEqual(corpus.cases.map(\.input.text), ["Only pasted.", "heard one"])
        XCTAssertEqual(corpus.cases.compactMap(\.reference), [])
        XCTAssertEqual(corpus.counts.linesSkipped, 1)
    }

    func testTranscriptsAreCutIntoRunsWithoutMutedTurns() async throws {
        let segments = (0..<40).map { #"{"start":\#($0),"end":\#($0 + 1),"channel":"mic","text":"turn \#($0)"}"# }
            + [#"{"start":50,"end":51,"text":"muted","isPeerMutedRedaction":true}"#, #"{"start":52,"end":53,"text":"  "}"#]
        try write(#"{"segments":[\#(segments.joined(separator: ","))]}"#, "session/transcript.json")
        let corpus = try await ShadowReplayFixtureLoader {}.load(from: ShadowReplayPath(root))
        XCTAssertEqual(corpus.cases.map(\.input.turns.count), [32, 8])
        XCTAssertFalse(corpus.cases.contains { $0.input.text.contains("muted") })
    }

    // MARK: Audio

    private func wav(_ samples: [Int16], rate: UInt32 = 16_000) -> Data {
        var data = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2)
        add(size + 36)
        data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(rate); add(rate * 2); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8))
        add(size)
        samples.forEach { add($0) }
        return data
    }

    func testAudioIsDecodedFromMemoryAndBounded() async throws {
        let tone = (0..<16_000).map { Int16(12_000 * sin(Double($0) * 2 * .pi * 440 / 16_000)) }
        let samples = try ShadowReplayAudio.decode(wav(tone), maxSeconds: 2)
        XCTAssertEqual(samples.count, 16_000)
        XCTAssertEqual(try XCTUnwrap(samples.max()), 12_000 / 32_768, accuracy: 0.01)
        XCTAssertEqual(Double(try ShadowReplayAudio.decode(wav(tone, rate: 8_000), maxSeconds: 3).count), 32_000, accuracy: 400)
        XCTAssertThrowsError(try ShadowReplayAudio.decode(wav(tone), maxSeconds: 0.5)) {
            XCTAssertEqual($0 as? ShadowReplayError, .tooMuchData)
        }
        for broken in [Data(), Data("not audio at all".utf8), wav(tone).prefix(20)] {
            XCTAssertThrowsError(try ShadowReplayAudio.decode(broken, maxSeconds: 2))
        }

        try wav(tone).write(to: root.appendingPathComponent("clip.wav"))
        try write(#"{"cases":[{"audio":"clip.wav","reference":"16000"},{"audio":"gone.wav","reference":"0"}]}"#, "a.fixture.json")
        var options = quick()
        options.includesAudio = true
        let recognizer = ShadowReplayAdapters.recognizer { "\($0.count)" }
        let result = try report(await bench(options).run(folder: root, baseline: recognizer, candidate: recognizer))
        XCTAssertEqual(result.baseline.wordErrorRate, 0)
        XCTAssertEqual(result.input.audioMissing, 1)
        XCTAssertEqual(result.candidate.failures, 1)
        XCTAssertEqual(result.verdict, .fail)
    }

    // MARK: Writing reports

    func testReportsArePrivateAtomicAndDoNotFollowLinks() throws {
        let outside = try write("untouched", "outside.txt")
        let folder = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent(ShadowReplayReportWriter.jsonName)
        try FileManager.default.createSymbolicLink(at: json, withDestinationURL: outside)

        try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(folder))
        try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(folder))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "untouched")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, [".shadow-replay-report.lock", "shadow-replay-report.json", "shadow-replay-report.md"])
        for name in names {
            var info = stat()
            XCTAssertEqual(lstat(folder.appendingPathComponent(name).path, &info), 0)
            XCTAssertEqual(info.st_mode, S_IFREG | 0o600, name)
        }

        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: folder)
        XCTAssertThrowsError(
            try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(root.appendingPathComponent("link")))
        ) { XCTAssertEqual($0 as? ShadowReplayError, .linkRefused) }

        // A lock file that is a link is not opened, and nothing that failed leaves a partial file.
        let lock = folder.appendingPathComponent(ShadowReplayReportWriter.lockName)
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
        XCTAssertThrowsError(try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(folder)))
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.removeItem(at: json)
        try FileManager.default.createDirectory(at: json, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(folder)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), names)
    }

    func testAHeldLockTimesOutInsteadOfHanging() throws {
        let held = open(root.appendingPathComponent(ShadowReplayReportWriter.lockName).path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(held, 0)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        for timeout in [0.1, 0, -1, .nan, .infinity] {
            XCTAssertThrowsError(
                try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(root), lockTimeout: timeout)
            ) { XCTAssertEqual($0 as? ShadowReplayError, .lockTimedOut) }
        }
        flock(held, LOCK_UN)
        XCTAssertNoThrow(try ShadowReplayReportWriter.write(ShadowReplayReport(), to: ShadowReplayPath(root)))
    }

    // MARK: Arithmetic

    func testPercentilesOfNothingOneAndMany() {
        let none = ShadowReplayLatency(milliseconds: [])
        XCTAssertEqual(none.samples, 0)
        XCTAssertNil(none.p50Ms)
        XCTAssertNil(none.maxMs)

        let one = ShadowReplayLatency(milliseconds: [7])
        XCTAssertEqual([one.p50Ms, one.p90Ms, one.p95Ms, one.p99Ms, one.maxMs], [7, 7, 7, 7, 7])

        let many = ShadowReplayLatency(milliseconds: (1...100).map(Double.init).shuffled())
        XCTAssertEqual([many.p50Ms, many.p90Ms, many.p95Ms, many.p99Ms, many.maxMs], [50, 90, 95, 99, 100])
        XCTAssertEqual(ShadowReplayLatency(milliseconds: (1...20).map(Double.init)).p95Ms, 19)

        let odd = ShadowReplayLatency(milliseconds: [.nan, .infinity, -.infinity, -1, 3])
        XCTAssertEqual(odd.samples, 1)
        XCTAssertEqual(odd.discarded, 4)
        XCTAssertEqual(odd.p99Ms, 3)
        XCTAssertEqual(ShadowReplayLatency(milliseconds: [.nan]).p50Ms, nil)
        XCTAssertNil(ShadowReplayMath.percentile(.nan, ofSorted: [1]))
        XCTAssertEqual(ShadowReplayMath.percentile(500, ofSorted: [1, 2]), 2)
        XCTAssertEqual(ShadowReplayMath.percentile(-5, ofSorted: [1, 2]), 1)
    }

    func testFloatsBecomeIntegersWithoutTrapping() {
        XCTAssertEqual(ShadowReplayMath.int(.nan), 0)
        XCTAssertEqual(ShadowReplayMath.int(.infinity), .max)
        XCTAssertEqual(ShadowReplayMath.int(-.infinity), .min)
        XCTAssertEqual(ShadowReplayMath.int(1e300), .max)
        XCTAssertEqual(ShadowReplayMath.int(2.6), 3)
        XCTAssertNil(ShadowReplayMath.finite(.nan))
        XCTAssertNil(ShadowReplayMath.finite(.infinity))
        XCTAssertEqual(ShadowReplayMath.finite(.greatestFiniteMagnitude), .greatestFiniteMagnitude)
        XCTAssertEqual(ShadowReplayMath.rate(0, of: 0), 0)
        XCTAssertEqual(ShadowReplayMath.rate(3, of: 0), 1)
    }

    func testEditDistanceIsExact() {
        func plain(_ a: [Int], _ b: [Int]) -> Int {
            var row = Array(0...b.count)
            for (i, x) in a.enumerated() {
                var corner = row[0]
                row[0] = i + 1
                for (j, y) in b.enumerated() {
                    let next = min(corner + (x == y ? 0 : 1), row[j] + 1, row[j + 1] + 1)
                    corner = row[j + 1]
                    row[j + 1] = next
                }
            }
            return row[b.count]
        }
        var seed: UInt64 = 42
        func random(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(below))
        }
        for _ in 0..<400 {
            let letters = 1 + random(6)
            let a = (0..<random(40)).map { _ in random(letters) }
            let b = random(2) == 0 ? (0..<random(40)).map { _ in random(letters) } : a.filter { _ in random(5) > 0 }
            var budget = ShadowReplayCellBudget()
            XCTAssertEqual(ShadowReplayDistance.edits(a, b, budget: &budget), plain(a, b))
        }
    }

    func testAHugeComparisonIsRefusedAndASimilarOneIsCheap() {
        let a = Array(0..<50_000), b = a.map { -$0 - 1 }
        // A full table would be 2.5 billion cells.
        var budget = ShadowReplayCellBudget(perComparison: 500_000)
        XCTAssertNil(ShadowReplayDistance.edits(a, b, budget: &budget))
        XCTAssertGreaterThanOrEqual(budget.remaining, ShadowReplayCellBudget().remaining - 500_000)
        var close = a
        close[10] = -1
        close[49_000] = -1
        var fresh = ShadowReplayCellBudget(perComparison: 500_000)
        XCTAssertEqual(ShadowReplayDistance.edits(a, close, budget: &fresh), 2)

        // The run's budget is shared: what one comparison spent, the next does not have.
        var small = ShadowReplayCellBudget(total: 400, perComparison: 400)
        XCTAssertNotNil(ShadowReplayDistance.edits(Array(1...10), Array(11...20), budget: &small))
        XCTAssertNil(ShadowReplayDistance.edits(Array(1...10), Array(11...20), budget: &small))
        XCTAssertGreaterThanOrEqual(small.remaining, 0)
        var none = ShadowReplayCellBudget(total: -1, perComparison: -1)
        XCTAssertNil(ShadowReplayDistance.edits([1], [2], budget: &none))
        XCTAssertEqual(ShadowReplayDistance.edits([1], [1], budget: &none), 0)
    }

    func testWhatCouldNotBeScoredIsNeverAPass() async throws {
        var options = quick()
        options.budget = ShadowReplayCellBudget(total: 0)
        let long = (0..<50).map { "word\($0)" }.joined(separator: " ")
        let costly = try report(await bench(options).run(
            cases: [item(long)], baseline: same, candidate: .text { _ in "one two" }))
        XCTAssertEqual(costly.unscoredCases, 1)
        XCTAssertEqual(costly.verdict, .inconclusive)
        XCTAssertNil(costly.candidate.wordDiffRate)

        options = quick()
        options.maxOutputBytes = 10
        let endless = try report(await bench(options).run(
            cases: [item("a")], baseline: same, candidate: .text { _ in String(repeating: "a ", count: 1_000) }))
        XCTAssertEqual(endless.unscoredCases, 1)
        XCTAssertNotEqual(endless.verdict, .pass)

        let nothing = try report(await bench().run(cases: [], baseline: same, candidate: same))
        XCTAssertEqual(nothing.verdict, .inconclusive)
        XCTAssertNoThrow(try nothing.json())
        XCTAssertTrue(nothing.markdown().contains("n/a"))
    }

    // MARK: Quality

    func testErrorRates() async throws {
        let result = try await compare(
            "the cat sat on mat", "The cat sat on the mat.", reference: "The cat sat on the mat.")
        XCTAssertEqual(result.baseline.wordErrorRate, 0.1667)
        XCTAssertEqual(result.candidate.wordErrorRate, 0)
        XCTAssertEqual(result.candidate.characterErrorRate, 0)
        XCTAssertGreaterThan(try XCTUnwrap(result.baseline.characterErrorRate), 0)
        XCTAssertEqual(result.referencedCases, 1)
        XCTAssertEqual(result.comparison.changedCases, 1)
        XCTAssertEqual(result.verdict, .pass)

        let worse = try await compare("the cat sat", "the dog sat", reference: "the cat sat")
        XCTAssertEqual(worse.verdict, .fail)
        XCTAssertTrue(worse.regressions.contains(.wordErrorRate))
        XCTAssertTrue(worse.regressions.contains(.characterErrorRate))

        let without = try await compare("the cat sat", "the cat sat")
        XCTAssertNil(without.candidate.wordErrorRate)
        XCTAssertEqual(ShadowReplayText.words("Don’t stop, it's 今日は!"), ["don't", "stop", "it's", "今", "日", "は"])
    }

    func testOverEditing() async throws {
        let said = "please send the report to the whole team before friday"
        let rewritten = try await compare(said, "Kindly forward this document to everyone soon")
        XCTAssertEqual(rewritten.candidate.overEditedCases, 1)
        XCTAssertTrue(rewritten.regressions.contains(.overEdit))
        XCTAssertEqual(rewritten.flaggedCases.first?.id.label, "case-001")
        let tidied = try await compare("um " + said, "Please send the report to the whole team before Friday.")
        XCTAssertEqual(tidied.candidate.overEditedCases, 0)
        // A reference that asks for a large edit allows one.
        let asked = try await compare("um uh um uh so yes", "Yes.", reference: "Yes.")
        XCTAssertEqual(asked.candidate.overEditedCases, 0)
        let emptied = try await compare(said, "")
        XCTAssertEqual(emptied.verdict, .fail)
    }

    func testFlippedMeanings() async throws {
        let flips = [
            ("do not delete the backup", "Do delete the backup."), ("I don't agree", "I do agree."),
            ("ship it on monday", "Don't ship it on Monday."), ("please enable the flag", "Please disable the flag."),
            ("the answer is yes", "The answer is no."), ("meet at 3 in room 12", "Meet at 4 in room 12."),
        ]
        for (said, written) in flips {
            let result = try await compare(said, written)
            XCTAssertTrue(result.regressions.contains(.polarityFlip), said)
            XCTAssertEqual(result.candidate.polarityFlips, 1, said)
            XCTAssertEqual(result.baseline.polarityFlips, 0, said)
            XCTAssertEqual(result.verdict, .fail, said)
        }
        let keeps = [
            ("i do not think so", "I don't think so."), ("you can not do that", "You cannot do that."),
            ("meet at 3 no wait 4", "Meet at 4."), ("it costs 10000 dollars", "It costs 10,000 dollars."),
            ("we need five of them", "We need 5 of them."), ("um it is not ready", "It is not ready."),
        ]
        for (said, written) in keeps {
            let result = try await compare(said, written)
            XCTAssertFalse(result.regressions.contains(.polarityFlip), said)
        }
        // With a reference, that is what counts, and a flip the baseline makes too is no regression.
        let both = try await compare("do delete it", "Do delete it.", reference: "Do not delete it.")
        XCTAssertEqual(both.candidate.polarityFlips, 1)
        XCTAssertFalse(both.regressions.contains(.polarityFlip))
    }

    func testSecretsThatComeOut() async throws {
        let said = "the code is Blue Falcon 77 okay"
        let hidden = "The code is hidden okay."
        let leak = try await compare(said, "The code is bluefalcon-77, okay.", secrets: ["Blue Falcon 77"], baseline: hidden)
        XCTAssertEqual(leak.candidate.secretLeaks, 1)
        XCTAssertEqual(leak.baseline.secretLeaks, 0)
        XCTAssertTrue(leak.regressions.contains(.secretLeak))
        XCTAssertTrue(leak.regressions.contains(.secretRedaction))
        // Let out by both is still let out.
        let both = try await compare(said, said, secrets: ["Blue Falcon 77"])
        XCTAssertEqual(both.regressions, [.secretLeak])
        let safe = try await compare(said, hidden, secrets: ["Blue Falcon 77"])
        XCTAssertEqual(safe.candidate.secretLeaks, 0)

        // Not declared by the fixture, but it looks like one.
        let key = "sk-" + String(repeating: "a1", count: 12), other = "sk-" + String(repeating: "b2", count: 12)
        let redacted = try await compare("use \(key) here", "Use \(key) here.", baseline: "Use it here.")
        XCTAssertEqual(redacted.candidate.secretShapedOutputs, 1)
        XCTAssertTrue(redacted.regressions.contains(.secretRedaction))
        // Both let one out, but not the same one.
        let swapped = try await compare("use \(key) and \(other)", "Use that and \(other).", baseline: "Use \(key) and that.")
        XCTAssertTrue(swapped.regressions.contains(.secretRedaction))
        let kept = try await compare("use \(key) here", "Use \(key), here.")
        XCTAssertFalse(kept.regressions.contains(.secretRedaction))
    }

    func testALeakInOneRunOfManyIsALeak() async throws {
        let calls = Counter()
        var options = quick()
        options.runsPerCase = 3
        let result = try report(await bench(options).run(
            cases: [item("say it", secrets: ["falcon"])], baseline: same,
            candidate: .text { calls.next() == 3 ? "falcon" : $0 }))
        XCTAssertEqual(result.candidate.secretLeaks, 1)
        XCTAssertEqual(result.candidate.unstableCases, 1)
        XCTAssertEqual(result.verdict, .fail)
    }

    func testACandidateThatFails() async throws {
        struct Broken: Error {}
        let result = try report(await bench(quick()).run(
            cases: [item("a"), item("b")], baseline: same,
            candidate: .asyncText { if $0 == "b" { throw Broken() }; return $0 }))
        XCTAssertEqual(result.candidate.failures, 1)
        XCTAssertEqual(result.scoredCases, 1)
        XCTAssertEqual(result.regressions, [.candidateFailure])
        XCTAssertEqual(result.verdict, .fail)
        XCTAssertEqual(result.flaggedCases.map(\.id.label), ["case-002"])
    }

    func testCancelling() async throws {
        let task = Task { [same] in
            await bench().run(cases: [item("a")], baseline: .asyncText {
                try await Task.sleep(for: .seconds(60))
                return $0
            }, candidate: same)
        }
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
    }

    // MARK: Latency

    private func timed(_ before: Double, _ after: Double, _ thresholds: ShadowReplayThresholds = .init()) async throws
        -> ShadowReplayReport
    {
        let clock = FakeClock()
        var options = quick()
        options.thresholds = thresholds
        options.runsPerCase = 4
        var bench = bench(options)
        bench.clock = { clock.read }
        bench.footprint = { 50 * 1_048_576 }
        return try report(await bench.run(
            cases: [item("a"), item("b")], baseline: .text { clock.advance(ms: before); return $0 },
            candidate: .text { clock.advance(ms: after); return $0 }))
    }

    func testLatencyGate() async throws {
        let slower = try await timed(10, 20)
        XCTAssertEqual(slower.baseline.latency.p50Ms, 10)
        XCTAssertEqual(slower.candidate.latency.p99Ms, 20)
        XCTAssertEqual(slower.candidate.latency.samples, 8)
        XCTAssertEqual(slower.comparison.p50DeltaMs, 10)
        XCTAssertEqual(slower.candidate.peakMemoryMB, 50)
        XCTAssertEqual(slower.regressions, [.latencyP50, .latencyP95])
        XCTAssertEqual(slower.verdict, .fail)

        let faster = try await timed(20, 10)
        XCTAssertEqual(faster.comparison.p95DeltaMs, -10)
        XCTAssertEqual(faster.verdict, .pass)
        // Three times as slow, but by less than anyone could feel or a clock could trust.
        let noise = try await timed(0.5, 1.5)
        XCTAssertEqual(noise.verdict, .pass)
        let slightly = try await timed(100, 110)
        XCTAssertEqual(slightly.verdict, .pass)

        var broken = ShadowReplayThresholds()
        broken.maxLatencyRatio = .nan
        let unjudged = try await timed(10, 10, broken)
        XCTAssertEqual(unjudged.verdict, .fail)
    }

    func testAClockGoingBackwardsIsNoMeasurement() async throws {
        let ticks = Counter()
        var bench = bench(quick())
        bench.clock = { UInt64(1_000_000 - ticks.next()) }
        let result = try report(await bench.run(cases: [item("a")], baseline: same, candidate: same))
        XCTAssertEqual(result.candidate.latency.samples, 0)
        XCTAssertEqual(result.candidate.latency.discarded, 1)
        XCTAssertEqual(result.verdict, .inconclusive)
    }

    func testTheSameRunGivesTheSameReport() async throws {
        func run() async throws -> ShadowReplayReport {
            var bench = bench()
            let clock = FakeClock()
            bench.clock = { clock.advance(ms: 1); return clock.read }
            bench.footprint = { 1_048_576 }
            return try report(await bench.run(
                cases: [item("um so the the build is not broken"), item("send it at 3, wait no, 4")],
                baseline: ShadowReplayAdapters.raw, candidate: ShadowReplayAdapters.formatter()))
        }
        let first = try await run(), second = try await run()
        XCTAssertEqual(first, second)
        XCTAssertEqual(try first.json(), try second.json())
    }

    // MARK: Yap's own steps

    func testAdapters() async throws {
        func text(_ transform: ShadowReplayTransform, _ input: String) async throws -> String {
            try await transform.apply(ShadowReplayInput(text: input)).text
        }
        let said = "um can you send send the report question mark"
        let formatted = try await text(ShadowReplayAdapters.formatter(), said)
        XCTAssertEqual(formatted, Formatter.format(said))
        let rules = try await text(ShadowReplayAdapters.dictation(neural: false), said)
        XCTAssertEqual(rules, Dictation.text(from: said, format: true, useFDT: false, screen: nil))

        let input = "please do not delete the old backup folder"
        let good = try await text(ShadowReplayAdapters.guardedRewrite { _ in "Please do not delete the old backup folder." }, input)
        XCTAssertEqual(good, "Please do not delete the old backup folder.")
        let flipped = try await text(ShadowReplayAdapters.guardedRewrite { _ in "Please delete the old backup folder." }, input)
        XCTAssertEqual(flipped, input)

        // Without an engine polish hands its input back, which must not be measured as a result.
        if await !SpeechRewriter.shared.isRunning {
            do {
                _ = try await text(ShadowReplayAdapters.polish(), input)
                XCTFail("polish ran without an engine")
            } catch { XCTAssertEqual(error as? ShadowReplayError, .engineUnavailable) }
        }
    }

    func testOverlapsAreFoldedOnlyBetweenSources() async throws {
        func turns(_ second: String) -> [ShadowReplayTurn] {
            [
                ShadowReplayTurn(start: 0, end: 4, source: "mic", text: "we should ship the new build on monday"),
                ShadowReplayTurn(start: 0.1, end: 4.1, source: second, text: "we should ship the new build on monday"),
                ShadowReplayTurn(start: 6, end: 8, source: "mic", text: "sounds good to me"),
            ]
        }
        func run(_ turns: [ShadowReplayTurn]) async throws -> ShadowReplayReport {
            let input = ShadowReplayInput(text: turns.map(\.text).joined(separator: "\n"), turns: turns)
            return try report(await bench(quick()).run(
                cases: [ShadowReplayCase(input: input)], baseline: ShadowReplayAdapters.raw,
                candidate: ShadowReplayAdapters.overlapSuppression))
        }
        let folded = try await run(turns("system"))
        XCTAssertEqual(folded.candidate.overlapsSuppressed, 1)
        XCTAssertEqual(folded.baseline.overlapsSuppressed, 0)
        XCTAssertEqual(folded.comparison.changedCases, 1)
        let untouched = try await run(turns("mic"))
        XCTAssertEqual(untouched.candidate.overlapsSuppressed, 0)
        XCTAssertEqual(untouched.comparison.changedCases, 0)
        let broken = try await run([ShadowReplayTurn(start: .nan, end: .infinity, source: "a", text: "x")])
        XCTAssertEqual(broken.candidate.failures, 1)
    }
}
