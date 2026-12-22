import XCTest

@testable import yap_helper

final class SessionFolderTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("yap-folder-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func testNamesAndPathsAreCheckedAsBytes() {
        // The second has a `/` that a `Character` comparison does not see.
        for name in ["", ".", "..", "a/b", "a/\u{301}b", "a\0b"] {
            XCTAssertFalse(SessionFolder.isSafeName(name), name.debugDescription)
        }
        for name in ["transcript.json", ".hidden", "..a", "é.md"] { XCTAssertTrue(SessionFolder.isSafeName(name)) }
        for path in ["", "/a/../b", "..", "/a/..", "/a\0/b"] {
            XCTAssertFalse(SessionFolder.isSafePath(path), path.debugDescription)
        }
        XCTAssertTrue(SessionFolder.isSafePath("/a/..b/c"))
        XCTAssertTrue(SessionFolder.isSafePath("/a/./c"))
    }

    func testDotsInDisguiseAreRefusedButCanStillBeCleanedUp() throws {
        // Combining marks, a zero-width joiner and a zero-width space.
        let disguised = ["\u{301}..", "\u{301}.", ".\u{200D}.", "\u{200B}..", ".\u{903}", ".\u{20DD}.", "\u{FEFF}"]
        for name in disguised {
            XCTAssertFalse(SessionFolder.isSafeName(name), name.debugDescription)
        }
        for name in disguised.dropLast() {
            XCTAssertFalse(SessionFolder.isSafePath("/a/\(name)/b"), name.debugDescription)
        }
        for name in ["e\u{301}", "नमस्ते.md", "...", "a\u{200D}."] { XCTAssertTrue(SessionFolder.isSafeName(name)) }

        // One planted in a folder must not keep the folder from being removed.
        let tree = root.appendingPathComponent("tree")
        try fm.createDirectory(at: tree, withIntermediateDirectories: false)
        XCTAssertEqual(mkdir(tree.path + "/\u{200B}..", 0o700), 0)
        let planted = open(tree.path + "/\u{200B}../said.wav", O_CREAT | O_WRONLY, 0o600)
        XCTAssertGreaterThanOrEqual(planted, 0)
        close(planted)
        try SessionFolder.removeTree(at: tree)
        XCTAssertFalse(fm.fileExists(atPath: tree.path))
        XCTAssertTrue(fm.fileExists(atPath: root.path))
    }

    func testAppendingToAHardLinkedFileIsRefused() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        try Data("outside".utf8).write(to: outside)
        let folder = try SessionFolder.create(at: dir)
        try fm.linkItem(at: outside, to: dir.appendingPathComponent("manifest.jsonl"))
        XCTAssertThrowsError(try folder.append(Data("x".utf8), to: "manifest.jsonl", sync: false)) {
            XCTAssertEqual($0 as? SessionFolder.Failure, .shared)
        }
        XCTAssertThrowsError(try MeetingStore.appendManifestEvent(
            .sessionEnd(endedAt: "2026-12-21T00:00:00Z", durationSeconds: 1), in: dir))
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
        // Replacing it gives the name a file of its own.
        try folder.write(Data("own".utf8), to: "manifest.jsonl")
        try folder.append(Data("+".utf8), to: "manifest.jsonl", sync: false)
        XCTAssertEqual(try folder.read("manifest.jsonl"), Data("own+".utf8))
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
    }

    // MARK: Lock

    func testTheRecordingLockIsHeldSeenAndReleased() throws {
        _ = try SessionFolder.create(at: root)
        let lock = MeetingStore.acquireSessionLock(in: root)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertTrue(MeetingStore.isSessionLocked(root))
        XCTAssertEqual(MeetingStore.acquireSessionLock(in: root), -1)
        MeetingStore.releaseSessionLock(fd: lock, in: root)
        XCTAssertFalse(MeetingStore.isSessionLocked(root))
        XCTAssertEqual(try SessionFolder(root).names(), [])
    }

    func testALinkedRecordingLockIsRefusedAndItsTargetLeftAlone() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o600])
        _ = try SessionFolder.create(at: dir)
        let lock = dir.appendingPathComponent("recording.lock")
        try fm.createSymbolicLink(at: lock, withDestinationURL: outside)
        XCTAssertEqual(MeetingStore.acquireSessionLock(in: dir), -1)

        // The target being locked says nothing about this session.
        let held = open(outside.path, O_RDWR)
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))
        close(held)

        MeetingStore.releaseSessionLock(fd: -1, in: dir)
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        // A link to nothing must not make a file where it points.
        try fm.removeItem(at: outside)
        try fm.createSymbolicLink(at: lock, withDestinationURL: outside)
        XCTAssertEqual(MeetingStore.acquireSessionLock(in: dir), -1)
        XCTAssertFalse(fm.fileExists(atPath: outside.path))
    }

    func testARecordingLockThatIsNotAnEmptyFileOfItsOwnIsRefused() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        let folder = try SessionFolder.create(at: dir)
        let lock = dir.appendingPathComponent("recording.lock")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o644])
        try fm.linkItem(at: outside, to: lock)
        XCTAssertEqual(MeetingStore.acquireSessionLock(in: dir), -1)
        XCTAssertEqual(try fm.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int, 0o644)

        try folder.write(Data("x".utf8), to: "recording.lock")
        XCTAssertThrowsError(try folder.lock("recording.lock")) {
            XCTAssertEqual($0 as? SessionFolder.Failure, .notALock)
        }
        try folder.remove("recording.lock")
        XCTAssertEqual(mkfifo(lock.path, 0o600), 0)
        XCTAssertEqual(MeetingStore.acquireSessionLock(in: dir), -1)
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))

        // One of ours that others could read is taken, and made private.
        try folder.remove("recording.lock")
        fm.createFile(atPath: lock.path, contents: nil, attributes: [.posixPermissions: 0o644])
        let held = MeetingStore.acquireSessionLock(in: dir)
        XCTAssertGreaterThanOrEqual(held, 0)
        XCTAssertEqual(try fm.attributesOfItem(atPath: lock.path)[.posixPermissions] as? Int, 0o600)
        MeetingStore.releaseSessionLock(fd: held, in: dir)
    }

    // MARK: Permissions

    func testSessionFoldersArePrivateWhateverTheUmask() throws {
        func mode(_ url: URL) throws -> Int? {
            try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        let old = umask(0)
        defer { umask(old) }
        // Not there yet, so it is made on the way.
        let meetings = root.appendingPathComponent("Meetings")
        let made = try MeetingStore.createSession(captureMode: .singleMic, languageMode: .auto, root: meetings)
        for name in ["", "mic", "sys", "final"] {
            XCTAssertEqual(try mode(name.isEmpty ? made.directory : made.directory.appendingPathComponent(name)), 0o700, name)
        }
        XCTAssertEqual(try mode(meetings), 0o700)

        // One made by an older version is tightened when it is used again.
        for name in ["", "mic", "sys"] {
            XCTAssertEqual(chmod(made.directory.appendingPathComponent(name).path, 0o755), 0)
        }
        _ = try MeetingStore.inspectSessionForResume(in: made.directory)
        for name in ["", "mic", "sys"] {
            XCTAssertEqual(try mode(made.directory.appendingPathComponent(name)), 0o700, name)
        }
    }

    func testUnsafeNamesReachNothing() throws {
        let folder = try SessionFolder(root)
        XCTAssertThrowsError(try folder.write(Data("x".utf8), to: "../escaped"))
        XCTAssertThrowsError(try folder.append(Data("x".utf8), to: "../escaped", sync: false))
        XCTAssertThrowsError(try folder.read("../escaped"))
        XCTAssertThrowsError(try folder.remove("../escaped"))
        XCTAssertFalse(fm.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("escaped").path))
    }

    func testWritingReplacesAppendingAddsAndAFailureLeavesNothing() throws {
        let folder = try SessionFolder(root)
        try folder.write(Data("one".utf8), to: "a")
        try folder.write(Data("two".utf8), to: "a")
        try folder.append(Data("+".utf8), to: "a", sync: true)
        XCTAssertEqual(try folder.read("a"), Data("two+".utf8))
        let mode = try fm.attributesOfItem(atPath: root.appendingPathComponent("a").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try fm.createDirectory(at: root.appendingPathComponent("taken"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try folder.write(Data("x".utf8), to: "taken"))
        XCTAssertEqual(try folder.names().sorted(), ["a", "taken"])
    }

    func testRemovingATreeDoesNotFollowALinkOutOfIt() throws {
        let outside = root.appendingPathComponent("outside"), tree = root.appendingPathComponent("tree")
        for dir in [outside, tree.appendingPathComponent("mic")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: dir.appendingPathComponent("f"))
        }
        try fm.createSymbolicLink(at: tree.appendingPathComponent("link"), withDestinationURL: outside)
        try SessionFolder.removeTree(at: tree)
        XCTAssertFalse(fm.fileExists(atPath: tree.path))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("f").path))
    }

    func testAFolderPutInPlaceOfTheEmptiedOneIsNotRemoved() throws {
        let tree = root.appendingPathComponent("tree"), moved = root.appendingPathComponent("moved")
        let parent = try SessionFolder(root)
        let emptied = try SessionFolder.create(at: tree)
        // Swapped between emptying the folder and removing its name.
        try fm.moveItem(at: tree, to: moved)
        try fm.createDirectory(at: tree, withIntermediateDirectories: false)
        XCTAssertThrowsError(try parent.removeEmptied(emptied, named: "tree")) {
            XCTAssertEqual($0 as? SessionFolder.Failure, .replaced)
        }
        XCTAssertTrue(fm.fileExists(atPath: tree.path))
        // The same through a link to the emptied folder itself.
        try fm.removeItem(at: tree)
        try fm.createSymbolicLink(at: tree, withDestinationURL: moved)
        XCTAssertThrowsError(try parent.removeEmptied(emptied, named: "tree"))
        XCTAssertTrue(fm.fileExists(atPath: moved.path))
        try parent.removeEmptied(emptied, named: "moved")
        XCTAssertFalse(fm.fileExists(atPath: moved.path))
    }
}
