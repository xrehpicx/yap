import XCTest

@testable import yap_helper

/// Spoken names of the open workspace, as they are written in the code, and prose left alone.
final class CodeTokenGroundingTests: XCTestCase {
    private let open = YapEditLearnGate(isPrivacyLocked: false, isPrivacyMuted: false, isVaultLocked: false, isSecureField: false)
    private let workspace = [
        CodeToken("raj/py1-edit-to-learn", kind: .branch), CodeToken("YapSharedStore"), CodeToken("PhoneSyncServer"),
        CodeToken("useEffect"), CodeToken("useState"), CodeToken("useCase"), CodeToken("YapCore"), CodeToken("Supabase"),
        CodeToken("phoneNumber"), CodeToken("startDate"), CodeToken("endOfFile"), CodeToken("isValid"),
        CodeToken("openSettingsWindow"), CodeToken("URLSessionTask"), CodeToken("max_retry_count"),
        CodeToken("native/Sources/yap-helper/PlaybackHandoff.swift", kind: .file), CodeToken("package.json", kind: .file)
    ]
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-grounding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func ground(_ text: String, _ tokens: [CodeToken]? = nil, gate: YapEditLearnGate? = nil) -> String {
        CodeTokenGroundingEngine(index: CodeTokenIndex(tokens ?? workspace)).ground(text, gate: gate ?? open)
    }

    private func assertStays(_ text: String, _ tokens: [CodeToken]? = nil, line: UInt = #line) {
        XCTAssertEqual(ground(text, tokens), text, line: line)
    }

    private func work(_ body: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }

    // MARK: Names

    func testSpokenNamesBecomeCode() {
        for (spoken, written) in [
            ("yap shared store", "YapSharedStore"), ("phone sync server", "PhoneSyncServer"), ("use effect", "useEffect"),
            ("Move it to the yap shared store, please.", "Move it to the YapSharedStore, please."),
            ("the phone sync server's port", "the PhoneSyncServer's port"),
            ("wrap it in use effect and call use state twice", "wrap it in useEffect and call useState twice"),
            ("add a use effect hook", "add a useEffect hook"), ("does supabase do it", "does Supabase do it"),
            ("cancel the URL session task", "cancel the URLSessionTask"), ("raise max retry count", "raise max_retry_count"),
            ("look at playback handoff dot swift", "look at PlaybackHandoff.swift"), ("open package dot json", "open package.json"),
            ("check out raj slash py1 edit to learn", "check out raj/py1-edit-to-learn"),
            ("Phone-sync-server is down", "PhoneSyncServer is down")
        ] { XCTAssertEqual(ground(spoken), written) }
    }

    func testNamesThatWereMisheard() {
        XCTAssertEqual(ground("the phone sink server is down"), "the PhoneSyncServer is down")
        XCTAssertEqual(ground("add a use affect hook"), "add a useEffect hook")
        XCTAssertEqual(ground("restart the yap shard store"), "restart the YapSharedStore")
        // A word beside the name that adds no sound of its own is not taken with it.
        XCTAssertEqual(ground("so uh use effect hook"), "so uh useEffect hook")
        XCTAssertEqual(ground("a use affect hook"), "a useEffect hook")
    }

    func testAWordThatSaysItIsCodeDecides() {
        XCTAssertEqual(ground("rename the start date variable"), "rename the startDate variable")
        XCTAssertEqual(ground("the yap core module is slow"), "the YapCore module is slow")
        XCTAssertEqual(ground("call the function open settings window"), "call the function openSettingsWindow")
    }

    // MARK: Prose

    func testProseStays() {
        for text in [
            "call me on my phone number", "the start date is Monday", "we use state machines here", "how to use effect sizes",
            "a common use case for it", "is that is valid or not", "at the end of file two", "please open settings window two",
            "use effect sizes when you compare them", "the phone. Sync server is up", "phone, sync server", "phone\nsync server",
            "nothing here is a name", "", " ", "café phone 🙂", "the yap core of it"
        ] { assertStays(text) }
    }

    func testLiteralsAndAddressesStay() {
        for text in [
            "he said \"phone sync server\" to me", "he said “phone sync server” to me", "type `phone sync server` there",
            "it is 'phone sync server' there", "```\nphone sync server\n```", "the words phone sync server",
            "literally yap shared store", "see phone.sync.server", "a/phone sync/server", "yap@supabase.com", "https://supabase.com/x",
            "supabase.com", "phone_sync_server", "supabase(1)", "$supabase"
        ] { assertStays(text) }
        // A quote that is never closed quotes nothing.
        XCTAssertEqual(ground("the 5\" yap shared store"), "the 5\" YapSharedStore")
        XCTAssertEqual(ground("don't stop the phone sync server"), "don't stop the PhoneSyncServer")
    }

    func testWhatIsAlreadyRightStays() {
        assertStays("PhoneSyncServer and useEffect and Supabase and PlaybackHandoff.swift")
    }

    func testAnAmbiguousNameNeedsAWordThatDecides() {
        let both = [CodeToken("UserProfileStore"), CodeToken("userProfileStore")]
        assertStays("the user profile store is slow", both)
        XCTAssertEqual(ground("the user profile store class is slow", both), "the UserProfileStore class is slow")
        XCTAssertEqual(ground("the user profile store variable is slow", both), "the userProfileStore variable is slow")
        // Two that sound the same and are as close to what was heard.
        assertStays("the phone sank server", [CodeToken("PhoneSyncServer"), CodeToken("PhoneSinkServer")])
    }

    // MARK: Never

    func testLockedNothingChanges() {
        for change in [
            { $0.isPrivacyLocked = true }, { $0.isPrivacyMuted = true }, { $0.isVaultLocked = true }, { $0.isSecureField = true },
            { $0.isPrivacyLocked = nil }, { $0.isPrivacyMuted = nil }, { $0.isVaultLocked = nil }, { $0.isSecureField = nil }
        ] as [(inout YapEditLearnGate) -> Void] {
            var gate = open
            change(&gate)
            XCTAssertEqual(ground("yap shared store", gate: gate), "yap shared store")
        }
    }

    func testAPasswordIsNotRewritten() {
        assertStays("the password is yap shared store")
        assertStays("pass\u{200B}word: yap shared store")
    }

    func testTokensThatAreNoNamesAreLeftOut() {
        let index = CodeTokenIndex([
            CodeToken("ghp_abcdefghijklmnopqrstuvwx"), CodeToken("two words"), CodeToken("new\nline"), CodeToken("nul\0nul"),
            CodeToken("na\u{202E}me"), CodeToken("x"), CodeToken("main"), CodeToken(String(repeating: "aB", count: 100)), CodeToken("12345")
        ])
        XCTAssertEqual(index.entries.count, 0)
        XCTAssertFalse("\(workspace)".contains("Yap"))
    }

    // MARK: Limits

    func testTheIndexIsBounded() {
        let many = (0..<50_000).map { CodeToken("someName\($0)Thing") }
        XCTAssertLessThan(work {
            XCTAssertLessThanOrEqual(CodeTokenIndex(many).entries.count, CodeTokenIndex.maximumTokens)
        }, 6)
    }

    func testTheWorstTranscriptsTakeLittleTime() {
        // Names that all begin and sound alike.
        let alike = (0..<CodeTokenIndex.maximumTokens).map { CodeToken("aA" + String(repeating: "aB", count: $0 % 7) + "\($0)x") }
        let engine = CodeTokenGroundingEngine(index: CodeTokenIndex(alike + workspace), isCommonWord: { _ in true })
        let limit = YapSensitiveText.maximumBytes
        for piece in ["a ", "a", "ab ", "phone sync ", "use ", "\"", "“", "'", " '", "`", "```", "a'", "a.", "\n", "é", "yap shared shared "] {
            let text = String(repeating: piece, count: limit / piece.utf8.count)
            XCTAssertLessThan(work { _ = engine.ground(text, gate: open) }, 3, piece.debugDescription)
        }
        let long = String(repeating: "yap shared store ", count: 2_000)
        XCTAssertEqual(engine.ground(long, gate: open), long)
    }

    // MARK: The workspace

    private func write(_ text: String, _ path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func scan(_ files: [String] = []) throws -> [String] {
        try CodeWorkspaceScanner.tokens(root: root, openFiles: files).map(\.text)
    }

    func testAWorkspaceIsScanned() throws {
        try write("ref: refs/heads/raj/py1-edit\n", ".git/HEAD")
        try write("final class PhoneSyncServer {\n  func startNow() {}\n  let port = 1 }", "Sources/PhoneSyncServer.swift")
        try write("x", "node_modules/left/Pad.js")
        try write("x", ".env")
        try write("x", "photo.png")
        XCTAssertEqual(
            try scan(["Sources/PhoneSyncServer.swift"]), ["raj/py1-edit", "PhoneSyncServer", "startNow", "port", "PhoneSyncServer.swift"])
        XCTAssertEqual(
            ground("restart the phone sync server", try CodeWorkspaceScanner.tokens(root: root, openFiles: [])),
            "restart the PhoneSyncServer")
    }

    func testTheBranchOfAWorktree() throws {
        try write("ref: refs/heads/feature/one\n", "main/.git/worktrees/wt/HEAD")
        let plain = root.appendingPathComponent("main/.git/worktrees/wt").path
        try write("gitdir: \(plain)\n", ".git")
        XCTAssertEqual(try scan().first, "feature/one")
        // Only where git puts them.
        try write("ref: refs/heads/other\n", "elsewhere/HEAD")
        for path in [
            root.appendingPathComponent("elsewhere").path, "\(plain)/../wt", "main/.git/worktrees/wt", "\(plain)\0", ""
        ] {
            try write("gitdir: \(path)\n", ".git")
            XCTAssertEqual(try scan(), [], path.debugDescription)
        }
    }

    func testBranchNamesAreChecked() {
        func name(_ head: String) -> String? { CodeWorkspaceScanner.branchName(fromHead: Data(head.utf8)) }
        XCTAssertEqual(name("ref: refs/heads/main\n"), "main")
        for head in [
            "", "8f14e45fceea467fa0e6", "ref: refs/heads/", "ref: refs/heads/a..b", "ref: refs/heads/../x", "ref: refs/heads/a//b",
            "ref: refs/heads/-x", "ref: refs/heads/a b", "ref: refs/heads/a\0b", "ref: refs/heads/a\nb", "ref: refs/heads/é",
            "ref: refs/heads/" + String(repeating: "a", count: 200)
        ] { XCTAssertNil(name(head), head.debugDescription) }
    }

    func testNothingOutsideTheWorkspaceIsRead() throws {
        let outside = root.deletingLastPathComponent().appendingPathComponent("yap-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("class SecretThing {}".utf8).write(to: outside.appendingPathComponent("SecretFile.swift"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Linked.swift"), withDestinationURL: outside.appendingPathComponent("SecretFile.swift"))
        try write("class HiddenThing {}", ".hidden/File.swift")
        XCTAssertEqual(try scan([
            "linked/SecretFile.swift", "Linked.swift", "../\(outside.lastPathComponent)/SecretFile.swift", ".hidden/File.swift",
            outside.appendingPathComponent("SecretFile.swift").path, "..\u{0}/x.swift", "", "a//b.swift", "../\u{301}x.swift"
        ]), [])
        XCTAssertThrowsError(try CodeWorkspaceScanner.tokens(root: root.appendingPathComponent("linked"), openFiles: []))
        XCTAssertThrowsError(try CodeWorkspaceScanner.tokens(root: URL(string: "file:///tmp/%00a")!, openFiles: []))
        XCTAssertEqual(try CodeWorkspaceScanner.tokens(root: root.appendingPathComponent("none"), openFiles: []), [])
    }

    func testDeclarationsAreReadInOneBoundedWalk() {
        XCTAssertEqual(
            CodeWorkspaceScanner.declaredNames(in: Data("""
                struct A_b: C { } // class
                NotThis func\tgoOn(x: let) export const useThing = () => class
                """.utf8)),
            ["A_b", "goOn", "useThing"])
        let huge = Data(String(repeating: "func a", count: 100_000).utf8) + Data(repeating: 0x61, count: 1_000_000)
        XCTAssertLessThan(work { _ = CodeWorkspaceScanner.declaredNames(in: huge) }, 3)
        let many = Data((0..<20_000).map { "let name\($0) " }.joined().utf8)
        XCTAssertEqual(CodeWorkspaceScanner.declaredNames(in: many).count, CodeWorkspaceScanner.maximumSymbols)
    }
}
