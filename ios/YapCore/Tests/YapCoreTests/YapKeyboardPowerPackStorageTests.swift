import XCTest
@testable import YapCore

/// How the keyboard's drawers keep their files: between two processes, against links,
/// against files that are damaged or too large, and behind Privacy Lock.
final class YapKeyboardPowerPackStorageTests: XCTestCase {
    private var base: URL!
    private var folder: URL!
    private var outside: URL!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let files = FileManager.default

    private static let protecting = YapDrawerProtector { _ in true }

    /// Says what it is told to, and can turn on after it was asked a number of times.
    private final class LockSwitch: @unchecked Sendable {
        private let guardLock = NSLock()
        private var isOn = false
        private var offAnswersLeft: Int?
        func set(_ value: Bool) { guardLock.withLock { (isOn, offAnswersLeft) = (value, nil) } }
        func turnOn(afterAnswers count: Int) { guardLock.withLock { (isOn, offAnswersLeft) = (false, count) } }
        func answer() -> Bool {
            guardLock.withLock {
                if let left = offAnswersLeft {
                    if left == 0 { isOn = true } else { offAnswersLeft = left - 1 }
                }
                return isOn
            }
        }
    }

    private let lock = LockSwitch()

    override func setUpWithError() throws {
        base = files.temporaryDirectory.appendingPathComponent("yap-k2s-\(UUID().uuidString)")
        folder = base.appendingPathComponent("container")
        outside = base.appendingPathComponent("outside")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? files.removeItem(at: base)
        UserDefaults().removePersistentDomain(forName: base.lastPathComponent)
    }

    private var clipboard: YapClipboardHistoryStore {
        YapClipboardHistoryStore(containerURL: folder, protector: Self.protecting) { [lock] in lock.answer() }
    }
    private var stickers: YapCustomStickerStore {
        YapCustomStickerStore(containerURL: folder, protector: Self.protecting) { [lock] in lock.answer() }
    }
    private var recents: YapEmojiRecentsStore {
        YapEmojiRecentsStore(containerURL: folder, protector: Self.protecting) { [lock] in lock.answer() }
    }
    private var shared: YapSharedStore {
        YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: base.lastPathComponent),
            enableDarwinNotifications: false
        )
    }

    private func list(in root: URL, wait: TimeInterval = 60) -> YapProtectedJSONFile<[String]> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: root, name: "List", protector: Self.protecting, lockWait: wait),
            name: "list.json", maximumBytes: 64 * 1_024
        )
    }

    private static func png(_ width: Int, _ height: Int, padding: Int = 0) -> Data {
        func big(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(value >> $0 & 0xFF) } }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8)
            + big(width) + big(height) + [8, 6, 0, 0, 0]) + Data(count: padding)
    }

    private func pictureURL(_ sticker: YapCustomSticker) throws -> URL {
        stickers.directory.appendingPathComponent(try XCTUnwrap(sticker.imageFilename))
    }

    private func names(in url: URL) throws -> Set<String> {
        Set(try files.contentsOfDirectory(atPath: url.path))
    }

    private func assertThrows<Result>(
        _ expected: YapDrawerStorageError, _ body: @autoclosure () throws -> Result, _ message: String = "",
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try body(), message, line: line) { error in
            switch error {
            case YapClipboardHistoryError.storage(let reason), YapCustomStickerError.storage(let reason):
                XCTAssertEqual(reason, expected, line: line)
            default:
                XCTAssertEqual(error as? YapDrawerStorageError, expected, line: line)
            }
        }
    }

    // MARK: - 1. Between Threads And Processes

    func testChangesOnManyThreadsAreAllKept() throws {
        let list = list(in: folder)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            _ = try? list.update(default: []) { $0.append("\(index)") }
        }
        XCTAssertEqual(Set(try XCTUnwrap(list.load())).count, 40)
    }

    /// An `flock` belongs to the open file and not to the process, so one taken here on a
    /// second descriptor is what a lock of the other process is.
    func testNothingIsChangedWhileAnotherProcessHasTheLock() throws {
        let list = list(in: folder, wait: 0.05)
        try list.update(default: []) { $0 = ["kept"] }
        let file = open(list.folder.url.appendingPathComponent(".lock").path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(file, 0)
        defer { close(file) }
        XCTAssertEqual(flock(file, LOCK_EX | LOCK_NB), 0)
        assertThrows(.busy, try list.update(default: []) { $0.append("lost") })
        assertThrows(.busy, try list.reset { $0 = [] })
        assertThrows(.busy, try list.load())
        XCTAssertEqual(flock(file, LOCK_UN), 0)
        XCTAssertEqual(try list.load(), ["kept"])
        try list.reset { $0 = [] }
        XCTAssertEqual(try list.load(), [])
    }

    func testTheLockFileOutlivesEveryClear() throws {
        func inode(_ url: URL) throws -> UInt64 {
            var info = stat()
            XCTAssertEqual(lstat(url.appendingPathComponent(".lock").path, &info), 0)
            return info.st_ino
        }
        _ = try clipboard.capture("hello", now: start)
        let clipboardFolder = clipboard.fileURL.deletingLastPathComponent()
        let clipboardLock = try inode(clipboardFolder)
        try Data("damaged".utf8).write(to: clipboard.fileURL)
        try clipboard.clearAll()
        XCTAssertEqual(try inode(clipboardFolder), clipboardLock)

        try stickers.addImage(Self.png(8, 8))
        let stickerLock = try inode(stickers.directory)
        try stickers.deleteAll()
        XCTAssertEqual(try names(in: stickers.directory), [".lock"])
        XCTAssertEqual(try inode(stickers.directory), stickerLock)
    }

    /// Several at once make the lock file of a folder that has none yet. They go around the
    /// lock between threads, as processes do.
    func testTheFirstChangesOfAllCanComeAtOnce() throws {
        let failures = LockedCount()
        for round in 0..<300 {
            let url = folder.appendingPathComponent("round-\(round)")
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
                defer { close(descriptor) }
                let directory = YapDrawerDirectory(descriptor: descriptor, protector: Self.protecting)
                do {
                    close(try directory.lock(until: ProcessInfo.processInfo.systemUptime + 60))
                } catch {
                    failures.add()
                }
            }
        }
        XCTAssertEqual(failures.value, 0)
    }

    private final class LockedCount: @unchecked Sendable {
        private let guardLock = NSLock()
        private var count = 0
        var value: Int { guardLock.withLock { count } }
        func add() { guardLock.withLock { count += 1 } }
    }

    #if os(macOS)
    /// Runs this same test in three more processes, which all add to one list at once.
    func testChangesOfSeveralProcessesAreAllKept() throws {
        let perProcess = 40
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["YAP_DRAWER_CHILD_FOLDER"], let child = environment["YAP_DRAWER_CHILD"] {
            let root = URL(fileURLWithPath: path)
            try Data().write(to: root.appendingPathComponent("ready-\(child)"))
            while !files.fileExists(atPath: root.appendingPathComponent("go").path) { usleep(500) }
            for index in 0..<perProcess {
                try list(in: root).update(default: []) { $0.append("\(child)-\(index)") }
            }
            return
        }
        let children = try (0..<3).map { index in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [
                "-XCTest", "YapCoreTests.YapKeyboardPowerPackStorageTests/testChangesOfSeveralProcessesAreAllKept",
                Bundle(for: Self.self).bundlePath
            ]
            process.environment = environment.merging(
                ["YAP_DRAWER_CHILD_FOLDER": folder.path, "YAP_DRAWER_CHILD": "\(index)"]
            ) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        defer { for child in children where child.isRunning { child.terminate() } }
        let deadline = Date(timeIntervalSinceNow: 120)
        while try names(in: folder).filter({ $0.hasPrefix("ready-") }).count < 3 {
            guard Date() < deadline, children.allSatisfy(\.isRunning) else { return XCTFail("a process did not start") }
            usleep(5_000)
        }
        try Data().write(to: folder.appendingPathComponent("go"))
        for child in children {
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
        }
        XCTAssertEqual(Set(try XCTUnwrap(list(in: folder).load())).count, 3 * perProcess)
    }
    #endif

    // MARK: - 2. Links

    func testALinkInTheFoldersPlaceIsNotFollowed() throws {
        for isDangling in [false, true] {
            let target = outside.appendingPathComponent(isDangling ? "gone" : "here")
            if !isDangling {
                try files.createDirectory(at: target, withIntermediateDirectories: true)
                let item = YapClipboardItem(text: "planted", capturedAt: start)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .secondsSince1970
                try encoder.encode(YapClipboardHistoryStore.Archive(items: [item]))
                    .write(to: target.appendingPathComponent("history.json"))
                try Data("[]".utf8).write(to: target.appendingPathComponent("stickers.json"))
            }
            for name in ["KeyboardClipboard", "KeyboardStickers", "KeyboardDrawers"] {
                let link = folder.appendingPathComponent(name)
                try? files.removeItem(at: link)
                try files.createSymbolicLink(at: link, withDestinationURL: target)
            }
            XCTAssertEqual(clipboard.items(now: start), [])
            assertThrows(.unreadable, try clipboard.capture("hello", now: start))
            assertThrows(.unreadable, try clipboard.clearAll())
            assertThrows(.unreadable, try stickers.addImage(Self.png(8, 8)))
            assertThrows(.unreadable, try stickers.deleteAll())
            assertThrows(.unreadable, try recents.record("🍕", now: start))
            if isDangling {
                XCTAssertFalse(files.fileExists(atPath: target.path))
            } else {
                XCTAssertEqual(try names(in: target), ["history.json", "stickers.json"])
            }
        }
        // The store's own folder.
        let link = base.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        assertThrows(.unreadable, try list(in: link).update(default: []) { $0 = ["a"] })
        XCTAssertEqual(try names(in: outside), ["here"])
    }

    /// `parent` is the link, and the store's folder is somewhere behind it.
    func testALinkAboveTheStoresFolderIsNotFollowed() throws {
        let link = base.appendingPathComponent("parent")
        try files.createDirectory(at: outside.appendingPathComponent("old/deep"), withIntermediateDirectories: true)
        let there = outside.appendingPathComponent("old/deep")
        try list(in: there).update(default: []) { $0 = ["planted"] }
        try YapClipboardHistoryStore(containerURL: there, protector: Self.protecting) { false }.capture("planted", now: start)
        let settings = there.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        try JSONEncoder().encode(YapSettings(privacyLockEnabled: false)).write(to: settings)

        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        for path in ["new", "new/deeper/still", "old", "old/deep", "old/deep/new"] {
            let root = link.appendingPathComponent(path)
            let store = YapClipboardHistoryStore(containerURL: root, protector: Self.protecting) { false }
            assertThrows(.unreadable, try store.capture("hello", now: start))
            assertThrows(.unreadable, try store.clearAll())
            XCTAssertEqual(store.items(now: start), [], path)
            assertThrows(.unreadable, try list(in: root).update(default: []) { $0 = ["a"] })
            assertThrows(.unreadable, try list(in: root).load())
        }
        XCTAssertEqual(try list(in: there).load(), ["planted"])
        XCTAssertEqual(try names(in: outside), ["old"])
        XCTAssertEqual(try names(in: outside.appendingPathComponent("old")), ["deep"])
        XCTAssertEqual(try names(in: there), ["List", "KeyboardClipboard", settings.lastPathComponent])
        // What the shared store has behind a link does not count either.
        let behind = YapSharedStore(
            customContainerURL: link.appendingPathComponent("old/deep"),
            customDefaults: UserDefaults(suiteName: base.lastPathComponent), enableDarwinNotifications: false
        )
        XCTAssertTrue(YapDrawerSharedFiles(store: behind).isPrivacyLocked)

        try files.removeItem(at: link)
        let gone = outside.appendingPathComponent("gone")
        try files.createSymbolicLink(at: link, withDestinationURL: gone)
        assertThrows(.unreadable, try list(in: link.appendingPathComponent("new")).update(default: []) { $0 = ["a"] })
        XCTAssertFalse(files.fileExists(atPath: gone.path))

        // A link whose name only the system tells from what follows it.
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        let accented = URL(fileURLWithPath: link.path + "/\u{301}new")
        assertThrows(.unreadable, try list(in: accented).update(default: []) { $0 = ["a"] })
        XCTAssertEqual(try names(in: outside), ["old"])
    }

    func testMissingFoldersAreMadeOneByOne() throws {
        let root = folder.appendingPathComponent("a/b/c")
        let list = list(in: root)
        XCTAssertNil(try list.load())
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("a").path))
        try list.update(default: []) { $0 = ["kept"] }
        XCTAssertEqual(try list.load(), ["kept"])
        for path in ["a", "a/b", "a/b/c", "a/b/c/List"] {
            var info = stat()
            XCTAssertEqual(lstat(folder.appendingPathComponent(path).path, &info), 0, path)
            XCTAssertEqual(info.st_mode & 0o7777, 0o700, path)
        }
        // A file on the way.
        try Data().write(to: folder.appendingPathComponent("file"))
        let behind = self.list(in: folder.appendingPathComponent("file/new"))
        assertThrows(.unreadable, try behind.update(default: []) { $0 = ["a"] })
    }

    func testOpeningFoldersLeavesNoDescriptorOpen() throws {
        func count() -> Int { (0..<Int32(1_024)).filter { fcntl($0, F_GETFD) >= 0 }.count }
        let link = base.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        let before = count()
        for index in 0..<40 {
            try list(in: folder.appendingPathComponent("\(index)/a/b")).update(default: []) { $0 = ["a"] }
            _ = try? list(in: link.appendingPathComponent("a")).update(default: []) { $0 = ["a"] }
        }
        // Other threads of the test process may have opened a few.
        XCTAssertLessThan(count(), before + 20)
    }

    func testOnlyTheSystemsOwnLinksAreWrittenOut() throws {
        for (path, expected) in [
            ("/var", "/private/var"), ("/var/mobile/a", "/private/var/mobile/a"), ("/tmp", "/private/tmp"),
            ("/tmp/a", "/private/tmp/a"), ("/varfoo/a", "/varfoo/a"), ("/tmpfoo", "/tmpfoo"),
            ("/data/var/a", "/data/var/a"), ("/a/tmp", "/a/tmp"), ("/private/var/a", "/private/var/a"),
            ("/etc/a", "/etc/a"), ("/Var/a", "/Var/a"), ("/a/..b/c..", "/a/..b/c..")
        ] {
            let names = try YapDrawerFolder.names(of: URL(fileURLWithPath: path))
            XCTAssertEqual("/" + names.joined(separator: "/"), expected)
        }
    }

    func testAPathThatGoesUpIsRefused() throws {
        for url in [
            URL(fileURLWithPath: folder.path + "/../outside"), URL(fileURLWithPath: folder.path + "/new/.."),
            // To Swift, "/" and the accent are one character.
            URL(fileURLWithPath: folder.path + "/../\u{301}a"), URL(fileURLWithPath: folder.path + "/new/../\u{301}a"),
            URL(fileURLWithPath: "../outside", relativeTo: folder), folder.appendingPathComponent("../outside"),
            URL(string: "file://\(folder.path)/%2E%2E/outside")!, URL(string: "https://example.com/a")!
        ] {
            assertThrows(.unreadable, try list(in: url).update(default: []) { $0 = ["a"] })
        }
        XCTAssertEqual(try names(in: outside), [])
    }

    /// `URL.path` gives a NUL as "%00", so looking for one there finds nothing.
    func testAPathWithANULInItIsRefused() throws {
        let top = URL(fileURLWithPath: "/tmp/")
        for url in [
            URL(fileURLWithPath: "/tmp/\0foo"), URL(string: "file:///tmp/%00foo")!,
            URL(string: "file:///tmp/foo%00")!, URL(string: "file:///tmp/foo%00/a")!,
            URL(fileURLWithPath: "/\0"), top.appendingPathComponent("a\0b"),
            URL(fileURLWithPath: "a\0b", relativeTo: top), URL(string: "%00a", relativeTo: top)!,
            URL(fileURLWithPath: "a", relativeTo: URL(fileURLWithPath: "/tmp/\0b/"))
        ] {
            assertThrows(.unreadable, try YapDrawerFolder.names(of: url), url.absoluteString)
        }
        // And nothing is made for one, under any name.
        for url in [URL(fileURLWithPath: folder.path + "/\0new"), URL(string: "file://\(folder.path)/%00new")!] {
            assertThrows(.unreadable, try list(in: url).update(default: []) { $0 = ["a"] })
            assertThrows(.unreadable, try list(in: url).load())
        }
        XCTAssertEqual(try names(in: folder), [])
        // A folder that is really called "%00foo" has no NUL in its name.
        for url in [URL(fileURLWithPath: "/tmp/%00foo"), URL(string: "file:///tmp/%2500foo")!] {
            XCTAssertEqual(try YapDrawerFolder.names(of: url), ["private", "tmp", "%00foo"])
        }
    }

    func testAPathThatHidesWhereItLeadsIsRefused() throws {
        let base = URL(string: "file:///tmp/x/../b/")!
        for url in [
            URL(fileURLWithPath: "/tmp/../\u{301}escape"), URL(string: "file:///tmp/../%CC%81escape")!,
            // A "/" that `path` leaves encoded, and a `..` that is gone from the absolute path.
            URL(string: "file:///tmp/a%2F..%2Fb")!, URL(string: "file:///tmp/a%2Fb")!,
            URL(string: "a", relativeTo: base)!, URL(fileURLWithPath: "a", relativeTo: base),
            // Not UTF-8: `path` is empty, which would be the top of the disk.
            URL(string: "file:///tmp/%FFfoo")!, URL(string: "file:///tmp/%FF%00foo")!, URL(fileURLWithPath: "/"),
            URL(string: "file:///.")!
        ] {
            assertThrows(.unreadable, try YapDrawerFolder.names(of: url), url.absoluteString)
        }
        let plain = "/data/Application Support/e\u{301}#?%/a"
        XCTAssertEqual(
            try YapDrawerFolder.names(of: URL(fileURLWithPath: plain)).map { Array($0.utf8) },
            plain.split(separator: "/").map { Array($0.utf8) }
        )
    }

    func testALinkInAFilesPlaceIsNotFollowed() throws {
        _ = try clipboard.capture("hello", now: start)
        let planted = try Data(contentsOf: clipboard.fileURL)
        let sticker = try stickers.addImage(Self.png(8, 8))
        try recents.record("🍕", now: start)
        for isDangling in [false, true] {
            let target = outside.appendingPathComponent(isDangling ? "gone" : "here")
            func link(_ url: URL, to contents: Data) throws {
                if !isDangling { try contents.write(to: target) }
                try? files.removeItem(at: url)
                try files.createSymbolicLink(at: url, withDestinationURL: target)
            }
            func assertTarget(_ contents: Data, line: UInt = #line) {
                XCTAssertEqual(try? Data(contentsOf: target), isDangling ? nil : contents, line: line)
            }
            try link(clipboard.fileURL, to: planted)
            XCTAssertEqual(clipboard.items(now: start), [])
            assertThrows(.unreadable, try clipboard.capture("more", now: start))
            assertTarget(planted)
            // The link goes, and what it leads to stays.
            try clipboard.clearAll()
            assertTarget(planted)
            XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: clipboard.fileURL.path))

            try link(recents.fileURL, to: Data(#"{"entries":[]}"#.utf8))
            assertThrows(.unreadable, try recents.record("🍕", now: start))
            assertTarget(Data(#"{"entries":[]}"#.utf8))

            // The picture that belongs there, so that only the link is wrong with it.
            try link(pictureURL(sticker), to: Self.png(8, 8))
            XCTAssertNil(stickers.imageData(for: sticker))
            assertTarget(Self.png(8, 8))
        }
        try stickers.delete(id: sticker.id)
        XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: pictureURL(sticker).path))
        XCTAssertTrue(files.fileExists(atPath: outside.appendingPathComponent("here").path))
        // One in the lock's place would lock another file than the other process does.
        let lockURL = clipboard.fileURL.deletingLastPathComponent().appendingPathComponent(".lock")
        try files.removeItem(at: lockURL)
        try files.createSymbolicLink(at: lockURL, withDestinationURL: outside.appendingPathComponent("lock"))
        assertThrows(.unreadable, try clipboard.capture("more", now: start))
        XCTAssertFalse(files.fileExists(atPath: outside.appendingPathComponent("lock").path))
    }

    // MARK: - 3. Protection

    func testEveryDrawerFileIsCompleteUnlessOpen() throws {
        let probe = open(folder.path, O_RDONLY)
        defer { close(probe) }
        try XCTSkipUnless(YapDrawerProtector.disk.protect(probe), "this disk has no protection classes")
        // Another class than the one asked for, so that nothing is right by inheritance.
        XCTAssertEqual(fcntl(probe, F_SETPROTECTIONCLASS, 3), 0)

        let store = shared
        _ = try YapClipboardHistoryStore(store: store).capture("hello", now: start)
        try YapCustomStickerStore(store: store).addImage(Self.png(8, 8))
        try YapEmojiRecentsStore(store: store).record("🍕", now: start)
        try store.updateKeyboardPowerPackPreferences { $0.hapticProfile = .whisper }
        var checked: Set<String> = []
        for name in ["KeyboardClipboard", "KeyboardStickers", "KeyboardDrawers"] {
            let directory = folder.appendingPathComponent(name)
            for file in try names(in: directory) {
                let descriptor = open(directory.appendingPathComponent(file).path, O_RDONLY)
                defer { close(descriptor) }
                XCTAssertEqual(fcntl(descriptor, F_GETPROTECTIONCLASS), 2, "\(name)/\(file)")
                checked.insert(file.hasSuffix(".png") ? "picture" : file)
            }
        }
        XCTAssertEqual(
            checked, [".lock", "history.json", "stickers.json", "picture", "emoji-recents.json", "preferences.json"]
        )
    }

    /// One that was made before it could be protected, or by an older Yap.
    func testALockFileThatWasThereIsProtectedToo() throws {
        let probe = open(folder.path, O_RDONLY)
        defer { close(probe) }
        try XCTSkipUnless(fcntl(probe, F_SETPROTECTIONCLASS, 3) == 0
            && fcntl(probe, F_GETPROTECTIONCLASS) == 3, "this disk has no protection classes")
        let directory = folder.appendingPathComponent("KeyboardClipboard")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent(".lock")
        XCTAssertTrue(files.createFile(atPath: lockURL.path, contents: nil))
        let file = open(lockURL.path, O_RDONLY)
        defer { close(file) }
        XCTAssertEqual(fcntl(file, F_SETPROTECTIONCLASS, 3), 0)
        XCTAssertEqual(fcntl(file, F_GETPROTECTIONCLASS), 3)
        _ = try YapClipboardHistoryStore(containerURL: folder) { false }.capture("hello", now: start)
        XCTAssertEqual(fcntl(file, F_GETPROTECTIONCLASS), 2)
    }

    /// The disk refuses for one of the three alone, and nothing is kept.
    func testNothingIsKeptWhenAnyPartCannotBeProtected() throws {
        @Sendable func kind(_ file: Int32) -> String {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(file, F_GETPATH, &path) == 0 else { return "" }
            let name = (String(cString: path) as NSString).lastPathComponent
            return name.hasPrefix(".unfinished-") ? "file" : name == ".lock" ? "lock" : "folder"
        }
        for refused in ["folder", "lock", "file"] {
            for isThere in [false, true] {
                let root = folder.appendingPathComponent("\(refused)-\(isThere)")
                if isThere { try list(in: root).update(default: []) { $0 = ["kept"] } }
                let refusing = YapProtectedJSONFile<[String]>(
                    folder: YapDrawerFolder(
                        root: root, name: "List", protector: YapDrawerProtector { kind($0) != refused }, lockWait: 1
                    ),
                    name: "list.json", maximumBytes: 1_024
                )
                assertThrows(.notSaved, try refusing.update(default: []) { $0.append("lost") })
                XCTAssertEqual(try list(in: root).load(), isThere ? ["kept"] : nil, refused)
                // The lock was let go of.
                try list(in: root).update(default: []) { $0.append("more") }
            }
        }
    }

    func testOnlyADiskWithoutClassesMayRefuse() {
        typealias Answer = YapDrawerProtector.Answer
        func isProtected(_ before: Answer, _ set: Answer, _ after: Answer, allowed: Bool) -> Bool {
            var answers = [before, after]
            return YapDrawerProtector.isProtected(
                current: { answers.removeFirst() }, set: { set }, allowsDisksWithoutClasses: allowed
            )
        }
        for allowed in [false, true] {
            XCTAssertTrue(isProtected(.value(2), .error(EIO), .error(EIO), allowed: allowed))
            XCTAssertTrue(isProtected(.value(3), .value(0), .value(2), allowed: allowed))
            // It said yes, and it is another class.
            XCTAssertFalse(isProtected(.value(3), .value(0), .value(3), allowed: allowed))
            for code in [EPERM, EACCES, EIO, EBADF, ENOSPC, EROFS] {
                XCTAssertFalse(isProtected(.value(3), .error(code), .value(3), allowed: allowed))
                XCTAssertFalse(isProtected(.value(3), .value(0), .error(code), allowed: allowed))
            }
            for code in [ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL] {
                XCTAssertEqual(isProtected(.error(code), .error(code), .error(code), allowed: allowed), allowed)
                XCTAssertEqual(isProtected(.error(code), .value(0), .error(code), allowed: allowed), allowed)
            }
        }
    }

    func testTheClipboardFolderIsKeptOutOfBackups() throws {
        _ = try clipboard.capture("hello", now: start)
        let directory = clipboard.fileURL.deletingLastPathComponent()
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: - 4. Damaged And Too Large

    func testDamagedAndOversizedFilesAreNotReadAsEmpty() throws {
        _ = try clipboard.capture("hello", now: start)
        try stickers.addText("hello")
        try recents.record("🍕", now: start)
        let list = list(in: folder)
        try list.update(default: []) { $0 = ["kept"] }

        // Whole and valid, and longer than the drawer would ever write.
        let padded = try Data(contentsOf: clipboard.fileURL) + Data(repeating: 0x20, count: 4 * 1_024 * 1_024)
        let cases: [(Data, YapDrawerStorageError)] = [
            (Data("{\"items\":[{\"te".utf8), .corrupt), (Data(), .corrupt), (padded, .oversized)
        ]
        for (contents, error) in cases {
            try contents.write(to: clipboard.fileURL)
            XCTAssertEqual(clipboard.items(now: start), [])
            assertThrows(error, try clipboard.capture("new", now: start))
            assertThrows(error, try clipboard.clearUnpinned())
            assertThrows(error, try clipboard.setTimeToLive(3_600, now: start))
            XCTAssertEqual(try Data(contentsOf: clipboard.fileURL), contents)
            // What the user asked to be gone is gone, and the drawer works again.
            try clipboard.clearAll()
            XCTAssertFalse(files.fileExists(atPath: clipboard.fileURL.path))
            _ = try clipboard.capture("new", now: start)
            XCTAssertEqual(clipboard.items(now: start).map(\.text), ["new"])
        }

        let stickersURL = stickers.directory.appendingPathComponent("stickers.json")
        try Data("[1]".utf8).write(to: stickersURL)
        assertThrows(.corrupt, try stickers.addText("new"))
        assertThrows(.corrupt, try stickers.addImage(Self.png(8, 8)))
        XCTAssertEqual(try Data(contentsOf: stickersURL), Data("[1]".utf8))
        try stickers.deleteAll()
        XCTAssertEqual(try stickers.addText("new").text, "new")

        // Valid JSON with entries of another kind.
        try Data(#"{"entries":"x"}"#.utf8).write(to: recents.fileURL)
        assertThrows(.corrupt, try recents.record("🍕", now: start))
        XCTAssertEqual(try Data(contentsOf: recents.fileURL), Data(#"{"entries":"x"}"#.utf8))
        try recents.clear()
        XCTAssertEqual(try recents.record("🍕", now: start).recent, ["🍕"])

        // Nothing is written that would not be read again.
        assertThrows(.oversized, try list.update(default: []) { $0.append(String(repeating: "a", count: 64 * 1_024)) })
        XCTAssertEqual(try list.load(), ["kept"])
    }

    /// A file that has grown since it was measured is read to one byte past the limit.
    func testReadingStopsAtTheLimit() throws {
        let url = folder.appendingPathComponent("grown")
        try Data(count: 200_000).write(to: url)
        for (limit, end) in [(100_000, 100_001), (199_999, 200_000)] {
            let file = open(url.path, O_RDONLY)
            defer { close(file) }
            assertThrows(.oversized, try YapDrawerDirectory.bytes(of: file, maximumBytes: limit))
            XCTAssertEqual(lseek(file, 0, SEEK_CUR), off_t(end))
        }
        let file = open(url.path, O_RDONLY)
        defer { close(file) }
        XCTAssertEqual(try YapDrawerDirectory.bytes(of: file, maximumBytes: 200_000).count, 200_000)
    }

    // MARK: - 5. Privacy Lock

    func testRecentsAreNeitherKeptNorShownWithPrivacyLockOn() throws {
        try recents.record("🍕", now: start)
        let before = try Data(contentsOf: recents.fileURL)
        lock.set(true)
        XCTAssertEqual(recents.load().entries, [])
        XCTAssertEqual(try recents.record("🚗", now: start).entries, [])
        XCTAssertEqual(try Data(contentsOf: recents.fileURL), before)
        XCTAssertEqual(try recents.setPreferredSkinTone(.dark).entries, [])
        lock.set(false)
        XCTAssertEqual(recents.load().recent, ["🍕"])
    }

    /// Asked for before the wait for the other process, and turned on during it.
    func testALockTurnedOnDuringAChangeCounts() throws {
        try recents.record("🍕", now: start)
        _ = try clipboard.capture("before", now: start)
        let saved = [try Data(contentsOf: recents.fileURL), try Data(contentsOf: clipboard.fileURL)]
        lock.turnOn(afterAnswers: 1)
        XCTAssertEqual(try recents.record("🚗", now: start).entries, [])
        lock.turnOn(afterAnswers: 1)
        XCTAssertEqual(try clipboard.capture("during", now: start), .privacyLocked)
        lock.turnOn(afterAnswers: 1)
        XCTAssertEqual(clipboard.items(now: start), [])
        lock.turnOn(afterAnswers: 1)
        XCTAssertThrowsError(try stickers.addText("during")) {
            XCTAssertEqual($0 as? YapCustomStickerError, .privacyLocked)
        }
        XCTAssertEqual([try Data(contentsOf: recents.fileURL), try Data(contentsOf: clipboard.fileURL)], saved)
        lock.set(false)
        XCTAssertEqual(stickers.stickers(), [])
    }

    /// `YapSharedStore` has Privacy Lock on when it cannot read its settings. The drawers are
    /// locked by a file they will not read, too: one that is far larger than Yap writes.
    func testEveryDrawerIsLockedWhileTheSettingsCannotBeRead() throws {
        let store = shared
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        store.saveHistory([YapDictationItem(rawText: "said", formattedText: "said", createdAt: start)])
        // This disk's own protection, where it has any: only what is read matters here.
        _ = try clipboard.capture("copied", now: start)
        try stickers.addText("sticker")
        try recents.record("🍕", now: start)
        func shown() -> [Int] {
            [
                YapClipboardHistoryStore(store: store).items(now: start).count,
                YapCustomStickerStore(store: store).stickers().count,
                YapEmojiRecentsStore(store: store).load().entries.count,
                YapKeyboardDictationFeed.load(from: store).dictations.count
            ]
        }
        XCTAssertEqual(shown(), [1, 1, 1, 1])
        let settings = folder.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let valid = try Data(contentsOf: settings)
        let tooLarge = valid + Data(repeating: 0x20, count: YapDrawerSharedFiles.maximumBytes)
        for (contents, isDamaged) in [(Data("{".utf8), true), (Data(), true), (tooLarge, false)] {
            try contents.write(to: settings)
            XCTAssertEqual(store.loadPrivacyLockEnabled(), isDamaged)
            XCTAssertEqual(shown(), [0, 0, 0, 0])
        }
        try valid.write(to: settings)
        XCTAssertEqual(shown(), [1, 1, 1, 1])
        // Never written to a file: the store's own copy says that Privacy Lock is on.
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        try files.removeItem(at: settings)
        XCTAssertEqual(shown(), [0, 0, 0, 0])
    }

    // MARK: - 6. Pictures

    func testAPictureIsCheckedAgainWhenItIsRead() throws {
        let whole = Self.png(64, 32, padding: 100)
        let sticker = try stickers.addImage(whole)
        let url = try pictureURL(sticker)
        XCTAssertEqual(stickers.imageData(for: sticker), whole)
        let replacements = [
            Self.png(64, 32, padding: YapCustomStickerStore.maximumImageBytes + 1 - Self.png(64, 32).count),
            Self.png(20_000, 32, padding: 100), Self.png(65, 32, padding: 100), Self.png(64, 32, padding: 101),
            Data(count: whole.count), Data()
        ]
        XCTAssertEqual(replacements[0].count, 524_289)
        for replacement in replacements {
            try replacement.write(to: url)
            XCTAssertNil(stickers.imageData(for: sticker), "\(replacement.count) bytes")
        }
        // Even where the list was changed to go with it.
        try replacements[0].write(to: url)
        var agreeing = sticker
        agreeing.content = .image(format: .png, pixelWidth: 64, pixelHeight: 32, byteCount: 524_289)
        XCTAssertNil(stickers.imageData(for: agreeing))
        try replacements[1].write(to: url)
        agreeing.content = .image(format: .png, pixelWidth: 20_000, pixelHeight: 32, byteCount: whole.count)
        XCTAssertNil(stickers.imageData(for: agreeing))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode([agreeing]).write(to: stickers.directory.appendingPathComponent("stickers.json"))
        XCTAssertEqual(stickers.stickers(), [])

        try whole.write(to: url)
        XCTAssertEqual(stickers.imageData(for: sticker), whole)
    }

    func testAllPicturesTogetherAreLimitedByWhatIsOnTheDisk() throws {
        let sticker = try stickers.addImage(Self.png(8, 8))
        // The list still says 29 bytes.
        let handle = try FileHandle(forWritingTo: pictureURL(sticker))
        try handle.truncate(atOffset: UInt64(YapCustomStickerStore.maximumTotalImageBytes - 100))
        try handle.close()
        XCTAssertThrowsError(try stickers.addImage(Self.png(8, 8, padding: 200))) {
            XCTAssertEqual($0 as? YapCustomStickerError, .storageFull)
        }
        XCTAssertEqual(stickers.stickers().count, 1)
        XCTAssertEqual(try names(in: stickers.directory).filter { $0.hasSuffix(".png") }.count, 1)
        try stickers.delete(id: sticker.id)
        try stickers.addImage(Self.png(8, 8, padding: 200))
    }

    func testPicturesNoStickerHasAreDeletedAndLinksAreNotFollowed() throws {
        let kept = try stickers.addImage(Self.png(8, 8))
        let directory = stickers.directory
        let secret = outside.appendingPathComponent("secret.png")
        try Self.png(8, 8).write(to: secret)
        let orphan = "\(UUID().uuidString).png"
        // More than there is room for, so that it also must not be counted.
        XCTAssertTrue(files.createFile(atPath: directory.appendingPathComponent(orphan).path, contents: nil))
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent(orphan))
        try handle.truncate(atOffset: UInt64(YapCustomStickerStore.maximumTotalImageBytes))
        try handle.close()
        let link = "\(UUID().uuidString).jpg"
        try files.createSymbolicLink(at: directory.appendingPathComponent(link), withDestinationURL: secret)
        try Data("half".utf8).write(to: directory.appendingPathComponent(".unfinished-\(UUID().uuidString)"))
        try Data("not ours".utf8).write(to: directory.appendingPathComponent("notes.txt"))

        let added = try stickers.addImage(Self.png(16, 16))
        XCTAssertEqual(try names(in: directory), [
            ".lock", "stickers.json", "notes.txt", try XCTUnwrap(kept.imageFilename), try XCTUnwrap(added.imageFilename)
        ])
        XCTAssertEqual(try Data(contentsOf: secret), Self.png(8, 8))

        // With no list to go by, no picture is an orphan.
        try Data("{".utf8).write(to: directory.appendingPathComponent("stickers.json"))
        assertThrows(.corrupt, try stickers.addImage(Self.png(8, 8)))
        XCTAssertEqual(stickers.imageData(for: kept), Self.png(8, 8))
        try stickers.deleteAll()
        XCTAssertEqual(try names(in: directory), [".lock"])
    }

    // MARK: - 7. Dictation Feed

    func testTheFeedIsEmptyWhenTheDictationsCannotBeRead() throws {
        let store = shared
        store.saveHistory([YapDictationItem(rawText: "stale", formattedText: "stale", createdAt: start)])
        XCTAssertEqual(YapKeyboardDictationFeed.load(from: store).dictations.map(\.text), ["stale"])
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent(YapDrawerSharedFiles.syncStateName).path))
        let history = folder.appendingPathComponent(YapDrawerSharedFiles.historyName)
        let valid = try Data(contentsOf: history)
        let planted = outside.appendingPathComponent("history.json")
        try valid.write(to: planted)
        for contents in [Data("[{".utf8), Data(), valid + Data(repeating: 0x20, count: YapDrawerSharedFiles.maximumBytes)] {
            try contents.write(to: history)
            // The copy in `UserDefaults` is still there.
            XCTAssertNotEqual(store.loadHistory().count, 0)
            XCTAssertEqual(YapKeyboardDictationFeed.load(from: store), .empty)
        }
        try files.removeItem(at: history)
        XCTAssertEqual(YapKeyboardDictationFeed.load(from: store).dictations, [])
        try files.createSymbolicLink(at: history, withDestinationURL: planted)
        XCTAssertEqual(YapKeyboardDictationFeed.load(from: store), .empty)
    }

    func testTheFeedLooksNoFurtherThanItsLimit() {
        let limit = YapKeyboardDictationFeed.maximumScanned
        func dictation(_ index: Int) -> YapDictationItem {
            let text = index == limit ? "beyond" : "words \(index)"
            return YapDictationItem(
                rawText: text, formattedText: text, createdAt: start.addingTimeInterval(index == limit ? 9_999 : 0)
            )
        }
        let snippets = (0...limit).map { YapSnippet(label: $0 == limit ? "A" : "B", trigger: "t", expansion: "e\($0)") }
        let feed = YapKeyboardDictationFeed.make(
            dictations: (0...limit).map(dictation), snippets: snippets, isPrivacyLocked: false
        )
        XCTAssertEqual(feed.items.count, 25)
        XCTAssertFalse(feed.dictations.contains { $0.text == "beyond" })
        XCTAssertFalse(feed.snippets.contains { $0.title == "A" })
    }

    // MARK: - 8. Glide Trail

    func testNoTimeMakesATrailThatIsNotANumber() {
        let huge = Double.greatestFiniteMagnitude
        for shape in YapGlideTrailShape.allCases {
            for (first, now) in [(huge, huge), (huge, .infinity), (huge, .nan), (-huge, -huge), (1, huge), (1, .infinity), (1, .nan)] {
                let trail = YapGlideTrailGeometry()
                for index in 0..<30 { trail.append(CGPoint(x: 10 + Double(index) * 8, y: 40), at: first) }
                trail.update(style: YapGlideTrailStyle(shape: shape), now: now)
                XCTAssertFalse(trail.nodes.isEmpty)
                if first == now, !shape.isContinuous { XCTAssertGreaterThan(trail.marks.count, 3) }
                for node in trail.nodes + trail.marks.map(\.node) {
                    XCTAssertTrue((0...1).contains(node.alpha), "\(shape) \(first) \(now) \(node.alpha)")
                    XCTAssertTrue((0...1).contains(node.speed) && (0...1).contains(node.progress))
                    XCTAssertTrue((0...12).contains(node.halfWidth))
                    XCTAssertTrue(node.center.x.isFinite && node.center.y.isFinite)
                }
                for point in trail.outline + trail.core + trail.marks.flatMap({ [$0.start, $0.end] }) {
                    XCTAssertTrue(point.x.isFinite && point.y.isFinite)
                }
                XCTAssertTrue(trail.bounds.width.isFinite && trail.bounds.height.isFinite)
            }
        }
        for now in [huge, -huge, .infinity, -.infinity, .nan, 0, 1.3] {
            for distance in [CGFloat(0), 50, .infinity, .nan] {
                XCTAssertTrue((0.549...1.001).contains(YapGlideTrailGeometry.pulse(distance: distance, now: now)))
            }
        }
        // The same wave as before at an ordinary time: strongest every 0.4 s.
        XCTAssertEqual(YapGlideTrailGeometry.pulse(distance: 0, now: 800), 1, accuracy: 0.001)
        XCTAssertEqual(YapGlideTrailGeometry.pulse(distance: 0, now: 800.2), 0.55, accuracy: 0.001)
    }
}
