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
        XCTAssertNotNil(lock)
        XCTAssertTrue(MeetingStore.isSessionLocked(root))
        XCTAssertNil(MeetingStore.acquireSessionLock(in: root))
        lock?.release()
        XCTAssertFalse(MeetingStore.isSessionLocked(root))
        XCTAssertEqual(try SessionFolder(root).names(), [])
    }

    func testReleasingALockLeavesTheOneNowAtItsPath() throws {
        let dir = root.appendingPathComponent("session"), moved = root.appendingPathComponent("moved")
        _ = try SessionFolder.create(at: dir)
        let first = MeetingStore.acquireSessionLock(in: dir)
        XCTAssertNotNil(first)
        try fm.moveItem(at: dir, to: moved)
        _ = try SessionFolder.create(at: dir)
        let second = MeetingStore.acquireSessionLock(in: dir)
        XCTAssertNotNil(second)

        first?.release()
        XCTAssertTrue(MeetingStore.isSessionLocked(dir))
        XCTAssertNil(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertEqual(try SessionFolder(moved).names(), [])
        second?.release()
        first?.release()
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))
        XCTAssertEqual(try SessionFolder(dir).names(), [])
    }

    func testReleasingALockLeavesAnotherFilePutUnderItsName() throws {
        let folder = try SessionFolder(root)
        let first = try folder.lock("recording.lock")
        try folder.remove("recording.lock")
        let second = try folder.lock("recording.lock")
        XCTAssertNotNil(second)
        first?.release()
        XCTAssertTrue(folder.isLocked("recording.lock"))
        XCTAssertNil(try folder.lock("recording.lock"))
        second?.release()
        XCTAssertEqual(try folder.names(), [])
    }

    func testClearingAStaleLockLeavesOneThatIsHeld() throws {
        let folder = try SessionFolder(root)
        fm.createFile(atPath: root.appendingPathComponent("recording.lock").path, contents: nil)
        XCTAssertTrue(MeetingStore.clearStaleSessionLock(in: root))
        XCTAssertEqual(try folder.names(), [])

        let held = MeetingStore.acquireSessionLock(in: root)
        XCTAssertNotNil(held)
        XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: root))
        XCTAssertNil(AmbientEpisodeArchiver.completeInterruptedEpisode(in: root))
        XCTAssertTrue(MeetingStore.isSessionLocked(root))
        held?.release()
    }

    func testALockThatCannotBeCheckedIsNotCleared() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        let lock = dir.appendingPathComponent("recording.lock")
        let folder = try SessionFolder.create(at: dir)
        XCTAssertTrue(MeetingStore.clearStaleSessionLock(in: dir), "there is none")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o600])

        func assertStays(_ what: String, _ make: () throws -> Void) throws {
            try make()
            var before = stat(), after = stat()
            XCTAssertEqual(lstat(lock.path, &before), 0, what)
            XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: dir), what)
            XCTAssertEqual(lstat(lock.path, &after), 0, what)
            XCTAssertEqual(before.st_ino, after.st_ino, what)
            XCTAssertEqual(before.st_mode, after.st_mode, what)
            XCTAssertEqual(before.st_size, after.st_size, what)
            try fm.removeItem(at: lock)
        }
        try assertStays("mode 000") {
            fm.createFile(atPath: lock.path, contents: nil)
            XCTAssertEqual(chmod(lock.path, 0), 0)
        }
        try assertStays("symlink") { try fm.createSymbolicLink(at: lock, withDestinationURL: outside) }
        try assertStays("hard link") { try fm.linkItem(at: outside, to: lock) }
        try assertStays("not empty") { try folder.write(Data("x".utf8), to: "recording.lock") }
        try assertStays("pipe") { XCTAssertEqual(mkfifo(lock.path, 0o600), 0) }
        try assertStays("folder") { try fm.createDirectory(at: lock, withIntermediateDirectories: false) }
        // A good one that cannot be removed.
        fm.createFile(atPath: lock.path, contents: nil, attributes: [.posixPermissions: 0o600])
        XCTAssertEqual(chmod(dir.path, 0o500), 0)
        let cleared = MeetingStore.clearStaleSessionLock(in: dir)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        XCTAssertFalse(cleared)
        XCTAssertEqual(try folder.names(), ["recording.lock"])
        XCTAssertTrue(fm.fileExists(atPath: outside.path))

        // Nor can anything be said of a session folder that cannot be opened.
        let linked = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: linked, withDestinationURL: dir)
        XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: linked))
        XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: root.appendingPathComponent("missing")))
    }

    func testALockThatCannotBeCheckedCountsAsHeld() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        let lock = dir.appendingPathComponent("recording.lock")
        XCTAssertFalse(MeetingStore.isSessionLocked(dir), "there is no session")
        let folder = try SessionFolder.create(at: dir)
        XCTAssertFalse(MeetingStore.isSessionLocked(dir), "there is no lock")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o600])

        let held = try XCTUnwrap(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertTrue(MeetingStore.isSessionLocked(dir))
        XCTAssertEqual(chmod(lock.path, 0), 0)
        XCTAssertTrue(MeetingStore.isSessionLocked(dir), "held, mode 000")
        held.release()
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))

        func assertHeld(_ what: String, _ make: () throws -> Void) throws {
            try make()
            var before = stat(), after = stat()
            XCTAssertEqual(lstat(lock.path, &before), 0, what)
            XCTAssertTrue(MeetingStore.isSessionLocked(dir), what)
            XCTAssertEqual(lstat(lock.path, &after), 0, what)
            XCTAssertEqual(before.st_ino, after.st_ino, what)
            XCTAssertEqual(before.st_mode, after.st_mode, what)
            try fm.removeItem(at: lock)
            XCTAssertFalse(MeetingStore.isSessionLocked(dir), what)
        }
        try assertHeld("mode 000") {
            fm.createFile(atPath: lock.path, contents: nil)
            XCTAssertEqual(chmod(lock.path, 0), 0)
        }
        try assertHeld("symlink") { try fm.createSymbolicLink(at: lock, withDestinationURL: outside) }
        try assertHeld("symlink to nothing") {
            try fm.createSymbolicLink(at: lock, withDestinationURL: root.appendingPathComponent("missing"))
        }
        try assertHeld("hard link") { try fm.linkItem(at: outside, to: lock) }
        try assertHeld("not empty") { try folder.write(Data("x".utf8), to: "recording.lock") }
        try assertHeld("pipe") { XCTAssertEqual(mkfifo(lock.path, 0o600), 0) }
        try assertHeld("folder") { try fm.createDirectory(at: lock, withIntermediateDirectories: false) }

        // One a crash left is free, and looking at it does not change it.
        fm.createFile(atPath: lock.path, contents: nil, attributes: [.posixPermissions: 0o644])
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))
        XCTAssertEqual(try fm.attributesOfItem(atPath: lock.path)[.posixPermissions] as? Int, 0o644)

        // Nothing can be ruled out in a session folder that cannot be opened.
        let linked = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: linked, withDestinationURL: dir)
        XCTAssertTrue(MeetingStore.isSessionLocked(linked))
        XCTAssertEqual(chmod(dir.path, 0), 0)
        let locked = MeetingStore.isSessionLocked(dir)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        XCTAssertTrue(locked)
    }

    /// Each replacement lands after the old lock file was opened and before it is locked.
    func testALockReplacedWhileItIsCheckedCountsAsHeld() throws {
        let folder = try SessionFolder(root), name = "recording.lock"
        let lock = root.appendingPathComponent(name), aside = root.appendingPathComponent("aside")
        var holder: SessionFolder.Lock?
        let races: [(String, () -> Void)] = [
            ("moved aside, new one held", {
                XCTAssertEqual(rename(lock.path, aside.path), 0)
                holder = try? folder.lock(name)
                XCTAssertNotNil(holder)
            }),
            ("removed, new one held", {
                XCTAssertEqual(unlink(lock.path), 0)
                holder = try? folder.lock(name)
                XCTAssertNotNil(holder)
            }),
            ("moved aside, none in its place", { XCTAssertEqual(rename(lock.path, aside.path), 0) }),
            ("removed, none in its place", { XCTAssertEqual(unlink(lock.path), 0) }),
            ("moved aside, a link to it in its place", {
                XCTAssertEqual(rename(lock.path, aside.path), 0)
                XCTAssertEqual(symlink(aside.path, lock.path), 0)
            }),
        ]
        let checks: [(String, (() -> Void) -> Bool)] = [
            ("isLocked", { folder.isLocked(name, opened: $0) }),
            ("lock", { (try? folder.lock(name, opened: $0)) == nil }),
            ("clearLock", { (try? folder.clearLock(name, opened: $0)) != true }),
        ]
        for (what, race) in races {
            for (check, refuses) in checks {
                fm.createFile(atPath: lock.path, contents: nil, attributes: [.posixPermissions: 0o600])
                XCTAssertTrue(refuses(race), "\(check): \(what)")
                if let held = holder {
                    XCTAssertTrue(MeetingStore.isSessionLocked(root), "\(check): \(what)")
                    XCTAssertTrue(held.release(), "\(check) took the new lock file: \(what)")
                    holder = nil
                }
                for left in try folder.names() { try folder.remove(left) }
            }
        }
    }

    /// Two lock files keep trading places in one step, and the one with the name is always held. So
    /// no answer but "held" is ever right, however the checks and the trades interleave.
    func testALockThatIsAlwaysHeldIsNeverSeenFreeWhileItIsReplaced() throws {
        let folder = try SessionFolder(root), name = "recording.lock"
        let lock = root.appendingPathComponent(name).path, spare = root.appendingPathComponent("spare").path
        var named = open(lock, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        var other = open(spare, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertTrue(named >= 0 && other >= 0)
        XCTAssertEqual(flock(named, LOCK_EX | LOCK_NB), 0)
        defer { close(named); close(other) }

        let tally = NSLock(), done = DispatchGroup()
        var stop = false, wrong: [String: Int] = [:], asked = 0
        for _ in 0..<3 {
            DispatchQueue.global().async(group: done) {
                while !tally.withLock({ stop }) {
                    var seen: [String] = []
                    if !folder.isLocked(name) { seen.append("isLocked") }
                    if !MeetingStore.isSessionLocked(self.root) { seen.append("isSessionLocked") }
                    if let taken = try? folder.lock(name) { seen.append("lock"); taken.release() }
                    tally.withLock { asked += 1; for check in seen { wrong[check, default: 0] += 1 } }
                }
            }
        }
        var trades = 0
        let end = Date().addingTimeInterval(2)
        while Date() < end, tally.withLock({ wrong.isEmpty }) {
            // A check may be holding the spare for a moment.
            guard flock(other, LOCK_EX | LOCK_NB) == 0 else { continue }
            guard renamex_np(spare, lock, UInt32(RENAME_SWAP)) == 0 else { XCTFail("swap: \(errno)"); break }
            _ = flock(named, LOCK_UN)
            swap(&named, &other)
            trades += 1
        }
        tally.withLock { stop = true }
        done.wait()
        XCTAssertEqual(wrong, [:], "after \(trades) trades and \(asked) rounds of checks")
        XCTAssertGreaterThan(trades, 0)
        XCTAssertGreaterThan(asked, 0)
        print("lock trades: \(trades), rounds of checks: \(asked)")
    }

    func testASessionWhoseLockCannotBeCheckedIsNotDeleted() throws {
        let dir = root.appendingPathComponent("session")
        let folder = try SessionFolder.create(at: dir)
        try folder.write(Data("words".utf8), to: "transcript.json")
        let held = try XCTUnwrap(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertEqual(chmod(dir.appendingPathComponent("recording.lock").path, 0), 0)
        for state in ["held", "left by a crash"] {
            XCTAssertThrowsError(try MeetingStore.deleteSession(id: "session", root: root, activeSessionId: ""), state) {
                XCTAssertEqual(($0 as NSError).code, 12, state)
            }
            XCTAssertEqual(try folder.read("transcript.json"), Data("words".utf8), state)
            XCTAssertTrue(fm.fileExists(atPath: dir.path), state)
            guard state == "held" else { break }
            held.release()
            fm.createFile(atPath: dir.appendingPathComponent("recording.lock").path, contents: nil)
            XCTAssertEqual(chmod(dir.appendingPathComponent("recording.lock").path, 0), 0)
        }
    }

    func testALinkedRecordingLockIsRefusedAndItsTargetLeftAlone() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o600])
        _ = try SessionFolder.create(at: dir)
        let lock = dir.appendingPathComponent("recording.lock")
        try fm.createSymbolicLink(at: lock, withDestinationURL: outside)
        XCTAssertNil(MeetingStore.acquireSessionLock(in: dir))

        // Whether or not anyone holds the target.
        XCTAssertTrue(MeetingStore.isSessionLocked(dir))
        XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: dir))
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        // A link to nothing must not make a file where it points.
        try fm.removeItem(at: outside)
        XCTAssertNil(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: dir))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: lock.path), outside.path)
        XCTAssertFalse(fm.fileExists(atPath: outside.path))
    }

    func testARecordingLockThatIsNotAnEmptyFileOfItsOwnIsRefused() throws {
        let outside = root.appendingPathComponent("outside"), dir = root.appendingPathComponent("session")
        let folder = try SessionFolder.create(at: dir)
        let lock = dir.appendingPathComponent("recording.lock")
        fm.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o644])
        try fm.linkItem(at: outside, to: lock)
        XCTAssertNil(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertEqual(try fm.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int, 0o644)

        try folder.write(Data("x".utf8), to: "recording.lock")
        XCTAssertThrowsError(try folder.lock("recording.lock")) {
            XCTAssertEqual($0 as? SessionFolder.Failure, .notALock)
        }
        try folder.remove("recording.lock")
        XCTAssertEqual(mkfifo(lock.path, 0o600), 0)
        XCTAssertNil(MeetingStore.acquireSessionLock(in: dir))

        // One of ours that others could read is taken, and made private.
        try folder.remove("recording.lock")
        fm.createFile(atPath: lock.path, contents: nil, attributes: [.posixPermissions: 0o644])
        let held = MeetingStore.acquireSessionLock(in: dir)
        XCTAssertNotNil(held)
        XCTAssertEqual(try fm.attributesOfItem(atPath: lock.path)[.posixPermissions] as? Int, 0o600)
        held?.release()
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

    func testFoldersAndFilesCanBeUsedUnderAUmaskThatTakesEverything() throws {
        func mode(_ url: URL) throws -> Int? {
            try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        let old = umask(0o777)
        defer { umask(old) }
        let parent = root.appendingPathComponent("new"), dir = parent.appendingPathComponent("session")
        let folder = try SessionFolder.create(at: dir)
        try folder.makeSubfolder("mic").write(Data("x".utf8), to: "f")
        for url in [parent, dir, dir.appendingPathComponent("mic")] { XCTAssertEqual(try mode(url), 0o700) }
        for _ in 0..<2 { try folder.append(Data("+".utf8), to: "log", sync: false) }
        XCTAssertEqual(try folder.read("log"), Data("++".utf8))
        XCTAssertEqual(try mode(dir.appendingPathComponent("mic/f")), 0o600)
        let wav = dir.appendingPathComponent("mic/000000.wav")
        try PCM16WAVFile(creating: wav).append(int16: [1, 2])
        XCTAssertEqual(try PCM16WAVFile.readFloats(from: wav).count, 2)

        // A link under the name is refused, and what it points at keeps its mode.
        let shut = root.appendingPathComponent("shut")
        XCTAssertEqual(mkdir(shut.path, 0o700), 0)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("sys"), withDestinationURL: shut)
        XCTAssertThrowsError(try folder.makeSubfolder("sys"))
        XCTAssertThrowsError(try SessionFolder.create(at: dir.appendingPathComponent("sys")))
        XCTAssertEqual(try mode(shut), 0)
    }

    // MARK: Files changed in place

    func testAWAVFileThatIsLinkedElsewhereIsNeverChanged() throws {
        let outside = root.appendingPathComponent("outside.wav"), dir = root.appendingPathComponent("mic")
        let chunk = dir.appendingPathComponent("chunk.wav")
        _ = try SessionFolder.create(at: dir)
        // As a crash leaves it: a header that says there is no audio, and an odd byte at the end.
        let unfinished = PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: 16_000) + Data([1, 2, 3])
        try unfinished.write(to: outside)

        for symbolic in [false, true] {
            if symbolic {
                try fm.createSymbolicLink(at: chunk, withDestinationURL: outside)
            } else {
                try fm.linkItem(at: outside, to: chunk)
            }
            XCTAssertFalse(PCM16WAVFile.repairHeaderIfNeeded(at: chunk))
            XCTAssertThrowsError(try PCM16WAVFile(creating: chunk))
            XCTAssertEqual(try Data(contentsOf: outside), unfinished)
            try fm.removeItem(at: chunk)
        }
        // Nor through a linked folder, or into something that is not a file.
        let linked = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: linked, withDestinationURL: root)
        XCTAssertFalse(PCM16WAVFile.repairHeaderIfNeeded(at: linked.appendingPathComponent("outside.wav")))
        XCTAssertThrowsError(try PCM16WAVFile(creating: linked.appendingPathComponent("outside.wav")))
        XCTAssertEqual(try Data(contentsOf: outside), unfinished)
        XCTAssertEqual(mkfifo(chunk.path, 0o600), 0)
        XCTAssertFalse(PCM16WAVFile.repairHeaderIfNeeded(at: chunk))
        XCTAssertThrowsError(try PCM16WAVFile(creating: chunk))
        try fm.removeItem(at: chunk)

        // One of its own is repaired, and starts empty when it is made again.
        try unfinished.write(to: chunk)
        XCTAssertTrue(PCM16WAVFile.repairHeaderIfNeeded(at: chunk))
        XCTAssertEqual(try PCM16WAVFile.readFloats(from: chunk).count, 1)
        try PCM16WAVFile(creating: chunk).close()
        XCTAssertEqual(try Data(contentsOf: chunk), PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: 16_000))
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
