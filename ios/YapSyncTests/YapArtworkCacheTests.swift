import UIKit
import XCTest
@testable import YapCore
import YapTelemetry

/// `YapArtworkCache` with real files and real pictures: what is decoded, what goes and when,
/// and which covers the widgets get a copy of. Run by `run-on-simulator.sh`: the cache is in
/// the app's target, and decodes with UIKit.
final class YapArtworkCacheTests: XCTestCase {
    private var folder: URL!
    private var store: YapSharedStore!
    private var cache: YapArtworkCache!
    private var suite = ""

    override func setUpWithError() throws {
        suite = "yap-artwork-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = YapSharedStore(
            customContainerURL: folder.appendingPathComponent("shared"), customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func id(_ number: Int) -> String { String(format: "%032x", number) }

    private func picture(_ color: UIColor = .orange, side: CGFloat = 1024) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).jpegData(withCompressionQuality: 0.7) {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func ref(_ number: Int, _ version: String? = "v") -> YapArtworkReference {
        YapArtworkReference(id: id(number), etag: version)
    }

    private func answering(_ response: YapArtworkResponse?) -> YapArtworkCache.Fetcher {
        { _, _ in response }
    }

    /// The persona is 1, the newest days are 2 to 4, an older day 5; the meeting is 10 and
    /// the moment 11.
    private func saveVibes() -> YapVibesSnapshot {
        let vibes = YapVibesSnapshot(
            generatedAt: "2027-01-15T08:00:00Z", macName: "Mac",
            persona: YapVibesPersona(title: "Builder", summary: "", artworkId: id(1), artworkEtag: "v"),
            days: (0..<4).map { YapVibesDay(date: "2027-01-\(15 - $0)", title: "", artworkId: id(2 + $0), artworkEtag: "v") },
            meetings: [
                YapVibesMeeting(id: "m", title: "Sync", createdAt: "2027-01-15T07:00:00Z", artworkId: id(10), artworkEtag: "v"),
                YapVibesMeeting(id: "a", title: "Walk", createdAt: "2027-01-15T06:00:00Z", isAmbient: true, artworkId: id(11), artworkEtag: "v"),
            ]
        )
        store.saveVibesSnapshot(vibes)
        return vibes
    }

    private func pixels(_ image: UIImage?) -> CGFloat? {
        image.map { max($0.size.width, $0.size.height) * $0.scale }
    }

    func testThumbnailsAreDecodedAtTheSizeTheyAreDrawnAt() async throws {
        XCTAssertEqual([1, 138, 168, 169, 396, 444, 474, 600, 1024, 4000].map(YapArtworkCache.thumbnailSize), [168, 168, 168, 474, 474, 474, 474, 1024, 1024, 1024])
        let reference = YapArtworkReference(id: id(10), etag: "v1")
        for (asked, size) in [(168, CGFloat(168)), (444, 474), (1024, 1024)] {
            let image = await cache.thumbnail(for: reference, maxPixel: asked, fetch: answering(.image(picture(), etag: "v1")))
            XCTAssertEqual(pixels(image), size)
            XCTAssertEqual(pixels(cache.memoryThumbnail(for: reference, maxPixel: asked)), size, "there without waiting")
        }
        // Not asked for again while it is the version the Vibes name.
        let kept = await cache.thumbnail(for: reference, maxPixel: 168) { _, _ in
            XCTFail("asked the Mac")
            return nil
        }
        XCTAssertNotNil(kept)
        let bad = await cache.thumbnail(for: YapArtworkReference(id: "../x"), maxPixel: 168, fetch: answering(.image(picture(), etag: nil)))
        XCTAssertNil(bad)
    }

    func testANewVersionReplacesEverySizeInMemory() async throws {
        let id = id(10)
        _ = await cache.thumbnail(for: YapArtworkReference(id: id, etag: "v1"), maxPixel: 168, fetch: answering(.image(picture(.red), etag: "v1")))
        let before = try XCTUnwrap(cache.memoryThumbnail(for: YapArtworkReference(id: id, etag: "v1"), maxPixel: 168))
        let after = await cache.thumbnail(for: YapArtworkReference(id: id, etag: "v2"), maxPixel: 168, fetch: answering(.image(picture(.blue), etag: "v2")))
        XCTAssertNotNil(after)
        XCTAssertFalse(before === after)
        XCTAssertNil(cache.memoryThumbnail(for: YapArtworkReference(id: id, etag: "v1"), maxPixel: 168))
    }

    func testACoverTheMacNoLongerHasGoesEverywhereAtOnce() async throws {
        _ = saveVibes()
        let reference = YapArtworkReference(id: id(2), etag: "v1")
        _ = await cache.thumbnail(for: reference, maxPixel: 168, fetch: answering(.image(picture(), etag: "v1")))
        XCTAssertTrue(store.hasWidgetArtwork(id: reference.id))

        // Out of reach: the old version stays, and is still that version and not the newer one
        // that is named now.
        let newer = YapArtworkReference(id: reference.id, etag: "v2")
        let offline = await cache.thumbnail(for: newer, maxPixel: 168, fetch: answering(nil))
        XCTAssertNil(offline)
        let old = await cache.thumbnail(for: reference, maxPixel: 168, fetch: answering(nil))
        XCTAssertNotNil(old)
        XCTAssertTrue(store.hasWidgetArtwork(id: reference.id))

        // 404: gone from the disk, from memory and from the widgets' container.
        let gone = await cache.thumbnail(for: newer, maxPixel: 168, fetch: answering(.gone))
        XCTAssertNil(gone)
        XCTAssertNil(cache.memoryThumbnail(for: reference, maxPixel: 168))
        XCTAssertNil(cache.memoryImage(for: reference))
        XCTAssertFalse(store.hasWidgetArtwork(id: reference.id))
        let count = await cache.count()
        XCTAssertEqual(count, 0)
        let outcome = await cache.load(newer, fetch: answering(.gone)).1
        XCTAssertEqual(outcome, .gone)
    }

    func testAPurgeKeepsOnlyWhatTheVibesName() async throws {
        let vibes = saveVibes()
        for number in [1, 2, 10, 11, 77] {
            _ = await cache.thumbnail(for: YapArtworkReference(id: id(number), etag: "v"), maxPixel: 168, fetch: answering(.image(picture(), etag: "v")))
        }
        // A copy of a meeting's cover, as a build before this one left it.
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: picture(side: 64), id: id(10), privateIDs: []))
        await cache.purge(keeping: vibes.referencedArtworkIDs())
        let count = await cache.count()
        XCTAssertEqual(count, 4)
        XCTAssertNil(cache.memoryThumbnail(for: ref(77), maxPixel: 168))
        XCTAssertNotNil(cache.memoryThumbnail(for: ref(11), maxPixel: 168))
        XCTAssertEqual(Set(store.widgetArtworkIDs()), [id(1), id(2)])
        await cache.purge(keeping: [])
        let none = await cache.count()
        XCTAssertEqual(none, 0)
        XCTAssertEqual(store.widgetArtworkIDs(), [])
    }

    func testACoverPurgedWhileItIsOnItsWayIsNotKept() async throws {
        let id = id(10), data = picture(), cache = cache!
        let image = await cache.thumbnail(for: YapArtworkReference(id: id, etag: "v"), maxPixel: 168) { _, _ in
            await cache.purge(keeping: [])
            return .image(data, etag: "v")
        }
        XCTAssertNil(image)
        // Named again, it is fetched like any other.
        let again = await cache.thumbnail(for: YapArtworkReference(id: id, etag: "v"), maxPixel: 168, fetch: answering(.image(data, etag: "v")))
        XCTAssertNotNil(again)
    }

    func testTheWidgetsGetThePersonaAndTheNewestDaysAndNeverAMoment() async throws {
        let vibes = saveVibes()
        await cache.purge(keeping: vibes.referencedArtworkIDs())
        for number in [1, 2, 3, 4, 5, 10, 11] {
            for pixels in [168, 474, 1024, 168] {
                _ = await cache.thumbnail(for: YapArtworkReference(id: id(number), etag: "v"), maxPixel: pixels, fetch: answering(.image(picture(), etag: "v")))
            }
        }
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([1, 2, 3, 4].map(id)))
    }

    // MARK: - Privacy Lock

    /// Every cover of the Vibes on disk, in memory at two sizes, and copied for the widgets.
    private func fill(_ numbers: [Int]) async {
        for number in numbers {
            for pixels in [168, 1024] {
                _ = await cache.thumbnail(
                    for: YapArtworkReference(id: id(number), etag: "v"), maxPixel: pixels, fetch: answering(.image(picture(), etag: "v"))
                )
            }
        }
    }

    private func onDisk(_ number: Int) -> Bool {
        ["img", "etag"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("covers/\(id(number)).\($0)").path)
        }
    }

    func testPrivacyLockTakesASealedCoverOutOfDiskMemoryAndTheWidgets() async throws {
        _ = saveVibes()
        await fill([1, 2, 3, 10, 11])
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([1, 2, 3].map(id)))

        // Day 2 was made from Ambient, 11 is a moment.
        let done = cache.seal(allowing: [ref(1), ref(3), ref(10)])
        for number in [2, 11] {
            XCTAssertNil(cache.memoryThumbnail(for: ref(number), maxPixel: 168), "out of memory before anything is awaited")
            XCTAssertNil(cache.memoryImage(for: ref(number)))
        }
        await done.value
        XCTAssertEqual([1, 2, 3, 10, 11].filter(onDisk), [1, 3, 10])
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([1, 3].map(id)))
        XCTAssertNotNil(cache.memoryThumbnail(for: ref(10), maxPixel: 168))

        // None is asked for again, by a view or ahead of time, while the lock is on.
        let asked: YapArtworkCache.Fetcher = { id, _ in
            XCTFail("asked the Mac for \(id)")
            return nil
        }
        for number in [2, 11] {
            let reference = YapArtworkReference(id: id(number), etag: "v")
            let seen = await cache.thumbnail(for: reference, maxPixel: 168, fetch: asked)
            XCTAssertNil(seen)
            _ = await cache.prefetch(reference, policy: .revalidate, fetch: asked)
        }
        // Off: fetched like any other, the widgets' copy as well.
        await cache.seal(allowing: nil).value
        await fill([2, 11])
        XCTAssertEqual([1, 2, 3, 10, 11].filter(onDisk), [1, 2, 3, 10, 11])
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([1, 2, 3].map(id)))
    }

    func testACoverSealedWhileItIsOnItsWayIsNotKept() async throws {
        _ = saveVibes()
        let sealed = id(2), data = picture(), cache = cache!
        let image = await cache.thumbnail(for: YapArtworkReference(id: sealed, etag: "v"), maxPixel: 168) { _, _ in
            await cache.seal(allowing: []).value
            return .image(data, etag: "v")
        }
        XCTAssertNil(image)
        XCTAssertFalse(onDisk(2))
        XCTAssertNil(cache.memoryImage(for: YapArtworkReference(id: sealed, etag: "v")))
        XCTAssertEqual(store.widgetArtworkIDs(), [])
    }

    /// The Mac calls a day's cover the same whatever is on it. The one made from Ambient is
    /// here, the Vibes now name the one made from what was dictated, and no Mac is in reach.
    func testAnAmbientCoverIsNotShownAsTheHomeCoverThatTookItsPlace() async throws {
        var vibes = saveVibes()
        await fill([2])
        XCTAssertEqual(store.widgetArtworkIDs(), [id(2)])
        let home = ref(2, "home")
        vibes.days[0].artworkEtag = "home"
        vibes.days[0].artworkSource = "home"
        store.saveVibesSnapshot(vibes)
        let allowed = vibes.artworkAllowedUnderPrivacyLock()
        XCTAssertTrue(allowed.contains(home))

        // Not with the lock off either: one is not the other.
        for pixels in [168, 1024] {
            XCTAssertNil(cache.memoryThumbnail(for: home, maxPixel: pixels))
            let seen = await cache.thumbnail(for: home, maxPixel: pixels, fetch: answering(nil))
            XCTAssertNil(seen)
        }
        let (image, _) = await cache.load(home, policy: .revalidate, fetch: answering(nil))
        XCTAssertNil(image)

        // The lock comes on: the day has a cover that may be shown, and this is not it.
        await cache.seal(allowing: allowed).value
        XCTAssertFalse(onDisk(2))
        XCTAssertEqual(store.widgetArtworkIDs(), [])
        for reference in [home, ref(2)] {
            let seen = await cache.thumbnail(for: reference, maxPixel: 168, fetch: answering(nil))
            XCTAssertNil(seen)
            XCTAssertNil(cache.memoryImage(for: reference))
        }
        // The one that is named is fetched and kept.
        let fetched = await cache.thumbnail(for: home, maxPixel: 168, fetch: answering(.image(picture(.blue), etag: "home")))
        XCTAssertNotNil(fetched)
        XCTAssertTrue(onDisk(2))
        XCTAssertEqual(store.widgetArtworkIDs(), [id(2)])
    }

    /// The other way round: the Vibes name the home cover, and by the time it is asked for the
    /// Mac has painted one from Ambient, which it sends under the same id.
    func testACoverOfAnotherVersionThanTheOneNamedIsThrownAway() async throws {
        let vibes = saveVibes()
        for locked in [false, true] {
            await cache.seal(allowing: locked ? vibes.artworkAllowedUnderPrivacyLock() : nil).value
            for answer in ["ambient", nil] as [String?] {
                for policy in [YapArtworkCache.Policy.ifStale, .revalidate] {
                    let (image, outcome) = await cache.load(ref(2), policy: policy, fetch: answering(.image(picture(), etag: answer)))
                    XCTAssertNil(image)
                    XCTAssertEqual(outcome, .failed)
                }
                let thumbnail = await cache.thumbnail(for: ref(2), maxPixel: 168, fetch: answering(.image(picture(), etag: answer)))
                XCTAssertNil(thumbnail)
                let ahead = await cache.prefetch(ref(2), fetch: answering(.image(picture(), etag: answer)))
                XCTAssertEqual(ahead, .failed)
            }
            XCTAssertFalse(onDisk(2))
            for version in ["v", "ambient", nil] as [String?] { XCTAssertNil(cache.memoryImage(for: ref(2, version))) }
            XCTAssertEqual(store.widgetArtworkIDs(), [])
        }

        // The home cover that is here stays, and is what is shown.
        await cache.seal(allowing: nil).value
        await fill([2])
        let (kept, outcome) = await cache.load(ref(2), policy: .revalidate, fetch: answering(.image(picture(.blue), etag: "ambient")))
        XCTAssertNotNil(kept)
        XCTAssertEqual(outcome, .failed)
        // "Not modified" is said of the copy that is here, not of the version that is named.
        let (other, said) = await cache.load(ref(2, "newer"), fetch: answering(.notModified))
        XCTAssertNil(other)
        XCTAssertEqual(said, .failed)
        let (same, unchanged) = await cache.load(ref(2), policy: .revalidate, fetch: answering(.notModified))
        XCTAssertNotNil(same)
        XCTAssertEqual(unchanged, .notModified)
    }

    /// A cover allowed with no version could be any version of it: it keeps none, on disk, in
    /// memory or for the widgets.
    func testACoverAllowedWithoutAVersionKeepsNothingUnderTheLock() async throws {
        _ = saveVibes()
        for missing in [nil, ""] as [String?] {
            for isDecoded in [true, false] {
                await fill([2, 3])
                XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([2, 3].map(id)))
                if !isDecoded { cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store) }
                let done = cache.seal(allowing: [ref(2, missing), ref(3)])
                XCTAssertNil(cache.memoryImage(for: ref(2)), "out of memory before anything is awaited")
                XCTAssertNil(cache.memoryThumbnail(for: ref(2), maxPixel: 168))
                await done.value
                XCTAssertEqual([2, 3].filter(onDisk), [3])
                XCTAssertEqual(store.widgetArtworkIDs(), [id(3)])
                await cache.seal(allowing: nil).value
            }
        }

        // Nor does a file that has lost its version stay for a cover allowed without one.
        await fill([2])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("covers/\(id(2)).etag"))
        cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store)
        await cache.seal(allowing: [ref(2, nil), ref(3)]).value
        XCTAssertEqual([2, 3].filter(onDisk), [3])
        XCTAssertEqual(store.widgetArtworkIDs(), [id(3)])
    }

    /// Asked for with no version, a cover that is here is not found.
    func testACoverAskedForWithoutAVersionIsNotFound() async throws {
        _ = saveVibes()
        await fill([2])
        for missing in [nil, ""] as [String?] {
            let reference = ref(2, missing)
            for isDecoded in [true, false] {
                if !isDecoded { cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store) }
                XCTAssertNil(cache.memoryImage(for: reference))
                for pixels in [168, 1024] {
                    XCTAssertNil(cache.memoryThumbnail(for: reference, maxPixel: pixels))
                    let seen = await cache.thumbnail(for: reference, maxPixel: pixels, fetch: nil)
                    XCTAssertNil(seen)
                }
                let whole = await cache.cachedImage(for: reference)
                XCTAssertNil(whole)
                let isCurrent = await cache.isCurrent(reference)
                XCTAssertFalse(isCurrent)
            }
            // The one that is named is still there.
            let named = await cache.thumbnail(for: ref(2), maxPixel: 168, fetch: nil)
            XCTAssertNotNil(named)
        }
    }

    /// Nothing is kept unless the version asked for and the one that came are both there and
    /// the same.
    func testADownloadWithoutAVersionIsThrownAway() async throws {
        _ = saveVibes()
        for (named, sent) in [(nil, nil), (nil, "v"), ("", ""), ("", "v"), ("v", nil), ("v", "")] as [(String?, String?)] {
            let reference = ref(2, named), label = "\(named ?? "nil") / \(sent ?? "nil")"
            for policy in [YapArtworkCache.Policy.ifStale, .revalidate] {
                let (image, outcome) = await cache.load(reference, policy: policy, fetch: answering(.image(picture(), etag: sent)))
                XCTAssertNil(image, label)
                XCTAssertEqual(outcome, .failed, label)
                let ahead = await cache.prefetch(reference, policy: policy, fetch: answering(.image(picture(), etag: sent)))
                XCTAssertEqual(ahead, .failed, label)
            }
            let thumbnail = await cache.thumbnail(for: reference, maxPixel: 168, fetch: answering(.image(picture(), etag: sent)))
            XCTAssertNil(thumbnail, label)
            XCTAssertFalse(onDisk(2), label)
            for version in [named, sent, "v"] { XCTAssertNil(cache.memoryImage(for: ref(2, version)), label) }
            XCTAssertEqual(store.widgetArtworkIDs(), [], label)
        }
        // With no version to hold the answer against, the Mac is not even asked.
        let (_, outcome) = await cache.load(ref(2, nil)) { id, _ in
            XCTFail("asked the Mac for \(id)")
            return nil
        }
        XCTAssertEqual(outcome, .failed)
    }

    /// Two versions asked for at once are two requests: neither is given the other's picture.
    func testTwoVersionsOfACoverDoNotShareARequest() async throws {
        let data = picture(), asked = cache!
        async let first = asked.load(ref(10, "one")) { _, _ in
            try? await Task.sleep(for: .milliseconds(100))
            return .image(data, etag: "one")
        }
        async let second = asked.load(ref(10, "two")) { _, _ in
            try? await Task.sleep(for: .milliseconds(100))
            return .image(data, etag: "one")
        }
        let (one, two) = await (first, second)
        XCTAssertEqual(one.1, .downloaded)
        XCTAssertEqual(two.1, .failed)
        XCTAssertNil(two.0)
    }

    /// A sync manager paired with a Mac that is not there, over what is on file.
    @MainActor
    private func paired() -> YapSyncManager {
        let mac = UUID(), tokens = YapInMemoryTokenStore()
        tokens.saveToken(String(repeating: "ab", count: 32), for: mac)
        var state = store.loadSyncState()
        state.upsertPairedMac(YapPairedMac(id: mac, macName: "Mac"), makePrimary: true)
        store.saveSyncState(state)
        return YapSyncManager(
            store: store, tokens: tokens, diagnosticLog: YapDiagnosticLog(directory: folder.appendingPathComponent("log")),
            telemetryStore: YapResourceTelemetryStore(directory: folder.appendingPathComponent("telemetry")), artwork: cache
        )
    }

    /// Opened with the lock on and no Vibes on file, or ones that cannot be read: nothing says
    /// which of the covers here are Ambient's, so none stays.
    @MainActor
    func testALockedLaunchWithoutVibesLeavesNoCoverBehind() async throws {
        for wasRead in [false, true] {
            _ = saveVibes()
            await fill([1, 2, 10, 11, 77])
            XCTAssertFalse(store.widgetArtworkIDs().isEmpty)
            store.clearVibesSnapshot()
            // As after a relaunch, with nothing decoded, and with it.
            if !wasRead { cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store) }
            let sync = paired()
            XCTAssertNil(sync.macVibes)
            sync.setPrivacyLocked(true)
            for number in [1, 2, 10, 11, 77] { XCTAssertNil(cache.memoryImage(for: ref(number))) }
            for _ in 0..<300 where [1, 2, 10, 11, 77].contains(where: onDisk) || !store.widgetArtworkIDs().isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual([1, 2, 10, 11, 77].filter(onDisk), [])
            XCTAssertEqual(store.widgetArtworkIDs(), [])
            await cache.seal(allowing: nil).value
        }
    }

    /// A copy for the widgets whose cover iOS has emptied out of Caches says nothing of its
    /// version: it goes as well.
    func testAWidgetCopyThatCannotBeToldGoesWithTheLock() async throws {
        let vibes = saveVibes()
        await fill([2, 3])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("covers/\(id(2)).img"))
        cache = YapArtworkCache(directory: folder.appendingPathComponent("covers"), widgetStore: store)
        await cache.seal(allowing: vibes.artworkAllowedUnderPrivacyLock()).value
        XCTAssertEqual(store.widgetArtworkIDs(), [id(3)])
        XCTAssertEqual([2, 3].filter(onDisk), [3])
    }

    /// The switch, all the way through the sync manager: with Vibes on file and no Mac to ask.
    @MainActor
    func testSwitchingTheLockOnEvictsWhatTheVibesSayIsAmbient() async throws {
        var vibes = saveVibes()
        vibes.days[0].artworkSource = "ambient"
        for index in 1..<4 { vibes.days[index].artworkSource = "home" }
        store.saveVibesSnapshot(vibes)
        await fill([1, 2, 3, 10, 11])
        let sync = paired()
        sync.setPrivacyLocked(false)
        XCTAssertNotNil(cache.memoryThumbnail(for: ref(2), maxPixel: 168))
        // The setting on file still says off, as when it could not be saved: what the app says goes.
        sync.setPrivacyLocked(true)
        XCTAssertNil(cache.memoryThumbnail(for: ref(2), maxPixel: 168))
        XCTAssertNil(cache.memoryThumbnail(for: ref(11), maxPixel: 168))
        for _ in 0..<200 where onDisk(2) || onDisk(11) || store.hasWidgetArtwork(id: id(2)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual([1, 2, 3, 10, 11].filter(onDisk), [1, 3, 10])
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set([1, 3].map(id)))
    }
}
