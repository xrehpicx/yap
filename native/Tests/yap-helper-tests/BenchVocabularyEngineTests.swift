import XCTest

@testable import yap_helper

final class BenchVocabularyEngineTests: XCTestCase {
    private final class World: @unchecked Sendable {
        var locked = false
        /// Privacy comes on after this many more looks at it, so in the middle of what is asked next.
        var looksBeforeLocking: Int?
        var date = Date(timeIntervalSince1970: 1_800_000_000)

        func isLocked() -> Bool {
            guard let looks = looksBeforeLocking else { return locked }
            looksBeforeLocking = max(0, looks - 1)
            return looks == 0
        }
    }
    private let world = World()
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func engine(_ url: URL? = nil, lockPatience: TimeInterval = 10) -> BenchVocabularyEngine {
        BenchVocabularyEngine(
            url: url, isLocked: { [world] in world.isLocked() }, now: { [world] in world.date }, lockPatience: lockPatience)
    }

    // MARK: - Extraction

    func testReadsBranchFilesSelectionAndMeetings() {
        let words = BenchVocabularyEngine.extract(from: BenchContext(
            branch: "feat/eng-4521-supabase-login", windowTitle: "LiveDictationTyper.swift — yap",
            fileNames: ["SpeculativePolisher.swift"], selection: "let engine = BenchVocabularyEngine()",
            meetingTitles: ["Kubernetes rollout", "Meeting — Dec 1, 9:00 AM"], participantNames: ["Priyanka Raghunathan", "Speaker 2"]))
        for word in ["ENG-4521", "supabase", "SpeculativePolisher", "LiveDictationTyper", "BenchVocabularyEngine", "Raghunathan"] {
            XCTAssertTrue(words.contains(word), "\(word) in \(words)")
        }
        for word in ["feat", "login", "swift", "Speaker", "Meeting", "let"] { XCTAssertFalse(words.contains(word), word) }
        XCTAssertLessThanOrEqual(words.count, BenchVocabularyEngine.maxOnBench)
    }

    func testSecretsNeverBecomeWords() {
        let secrets = [
            "Authorization: Bearer abcDEFghiJKLmno", "password = Zxqwvut", "API_KEY: Qwrtzplk", "sk-proj-Abcdefghijklmnop",
            "ghp_AbCdEfGhIjKlMnOpQrSt", "AKIAIOSFODNN7EXAMPLE", "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.Qrstuvwx",
            "raj.zxqv@example.com", "https://user:Zxqwvut@example.com/Qwrtzplk", "4111 1111 1111 1111", "code 482913",
            "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBg\n-----END PRIVATE KEY-----", "d41d8cd98f00b204e9800998ecf8427e",
        ]
        for secret in secrets {
            XCTAssertEqual(BenchVocabularyEngine.extract(from: BenchContext(windowTitle: secret, selection: secret)), [], secret)
        }
        XCTAssertTrue(BenchVocabularyEngine.extract(from: BenchContext(selection: "password = Zxqwvut\nuse Supabase")).contains("Supabase"))
    }

    func testPrivateFieldsAreRecognised() {
        XCTAssertTrue(BenchSecretFilter.isSensitiveField(role: "AXTextField", subrole: "AXSecureTextField", labels: []))
        for label in ["Password", "One-time code", "API key", "Card number", "PIN"] {
            XCTAssertTrue(BenchSecretFilter.isSensitiveField(role: "AXTextField", subrole: nil, labels: [nil, label]), label)
        }
        XCTAssertFalse(BenchSecretFilter.isSensitiveField(role: "AXTextArea", subrole: nil, labels: ["Message", "Spinner options"]))
    }

    // MARK: - Learning

    func testUsedTwiceUncorrectedIsKept() {
        let engine = engine()
        let bench = BenchContext(selection: "Supabase")
        XCTAssertEqual(engine.prime(bench), ["Supabase"])
        engine.noteDelivered("Open Supabase and Supabase again.")
        XCTAssertEqual(engine.keptTerms, [], "one take is one use")
        engine.noteDelivered("Check Supabase's logs.")
        XCTAssertEqual(engine.keptTerms, ["Supabase"])
        XCTAssertEqual(engine.prime(BenchContext()), ["Supabase"], "kept without being on the bench")
    }

    func testOneCorrectionReplacesTheWordForGood() {
        let engine = engine()
        let bench = BenchContext(selection: "Superbase")
        _ = engine.prime(bench)
        engine.noteDelivered("Open Superbase.")
        engine.noteDelivered("Open Superbase.")
        engine.noteCorrection(wrong: "Superbase", right: "Supabase")
        XCTAssertEqual(engine.keptTerms, ["Supabase"])
        XCTAssertEqual(engine.prime(bench), ["Supabase"], "the bench cannot bring the wrong spelling back")
        engine.noteCorrection(wrong: "supabase", right: "SupaBase")
        XCTAssertEqual(engine.keptTerms, ["SupaBase"], "a change of capitals counts")
        engine.noteCorrection(wrong: "Foobarix", right: "Bazquxor")
        XCTAssertEqual(engine.keptTerms, ["SupaBase"], "words that were never on the bench are not its business")
    }

    func testUnusedWordsExpireAndTheListStaysBounded() {
        let engine = engine()
        _ = engine.prime(BenchContext(selection: "Supabase"))
        engine.noteDelivered("Supabase")
        engine.noteDelivered("Supabase")
        world.date += BenchVocabularyEngine.lifetime - 60
        XCTAssertEqual(engine.prime(BenchContext()), ["Supabase"])
        world.date += 120
        XCTAssertEqual(engine.prime(BenchContext()), [])

        let letters = Array("abcdefghijklmnopqrst")
        for first in letters {
            let words = letters.map { "zxq\(first)w\($0)Vk" }.joined(separator: " ")
            _ = engine.prime(BenchContext(selection: words))
            engine.noteDelivered(words)
            engine.noteDelivered(words)
        }
        XCTAssertEqual(engine.keptTerms.count, BenchVocabularyEngine.maxTerms)
    }

    func testNothingIsReadLearnedOrWrittenWhileLocked() {
        let url = folder.appendingPathComponent("bench.json")
        let engine = engine(url)
        world.locked = true
        XCTAssertEqual(engine.prime(BenchContext(selection: "Supabase")), [])
        engine.noteDelivered("Supabase")
        engine.noteCorrection(wrong: "Superbase", right: "Supabase")
        engine.waitUntilIdle()
        XCTAssertEqual(engine.keptTerms, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPrivacyComingOnPartWayKeepsNothing() {
        let engine = engine()
        let bench = BenchContext(selection: "Supabase")
        world.looksBeforeLocking = 1
        XCTAssertEqual(engine.prime(bench), [], "locked while the bench was being read")
        world.looksBeforeLocking = nil
        engine.noteDelivered("Supabase")
        engine.noteDelivered("Supabase")
        XCTAssertEqual(engine.keptTerms, [], "nor is it remembered as seen")

        XCTAssertEqual(engine.prime(bench), ["Supabase"])
        for _ in 0..<2 {
            world.looksBeforeLocking = 1
            engine.noteDelivered("Supabase")
        }
        world.looksBeforeLocking = 1
        engine.noteCorrection(wrong: "Supabase", right: "Kubernetes")
        world.looksBeforeLocking = nil
        XCTAssertEqual(engine.keptTerms, [])
    }

    func testPrivacyComingOnWhileWaitingForTheFileWritesNothing() {
        let url = folder.appendingPathComponent("bench.json")
        let held = open(url.path + ".lock", O_RDWR | O_CREAT, 0o600)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        let engine = engine(url)
        learn("Supabase", with: engine)
        Thread.sleep(forTimeInterval: 0.5)
        world.locked = true
        flock(held, LOCK_UN)
        engine.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOnlySpokenWordsReachTheDiskAndResetRemovesThem() throws {
        let url = folder.appendingPathComponent("bench.json")
        let engine = engine(url)
        _ = engine.prime(BenchContext(selection: "Supabase Kubernetes"))
        engine.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "seeing a word stores nothing")
        engine.noteDelivered("Supabase")
        engine.waitUntilIdle()
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(saved.contains("Supabase"))
        XCTAssertFalse(saved.contains("Kubernetes"))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        engine.reset()
        engine.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// When the file was last read, which reading it changes and looking at it does not.
    private func lastRead(_ url: URL) -> Int {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_atimespec.tv_sec
    }
    private func setLastRead(_ url: URL, to seconds: Int) {
        // Changed after it was read, or APFS would not note the next read.
        var times = [timeval(tv_sec: seconds, tv_usec: 0), timeval(tv_sec: seconds + 86_400, tv_usec: 0)]
        XCTAssertEqual(utimes(url.path, &times), 0)
    }

    func testALockedEngineNeitherReadsItsFileNorShowsWhatIsInIt() throws {
        let url = folder.appendingPathComponent("bench.json")
        try json("Supabase").write(to: url)
        let longAgo = 978_307_200
        setLastRead(url, to: longAgo)

        XCTAssertTrue(BenchVocabularyEngine(url: url, isLocked: { true }).keptTerms.isEmpty)
        XCTAssertEqual(lastRead(url), longAgo, "not even opened")

        world.locked = true
        let engine = engine(url)
        XCTAssertEqual(engine.prime(BenchContext(selection: "Kubernetes")), [])
        engine.noteDelivered("Supabase")
        engine.noteCorrection(wrong: "Supabase", right: "SupaBase")
        engine.waitUntilIdle()
        XCTAssertEqual(engine.keptTerms, [])
        XCTAssertEqual(lastRead(url), longAgo)

        world.locked = false
        XCTAssertEqual(engine.prime(BenchContext()), ["Supabase"], "read once it may be")
        XCTAssertNotEqual(lastRead(url), longAgo)
        world.locked = true
        XCTAssertEqual(engine.keptTerms, [], "known, but not shown")
        world.locked = false
        XCTAssertEqual(engine.keptTerms, ["Supabase"])
    }

    func testPrivacyComingOnWhileTheFileIsReadKeepsNothingOfIt() throws {
        let url = folder.appendingPathComponent("bench.json")
        try json("Supabase").write(to: url)
        for looks in 0..<5 {
            world.looksBeforeLocking = looks
            let engine = engine(url)
            world.looksBeforeLocking = 0
            XCTAssertEqual(engine.keptTerms, [], "\(looks)")
            world.looksBeforeLocking = nil
            XCTAssertEqual(engine.keptTerms, ["Supabase"], "\(looks)")
        }
    }

    func testWhatIsLearnedOrForgottenAfterALockedStartJoinsTheFile() throws {
        let url = folder.appendingPathComponent("bench.json")
        try json("Supabase").write(to: url)
        world.locked = true
        let (learner, forgetter) = (engine(url), engine(url))
        world.locked = false
        // Its first look at the file is while something is being learned.
        learner.noteCorrection(wrong: "Supabase", right: "SupaBase")
        XCTAssertEqual(learner.keptTerms, ["SupaBase"])
        learner.waitUntilIdle()
        XCTAssertEqual(engine(url).keptTerms, ["SupaBase"])

        world.locked = true
        forgetter.reset()
        forgetter.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        world.locked = false
        XCTAssertEqual(forgetter.keptTerms, [])
    }

    // MARK: - The file

    private func json(_ word: String) -> Data {
        Data(#"{"rejected":{},"terms":[{"confirmed":true,"lastUsed":"2027-01-15T08:00:00Z","text":"\#(word)","uses":2}]}"#.utf8)
    }
    private func learn(_ word: String, with engine: BenchVocabularyEngine) {
        _ = engine.prime(BenchContext(selection: word))
        engine.noteDelivered(word)
        engine.noteDelivered(word)
    }

    func testALinkInPlaceOfTheFileIsNeitherReadNorWrittenThrough() throws {
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try json("Kubernetes").write(to: elsewhere)
        let url = folder.appendingPathComponent("bench.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: elsewhere)
        let engine = engine(url)
        XCTAssertEqual(engine.keptTerms, [])
        learn("Supabase", with: engine)
        engine.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: elsewhere), json("Kubernetes"))
    }

    func testAFolderReachedThroughALinkIsRefused() throws {
        let fm = FileManager.default
        let real = folder.appendingPathComponent("real/inner", isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try json("Kubernetes").write(to: real.appendingPathComponent("bench.json"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: folder.appendingPathComponent("real"))
        let engine = engine(folder.appendingPathComponent("link/inner/bench.json"))
        XCTAssertEqual(engine.keptTerms, [])
        learn("Supabase", with: engine)
        engine.waitUntilIdle()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: real.path), ["bench.json"])
        XCTAssertEqual(try Data(contentsOf: real.appendingPathComponent("bench.json")), json("Kubernetes"))
        XCTAssertEqual(engine.keptTerms, ["Supabase"], "still learned, in memory")
    }

    func testAnOversizedFileIsNotDecoded() throws {
        let url = folder.appendingPathComponent("bench.json")
        try json("Kubernetes").write(to: url)
        XCTAssertEqual(engine(url).keptTerms, ["Kubernetes"])
        try (json("Kubernetes") + Data(repeating: 0x20, count: 2 * 1024 * 1024)).write(to: url)
        let engine = engine(url)
        XCTAssertEqual(engine.keptTerms, [])
        learn("Supabase", with: engine)
        engine.waitUntilIdle()
        XCTAssertEqual(self.engine(url).keptTerms, ["Supabase"], "replaced by a sound one")
    }

    func testTwoWritersKeepEachOthersWords() {
        let url = folder.appendingPathComponent("bench.json")
        let (first, second) = (engine(url), engine(url))
        learn("Supabase", with: first)
        first.waitUntilIdle()
        learn("Kubernetes", with: second)
        second.waitUntilIdle()
        XCTAssertEqual(Set(engine(url).keptTerms), ["Supabase", "Kubernetes"])

        let words = (0..<8).map { "zxq\(Array("abcdefgh")[$0])wVk" }
        let writers = words.map { _ in engine(url) }
        DispatchQueue.concurrentPerform(iterations: words.count) { index in
            learn(words[index], with: writers[index])
            writers[index].waitUntilIdle()
        }
        XCTAssertEqual(Set(engine(url).keptTerms), Set(words + ["Supabase", "Kubernetes"]))
    }

    func testForgettingHappensOnceAndWorksWhileLocked() {
        let url = folder.appendingPathComponent("later/bench.json")
        let (first, second) = (engine(url), engine(url))
        first.reset()
        first.waitUntilIdle()
        learn("Supabase", with: second)
        second.waitUntilIdle()
        learn("Kubernetes", with: first)
        first.waitUntilIdle()
        XCTAssertEqual(Set(engine(url).keptTerms), ["Supabase", "Kubernetes"], "the reset does not come back")

        world.locked = true
        first.reset()
        first.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testForgettingNeverRemovesTheFileWithoutTheLock() throws {
        let url = folder.appendingPathComponent("bench.json")
        let engine = engine(url, lockPatience: 0.2)
        learn("Supabase", with: engine)
        engine.waitUntilIdle()
        let held = open(url.path + ".lock", O_RDWR)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        engine.reset()
        engine.waitUntilIdle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "someone else has the file")
        XCTAssertEqual(engine.keptTerms, [], "forgotten here at once")
        // The other process finishes its write, old words and all, and lets go.
        try json("Supabase").write(to: url)
        flock(held, LOCK_UN)
        let deadline = Date().addingTimeInterval(20)
        while FileManager.default.fileExists(atPath: url.path), Date() < deadline { usleep(20_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "tried again without being asked")
        XCTAssertEqual(engine.keptTerms, [])
    }

    func testAWriteWaitsForWhoeverHoldsTheLock() throws {
        let url = folder.appendingPathComponent("bench.json")
        let held = open(url.path + ".lock", O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(held, 0)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        let engine = engine(url)
        learn("Supabase", with: engine)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        flock(held, LOCK_UN)
        engine.waitUntilIdle()
        XCTAssertEqual(self.engine(url).keptTerms, ["Supabase"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".lock"), "the lock file stays")
    }

    func testALinkInPlaceOfTheLockIsNotFollowed() throws {
        let url = folder.appendingPathComponent("bench.json")
        let elsewhere = folder.appendingPathComponent("made-by-link")
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("bench.json.lock"), withDestinationURL: elsewhere)
        let engine = engine(url)
        learn("Supabase", with: engine)
        engine.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing is written without the lock")
    }

    func testPathsAreJudgedByTheirBytes() {
        for path in [
            "/a/../b", "/..", "/a/..", "/../a", "/a/../\u{301}b/c", "/a\u{301}/../b", "/var/../etc/x", "/a\0/b", "/a/b\0", "\0", "", "a/b",
        ] {
            XCTAssertNil(NoFollowFile.canonicalPath(path), path.debugDescription)
        }
        for (path, expected) in [
            ("/var", "/private/var"), ("/var/x", "/private/var/x"), ("/tmp/x", "/private/tmp/x"), ("/varfoo/x", "/varfoo/x"),
            ("/tmpfoo", "/tmpfoo"), ("/a/var/x", "/a/var/x"), ("/private/var/x", "/private/var/x"), ("/a/...", "/a/..."),
            ("/a/..b/c..", "/a/..b/c.."),
        ] {
            XCTAssertEqual(NoFollowFile.canonicalPath(path).map { Array($0.utf8) }, Array(expected.utf8), path)
        }
        XCTAssertNil(NoFollowFile.canonicalPath(URL(fileURLWithPath: "/a/x\0y/b")))
        XCTAssertNil(NoFollowFile.openFolder(folder.path + "/x/.."))
    }

    func testAURLIsRefusedForWhatItsEscapesHide() throws {
        let base = URL(string: "file:///a/b/")
        let refused: [URL?] = [
            URL(fileURLWithPath: "/tmp/\0foo"), URL(string: "file:///tmp/%00foo"), URL(string: "file:///tmp/foo%00"),
            URL(fileURLWithPath: "/tmp").appendingPathComponent("a\0b"),
            URL(string: "file:///tmp/%FFfoo"), URL(string: "file:///tmp/%C3/x"), URL(string: "file:///tmp/%C0%AE%C0%AE/x"),
            URL(string: "file:///tmp/a%2F..%2Fb"), URL(string: "file:///tmp/a%2f..%2fb"), URL(string: "file:///tmp/a%2Fb"),
            URL(string: "file:///tmp/../b"), URL(string: "file:///tmp/%2e%2E/b"), URL(string: "file:///tmp/.%2E/b"),
            URL(string: "file:///tmp/%2E%2E/%CC%81b"),
            // Resolving against the base takes the `..` out of sight, on either side.
            URL(string: "../x", relativeTo: base), URL(string: "%2e%2e/x", relativeTo: base),
            URL(string: "x", relativeTo: URL(string: "file:///a/../b/")), URL(string: "x", relativeTo: URL(string: "file:///a%00/b/")),
            URL(string: "/x", relativeTo: URL(string: "file:///a/../b/")), URL(string: "x", relativeTo: URL(string: "file:///a%2Fb/c/")),
            URL(fileURLWithPath: "x\0y", relativeTo: base), URL(fileURLWithPath: "../x", relativeTo: base),
            URL(string: "https://example.com/a"),
        ]
        for (index, url) in refused.enumerated() {
            XCTAssertNil(NoFollowFile.canonicalPath(try XCTUnwrap(url, "\(index)")), "\(index): \(url?.absoluteString ?? "")")
        }
        for (url, expected) in [
            (URL(string: "file:///tmp/%2500foo"), "/private/tmp/%00foo"), (URL(fileURLWithPath: "/a/%00foo"), "/a/%00foo"),
            (URL(string: "file:///a/x%252F..%252Fy"), "/a/x%2F..%2Fy"), (URL(string: "file:///a/my%20caf%C3%A9.swift"), "/a/my café.swift"),
            (URL(string: "file:///a/b%3Fc%23d"), "/a/b?c#d"), (URL(string: "file:///a/..b/c.."), "/a/..b/c.."),
            (URL(string: "x.swift", relativeTo: base), "/a/b/x.swift"),
        ] {
            XCTAssertEqual(NoFollowFile.canonicalPath(try XCTUnwrap(url)).map { Array($0.utf8) }, Array(expected.utf8), expected)
        }
    }

    func testDotsDressedUpWithMarksAreStillDots() throws {
        XCTAssertNil(NoFollowFile.canonicalPath(URL(string: "file:///tmp/%CC%81../x")!))
        // One of each kind that Swift draws together with the character before it, a slash included,
        // and a zero-width space, which is as invisible.
        for mark in ["\u{301}", "\u{903}", "\u{20DD}", "\u{FE0F}", "\u{200D}", "\u{200C}", "\u{200B}", "\u{1F3FD}"] {
            for part in ["\(mark)..", ".\(mark).", "..\(mark)", "\(mark).\(mark).\(mark)", "\(mark).", ".\(mark)"] {
                for path in ["/tmp/\(part)/x", "/tmp/\(part)", "/\(part)/x"] {
                    let escaped = path.utf8.map { $0 < 0x80 ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
                    XCTAssertNil(NoFollowFile.canonicalPath(path), escaped)
                    XCTAssertNil(NoFollowFile.canonicalPath(try XCTUnwrap(URL(string: "file://" + escaped))), escaped)
                }
                XCTAssertNil(NoFollowFile.openFolder(folder.path + "/" + part, create: true))
            }
            for path in ["/a/\(mark)x", "/a/x\(mark)..", "/a/...\(mark)", "/a/.x\(mark)/b"] {
                XCTAssertEqual(NoFollowFile.canonicalPath(path).map { Array($0.utf8) }, Array(path.utf8), path.debugDescription)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testABranchIsNotReadForADocumentURLThatHidesItsPath() throws {
        let git = folder.appendingPathComponent("repo/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/secret-plan\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        let repo = folder.appendingPathComponent("repo", isDirectory: true).absoluteString
        func branch(_ name: String) throws -> String? {
            GitBranchReader.branch(near: try XCTUnwrap(URL(string: repo + name), name), home: folder)
        }
        for name in ["a.swift", "%2500foo", "a%252Fb"] { XCTAssertEqual(try branch(name), "secret-plan", name) }
        for name in ["a%2F..%2Fb", "%00foo", "%FFfoo", "x/../a.swift", "%2e%2e/repo/a.swift"] { XCTAssertNil(try branch(name), name) }
        XCTAssertNil(GitBranchReader.branch(
            near: try XCTUnwrap(URL(string: "../repo/a.swift", relativeTo: URL(string: repo))), home: folder))
    }

    func testAFileReachedThroughDotsIsNeitherReadNorWritten() throws {
        let real = folder.appendingPathComponent("bench.json")
        try json("Kubernetes").write(to: real)
        for middle in ["x/../bench.json", "x/../\u{301}y/../bench.json"] {
            let engine = engine(URL(fileURLWithPath: folder.path + "/" + middle))
            XCTAssertEqual(engine.keptTerms, [], middle)
            learn("Supabase", with: engine)
            engine.waitUntilIdle()
            XCTAssertEqual(engine.keptTerms, ["Supabase"], "still learned, in memory")
        }
        XCTAssertEqual(try Data(contentsOf: real), json("Kubernetes"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["bench.json"])
    }

    // MARK: - Branch

    func testAWorktreePointerWithDotsOrNULIsRefused() throws {
        let fm = FileManager.default
        let git = folder.appendingPathComponent("real/.git", isDirectory: true)
        try fm.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/secret-plan\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        let marked = folder.appendingPathComponent("\u{301}real/.git", isDirectory: true)
        try fm.createDirectory(at: marked, withIntermediateDirectories: true)
        try Data("ref: refs/heads/secret-plan\n".utf8).write(to: marked.appendingPathComponent("HEAD"))
        let tree = folder.appendingPathComponent("tree", isDirectory: true)
        try fm.createDirectory(at: tree.appendingPathComponent("inner/.git"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/inner\n".utf8).write(to: tree.appendingPathComponent("inner/.git/HEAD"))
        func branch(_ pointer: String) throws -> String? {
            try Data("gitdir: \(pointer)\n".utf8).write(to: tree.appendingPathComponent(".git"))
            return GitBranchReader.branch(near: tree.appendingPathComponent("a.swift"), home: folder)
        }
        XCTAssertEqual(try branch(git.path), "secret-plan")
        XCTAssertEqual(try branch("inner/.git"), "inner")
        for pointer in [
            "../real/.git", "\(folder.path)/tree/../real/.git", "\(folder.path)/tree/../\u{301}real/.git", "../\u{301}real/.git",
            "\(git.path)/x/..", "\(git.path)\0", "\(git.path)\0/../x", "\0\(git.path)",
        ] {
            XCTAssertNil(try branch(pointer), pointer.debugDescription)
        }
        try fm.removeItem(at: tree.appendingPathComponent(".git"))
        try fm.moveItem(at: tree.appendingPathComponent("inner/.git"), to: tree.appendingPathComponent(".git"))
        XCTAssertNil(
            GitBranchReader.branch(near: URL(fileURLWithPath: folder.path + "/real/../tree/a.swift"), home: folder),
            "the document's own path is held to the same rule")
    }

    func testGitMetadataIsNeverReadThroughALink() throws {
        let fm = FileManager.default
        let head = Data("ref: refs/heads/secret-plan\n".utf8)
        func repo(_ name: String) throws -> URL {
            let repo = folder.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: repo, withIntermediateDirectories: true)
            return repo
        }
        func branch(_ repo: URL) -> String? { GitBranchReader.branch(near: repo.appendingPathComponent("a.swift"), home: folder) }

        let real = try repo("real")
        try fm.createDirectory(at: real.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try head.write(to: real.appendingPathComponent(".git/HEAD"))
        XCTAssertEqual(branch(real), "secret-plan")

        let linkedHead = try repo("linked-head")
        try fm.createDirectory(at: linkedHead.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: linkedHead.appendingPathComponent(".git/HEAD"), withDestinationURL: real.appendingPathComponent(".git/HEAD"))
        XCTAssertNil(branch(linkedHead))

        let linkedGit = try repo("linked-git")
        try fm.createSymbolicLink(at: linkedGit.appendingPathComponent(".git"), withDestinationURL: real.appendingPathComponent(".git"))
        XCTAssertNil(branch(linkedGit))

        let pointer = try repo("pointer")
        try fm.createSymbolicLink(at: folder.appendingPathComponent("hop"), withDestinationURL: real)
        try Data("gitdir: \(folder.path)/hop/.git\n".utf8).write(to: pointer.appendingPathComponent(".git"))
        XCTAssertNil(branch(pointer))

        let pipe = try repo("pipe")
        try fm.createDirectory(at: pipe.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(pipe.appendingPathComponent(".git/HEAD").path, 0o600), 0)
        XCTAssertNil(branch(pipe), "answers at once instead of waiting for a writer")

        let huge = try repo("huge")
        try fm.createDirectory(at: huge.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try (head + Data(repeating: 0x0A, count: 4096)).write(to: huge.appendingPathComponent(".git/HEAD"))
        XCTAssertNil(branch(huge))
    }

    func testBranchIsReadFromHeadInClonesAndWorktrees() throws {
        let fm = FileManager.default
        let repo = folder.appendingPathComponent("code/yap", isDirectory: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git/worktrees/w"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "ref: refs/heads/raj/fa1-bench\n".write(to: repo.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitBranchReader.branch(near: repo.appendingPathComponent("src/a.swift"), home: folder), "raj/fa1-bench")

        let tree = folder.appendingPathComponent("trees/w", isDirectory: true)
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        try "gitdir: \(repo.path)/.git/worktrees/w\n".write(to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/other\n".write(to: repo.appendingPathComponent(".git/worktrees/w/HEAD"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitBranchReader.branch(near: tree.appendingPathComponent("a.swift"), home: folder), "other")
        XCTAssertFalse(GitBranchReader.mayRead(folder.appendingPathComponent("Documents/x"), home: folder))
        XCTAssertFalse(GitBranchReader.mayRead(URL(fileURLWithPath: "/etc/x"), home: folder))
    }
}
