import UIKit
import XCTest
@testable import YapCore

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

    private func answering(_ response: YapArtworkResponse?) -> YapArtworkCache.Fetcher {
        { _, _ in response }
    }

    /// The persona is 1, the newest days are 2 to 4, an older day 5; the meeting is 10 and
    /// the moment 11.
    private func saveVibes() -> YapVibesSnapshot {
        let vibes = YapVibesSnapshot(
            generatedAt: "2027-01-15T08:00:00Z", macName: "Mac",
            persona: YapVibesPersona(title: "Builder", summary: "", artworkId: id(1)),
            days: (0..<4).map { YapVibesDay(date: "2027-01-\(15 - $0)", title: "", artworkId: id(2 + $0)) },
            meetings: [
                YapVibesMeeting(id: "m", title: "Sync", createdAt: "2027-01-15T07:00:00Z", artworkId: id(10)),
                YapVibesMeeting(id: "a", title: "Walk", createdAt: "2027-01-15T06:00:00Z", isAmbient: true, artworkId: id(11)),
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
            XCTAssertEqual(pixels(cache.memoryThumbnail(for: reference.id, maxPixel: asked)), size, "there without waiting")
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
        let before = try XCTUnwrap(cache.memoryThumbnail(for: id, maxPixel: 168))
        let after = await cache.thumbnail(for: YapArtworkReference(id: id, etag: "v2"), maxPixel: 168, fetch: answering(.image(picture(.blue), etag: "v2")))
        XCTAssertNotNil(after)
        XCTAssertFalse(before === after)
    }

    func testACoverTheMacNoLongerHasGoesEverywhereAtOnce() async throws {
        _ = saveVibes()
        let reference = YapArtworkReference(id: id(2), etag: "v1")
        _ = await cache.thumbnail(for: reference, maxPixel: 168, fetch: answering(.image(picture(), etag: "v1")))
        XCTAssertTrue(store.hasWidgetArtwork(id: reference.id))

        // Out of reach: the old version stays, though a newer one is named.
        let newer = YapArtworkReference(id: reference.id, etag: "v2")
        let offline = await cache.thumbnail(for: newer, maxPixel: 168, fetch: answering(nil))
        XCTAssertNotNil(offline)
        XCTAssertTrue(store.hasWidgetArtwork(id: reference.id))

        // 404: gone from the disk, from memory and from the widgets' container.
        let gone = await cache.thumbnail(for: newer, maxPixel: 168, fetch: answering(.gone))
        XCTAssertNil(gone)
        XCTAssertNil(cache.memoryThumbnail(for: reference.id, maxPixel: 168))
        XCTAssertNil(cache.memoryImage(for: reference.id))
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
        XCTAssertNil(cache.memoryThumbnail(for: id(77), maxPixel: 168))
        XCTAssertNotNil(cache.memoryThumbnail(for: id(11), maxPixel: 168))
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
}
