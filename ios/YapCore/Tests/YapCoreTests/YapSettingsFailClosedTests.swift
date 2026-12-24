import Foundation
import XCTest
@testable import YapCore

/// Settings that are there and cannot be read have Privacy Lock on, wherever Yap reads them:
/// the app, its keyboard and the keyboard's sandbox in the app all go through `loadSettings`.
/// And nothing the store keeps is read, saved or deleted through a link.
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
        store.saveSettings(YapSettings(privacyLockEnabled: locked, autoCopyDictations: true), explicitUnlock: !locked)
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

    /// Nothing is written, replaced or deleted in a folder that a link leads to.
    func testNothingIsSavedThroughALinkInPlaceOfTheFolder() throws {
        let files = FileManager.default
        let good = try saved(locked: false)
        store.postKeyboardCommand(YapKeyboardCommand(action: .startDictation))
        XCTAssertTrue(store.saveSettingsTuning(YapSettingsTuning()))
        XCTAssertNotNil(store.loadSettingsTuning())
        let elsewhere = folder.appendingPathExtension("elsewhere")
        let gone = folder.appendingPathExtension("gone")
        try files.moveItem(at: folder, to: elsewhere)
        defer { try? files.removeItem(at: elsewhere) }
        try Data("sentinel".utf8).write(to: elsewhere.appendingPathComponent("sentinel"))
        func contents() throws -> [String: Data] {
            try files.contentsOfDirectory(at: elsewhere, includingPropertiesForKeys: nil)
                .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
        }
        func link(to target: URL) throws {
            try? files.removeItem(at: folder)
            try files.createSymbolicLink(at: folder, withDestinationURL: target)
        }
        func saveEverything(locked: Bool) {
            XCTAssertFalse(store.saveSettings(YapSettings(privacyLockEnabled: locked)))
            store.saveHistory([])
            var preferences = store.loadKeyboardPreferences()
            preferences.autoListenOnKeyboardOpen.toggle()
            XCTAssertFalse(store.saveKeyboardPreferences(preferences))
            XCTAssertFalse(store.saveWidgetInteractionState(YapWidgetInteractionState()))
            XCTAssertFalse(store.saveSettingsTuning(YapSettingsTuning()))
            XCTAssertNil(store.loadSettingsTuning())
            store.clearPendingKeyboardCommand()
        }

        // With settings of its own in it, and with none, nor a lock file.
        for hasSettings in [true, false] {
            if !hasSettings {
                for name in [file.lastPathComponent, store.settingsLockURL.lastPathComponent] {
                    try files.removeItem(at: elsewhere.appendingPathComponent(name))
                }
            }
            let before = try contents()
            XCTAssertEqual(before[file.lastPathComponent], hasSettings ? good : nil)
            for locked in [false, true] {
                try link(to: elsewhere)
                defaults.removeObject(forKey: Self.key)
                saveEverything(locked: locked)
                XCTAssertEqual(try contents(), before)
                XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: folder.path), elsewhere.path)
                assertLocked("saved with a link in place of the folder")
            }
        }

        // One to nowhere: the folder it names is not made, by a new store either.
        try link(to: gone)
        saveEverything(locked: false)
        _ = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertFalse(files.fileExists(atPath: gone.path))
        assertLocked("saved with a link to nowhere in place of the folder")
    }

    /// The copy in the defaults is what counts once the link is gone and there is no file.
    func testUnlockedSettingsThatWereRefusedAreNotLeftInTheDefaults() throws {
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        XCTAssertNil(defaults.object(forKey: Self.key))
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        try FileManager.default.removeItem(at: folder)
        assertLocked("locked while the link was there")
        // With a folder of its own again, the user can turn it off.
        _ = try saved(locked: false)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
    }

    /// A new install: the folder, and those above it, are made by the first save.
    func testTheFirstSaveMakesTheFolder() throws {
        try FileManager.default.removeItem(at: folder)
        let deep = folder.appendingPathComponent("a/b", isDirectory: true)
        let store = YapSharedStore(customContainerURL: deep, customDefaults: defaults, enableDarwinNotifications: false)
        try FileManager.default.removeItem(at: folder)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        store.saveSettings(YapSettings(privacyLockEnabled: false, autoCopyDictations: true))
        defaults.removeObject(forKey: Self.key)
        XCTAssertTrue(store.loadSettings().autoCopyDictations, "read from its file")
        XCTAssertTrue(store.isPrivacyLockConfirmedOff())
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: deep.path)),
                       [file.lastPathComponent, store.settingsLockURL.lastPathComponent])
    }

    /// The lock file is written to, so what is in its place has to be a file of Yap's own.
    func testSettingsAreNotSavedWithSomethingElseInPlaceOfTheirLockFile() throws {
        let files = FileManager.default
        let good = try saved(locked: false)
        let lock = store.settingsLockURL
        let elsewhere = folder.appendingPathExtension("elsewhere")
        let gone = folder.appendingPathExtension("gone")
        try Data("sentinel".utf8).write(to: elsewhere)
        defer { try? files.removeItem(at: elsewhere) }
        let places: [(String, () throws -> Void)] = [
            ("a link", { try files.createSymbolicLink(at: lock, withDestinationURL: elsewhere) }),
            ("a link to nowhere", { try files.createSymbolicLink(at: lock, withDestinationURL: gone) }),
            ("another name of a file", { try files.linkItem(at: elsewhere, to: lock) }),
            ("a folder", { try files.createDirectory(at: lock, withIntermediateDirectories: false) }),
            ("a pipe", { XCTAssertEqual(mkfifo(lock.path, 0o600), 0) }),
        ]
        for (what, put) in places {
            try files.removeItem(at: lock)
            try put()
            for locked in [false, true] {
                XCTAssertFalse(store.saveSettings(YapSettings(privacyLockEnabled: locked)), what)
                XCTAssertEqual(try Data(contentsOf: file), good, what)
                XCTAssertEqual(defaults.data(forKey: Self.key), good, what)
            }
            XCTAssertEqual(try Data(contentsOf: elsewhere), Data("sentinel".utf8), what)
            XCTAssertFalse(files.fileExists(atPath: gone.path), what)
        }
        // The lock that could not be saved counts once there is a lock file again.
        try files.removeItem(at: lock)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertEqual(store.savedPrivacyLock(), .off(generation: 1))
    }

    /// A lock that went on behind a link is told from the one before it, once the link is gone.
    func testTheLockGenerationGoesOnAfterALinkInPlaceOfTheFolder() throws {
        let files = FileManager.default
        _ = try saved(locked: true)
        _ = try saved(locked: false)
        XCTAssertEqual(store.savedPrivacyLock(), .off(generation: 1))
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.moveItem(at: folder, to: elsewhere)
        defer { try? files.removeItem(at: elsewhere) }
        try files.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        XCTAssertFalse(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertEqual(store.savedPrivacyLock(), .onOrUnknown)
        let behind = store.loadSettings().privacyLockGeneration
        XCTAssertGreaterThan(behind, 1)
        try files.removeItem(at: folder)
        try files.moveItem(at: elsewhere, to: folder)
        XCTAssertFalse(store.isPrivacyLockConfirmedOff(), "the copy in the defaults has it on")
        // By another process, which knows nothing of what this one could not save.
        let other = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertTrue(other.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertGreaterThanOrEqual(other.loadSettings().privacyLockGeneration, behind)
        XCTAssertTrue(other.isPrivacyLockConfirmedOff())
    }

    // MARK: Covers And Photos

    private static let cover = String(repeating: "a", count: 32)
    private static let otherCover = String(repeating: "b", count: 32)

    /// Every file under `root`, and where every link in it leads.
    private func tree(_ root: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(name)
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                found[name] = Data("-> \(target)".utf8)
            } else {
                found[name] = (try? Data(contentsOf: url)) ?? Data("folder".utf8)
            }
        }
        return found
    }

    private func newMovie() throws -> URL {
        let url = folder.deletingLastPathComponent().appendingPathComponent("\(suite)-\(UUID().uuidString).mov")
        try Data("movie".utf8).write(to: url)
        return url
    }

    private func newClip() -> YapVisualMoment {
        let id = UUID()
        return YapVisualMoment(id: id, kind: .slide, video: YapVisualVideo(
            filename: YapVisualVideo.filename(for: id), durationSeconds: 1, pixelWidth: 4, pixelHeight: 3, byteCount: 5
        ))
    }

    /// Everything that saves, reads or deletes a cover or a photo, `kept` being one that is
    /// there behind the link.
    private func useEveryPicture(kept: YapVisualMoment, line: UInt = #line) throws {
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: Data([1, 2, 3]), id: Self.cover, privateIDs: []), line: line)
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: Data([1, 2, 3]), id: Self.otherCover, privateIDs: []), line: line)
        // One that became private is deleted on the way, and not through a link.
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: Data([1]), id: Self.cover, privateIDs: [Self.cover]), line: line)
        XCTAssertFalse(store.hasWidgetArtwork(id: Self.cover), line: line)
        XCTAssertEqual(store.widgetArtworkIDs(), [], line: line)
        XCTAssertEqual(store.purgePrivateWidgetArtwork(privateIDs: [Self.cover]), 0, line: line)
        store.touchWidgetArtwork(id: Self.cover)
        store.pruneWidgetArtwork(privateIDs: [Self.cover])
        store.removeWidgetArtwork(id: Self.cover)
        XCTAssertNil(YapSharedStore.pictureData(
            at: try XCTUnwrap(store.widgetArtworkURL(id: Self.cover)), maximumBytes: 1_024), line: line)

        XCTAssertNil(store.visualMomentImageData(for: kept), line: line)
        XCTAssertFalse(store.hasVisualMomentImage(filename: kept.imageFilename), line: line)
        XCTAssertNil(YapSharedStore.pictureData(
            at: try XCTUnwrap(store.visualMomentImageURL(for: kept)), maximumBytes: 1_024), line: line)
        XCTAssertFalse(store.addVisualMoment(YapVisualMoment(kind: .slide), jpegData: Data([1, 2, 3])), line: line)
        let movie = try newMovie()
        XCTAssertFalse(store.addVisualMoment(newClip(), posterJPEG: Data([1]), movieAt: movie), line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path), "the clip was left behind", line: line)
        store.pruneVisualMoments(maxCount: 0)
        store.deleteVisualMoment(id: kept.id)
    }

    /// One cover, one photo and a file of someone else's in each of the two folders.
    private func savePictures() throws -> YapVisualMoment {
        let photo = YapVisualMoment(kind: .slide)
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data([9]), id: Self.cover, privateIDs: []))
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data([8])))
        for directory in [store.widgetArtworkDirectory, store.visualMomentsDirectory] {
            try Data("sentinel".utf8).write(to: directory.appendingPathComponent("sentinel.txt"))
        }
        return photo
    }

    func testNoPictureIsSavedOrDeletedThroughALinkInPlaceOfTheFolder() throws {
        let files = FileManager.default
        let photo = try savePictures()
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.moveItem(at: folder, to: elsewhere)
        defer { try? files.removeItem(at: elsewhere) }
        try files.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        let before = try tree(elsewhere)
        let used = try files.attributesOfItem(
            atPath: elsewhere.appendingPathComponent("widget-artwork/\(Self.cover).jpg").path)[.modificationDate] as? Date
        try useEveryPicture(kept: photo)
        store.clearWidgetArtwork()
        store.clearVisualMoments()
        XCTAssertEqual(try tree(elsewhere), before)
        XCTAssertEqual(try files.attributesOfItem(
            atPath: elsewhere.appendingPathComponent("widget-artwork/\(Self.cover).jpg").path)[.modificationDate] as? Date, used)

        // Without the folders there, they are not made either.
        for name in ["widget-artwork", "visual-moments"] { try files.removeItem(at: elsewhere.appendingPathComponent(name)) }
        let without = try tree(elsewhere)
        try useEveryPicture(kept: photo)
        XCTAssertEqual(try tree(elsewhere), without)
    }

    func testNoPictureIsSavedOrDeletedThroughALinkInPlaceOfItsOwnFolder() throws {
        let files = FileManager.default
        let photo = try savePictures()
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: elsewhere) }
        let directories = [store.widgetArtworkDirectory, store.visualMomentsDirectory]
        for directory in directories {
            let target = elsewhere.appendingPathComponent(directory.lastPathComponent)
            try files.moveItem(at: directory, to: target)
            try files.createSymbolicLink(at: directory, withDestinationURL: target)
        }
        let before = try tree(elsewhere)
        try useEveryPicture(kept: photo)
        XCTAssertEqual(try tree(elsewhere), before)

        // Clearing takes the link away, and nothing of what it led to. Then there is room for
        // a folder of Yap's own.
        store.clearWidgetArtwork()
        store.clearVisualMoments()
        XCTAssertEqual(try tree(elsewhere), before)
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data([1]), id: Self.cover, privateIDs: []))
        XCTAssertTrue(store.addVisualMoment(YapVisualMoment(kind: .slide), jpegData: Data([1])))
        XCTAssertEqual(try tree(elsewhere), before)

        // A link to nowhere: the folder it names is not made.
        for directory in directories {
            try files.removeItem(at: directory)
            try files.createSymbolicLink(at: directory, withDestinationURL: elsewhere.appendingPathComponent("gone"))
        }
        try useEveryPicture(kept: photo)
        XCTAssertEqual(try tree(elsewhere), before)
    }

    /// A link in place of one picture is not a picture. It can be replaced or deleted, and what
    /// it leads to stays as it is.
    func testALinkInPlaceOfAPictureIsNotFollowed() throws {
        let files = FileManager.default
        let photo = try savePictures()
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.createDirectory(at: elsewhere.appendingPathComponent("inside"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: elsewhere) }
        let secret = elsewhere.appendingPathComponent("secret.jpg")
        try Data("secret".utf8).write(to: secret)
        try Data("secret".utf8).write(to: elsewhere.appendingPathComponent("inside/more.jpg"))
        let before = try tree(elsewhere)
        let cover = try XCTUnwrap(store.widgetArtworkURL(id: Self.cover))
        let picture = try XCTUnwrap(store.visualMomentImageURL(for: photo))
        func link(_ url: URL, to target: URL) throws {
            try? files.removeItem(at: url)
            try files.createSymbolicLink(at: url, withDestinationURL: target)
        }

        try link(cover, to: secret)
        try link(picture, to: secret)
        XCTAssertFalse(store.hasWidgetArtwork(id: Self.cover))
        XCTAssertEqual(store.widgetArtworkIDs(), [])
        XCTAssertNil(YapSharedStore.pictureData(at: cover, maximumBytes: 1_024))
        XCTAssertNil(YapSharedStore.pictureData(at: picture, maximumBytes: 1_024))
        XCTAssertNil(store.visualMomentImageData(for: photo))
        XCTAssertFalse(store.hasVisualMomentImage(filename: photo.imageFilename))

        // Replaced by a save.
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data([4]), id: Self.cover, privateIDs: []))
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data([5])))
        XCTAssertEqual(YapSharedStore.pictureData(at: cover, maximumBytes: 1_024), Data([4]))
        XCTAssertNil(YapSharedStore.pictureData(at: cover, maximumBytes: 0), "larger than was asked for")
        XCTAssertEqual(store.visualMomentImageData(for: photo), Data([5]))
        XCTAssertEqual(try tree(elsewhere), before)

        // Deleted by everything that deletes, a link to a folder and one inside a folder too.
        let strays = store.widgetArtworkDirectory.appendingPathComponent("strays/deeper", isDirectory: true)
        for delete in [
            { self.store.removeWidgetArtwork(id: Self.cover) },
            { self.store.pruneWidgetArtwork(privateIDs: []) },
            { self.store.clearWidgetArtwork() },
        ] {
            for target in [secret, elsewhere] {
                try files.createDirectory(at: strays, withIntermediateDirectories: true)
                try link(strays.appendingPathComponent("link"), to: elsewhere)
                try link(cover, to: target)
                delete()
                XCTAssertThrowsError(try files.destinationOfSymbolicLink(atPath: cover.path), "still a link")
                XCTAssertEqual(try tree(elsewhere), before)
            }
        }
        XCTAssertFalse(files.fileExists(atPath: strays.path))
        try link(picture, to: elsewhere)
        store.deleteVisualMoment(id: photo.id)
        XCTAssertThrowsError(try files.destinationOfSymbolicLink(atPath: picture.path), "still a link")
        XCTAssertEqual(try tree(elsewhere), before)

        // And a link is not taken for a clip.
        let movie = try newMovie()
        try link(movie, to: secret)
        XCTAssertFalse(store.addVisualMoment(newClip(), posterJPEG: Data([1]), movieAt: movie))
        XCTAssertEqual(try tree(elsewhere), before)
    }

    /// A clip on another disk is copied where it cannot be moved.
    func testAClipCanBeCopiedIn() throws {
        let movie = try newMovie()
        defer { try? FileManager.default.removeItem(at: movie) }
        let copied: Void? = try store.withSubfolder("clips", creating: true) {
            try $0.copyIn(fileAt: movie.path, as: "a.mov")
        }
        XCTAssertNotNil(copied)
        XCTAssertEqual(try tree(folder.appendingPathComponent("clips")), ["a.mov": Data("movie".utf8)])
        let link = folder.appendingPathComponent("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: movie)
        XCTAssertThrowsError(try store.withSubfolder("clips") { try $0.copyIn(fileAt: link.path, as: "b.mov") })
        XCTAssertEqual(try tree(folder.appendingPathComponent("clips")).count, 1)

        // And copied out, over nothing that is there and through no link.
        try store.withSubfolder("clips") { clips in
            XCTAssertTrue(try clips.copyOut("a.mov", to: clips, as: "c.mov", sharingBytes: false))
            XCTAssertFalse(try clips.copyOut("gone.mov", to: clips, as: "d.mov", sharingBytes: false))
            XCTAssertEqual(symlinkat(movie.path, clips.descriptor, "link.mov"), 0)
            for sharing in [true, false] {
                XCTAssertThrowsError(try clips.copyOut("a.mov", to: clips, as: "c.mov", sharingBytes: sharing))
                XCTAssertThrowsError(try clips.copyOut("a.mov", to: clips, as: "link.mov", sharingBytes: sharing))
                XCTAssertThrowsError(try clips.copyOut("link.mov", to: clips, as: "d.mov", sharingBytes: sharing))
            }
            try clips.remove("link.mov")
        }
        XCTAssertEqual(try tree(folder.appendingPathComponent("clips")),
                       ["a.mov": Data("movie".utf8), "c.mov": Data("movie".utf8)])
    }

    /// What is played and shared is a copy of the file Yap keeps, and never of what a link in
    /// its place, or in place of a folder above it, leads to.
    func testOnlyAPhotoOrClipOfYapsOwnIsStaged() throws {
        let files = FileManager.default
        let temporary = folder.appendingPathExtension("temporary")
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { for url in [temporary, elsewhere] { try? files.removeItem(at: url) } }
        func staged() throws -> [String: Data] {
            let copies = temporary.appendingPathComponent(YapStagedMoment.directoryName)
            return files.fileExists(atPath: copies.path) ? try tree(copies) : [:]
        }
        let photo = try savePictures()
        let clip = newClip()
        let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let movie = try newMovie()
        try bytes.write(to: movie)
        XCTAssertTrue(store.addVisualMoment(clip, posterJPEG: Data([7]), movieAt: movie))

        for (moment, kept, content) in [
            (clip, try XCTUnwrap(store.visualMomentVideoURL(for: clip)), bytes),
            (photo, try XCTUnwrap(store.visualMomentImageURL(for: photo)), Data([8])),
        ] {
            // A copy with the same bytes and the same kind of name, apart from the original.
            var copy = try XCTUnwrap(store.stageVisualMoment(moment, inTemporary: temporary)) as YapStagedMoment?
            let url = try XCTUnwrap(copy?.url)
            XCTAssertEqual(try Data(contentsOf: url), content)
            XCTAssertEqual(url.pathExtension, kept.pathExtension)
            XCTAssertTrue(url.path.hasPrefix(temporary.path))
            let second = try XCTUnwrap(store.stageVisualMoment(moment, inTemporary: temporary))
            XCTAssertNotEqual(second.url, url)
            second.remove()
            XCTAssertFalse(files.fileExists(atPath: second.url.path))
            XCTAssertTrue(files.fileExists(atPath: url.path), "each has its own")
            // Gone once nobody has it, and what Yap keeps is not.
            copy = nil
            XCTAssertEqual(try staged(), [:])
            XCTAssertEqual(try Data(contentsOf: kept), content)

            // The file, its folder and Yap's folder, each with a link in its place that leads
            // to one that can be read.
            for original in [kept, store.visualMomentsDirectory, folder!] {
                let target = elsewhere.appendingPathComponent(original.lastPathComponent)
                try files.moveItem(at: original, to: target)
                try files.createSymbolicLink(at: original, withDestinationURL: target)
                XCTAssertEqual(try Data(contentsOf: kept), content, "the link leads to it")
                XCTAssertNil(store.stageVisualMoment(moment, inTemporary: temporary), original.lastPathComponent)
                XCTAssertEqual(try staged(), [:], original.lastPathComponent)
                try files.removeItem(at: original)
                try files.moveItem(at: target, to: original)
            }

            // Neither a folder nor a pipe, which must not be waited for, nor nothing at all.
            try files.removeItem(at: kept)
            XCTAssertNil(store.stageVisualMoment(moment, inTemporary: temporary))
            try files.createDirectory(at: kept, withIntermediateDirectories: false)
            XCTAssertNil(store.stageVisualMoment(moment, inTemporary: temporary))
            try files.removeItem(at: kept)
            XCTAssertEqual(mkfifo(kept.path, 0o600), 0)
            XCTAssertNil(store.stageVisualMoment(moment, inTemporary: temporary))
            XCTAssertEqual(try staged(), [:])
            try files.removeItem(at: kept)
            try content.write(to: kept)
        }

        // What Yap had when it was ended goes at the next launch, and nothing else does.
        let left = try XCTUnwrap(store.stageVisualMoment(clip, inTemporary: temporary))
        try Data("other".utf8).write(to: temporary.appendingPathComponent("other"))
        YapStagedMoment.removeLeftovers(inTemporary: temporary)
        XCTAssertFalse(files.fileExists(atPath: left.url.path))
        XCTAssertEqual(try tree(temporary), ["other": Data("other".utf8)])
    }

    /// The page of a photo or a clip hands a player or a share sheet its copy and nothing else.
    func testThePageOfAPhotoPlaysAndSharesOnlyTheCopy() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: ios.appendingPathComponent("Yap/\(path).swift"), encoding: .utf8)
        }
        func body(_ start: String, in text: String) throws -> String {
            try XCTUnwrap(XCTUnwrap(text.components(separatedBy: start).dropFirst().first).components(separatedBy: "\n    }\n").first)
        }
        let model = try source("Services/YapMediaViewerModel")
        XCTAssertTrue(model.contains("YapMomentExport.staged($0.0, in: $0.1, access: access, store: store)"))
        XCTAssertTrue(model.contains("self.present(copies.map(\\.url), from: presenter)"))
        XCTAssertEqual(model.components(separatedBy: "UIActivityViewController(activityItems:").count, 2)
        for path in ["Views/YapMediaViewerController", "Views/YapMediaViewerChrome", "Views/YapMomentInspector", "Views/YapMomentGrid"] {
            let text = try source(path)
            XCTAssertFalse(text.contains("ShareLink("), path)
            XCTAssertFalse(text.contains("UIActivityViewController("), path)
        }
        let clip = try source("Services/YapClipPlayback")
        XCTAssertTrue(clip.contains("AVPlayerItem(url: copy.url)"))
        XCTAssertEqual(clip.components(separatedBy: "AVPlayerItem(").count, 2)
        XCTAssertEqual(clip.components(separatedBy: "AVPlayer(").count, 2)
        // The copy goes with the page, and when the lock comes on.
        let evicts = try body("    func evict() {", in: clip)
        for part in ["player.pause()", "player.replaceCurrentItem(with: nil)", "staged?.remove()", "staged = nil"] {
            XCTAssertTrue(evicts.contains(part), part)
        }
        for start in ["    func letGoForPrivacyLock() {", "    func closed() {"] {
            XCTAssertTrue(try body(start, in: model).contains("evict()"), start)
        }
        XCTAssertTrue(try body("    private func evict() {", in: model).contains("clip.evict()"))
        XCTAssertTrue(try body("    func dismiss() {", in: model).contains("dropCopies()"))
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(
            at: ios.appendingPathComponent("Yap"), includingPropertiesForKeys: nil)) where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for path in ["visualMomentVideoURL", "visualMomentImageURL", "visualMomentsDirectory"] {
                XCTAssertFalse(text.contains(path), "\(url.lastPathComponent): \(path)")
            }
        }
    }

    /// Nothing in the store's own files or its extensions goes by path to what is in its folder.
    func testTheStoreAndItsExtensionsOpenTheirFolderAndDoNotGoByPath() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/YapCore")
        var checked: Set<String> = []
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("extension YapSharedStore") else { continue }
            checked.insert(url.lastPathComponent)
            for byPath in ["Data(contentsOf:", ".write(to:", "contentsOfDirectory(", "createDirectory(",
                           "fileExists(atPath:", "setAttributes(", ".moveItem(", ".copyItem("] {
                XCTAssertFalse(text.contains(byPath), "\(url.lastPathComponent): \(byPath)")
            }
            // Only the movie the camera handed over is deleted by its path.
            for line in text.components(separatedBy: "\n") where line.contains("removeItem(") {
                XCTAssertTrue(line.contains("removeItem(at: movieURL)"), "\(url.lastPathComponent): \(line)")
            }
        }
        XCTAssertTrue(checked.isSuperset(of: [
            "YapSharedStore+Widgets.swift", "YapSharedStore+KeyboardPreferences.swift", "YapVisualCaptureModels.swift",
        ]), "\(checked)")
        let loader = sources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YapLiveActivity/Widgets/YapWidgetImageLoader.swift")
        XCTAssertTrue(try String(contentsOf: loader, encoding: .utf8).contains("YapSharedStore.pictureData(at: url"))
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
        store.saveSettings(settings, explicitUnlock: true)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        XCTAssertTrue(store.isPrivacyLockConfirmedOff())
    }

    /// The file says that the lock is off and the copy in the defaults that it is on, or the other
    /// way round. The settings that are read, changed and saved again say what the file does.
    func testSavingAnotherSettingDoesNotSettleCopiesThatDoNotAgree() throws {
        let on = try saved(locked: true), off = try saved(locked: false)
        let word = YapVocabularyEntry(spokenForm: "yap", replacement: "Yap")
        for (inFile, inDefaults) in [(off, on), (on, off), (off, Data("{".utf8))] {
            try inFile.write(to: file)
            defaults.set(inDefaults, forKey: Self.key)
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            // As the sync does with the words a Mac sent.
            var settings = store.loadSettings()
            XCTAssertEqual(settings.privacyLockEnabled, inFile == on)
            settings.vocabulary = [word]
            settings.privacyLockEnabled = false
            for _ in 0..<2 {
                XCTAssertTrue(store.saveSettings(settings))
                assertLocked("nobody turned it off")
                XCTAssertEqual(store.loadSettings().vocabulary.map(\.id), [word.id], "the words are saved")
                XCTAssertEqual(try Data(contentsOf: file), defaults.data(forKey: Self.key), "and both say the same")
            }

            // The user does.
            XCTAssertTrue(store.saveSettings(settings, explicitUnlock: true))
            XCTAssertTrue(store.isPrivacyLockConfirmedOff())
            XCTAssertEqual(try Data(contentsOf: file), defaults.data(forKey: Self.key))
            // And it stays off when something else is saved after that.
            XCTAssertTrue(store.saveSettings(store.loadSettings()))
            XCTAssertTrue(store.isPrivacyLockConfirmedOff())
        }
    }

    /// Only the switch says that the user turned the lock off, and a save that had to wait for it.
    func testOnlyTheSwitchTurnsTheLockOff() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var saying: [String: Int] = [:]
        for folder in ["Yap", "YapCore/Sources", "YapKeyboard", "Shared", "YapLiveActivity", "YapShareExtension"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: ios.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let count = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "explicitUnlock:").count - 1
                if count > 0 { saying[url.lastPathComponent] = count }
            }
        }
        XCTAssertEqual(saying, ["YapSharedStore.swift": 1, "YapDictationBridge.swift": 5])
        let app = try String(contentsOf: ios.appendingPathComponent("Yap/Services/YapDictationBridge.swift"), encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "explicitUnlock: unlockWaitsToBeSaved").count - 1, 2)
        XCTAssertEqual(app.components(separatedBy: "explicitUnlock: self.unlockWaitsToBeSaved").count - 1, 1)
        let toggle = try XCTUnwrap(app.components(separatedBy: "    func setPrivacyLockEnabled(_ enabled: Bool) {").last?
            .components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(toggle.contains("store.saveSettings(settings, explicitUnlock: true)"))
        XCTAssertTrue(toggle.contains("store.saveSettings(next, explicitUnlock: !enabled)"))
        XCTAssertEqual(app.components(separatedBy: "unlockWaitsToBeSaved = true").count - 1, 1)
        XCTAssertEqual(app.components(separatedBy: "unlockWaitsToBeSaved = !enabled").count - 1, 1)
        XCTAssertTrue(toggle.contains("unlockWaitsToBeSaved = true") && toggle.contains("unlockWaitsToBeSaved = !enabled"))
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
