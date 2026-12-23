import AppKit
import CryptoKit
import SwiftUI
import XCTest

@testable import yap_helper

/// Day Look on the Mac: that it draws what the iPhone draws, takes a look with a photo and does
/// without one, never touches the photo's own file, and gives the original back in the viewer.
/// `YapDayLookTests` has the iPhone's side.
final class DayLookTests: XCTestCase {
    private var tmp: URL!
    private let day = "2027-01-15"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-day-look-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    // MARK: - The same picture as on the iPhone

    /// `YapDayLookTests` on the iPhone expects the same tables, from the same file.
    func testTheTableIsTheOneTheIPhoneDraws() throws {
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        XCTAssertEqual(
            try Data(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/Look/YapDayLook.swift")),
            try Data(contentsOf: root.appendingPathComponent("ios/YapCore/Sources/YapCore/Look/YapDayLook.swift")), "one file, twice")

        let warm = try XCTUnwrap(YapDayLook.recipe(for: .init(
            day: "2027-01-15", chillScore: 40, moods: ["happy": 0.7, "surprised": 0.3], accent: [0.9, 0.5, 0.2])))
        let cool = try XCTUnwrap(YapDayLook.recipe(for: .init(day: "2027-01-16", chillScore: 90, moods: ["sad": 0.6, "neutral": 0.4])))
        let bounds = try XCTUnwrap(YapLookRecipe(
            day: "2027-01-17", temperature: -0.15, saturation: 0.08, contrast: 0.06, splitTone: 0.08, shadowHue: 0.58, lightHue: 0.08))
        for (recipe, expected) in [
            (warm, "7a7a9041d7e567ee0ece3b609abb992c7d6b53de655ada925c74e915867a9cbc"),
            (cool, "92ea33efd08554e577cae43d8c4defe4cc4e55a3bde2212fd812514c5bfeacda"),
            (bounds, "4df712951c30fa0262b0cc09c4418ea06d6736b467cccb64b974aa197f787e03"),
        ] {
            let hash = SHA256.hash(data: YapDayLook.cubeData(recipe)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, expected, recipe.drawingKey)
        }
    }

    func testNoLookGoesFarWhoeverSentIt() throws {
        let wild = try JSONDecoder().decode(
            YapLookRecipe.self,
            from: Data(#"{"day":"2027-01-15","temp":50,"sat":50,"con":50,"split":50,"shadow":0.6,"light":0.1}"#.utf8))
        XCTAssertEqual([wild.temperature, wild.saturation, wild.contrast, wild.splitTone], [0.15, 0.08, 0.06, 0.08])
        let cube = YapDayLook.cube(wild), side = YapDayLook.cubeSide
        var sum = 0.0
        for index in 0..<(side * side * side) {
            for (channel, place) in [index % side, index / side % side, index / side / side].enumerated() {
                sum += abs(Double(cube[index * 4 + channel]) - Double(place) / Double(side - 1))
            }
        }
        XCTAssertLessThan(sum / Double(side * side * side * 3), 0.045)
    }

    /// The filter draws the table: a colour comes out as the table has it, and black and white as they were.
    func testThePictureIsDrawnAsTheTableSays() throws {
        let recipe = try look()
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let drawn = YapLookRenderer.image(try picture(space: space), in: recipe)
            XCTAssertEqual(drawn.colorSpace?.name, name, "an iPhone's photo keeps the colours it has")
            let cube = YapDayLook.cube(recipe), side = YapDayLook.cubeSide
            // The grey in the middle is a point of the table.
            let middle = (16 * side * side + 16 * side + 16) * 4
            let grey = try rgb(drawn, 100, 10)
            for channel in 0..<3 {
                XCTAssertEqual(Double(grey[channel]), Double(cube[middle + channel]) * 255, accuracy: 2, "\(name)")
            }
            XCTAssertEqual(try rgb(drawn, 10, 10), [0, 0, 0])
            XCTAssertEqual(try rgb(drawn, 190, 10), [255, 255, 255])
        }
        let plain = try picture()
        XCTAssertTrue(YapLookRenderer.image(plain, in: nil) === plain)
    }

    // MARK: - With a photo, and without

    private func object(_ changes: [String: Any?] = [:]) throws -> [String: Any] {
        let image = try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(), as: .jpeg, quality: 1))
        var body: [String: Any] = [
            "id": UUID().uuidString, "capturedAt": "2027-01-15T07:58:00Z", "kind": "ambientPhoto", "useAsDayCover": false,
            "mimeType": "image/jpeg", "imageBase64": image.base64EncodedString(),
        ]
        for (key, value) in changes { body[key] = value }
        return body
    }

    private func upload(_ changes: [String: Any?] = [:]) throws -> PhoneSyncMediaUpload {
        let body = try JSONDecoder().decode(
            PhoneSyncMediaRequest.self, from: JSONSerialization.data(withJSONObject: object(changes)))
        return try PhoneSyncMediaUpload.make(body, now: t0).get()
    }

    func testAPhotoIsTakenWithALookWithoutOneAndWithOneThatIsNotALook() throws {
        XCTAssertNil(try upload().look, "an iPhone from before looks")
        let sent: [String: Any] = ["day": day, "temp": 0.1, "sat": 0.02, "con": 0.01, "split": 0.05, "shadow": 0.6, "light": 0.1, "doc": true]
        let look = try XCTUnwrap(try upload(["look": sent]).look)
        XCTAssertEqual(look.temperature, 0.1)
        XCTAssertEqual(look.isDocument, true)
        for odd in ["blue", 7, ["day": "never"], ["temp": 0.1], [1, 2]] as [Any] {
            XCTAssertNil(try upload(["look": odd]).look, "\(odd)")
        }
    }

    func testTheLookIsKeptBesideAPhotoWhoseFileIsTheSameWithoutIt() async throws {
        let store = PhoneSyncMediaStore()
        var environment = PhoneSyncMediaEnvironment()
        environment.root = tmp.appendingPathComponent("SyncedMedia", isDirectory: true)
        environment.meetingsRoot = tmp.appendingPathComponent("Meetings", isDirectory: true)
        environment.homeCovers = tmp.appendingPathComponent("covers", isDirectory: true)
        environment.ambientVaultLocked = false
        let fixed = environment
        store.environment = { fixed }
        let device = PhoneSyncDevice(deviceId: "IPHONE-1", deviceName: "iPhone", tokenHash: "hash", pairedAt: t0.timeIntervalSince1970)
        let image = try object()["imageBase64"]
        var files: [Data] = []
        for look in [nil, ["day": day, "temp": 0.15, "split": 0.08, "light": 0.1, "shadow": 0.6] as [String: Any]] {
            let id = UUID().uuidString
            let body = try object(["id": id, "look": look, "imageBase64": image])
            let response = await store.respond(
                to: PhoneSyncHTTPRequest(
                    method: "POST", path: "/v1/media", headers: [:], body: try JSONSerialization.data(withJSONObject: body)),
                device: device, now: t0)
            XCTAssertEqual(response.status, 200)
            let found = try XCTUnwrap(AmbientTimelineStore.newestSyncedRecords(root: fixed.root).first { $0.record.id == id })
            XCTAssertEqual(found.record.look?.temperature, look == nil ? nil : 0.15)
            let sidecar = try String(contentsOf: found.directory.appendingPathComponent("\(id).json"), encoding: .utf8)
            XCTAssertEqual(sidecar.contains("\"look\""), look != nil, "without one it is as it always was")
            files.append(try Data(contentsOf: found.directory.appendingPathComponent(found.record.fileName)))
        }
        XCTAssertEqual(files[0], files[1], "nothing of the look is in the file")
    }

    // MARK: - Look off

    func testAnythingWithWritingOnItIsShownAsItIs() throws {
        XCTAssertEqual(try photo().lookState(), .look(day: day))
        XCTAssertEqual(try photo(kind: .whiteboard).lookState(), .offDocument)
        XCTAssertEqual(try photo(ocr: "Total 42").lookState(), .offDocument)
        XCTAssertEqual(try photo(document: true).lookState(), .offDocument, "the iPhone saw what this Mac cannot")
        XCTAssertEqual(try photo(kind: .whiteboard, document: false).lookState(), .look(day: day), "and its switch is what counts")
        XCTAssertEqual(try photo(kind: .whiteboard, choice: .on).lookState(), .look(day: day))
        XCTAssertEqual(try photo(choice: .off).lookState(), .original)
        XCTAssertEqual(try photo().lookState(words: "Total 42"), .offDocument, "of a locked one that is open")
        var plain = try photo()
        plain.look = nil
        XCTAssertNil(plain.lookState())
        XCTAssertEqual(plain.lookOptions(), [])
        XCTAssertEqual(try photo(kind: .slide).lookOptions(), [.look(day: day), .offDocument])
        XCTAssertEqual(try photo().lookOptions(), [.look(day: day), .original])
    }

    // MARK: - In the viewer

    @MainActor
    func testTheViewerShowsTheLookAndTheOriginalWhileItIsHeldAndCopiesEither() async throws {
        let item = MediaViewerItem(try kept())
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.open(item, among: [item])
        try await until("it shows") { model.phase == .ready }
        XCTAssertEqual(model.lookState, .look(day: day))
        XCTAssertTrue(MediaViewerRail.hasContent(model))
        let graded = try XCTUnwrap(model.graded), original = try XCTUnwrap(model.image)
        XCTAssertTrue(model.shownImage === graded)
        XCTAssertNotEqual(try grey(graded), try grey(original))

        model.canvas(isHeld: true)
        XCTAssertTrue(model.isPeeking)
        XCTAssertTrue(model.shownImage === original)
        model.canvas(isHeld: false)
        XCTAssertTrue(model.shownImage === graded)

        let copied = await model.exportPicture(), untouched = await model.exportPicture(original: true)
        XCTAssertEqual(try rgb(try XCTUnwrap(copied), 100, 10), try grey(graded))
        XCTAssertEqual(try rgb(try XCTUnwrap(untouched), 100, 10), try grey(original))

        // Without blocks and with them alike: what is being covered is the picture as it is.
        model.beginRedaction()
        try await until("redacting") { model.draft != nil }
        XCTAssertTrue(model.shownImage === model.image)
        model.canvas(isHeld: true)
        XCTAssertFalse(model.isPeeking)
        model.close()
        XCTAssertNil(model.graded)
    }

    @MainActor
    func testTurningTheLookOffIsKeptAndTheFileIsNotTouched() async throws {
        let photo = try kept()
        let item = MediaViewerItem(photo)
        let bytes = try Data(contentsOf: photo.imageURL)
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.open(item, among: [item])
        try await until("it shows") { model.phase == .ready }
        for (state, choice) in [(YapLookState.original, YapLookChoice.off), (.look(day: day), .on)] {
            model.setLook(state)
            XCTAssertEqual(model.lookState, state, "at once")
            try await until("it is drawn") { (model.graded != nil) == (choice == .on) }
            try await until("it is kept") { (try? self.reread(photo).look?.choice) == choice }
            XCTAssertEqual(try Data(contentsOf: photo.imageURL), bytes)
        }
        model.close()
    }

    @MainActor
    func testALockedPhotoHasNoLookToSeeOrChoose() async throws {
        let photo = try kept()
        var environment = MediaMomentEnvironment()
        environment.backend = SoftwareVaultBackend()
        environment.homeCovers = tmp.appendingPathComponent("covers", isDirectory: true)
        // Drawn small in its look first, which has to go with the lock.
        let size = AmbientPhotoImageCache.thumbnailPixels
        let small = await AmbientPhotoImageCache.image(for: photo, maxPixels: size, inLook: true)
        XCTAssertNotNil(small)
        try MediaMomentStore.lock(MediaViewerItem(photo), environment: environment)
        AmbientPhotoImageCache.evict([photo])
        XCTAssertNil(AmbientPhotoImageCache.cached(photo, maxPixels: size, inLook: true))
        let locked = MediaViewerItem(try reread(photo))
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.environment = environment
        model.open(locked, among: [locked])
        try await until("it is locked") { model.phase == .locked }
        XCTAssertNil(model.lookState)
        XCTAssertNil(model.graded)
        XCTAssertFalse(MediaViewerRail.hasContent(model))
        model.close()
    }

    /// Every look a photo was drawn in goes with it, not only the one it is shown in now.
    func testEvictingAPhotoDropsItInEveryLook() async throws {
        let photo = try kept(), size = AmbientPhotoImageCache.thumbnailPixels
        var other = photo
        other.look = try XCTUnwrap(YapLookRecipe(day: day, temperature: -0.1))
        for shown in [photo, other] {
            let image = await AmbientPhotoImageCache.image(for: shown, maxPixels: size, inLook: true)
            XCTAssertNotNil(image)
        }
        XCTAssertNotEqual(
            AmbientPhotoImageCache.key(photo, maxPixels: size, inLook: true), AmbientPhotoImageCache.key(other, maxPixels: size, inLook: true))
        AmbientPhotoImageCache.evict([other])
        for shown in [photo, other] {
            XCTAssertNil(AmbientPhotoImageCache.cached(shown, maxPixels: size, inLook: true))
        }
    }

    /// With `YAP_PREVIEW_DIR` set, what the viewer looks like is written there.
    @MainActor
    func testTheRowIsDrawnBesideThePicture() async throws {
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.railOpen = true
        let item = MediaViewerItem(try kept())
        model.open(item, among: [item])
        try await until("it shows") { model.phase == .ready }
        for (name, held) in [("look", false), ("original", true)] {
            model.canvas(isHeld: held)
            let size = CGSize(width: 900, height: 560)
            let host = NSHostingView(rootView: MediaViewerView(model: model).frame(width: size.width, height: size.height))
            host.sizingOptions = []
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            if let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"] {
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("day-look-\(name).png"))
            }
        }
        model.close()
    }

    // MARK: - Helpers

    private func look(_ choice: YapLookChoice? = nil, document: Bool? = nil) throws -> YapLookRecipe {
        try XCTUnwrap(YapLookRecipe(
            day: day, temperature: 0.15, saturation: 0.05, contrast: 0.02, splitTone: 0.08, shadowHue: 0.6, lightHue: 0.1,
            choice: choice, isDocument: document))
    }

    private func photo(
        kind: PhoneSyncMediaKind = .ambientPhoto, ocr: String? = nil, document: Bool? = nil, choice: YapLookChoice? = nil
    ) throws -> AmbientSyncedPhoto {
        AmbientSyncedPhoto(
            id: UUID().uuidString, momentId: nil, capturedAt: t0, receivedAt: t0, kind: kind, dateKey: day, caption: nil,
            ocrText: ocr, attachedTo: "ambient", sessionId: nil, imageURL: tmp.appendingPathComponent("none.jpg"), bytes: 1,
            look: try look(choice, document: document))
    }

    /// A photo with a look and its sidecar, as the endpoint leaves them.
    private func kept() throws -> AmbientSyncedPhoto {
        let id = UUID().uuidString
        let directory = tmp.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(), as: .png))
        XCTAssertTrue(PhoneSyncMediaFiles.write(bytes, to: directory.appendingPathComponent("\(id).png")))
        let record = PhoneSyncMediaRecord(
            id: id, momentId: nil, capturedAt: "2027-01-15T08:00:00Z", receivedAt: "2027-01-15T08:00:00Z", kind: "ambientPhoto",
            dateKey: day, caption: nil, ocrText: nil, attachedTo: "ambient", sessionId: nil, useAsDayCover: false,
            mimeType: "image/png", fileName: "\(id).png", bytes: bytes.count, deviceId: "IPHONE-1", dayCoverFileName: nil,
            look: try look(document: false))
        XCTAssertTrue(PhoneSyncMediaFiles.write(
            try XCTUnwrap(PhoneSyncMediaFiles.encoded(record)), to: directory.appendingPathComponent("\(id).json")))
        return try XCTUnwrap(AmbientTimelineStore.syncedPhoto(record, in: directory))
    }

    private func reread(_ photo: AmbientSyncedPhoto) throws -> AmbientSyncedPhoto {
        let directory = photo.imageURL.deletingLastPathComponent()
        let record = try XCTUnwrap(PhoneSyncMediaFiles.record(inSidecar: "\(photo.id).json", of: directory))
        return try XCTUnwrap(AmbientTimelineStore.syncedPhoto(record, in: directory))
    }

    /// Black, the grey in the middle of the table, and white, side by side.
    private func picture(space: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)) throws -> CGImage {
        let space = try XCTUnwrap(space)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 201, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (index, level) in [0, 0.5, 1].enumerated() {
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [level, level, level, 1])))
            context.fill(CGRect(x: index * 67, y: 0, width: 67, height: 100))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func grey(_ image: NSImage) throws -> [Int] {
        try rgb(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)), 100, 10)
    }

    /// RGB at a pixel counted from the top left corner, in the picture's own colours.
    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: try XCTUnwrap(image.colorSpace),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel.prefix(3).map(Int.init)
    }

    private func until(_ what: String, _ done: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(30)
        while await !done() {
            if Date() > end { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
