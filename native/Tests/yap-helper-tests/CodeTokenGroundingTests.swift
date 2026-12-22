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

    private let ordinary = [
        CodeToken("HealthCareSystem"), CodeToken("HealthCare"), CodeToken("Health"), CodeToken("healthCareSystem2"),
        CodeToken("StartDate"), CodeToken("usePolicy"), CodeToken("syncPhoneContacts"), CodeToken("PhoneSyncParity"),
        CodeToken("CustomerSupportTeam"), CodeToken("Sources/OrderHistoryView.swift", kind: .file),
        CodeToken("health-care-plan", kind: .branch)
    ]

    /// A name made of ordinary English is not enough: without a word that says it is code, these
    /// are sentences.
    func testOrdinaryPhrasesStayProse() {
        for text in [
            "We need a better health care system.", "health care system", "The health care system is broken", "Health care system reform",
            "changes in health care system funding", "open health care system data to everyone", "call health care system leaders",
            "a world class health care system", "the first class health care system we had", "I took a health care system class",
            "how does the health care system function", "we import health care system data",
            "they need a better health-care system", "healthcare system", "better health care for all", "a health class",
            "the health care class was fun", "the health care system protocol", "the acceptable use policy",
            "load API key",
            "the health class was fun", "what type of health care system is it", "the health care system. Class was fun",
            "ask the customer support team", "the customer support team component of the plan", "show me the order history view",
            "the phone in use policy", "please sync phone contacts", "the variable start date of the loan", "health care system dot dot dot",
            "health care system dot com", "a health care plan"
        ] { assertStays(text, ordinary) }
        for text in [
            "how does the health care system function", "Congress may extend the health care system.", "the health care system method",
            "we must implement the health care system", "a health care system property"
        ] {
            assertStays(text, ordinary)
            assertStays(text, [CodeToken("healthCareSystem")])
        }
        XCTAssertEqual(ground("call the start date function", [CodeToken("startDate")]), "call the startDate function")
    }

    func testOrdinaryPhrasesBecomeCodeNextToCode() {
        for (spoken, written) in [
            ("open health care system dot swift", "open HealthCareSystem dot swift"),
            ("open order history view dot swift", "open OrderHistoryView.swift"),
            ("refactor the health care system struct", "refactor the HealthCareSystem struct"),
            ("refactor the HealthCareSystem struct", "refactor the HealthCareSystem struct"),
            ("in health care system class", "in HealthCareSystem class"),
            ("rename the class health care system", "rename the class HealthCareSystem"),
            ("struct health care system needs a test", "struct HealthCareSystem needs a test"),
            ("add an enum health care system", "add an enum HealthCareSystem"),
            ("implement the health care system protocol", "implement the HealthCareSystem protocol"),
            ("refactor health care system", "refactor HealthCareSystem"),
            ("we refactor the health care system now", "we refactor the HealthCareSystem now"),
            ("import health care system.", "import HealthCareSystem."),
            ("the type health care system", "the type HealthCareSystem"), ("app dot health care system", "app dot HealthCareSystem"),
            ("open the order history view file", "open the OrderHistoryView file"),
            ("switch to the health care plan branch", "switch to the health-care-plan branch"),
            ("fix phone sync parity", "fix PhoneSyncParity")
        ] { XCTAssertEqual(ground(spoken, ordinary), written) }
    }

    /// Without the list of English every word would look like a name.
    func testWithoutAWordListOrdinaryPhrasesStay() {
        let engine = CodeTokenGroundingEngine(index: CodeTokenIndex(ordinary), isCommonWord: { _ in false })
        XCTAssertEqual(engine.ground("We need a better health care system.", gate: open), "We need a better health care system.")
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
        for text in [
            "Authorization: bearer supabase", "authorization: Basic supabase", "Bearer supabase", "Basic supabase", "Token supabase",
            "curl it with bearer supabase now", "the bearer token supabase works", "my token is supabase", "api key supabase",
            "API-Key: supabase", "Autho\u{1B}rization: supabase", "Bear\u{301}er supabase", "pa\tssword: supabase", "pássword: supabase",
            "O\u{1B}TP\u{1B}482910 supabase", "password supabase", "lun\u{1B}ch with supabase", "lun\u{200B}ch with supabase"
        ] { assertStays(text) }
        XCTAssertEqual(ground("love supabase ❤️ 👩‍👩‍👧"), "love Supabase ❤️ 👩‍👩‍👧")
    }

    /// A key ends where its line does or where the next word begins, not where the text ends.
    func testAKeyWithMoreAfterItIsNotRewritten() {
        for text in [
            "Token supabase\nContent-Type: application/json", "API-Key abc-supabase\nAccept: */*", "Basic abc+supabase\nHost: a"
        ] { assertStays(text) }
        let labels = [
            "Token", "Basic", "Bearer", "API-Key", "X-API-Key", "api key", "bearer token", "basic auth", "Authorization:",
            "Authorization: Token", "Authorization: Basic", "Authorization: Bearer", "Proxy-Authorization: Basic", "API-Key:"
        ]
        for label in labels {
            for value in ["supabase", "abc-supabase", "abc+supabase", "abc.supabase", "abc-x+supabase", "supabase-abc", "abc=supabase"] {
                for (before, after) in [
                    ("", "\nContent-Type: application/json"), ("", "\r\nHost: a\r\n\r\nhello"), ("", " and then some more text"),
                    ("", ". Then we go on."), ("Host: a\n", "\nAccept: b"), ("Here it is. ", ". Thanks."), ("send ", " to them"),
                    ("curl -H ", "\nand run it")
                ] { assertStays(before + label + " " + value + after) }
            }
        }
        // Without a space after the colon, and with something hidden in the label.
        for text in ["API-Key:abc-supabase\nHost: a", "To\u{301}ken supabase\nHost: a", "Bas\tic abc+supabase\nHost: a"] { assertStays(text) }
    }

    func testNamesNearAnOrdinaryTokenAreStillPutIn() {
        for (spoken, written) in [
            ("refresh the token in the yap shared store", "refresh the token in the YapSharedStore"),
            ("Token refresh is in the phone sync server", "Token refresh is in the PhoneSyncServer"),
            ("Basic setup of the yap shared store\nis done", "Basic setup of the YapSharedStore\nis done"),
            ("a basic drag-and-drop for the yap shared store", "a basic drag-and-drop for the YapSharedStore"),
            ("API key rotation is in the phone sync server", "API key rotation is in the PhoneSyncServer"),
            ("we want token-based access to supabase", "we want token-based access to Supabase")
        ] { XCTAssertEqual(ground(spoken), written) }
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
        let limit = YapEditLearnSensitivity.maximumBytes
        for piece in ["a ", "a", "ab ", "phone sync ", "use ", "\"", "“", "'", " '", "`", "```", "a'", "a.", "\n", "é", "yap shared shared ", "a-", "a+", "token-", "key is "] {
            let text = String(repeating: piece, count: limit / piece.utf8.count)
            XCTAssertLessThan(work { _ = engine.ground(text, gate: open) }, 3, piece.debugDescription)
        }
        let long = String(repeating: "yap shared store ", count: 2_000)
        XCTAssertEqual(engine.ground(long, gate: open), long)
    }

    /// One long word, and after it many that hang together: what stands before such a run is looked
    /// at once and not again for each of them.
    func testTheTimeGrowsWithTheLengthOnly() {
        // One that takes the square of it takes very long.
        continueAfterFailure = false
        let engine = CodeTokenGroundingEngine(index: CodeTokenIndex(workspace))
        for (head, piece) in [
            ("a", "x+"), ("a", "x-"), ("a", "x="), ("a", "x,"), ("a", "x "), ("a+", "x+"), ("a ", "x+"), ("e\u{301}", "x+"),
            ("a", "supabase+"), ("is ", "x+"), ("token-", "x+")
        ] {
            func seconds(_ bytes: Int) -> Double {
                let text = String(repeating: head, count: bytes / 2 / head.utf8.count) + " "
                    + String(repeating: piece, count: bytes / 2 / piece.utf8.count)
                XCTAssertFalse(YapEditLearnSensitivity.isTooLong(text))
                return (0..<3).map { _ in work { _ = engine.ground(text, gate: open) } }.min() ?? 0
            }
            // Sixteen times the text. The square of that would be 256 times the work.
            let limit = YapEditLearnSensitivity.maximumBytes / 4
            XCTAssertLessThan(seconds(limit), 64 * seconds(limit / 16), "\(head.debugDescription) \(piece.debugDescription)")
        }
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

    /// A folder beside the workspace, as the repository of a worktree is.
    private func makeOutside() throws -> URL {
        let outside = root.deletingLastPathComponent().appendingPathComponent("yap-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        return outside
    }

    @discardableResult
    private func makeGitFolder(_ path: String, in folder: URL, pointsTo back: String?) throws -> String {
        let git = folder.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/feature/one\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        if let back { try Data("\(back)\n".utf8).write(to: git.appendingPathComponent("gitdir")) }
        return git.path
    }

    func testTheBranchOfAWorktree() throws {
        let outside = try makeOutside(), pointer = root.appendingPathComponent(".git").path
        let git = try makeGitFolder("main/.git/worktrees/wt", in: outside, pointsTo: pointer)
        try write("gitdir: \(git)\n", ".git")
        XCTAssertEqual(try scan(), ["feature/one"])
        // Git writes the real path, "/private/var".
        try makeGitFolder("main/.git/worktrees/wt", in: outside, pointsTo: "/private" + pointer)
        XCTAssertEqual(try scan(), pointer.hasPrefix("/var/") ? ["feature/one"] : [])
    }

    /// Any repository can name any folder. Only one that names this workspace in turn is read.
    func testABranchOutsideIsOnlyReadWhenItPointsBack() throws {
        let outside = try makeOutside(), pointer = root.appendingPathComponent(".git").path
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("wt"), withIntermediateDirectories: true)
        try Data("gitdir: x\n".utf8).write(to: outside.appendingPathComponent("wt/.git"))
        let git = try makeGitFolder("main/.git/worktrees/wt", in: outside, pointsTo: pointer)
        func assertNoBranch(_ path: String, line: UInt = #line) throws {
            try write("gitdir: \(path)\n", ".git")
            XCTAssertEqual(try scan(), [], path.debugDescription, line: line)
        }
        for path in [
            "\(git)/../wt", "\(git)\0", "\(git)\nx", "", "/", "main/.git/worktrees/wt",
            "../\(outside.lastPathComponent)/main/.git/worktrees/wt"
        ] {
            try assertNoBranch(path)
        }
        // The one from the review, and others that are not where git keeps a worktree.
        try assertNoBranch(try makeGitFolder("other/worktrees/folder", in: outside, pointsTo: nil))
        try assertNoBranch(try makeGitFolder("other/worktrees/folder", in: outside, pointsTo: pointer))
        try assertNoBranch(try makeGitFolder("main/.git/worktrees/deep/er", in: outside, pointsTo: pointer))
        try assertNoBranch(try makeGitFolder("main/.git", in: outside, pointsTo: pointer))
        // It is the worktree of another folder, or does not say whose.
        for back in [
            nil, outside.appendingPathComponent("wt/.git").path, root.path, "\(pointer)/", "\(pointer)\0", "\(pointer)\nx", ".git", "",
            root.appendingPathComponent("none/.git").path, root.appendingPathComponent("../\(root.lastPathComponent)/.git").path,
            String(repeating: "/a", count: 4_000)
        ] {
            let other = try makeGitFolder("main/.git/worktrees/\(UUID().uuidString)", in: outside, pointsTo: back)
            try assertNoBranch(other)
        }
        // Links on either way.
        let files = FileManager.default
        try files.createSymbolicLink(at: outside.appendingPathComponent("linked"), withDestinationURL: outside.appendingPathComponent("main"))
        try assertNoBranch(outside.appendingPathComponent("linked/.git/worktrees/wt").path)
        try files.createSymbolicLink(at: outside.appendingPathComponent("back"), withDestinationURL: root)
        try assertNoBranch(try makeGitFolder(
            "main/.git/worktrees/back", in: outside, pointsTo: outside.appendingPathComponent("back/.git").path))
        for name in ["HEAD", "gitdir"] {
            let folder = try makeGitFolder("main/.git/worktrees/\(name)", in: outside, pointsTo: pointer)
            try files.moveItem(atPath: "\(folder)/\(name)", toPath: "\(folder)/real")
            try files.createSymbolicLink(atPath: "\(folder)/\(name)", withDestinationPath: "real")
            try assertNoBranch(folder)
        }
    }

    /// A submodule, or a repository that keeps its folder under another name.
    func testAGitFolderInsideTheWorkspaceIsRead() throws {
        let git = try makeGitFolder(".store/git", in: root, pointsTo: nil)
        for path in [git, ".store/git", "./.store/git"] {
            try write("gitdir: \(path)\n", ".git")
            XCTAssertEqual(try scan(), ["feature/one"], path)
        }
        let outside = try makeOutside()
        try makeGitFolder("git", in: outside, pointsTo: nil)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        for path in ["link/git", "\(root.path)/link/git", "\(root.path)-other/git", root.path, "."] {
            try write("gitdir: \(path)\n", ".git")
            XCTAssertEqual(try scan(), [], path)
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
