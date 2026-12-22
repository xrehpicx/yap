import XCTest

@testable import yap_helper

final class BenchVocabularyEngineTests: XCTestCase {
    private final class World: @unchecked Sendable {
        var locked = false
        var date = Date(timeIntervalSince1970: 1_800_000_000)
    }
    private let world = World()
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func engine(_ url: URL? = nil) -> BenchVocabularyEngine {
        BenchVocabularyEngine(url: url, isLocked: { [world] in world.locked }, now: { [world] in world.date })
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

    // MARK: - Branch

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
