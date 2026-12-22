import Foundation
import XCTest
@testable import YapCore

/// Settings that are there and cannot be read have Privacy Lock on, wherever Yap reads them:
/// the app, its keyboard and the keyboard's sandbox in the app all go through `loadSettings`.
final class YapSettingsFailClosedTests: XCTestCase {
    private static let key = "yap.shared.settings.v1"
    private var folder: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var store: YapSharedStore!
    private var file: URL { folder.appendingPathComponent("\(Self.key).json") }

    override func setUpWithError() throws {
        suite = "yap-settings-fail-closed-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
    }

    override func tearDown() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }

    private func saved(locked: Bool) throws -> Data {
        store.saveSettings(YapSettings(privacyLockEnabled: locked, autoCopyDictations: true))
        return try Data(contentsOf: file)
    }

    private func assertLocked(_ why: String, line: UInt = #line) {
        XCTAssertTrue(store.loadSettings().privacyLockEnabled, why, line: line)
        XCTAssertTrue(store.loadPrivacyLockEnabled(), why, line: line)
        XCTAssertTrue(YapDrawerSharedFiles(store: store).isPrivacyLocked, why, line: line)
        XCTAssertFalse(store.isPrivacyLockConfirmedOff(), "\(why): a send would be timed", line: line)
    }

    func testANewInstallIsNotLocked() {
        XCTAssertEqual(store.loadSettings(), YapSettings())
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "reading writes nothing")
        // Nor one whose folder is not there either.
        try? FileManager.default.removeItem(at: folder)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
    }

    func testSettingsThatCanBeReadAreHonored() throws {
        for locked in [false, true] {
            _ = try saved(locked: locked)
            XCTAssertEqual(store.loadSettings().privacyLockEnabled, locked)
            XCTAssertTrue(store.loadSettings().autoCopyDictations)
            XCTAssertEqual(YapDrawerSharedFiles(store: store).isPrivacyLocked, locked)
            XCTAssertEqual(store.isPrivacyLockConfirmedOff(), !locked)
        }
    }

    func testDamagedSettingsAreLocked() throws {
        let good = try saved(locked: false)
        let text = String(decoding: good, as: UTF8.self)
        func with(_ lock: String) -> Data {
            Data(text.replacingOccurrences(of: "\"privacyLockEnabled\" : false", with: lock).utf8)
        }
        XCTAssertEqual(with("\"privacyLockEnabled\" : false"), good)
        let damaged: [(String, Data)] = [
            ("empty", Data()), ("not JSON", Data("{ not json".utf8)), ("no object", Data("[]".utf8)),
            ("cut off in the middle", good.prefix(good.count / 2)), ("cut off at the end", good.dropLast(1)),
            ("nothing but zeros", Data(count: good.count)), ("more after it", good + Data("}".utf8)),
            ("a lock that is a word", with("\"privacyLockEnabled\" : \"no\"")),
            ("a lock that is null", with("\"privacyLockEnabled\" : null")),
            ("a lock under another name", with("\"privacyLockEnabledX\" : false")),
            ("two locks", with("\"privacyLockEnabled\" : false, \"privacyLockEnabled\" : true")),
        ]
        for (why, data) in damaged {
            for mirror in [nil, good, data] {
                try data.write(to: file)
                defaults.set(mirror, forKey: Self.key)
                assertLocked(why)
                XCTAssertEqual(try Data(contentsOf: file), data, "\(why): reading does not write")
            }
        }
        // The other settings come from the copy that can still be read.
        try Data("{".utf8).write(to: file)
        defaults.set(good, forKey: Self.key)
        XCTAssertTrue(store.loadSettings().autoCopyDictations)
    }

    func testSettingsThatCannotBeOpenedAreLocked() throws {
        let good = try saved(locked: false)
        // Kept from being read.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertThrowsError(try Data(contentsOf: file))
        assertLocked("no permission, with an unlocked copy in the defaults")
        defaults.removeObject(forKey: Self.key)
        assertLocked("no permission")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertFalse(store.loadPrivacyLockEnabled(), "and unlocked once it can be read again")

        // A folder that nobody may look into: whether there is a file cannot be told.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        assertLocked("a closed folder")
        defaults.set(good, forKey: Self.key)
        assertLocked("a closed folder, with an unlocked copy in the defaults")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)

        // A folder in its place, and a pipe, which must not be waited for.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        assertLocked("a folder")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        assertLocked("a pipe")
    }

    /// What a link leads to is not what Yap saved, even when it can be read and says unlocked.
    func testALinkInPlaceOfTheSettingsIsLocked() throws {
        let good = try saved(locked: false)
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try good.write(to: elsewhere)
        for (why, target) in [("a link to unlocked settings", elsewhere),
                              ("a link to nowhere", folder.appendingPathComponent("gone"))] {
            for mirror in [nil, good] {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
                defaults.set(mirror, forKey: Self.key)
                assertLocked(why)
            }
        }

        // Saving puts a file in place of the link, and leaves what it led to alone.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        store.saveSoundEffectsEnabled(false)
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), "still a link")
        XCTAssertEqual(try Data(contentsOf: elsewhere), good)
        assertLocked("saved over a link")
        _ = try saved(locked: false)
        XCTAssertFalse(store.loadPrivacyLockEnabled(), "and off once the user turns it off")
    }

    func testALinkInPlaceOfTheFolderIsLocked() throws {
        let good = try saved(locked: false)
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        for (why, target) in [("a folder that is a link to unlocked settings", elsewhere),
                              ("a folder that is a link to nowhere", folder.appendingPathExtension("gone"))] {
            for mirror in [nil, good] {
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
                defaults.set(mirror, forKey: Self.key)
                assertLocked(why)
            }
        }
    }

    /// Every other setting is saved by reading them all, changing one and saving them again.
    func testSavingAnotherSettingKeepsTheLockOn() throws {
        let good = try saved(locked: false)
        let changes: [(YapSharedStore) -> Void] = [
            { $0.saveSoundEffectsEnabled(false) },
            { store in
                var preferences = store.loadKeyboardPreferences()
                preferences.autoListenOnKeyboardOpen.toggle()
                store.saveKeyboardPreferences(preferences)
            },
            { store in
                var settings = store.loadSettings()
                settings.vocabulary = []
                store.saveSettings(settings)
            },
        ]
        for change in changes {
            try Data("{".utf8).write(to: file)
            defaults.set(good, forKey: Self.key)
            change(store)
            XCTAssertNotEqual(try Data(contentsOf: file), Data("{".utf8), "it was not saved")
            assertLocked("saved over damaged settings")
            XCTAssertTrue(store.loadSettings().autoCopyDictations, "what could still be read is kept")
        }
        // Turned off by the user, it is off.
        var settings = store.loadSettings()
        settings.privacyLockEnabled = false
        store.saveSettings(settings)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        XCTAssertTrue(store.isPrivacyLockConfirmedOff())
    }

    /// The app, the keyboard and the sandbox take the lock from what the store read.
    func testEveryReaderGoesThroughTheStore() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func code(_ path: String) throws -> String {
            try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
        }
        let app = try code("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(app.contains("let loadedSettings = store.loadSettings()"))
        XCTAssertTrue(app.contains("setPrivacyLocked(loadedSettings.privacyLockEnabled)"))
        let keyboard = try code("YapKeyboard/KeyboardViewController.swift")
        XCTAssertTrue(keyboard.contains("let loadedSettings = store.loadSettings()"))
        XCTAssertTrue(keyboard.contains("typing.isPrivacyLocked = viewModel.settings.privacyLockEnabled"))
        XCTAssertTrue(keyboard.contains("sendTracker.isPrivacyLocked = !store.isPrivacyLockConfirmedOff()"))
        let sandbox = try code("Yap/Views/KeyboardSandboxView.swift")
        XCTAssertTrue(sandbox.contains(".onChange(of: model.settings.privacyLockEnabled, initial: true)"))
        for text in [app, keyboard, sandbox] { XCTAssertFalse(text.contains(Self.key), "reads the file itself") }
    }
}
