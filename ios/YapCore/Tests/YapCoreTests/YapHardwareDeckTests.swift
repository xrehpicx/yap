import XCTest
@testable import YapCore

/// The hardware decks: which style is drawn and that it is remembered, the lens dial and
/// the scrub platter's angles, the camera's readouts, video clips as visual moments, and
/// the timeline of a meeting's kept audio.
final class YapHardwareDeckTests: XCTestCase {
    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapHardwareDeckTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.decks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    // MARK: - Style

    func testMonolithIsTheDefaultStyle() {
        XCTAssertEqual(YapHardwareDeckStyle.default, .monolith)
        XCTAssertEqual(YapSettings().hardwareDeckStyle, .monolith)
        XCTAssertEqual(YapHardwareDeckStyle.allCases, [.monolith, .teComposer, .alabaster])
    }

    func testStyleNames() {
        XCTAssertEqual(YapHardwareDeckStyle.monolith.displayName, "Monolith Disc")
        XCTAssertEqual(YapHardwareDeckStyle.teComposer.displayName, "TE Composer")
        XCTAssertEqual(YapHardwareDeckStyle.alabaster.displayName, "Alabaster")
        for style in YapHardwareDeckStyle.allCases {
            XCTAssertFalse(style.tagline.isEmpty)
        }
    }

    func testANewStoreReadsTheDefaultStyle() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(store.hardwareDeckStyle, .monolith)
        XCTAssertEqual(store.loadSettings().hardwareDeckStyle, .monolith)
    }

    func testStyleIsKeptAcrossStores() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        for style in [YapHardwareDeckStyle.teComposer, .alabaster, .monolith] {
            store.saveHardwareDeckStyle(style)
            XCTAssertEqual(store.hardwareDeckStyle, style)
            // Read again from the same container, as the next launch does.
            let reopened = YapSharedStore(customContainerURL: store.containerURL, enableDarwinNotifications: false)
            XCTAssertEqual(reopened.hardwareDeckStyle, style)
        }
    }

    func testSavingTheStyleLeavesTheOtherSettingsAlone() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        settings.saveSnapsToPhotos = true
        store.saveSettings(settings)
        store.saveHardwareDeckStyle(.alabaster)
        let loaded = store.loadSettings()
        XCTAssertEqual(loaded.hardwareDeckStyle, .alabaster)
        XCTAssertTrue(loaded.privacyLockEnabled)
        XCTAssertTrue(loaded.saveSnapsToPhotos)
    }

    func testSettingsFromBeforeTheDecksReadAsMonolith() throws {
        let encoded = try JSONEncoder().encode(YapSettings(hardwareDeckStyle: .teComposer))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["hardwareDeckStyle"] as? String, "teComposer")
        object.removeValue(forKey: "hardwareDeckStyle")
        object.removeValue(forKey: "keepMeetingAudio")
        let old = try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.hardwareDeckStyle, .monolith)
        // Settings from before meetings had audio keep it from here on, as a new install does.
        XCTAssertTrue(old.keepMeetingAudio)
    }

    func testAStyleFromANewerBuildReadsAsTheDefaultAndKeepsTheSettings() throws {
        let encoded = try JSONEncoder().encode(YapSettings(privacyLockEnabled: true))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["hardwareDeckStyle"] = "brassValve"
        let loaded = try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(loaded.hardwareDeckStyle, .monolith)
        XCTAssertTrue(loaded.privacyLockEnabled)
        XCTAssertEqual(
            try JSONDecoder().decode([YapHardwareDeckStyle].self, from: Data(#"["alabaster","nope"]"#.utf8)),
            [.alabaster, .monolith]
        )
    }

    // MARK: - Angles

    func testAngleIsClockwiseFromTwelve() {
        XCTAssertEqual(YapRotary.angle(x: 50, y: 0, centreX: 50, centreY: 50), 0, accuracy: 0.001)
        XCTAssertEqual(YapRotary.angle(x: 100, y: 50, centreX: 50, centreY: 50), 90, accuracy: 0.001)
        XCTAssertEqual(YapRotary.angle(x: 50, y: 100, centreX: 50, centreY: 50), 180, accuracy: 0.001)
        XCTAssertEqual(YapRotary.angle(x: 0, y: 50, centreX: 50, centreY: 50), 270, accuracy: 0.001)
        XCTAssertEqual(YapRotary.angle(x: 100, y: 0, centreX: 50, centreY: 50), 45, accuracy: 0.001)
        // The centre itself has no direction.
        XCTAssertEqual(YapRotary.angle(x: 50, y: 50, centreX: 50, centreY: 50), 0)
        XCTAssertEqual(YapRotary.distance(x: 53, y: 54, centreX: 50, centreY: 50), 5, accuracy: 0.001)
    }

    func testSignedAngleAndShortestWayRound() {
        XCTAssertEqual(YapRotary.signed(350), -10, accuracy: 0.001)
        XCTAssertEqual(YapRotary.signed(-190), 170, accuracy: 0.001)
        XCTAssertEqual(YapRotary.signed(720 + 30), 30, accuracy: 0.001)
        XCTAssertEqual(YapRotary.delta(from: 350, to: 10), 20, accuracy: 0.001)
        XCTAssertEqual(YapRotary.delta(from: 10, to: 350), -20, accuracy: 0.001)
        XCTAssertEqual(YapRotary.signed(.nan), 0)
    }

    func testADragAddsUpAcrossTwelveOClock() {
        var drag = YapRotaryDrag(startAngle: 300)
        XCTAssertEqual(drag.move(to: 340), 40, accuracy: 0.001)
        XCTAssertEqual(drag.move(to: 20), 80, accuracy: 0.001)
        XCTAssertEqual(drag.move(to: 100), 160, accuracy: 0.001)
        // And back the other way, past where it started.
        XCTAssertEqual(drag.move(to: 350), 50, accuracy: 0.001)
        XCTAssertEqual(drag.move(to: 280), -20, accuracy: 0.001)
        // More than once round.
        var spin = YapRotaryDrag(startAngle: 0)
        for angle in stride(from: 30.0, through: 720.0, by: 30.0) {
            spin.move(to: angle.truncatingRemainder(dividingBy: 360))
        }
        XCTAssertEqual(spin.turned, 720, accuracy: 0.001)
    }

    // MARK: - Lens Dial

    /// The back camera of an iPhone 16 Pro: the ultra-wide, the main lens, and a 5× telephoto.
    private var proSetup: YapCameraZoomSetup {
        YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 10], minZoom: 1, maxZoom: 189)
    }

    func testTheDialIsEngravedWithThePlannersStops() {
        let dial = YapLensDial(options: proSetup.options)
        XCTAssertEqual(dial.stops.map(\.label), ["0.5×", "1×", "2×", "5×"])
        XCTAssertEqual(dial.stops.map(\.rawZoom), [1, 2, 4, 10])
        XCTAssertEqual(dial.stops.map(\.angle), [-57, -19, 19, 57])
        XCTAssertEqual(dial.range, -57...57)
    }

    func testDialsWithFewerAndMoreStops() {
        XCTAssertEqual(YapLensDial.angles(count: 0), [])
        XCTAssertEqual(YapLensDial.angles(count: 1), [0])
        XCTAssertEqual(YapLensDial.angles(count: 2), [-19, 19])
        XCTAssertEqual(YapLensDial.angles(count: 3), [-38, 0, 38])
        // Six stops would run off the upper half at the standard spacing: they close up.
        let six = YapLensDial.angles(count: 6)
        XCTAssertEqual(six.first!, -YapLensDial.maximumReach, accuracy: 0.001)
        XCTAssertEqual(six.last!, YapLensDial.maximumReach, accuracy: 0.001)

        // A camera with a single lens: 1× and its 2× crop.
        let single = YapCameraZoomSetup(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 16)
        XCTAssertEqual(YapLensDial(options: single.options).stops.map(\.label), ["1×", "2×"])
        // The front camera has no picker, and so no dial.
        XCTAssertTrue(YapLensDial(options: YapCameraZoomSetup.none.options).isEmpty)
        XCTAssertEqual(YapLensDial(options: []).angle(forRawZoom: 3), 0)
        XCTAssertEqual(YapLensDial(options: []).rawZoom(forAngle: 30), 1)
    }

    func testEachStopsAngleAndZoomAgree() {
        let dial = YapLensDial(options: proSetup.options)
        for stop in dial.stops {
            XCTAssertEqual(dial.angle(forRawZoom: stop.rawZoom), stop.angle, accuracy: 0.0001)
            XCTAssertEqual(dial.rawZoom(forAngle: stop.angle), stop.rawZoom, accuracy: 0.0001)
        }
    }

    func testBetweenStopsTheDialIsEvenToTheEye() {
        let dial = YapLensDial(options: proSetup.options)
        // Halfway round from 1× to 2× is 1.4×: the square root of two times the main lens.
        XCTAssertEqual(dial.rawZoom(forAngle: 0), 2 * 2.0.squareRoot(), accuracy: 0.0001)
        XCTAssertEqual(dial.angle(forRawZoom: 2 * 2.0.squareRoot()), 0, accuracy: 0.0001)
        // An angle and the zoom it stands for give each other back all the way round.
        for angle in stride(from: -57.0, through: 57.0, by: 3.5) {
            XCTAssertEqual(dial.angle(forRawZoom: dial.rawZoom(forAngle: angle)), angle, accuracy: 0.0001)
        }
        // It only ever goes up.
        let zooms = stride(from: -57.0, through: 57.0, by: 1).map(dial.rawZoom(forAngle:))
        XCTAssertEqual(zooms, zooms.sorted())
    }

    func testTheDialStopsAtItsEnds() {
        let dial = YapLensDial(options: proSetup.options)
        XCTAssertEqual(dial.rawZoom(forAngle: -120), 1)
        XCTAssertEqual(dial.rawZoom(forAngle: 120), 10)
        XCTAssertEqual(dial.rawZoom(forAngle: .nan), 1)
        // A pinch past the last lens leaves the index on it.
        XCTAssertEqual(dial.angle(forRawZoom: 20), 57)
        XCTAssertEqual(dial.angle(forRawZoom: 0.2), -57)
        XCTAssertEqual(dial.angle(forRawZoom: .nan), -57)
        XCTAssertEqual(dial.clamped(90), 57)
    }

    func testAnIndexLetGoNearAStopSettlesOnIt() {
        let dial = YapLensDial(options: proSetup.options)
        XCTAssertEqual(dial.settled(-16), -19)
        XCTAssertEqual(dial.settled(22.5), 19)
        // Between two stops it stays where it was left.
        XCTAssertEqual(dial.settled(0), 0)
        XCTAssertEqual(dial.settled(90), 57)
        XCTAssertEqual(dial.stop(near: -50, tolerance: 12)?.label, "0.5×")
        XCTAssertNil(dial.stop(near: 0, tolerance: 12))
    }

    func testTheDialClicksAsItPassesAStop() {
        let dial = YapLensDial(options: proSetup.options)
        XCTAssertEqual(dial.detent(from: -25, to: -15)?.label, "1×")
        XCTAssertEqual(dial.detent(from: -15, to: -25)?.label, "1×")
        // Arriving on a stop is a click; leaving it is not, and neither is standing still.
        XCTAssertEqual(dial.detent(from: 10, to: 19)?.label, "2×")
        XCTAssertNil(dial.detent(from: 19, to: 25))
        XCTAssertNil(dial.detent(from: 19, to: 19))
        XCTAssertNil(dial.detent(from: -10, to: 10))
        // A fast turn over several stops clicks once, for the one it ends up nearest.
        XCTAssertEqual(dial.detent(from: -57, to: 30)?.label, "2×")
    }

    // MARK: - Readouts

    func testFocalLengthOfEachLens() {
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 0.5), "13 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 1), "24 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 2), "48 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 3), "77 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 5), "120 mm")
        // Between lenses it follows the zoom.
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 1.5), "36 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 10), "240 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: 0), "24 mm")
        XCTAssertEqual(YapCameraReadout.focalLength(forDisplayFactor: .nan), "24 mm")
    }

    func testFocalLengthFollowsThePlannersStops() {
        let setup = proSetup
        let lengths = setup.options.map { YapCameraReadout.focalLength(forDisplayFactor: $0.displayFactor) }
        XCTAssertEqual(lengths, ["13 mm", "24 mm", "48 mm", "120 mm"])
    }

    func testTheReadoutNamesTheLensAndHowSharpAClipIs() {
        XCTAssertEqual(
            YapCameraReadout.line(displayFactor: 1, isVideo: true, videoQuality: .uhd4K),
            "24 mm · 4K"
        )
        XCTAssertEqual(
            YapCameraReadout.line(displayFactor: 5, isVideo: false, videoQuality: .uhd4K),
            "120 mm"
        )
        XCTAssertEqual(
            YapCameraReadout.line(displayFactor: 0.5, isVideo: true, videoQuality: .hd1080),
            "13 mm · HD"
        )
        XCTAssertEqual(
            YapCameraReadout.line(displayFactor: nil, isVideo: false, videoQuality: .hd1080),
            "Front"
        )
        XCTAssertEqual(YapCameraReadout.VideoQuality(shortSide: 2_160), .uhd4K)
        XCTAssertEqual(YapCameraReadout.VideoQuality(shortSide: 1_080), .hd1080)
        XCTAssertEqual(YapCameraReadout.VideoQuality(shortSide: 720), .hd720)
    }

    func testClock() {
        XCTAssertEqual(YapCameraReadout.clock(0), "0:00")
        XCTAssertEqual(YapCameraReadout.clock(14.9), "0:14")
        XCTAssertEqual(YapCameraReadout.clock(725), "12:05")
        XCTAssertEqual(YapCameraReadout.clock(-4), "0:00")
        XCTAssertEqual(YapCameraReadout.clock(.infinity), "0:00")
    }

    // MARK: - Scrub Platter

    func testOnceRoundThePlatterIsTheWholeRecording() {
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: 0, duration: 2_300), 0)
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: 767, duration: 2_300), 120.05, accuracy: 0.01)
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: 2_300, duration: 2_300), 360)
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: 9_000, duration: 2_300), 360)
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: -5, duration: 2_300), 0)
        XCTAssertEqual(YapPlaybackScrub.time(forAngle: 90, duration: 2_300), 575, accuracy: 0.001)
        XCTAssertEqual(YapPlaybackScrub.time(forAngle: 400, duration: 2_300), 2_300)
        XCTAssertEqual(YapPlaybackScrub.time(forAngle: -10, duration: 2_300), 0)
        // A recording with no length has nowhere to seek to.
        XCTAssertEqual(YapPlaybackScrub.angle(forTime: 10, duration: 0), 0)
        XCTAssertEqual(YapPlaybackScrub.time(forAngle: 180, duration: 0), 0)
        XCTAssertEqual(YapPlaybackScrub.time(forAngle: .nan, duration: 60), 0)
    }

    func testAnAngleAndItsTimeGiveEachOtherBack() {
        for seconds in stride(from: 0.0, through: 2_300, by: 115) {
            let angle = YapPlaybackScrub.angle(forTime: seconds, duration: 2_300)
            XCTAssertEqual(YapPlaybackScrub.time(forAngle: angle, duration: 2_300), seconds, accuracy: 0.0001)
        }
    }

    func testDraggingThePlayheadStopsAtEitherEnd() {
        XCTAssertEqual(YapPlaybackScrub.angle(startAngle: 120, turned: 30), 150)
        XCTAssertEqual(YapPlaybackScrub.angle(startAngle: 120, turned: -200), 0)
        // Dragged on past the end, it stays at the end and does not start again.
        XCTAssertEqual(YapPlaybackScrub.angle(startAngle: 300, turned: 90), 360)
        XCTAssertEqual(YapPlaybackScrub.angle(startAngle: 300, turned: 500), 360)

        // A finger that goes from eleven o'clock over twelve to one o'clock.
        var drag = YapRotaryDrag(startAngle: 330)
        let start = YapPlaybackScrub.angle(forTime: 2_200, duration: 2_300)
        drag.move(to: 0)
        drag.move(to: 30)
        XCTAssertEqual(YapPlaybackScrub.angle(startAngle: start, turned: drag.turned), 360)
    }

    func testTheTurnUnderThePlayhead() {
        let starts = [0.0, 12.5, 40, 71]
        XCTAssertNil(YapPlaybackScrub.activeIndex(at: -1, starts: starts))
        XCTAssertEqual(YapPlaybackScrub.activeIndex(at: 0, starts: starts), 0)
        XCTAssertEqual(YapPlaybackScrub.activeIndex(at: 12.4, starts: starts), 0)
        XCTAssertEqual(YapPlaybackScrub.activeIndex(at: 12.5, starts: starts), 1)
        XCTAssertEqual(YapPlaybackScrub.activeIndex(at: 500, starts: starts), 3)
        XCTAssertNil(YapPlaybackScrub.activeIndex(at: 5, starts: []))
        // Two turns that began together: the later one in the transcript.
        XCTAssertEqual(YapPlaybackScrub.activeIndex(at: 13, starts: [0, 12.5, 12.5]), 2)
    }

    func testPinsThatWouldOverlapAreMovedApart() {
        // About the middle of where they belong: one goes back, one stays, one goes on.
        XCTAssertEqual(
            YapPlaybackScrub.pinAngles([100, 102, 104, 250], minimumSeparation: 18), [84, 102, 120, 250]
        )
        // They come back in the order they went in, whatever order that was.
        XCTAssertEqual(
            YapPlaybackScrub.pinAngles([250, 104, 100, 102], minimumSeparation: 18), [250, 120, 84, 102]
        )
        // At the same instant, the order they came in is kept.
        XCTAssertEqual(YapPlaybackScrub.pinAngles([100, 100], minimumSeparation: 18), [91, 109])
        // Moving one pair apart runs into the pin beside it, which moves along with them.
        let chain = YapPlaybackScrub.pinAngles([100, 101, 125], minimumSeparation: 18)
        XCTAssertEqual(chain[0], 100 - 28.0 / 3, accuracy: 0.001)
        XCTAssertEqual(chain[1] - chain[0], 18, accuracy: 0.001)
        XCTAssertEqual(chain[2] - chain[1], 18, accuracy: 0.001)
        // Nothing to move.
        XCTAssertEqual(YapPlaybackScrub.pinAngles([10, 200], minimumSeparation: 18), [10, 200])
        XCTAssertEqual(YapPlaybackScrub.pinAngles([], minimumSeparation: 18), [])
        XCTAssertEqual(YapPlaybackScrub.pinAngles([400], minimumSeparation: 18), [360])
    }

    func testPinsAtTheEndOfTheRecordingStayInsideIt() {
        XCTAssertEqual(YapPlaybackScrub.pinAngles([350, 355, 358], minimumSeparation: 18), [324, 342, 360])
        // The end of the recording is where its beginning is: a pin at each does not touch.
        XCTAssertEqual(YapPlaybackScrub.pinAngles([0, 180, 360], minimumSeparation: 18), [9, 180, 351])
        // More pins than fit at that spacing are spread, in order, and none leaves the platter.
        let many = YapPlaybackScrub.pinAngles(Array(repeating: 180.0, count: 30), minimumSeparation: 18)
        XCTAssertEqual(many, many.sorted())
        XCTAssertTrue(many.allSatisfy { $0 >= 0 && $0 <= 360 })
        XCTAssertEqual(many[1] - many[0], 12, accuracy: 0.001)
    }

    func testNoTwoPinsEverTouch() {
        // The rims the three housings have, with a pin of 28 and 8 between.
        for orbit in [110.0, 118, 122] {
            let separation = YapPlaybackScrub.pinSeparation(diameter: 28, gap: 8, radius: orbit)
            for seed in 1...200 {
                // Bunched up, spread out and in no order, the same every time it is run.
                var state = UInt64(seed)
                let angles = (0..<(2 + seed % 13)).map { _ -> Double in
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    return Double(state >> 33).truncatingRemainder(dividingBy: seed % 3 == 0 ? 40 : 361)
                }
                let placed = YapPlaybackScrub.pinAngles(angles, minimumSeparation: separation)
                XCTAssertEqual(placed, YapPlaybackScrub.pinAngles(angles, minimumSeparation: separation))
                for i in angles.indices {
                    XCTAssertTrue((0...360).contains(placed[i]))
                    for j in angles.indices where i != j {
                        if angles[i] < angles[j] { XCTAssertLessThan(placed[i], placed[j]) }
                        let apart = 2 * orbit * abs(sin((placed[i] - placed[j]) / 2 * .pi / 180))
                        XCTAssertGreaterThan(apart, 28 + 7.9, "seed \(seed)")
                    }
                }
            }
        }
    }

    func testAConversationLaidOutAlongItsLength() {
        let timeline = YapPlaybackTimeline(
            duration: 100,
            turns: [(offset: 0, words: 26), (offset: 5, words: 13), (offset: 60, words: 2)],
            others: [30]
        )
        XCTAssertEqual(timeline.span, 100)
        XCTAssertEqual(timeline.starts, [0, 5, 60])
        // The first turn would take ten seconds to say, and the second began after five.
        XCTAssertEqual(timeline.turns[0].end, 5, accuracy: 0.001)
        XCTAssertEqual(timeline.turns[1].end, 10.5, accuracy: 0.001)
        XCTAssertEqual(timeline.activeIndex(at: 7), 1)
        XCTAssertEqual(timeline.activeIndex(at: 59), 1)
        XCTAssertEqual(timeline.activeIndex(at: 60), 2)

        let density = timeline.density(buckets: 10)
        XCTAssertEqual(density.count, 10)
        XCTAssertEqual(density[0], 1, accuracy: 0.001)
        XCTAssertGreaterThan(density[6], 0)
        XCTAssertEqual(density[3], 0)
        XCTAssertTrue(density.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertEqual(timeline.density(buckets: 0), [])
    }

    func testAConversationIsNeverShorterThanWhatIsInIt() {
        // Saved as five seconds long, with a photo taken after ninety.
        let late = YapPlaybackTimeline(duration: 5, turns: [(offset: 2, words: 4)], others: [90, .nan])
        XCTAssertEqual(late.span, 90)
        // And with a turn that takes longer to say than the conversation is said to last.
        let long = YapPlaybackTimeline(duration: 1, turns: [(offset: 0, words: 52)])
        XCTAssertEqual(long.span, 20.5, accuracy: 0.001)
        // Nothing in it at all.
        let empty = YapPlaybackTimeline(duration: 0, turns: [])
        XCTAssertEqual(empty.span, 0)
        XCTAssertNil(empty.activeIndex(at: 3))
        XCTAssertEqual(empty.density(buckets: 4), [0, 0, 0, 0])
        XCTAssertEqual(YapPlaybackTimeline(duration: .nan, turns: [(offset: .nan, words: 0)]).starts, [0])
    }

    func testTimesTooLargeToAddUpDoNotBreakTheTimeline() {
        let huge = Double.greatestFiniteMagnitude
        let longest = YapPlaybackTimeline.longest
        func check(_ timeline: YapPlaybackTimeline, line: UInt = #line) {
            XCTAssertTrue(timeline.span.isFinite && timeline.span >= 0 && timeline.span <= longest, line: line)
            for turn in timeline.turns {
                XCTAssertTrue(turn.start.isFinite && turn.end.isFinite && turn.start >= 0, line: line)
                XCTAssertGreaterThanOrEqual(turn.end, turn.start, line: line)
            }
            for buckets in [1, 7, 120] {
                let density = timeline.density(buckets: buckets)
                XCTAssertEqual(density.count, buckets, line: line)
                XCTAssertTrue(density.allSatisfy { $0 >= 0 && $0 <= 1 }, line: line)
            }
        }
        let values = [huge, -huge, .infinity, -.infinity, .nan, 0, 12, .leastNonzeroMagnitude, longest]
        for duration in values {
            for offset in values {
                for next in values {
                    check(YapPlaybackTimeline(
                        duration: duration, turns: [(offset: offset, words: 5), (offset: next, words: .max)], others: [offset]
                    ))
                }
            }
        }
        // A broken date does not take the words of the rest with it.
        let late = YapPlaybackTimeline(duration: 60, turns: [(offset: 0, words: 5), (offset: huge, words: 5)])
        XCTAssertEqual(late.starts, [0, longest])
        XCTAssertEqual(late.density(buckets: 4), [1, 0, 0, 1])
        XCTAssertEqual(YapPlaybackTimeline(duration: huge, turns: [], others: [huge]).span, longest)

        // `span` and `turns` can be set to anything after it is made.
        for span in values {
            for start in values {
                for end in values {
                    var timeline = YapPlaybackTimeline(duration: 10, turns: [])
                    timeline.span = span
                    timeline.turns = [.init(start: start, end: end, words: 3), .init(start: 0, end: huge, words: .max)]
                    for buckets in [1, 120] {
                        XCTAssertTrue(timeline.density(buckets: buckets).allSatisfy { $0 >= 0 && $0 <= 1 })
                    }
                }
            }
        }
        // The clocks beside it say these times as well.
        for value in values {
            XCTAssertFalse(YapCameraReadout.clock(value).contains("-"))
            XCTAssertFalse(YapEditorialFormat.clock(value).contains("-"))
        }
        XCTAssertEqual(YapCameraReadout.clock(huge), YapCameraReadout.clock(longest))
    }

    // MARK: - Levels

    func testLevelHistoryKeepsTheNewest() {
        var history = YapDeckLevelHistory(capacity: 4)
        XCTAssertEqual(history.bars(3), [0, 0, 0])
        for level in [0.1, 0.2, 0.3, 0.4, 0.5, 7, -2, .nan] {
            history.push(level)
        }
        XCTAssertEqual(history.levels, [0.5, 1, 0, 0])
        XCTAssertEqual(history.bars(2), [0, 0])
        XCTAssertEqual(history.bars(6), [0, 0, 0.5, 1, 0, 0])
        XCTAssertEqual(history.bars(0), [])
        history.reset()
        XCTAssertTrue(history.levels.isEmpty)
    }

    func testTheHourRingLightsWhereSomethingWasHeard() {
        var ring = YapDeckHourRing(lamps: 60)
        let topOfHour = Date(timeIntervalSince1970: 3_600 * 480_000)
        ring.record(level: 0.6, at: topOfHour.addingTimeInterval(30))
        ring.record(level: 0.9, at: topOfHour.addingTimeInterval(45))
        ring.record(level: 0.4, at: topOfHour.addingTimeInterval(30 * 60))
        XCTAssertEqual(ring.buckets[0], 0.9)
        XCTAssertEqual(ring.buckets[30], 0.4)
        XCTAssertEqual(ring.buckets.filter { $0 > 0 }.count, 2)
        XCTAssertEqual(YapDeckHourRing.sweep(at: topOfHour.addingTimeInterval(30 * 60)), 180, accuracy: 0.001)
        XCTAssertEqual(YapDeckHourRing.sweep(at: topOfHour), 0, accuracy: 0.001)
        // The next hour starts with every lamp out.
        ring.record(level: 0.5, at: topOfHour.addingTimeInterval(3_600 + 5))
        XCTAssertEqual(ring.buckets.filter { $0 > 0 }.count, 1)
        XCTAssertEqual(ring.buckets[0], 0.5)
    }

    // MARK: - Video Moments

    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])

    /// A file standing in for a recorded movie, where the camera leaves it.
    private func makeMovie(bytes: Int = 4_096) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-clip-\(UUID().uuidString).mov")
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func clip(
        id: UUID = UUID(),
        at date: Date = Date(),
        kind: YapVisualMomentKind = .whiteboard,
        meeting: UUID? = nil,
        seconds: Double = 14.2,
        bytes: Int = 4_096
    ) -> YapVisualMoment {
        YapVisualMoment(
            id: id,
            capturedAt: date,
            kind: kind,
            meetingId: meeting,
            video: YapVisualVideo(
                filename: YapVisualVideo.filename(for: id),
                durationSeconds: seconds,
                pixelWidth: 3_840,
                pixelHeight: 2_160,
                hasAudio: false,
                byteCount: bytes
            )
        )
    }

    func testAClipIsAVisualMomentWithAVideo() {
        let photo = YapVisualMoment(kind: .whiteboard)
        XCTAssertFalse(photo.isVideo)
        XCTAssertTrue(photo.goesToMac)
        XCTAssertEqual(photo.displayLabel, "Whiteboard")
        XCTAssertEqual(photo.filenames, [photo.imageFilename])

        let moment = clip()
        XCTAssertTrue(moment.isVideo)
        XCTAssertFalse(moment.goesToMac)
        XCTAssertEqual(moment.displayLabel, "Whiteboard Clip")
        XCTAssertEqual(clip(kind: .ambientPhoto).displayLabel, "Clip")
        XCTAssertEqual(moment.video?.durationLabel, "0:14")
        XCTAssertEqual(moment.filenames, [moment.imageFilename, YapVisualVideo.filename(for: moment.id)])
        XCTAssertTrue(YapVisualVideo.isValidFilename(YapVisualVideo.filename(for: moment.id)))
        XCTAssertFalse(YapVisualVideo.isValidFilename("../\(moment.id.uuidString.lowercased()).mov"))
        XCTAssertFalse(YapVisualVideo.isValidFilename(moment.imageFilename))
        XCTAssertFalse(YapVisualVideo.isValidFilename("clip.mov"))
    }

    func testAClipIsReadBackAsItWasSaved() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let meeting = UUID()
        let moment = clip(meeting: meeting)
        let movie = try makeMovie()
        XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: movie))

        // The movie was moved into the photos' directory, beside its poster.
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
        let stored = try XCTUnwrap(store.visualMomentVideoURL(for: moment))
        XCTAssertEqual(stored.deletingLastPathComponent().lastPathComponent, YapSharedStore.visualMomentsDirectoryName)
        XCTAssertEqual(try Data(contentsOf: stored).count, 4_096)
        XCTAssertEqual(store.visualMomentImageData(for: moment), jpeg)

        let reopened = YapSharedStore(customContainerURL: store.containerURL, enableDarwinNotifications: false)
        let loaded = try XCTUnwrap(reopened.loadVisualMoments().first)
        XCTAssertEqual(loaded, moment)
        XCTAssertEqual(loaded.video?.durationSeconds, 14.2)
        XCTAssertEqual(loaded.video?.pixelWidth, 3_840)
        XCTAssertEqual(loaded.meetingId, meeting)
        XCTAssertEqual(loaded.kind, .whiteboard)
    }

    func testUndoingAClipRemovesItsMovieAndItsPoster() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let photo = YapVisualMoment(capturedAt: Date().addingTimeInterval(-60), kind: .slide)
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: jpeg))
        let moment = clip()
        XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: try makeMovie()))
        let movie = try XCTUnwrap(store.visualMomentVideoURL(for: moment))
        let poster = try XCTUnwrap(store.visualMomentImageURL(for: moment))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))

        // Undo in the camera, and Delete anywhere, end here.
        store.deleteVisualMoment(id: moment.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: poster.path))
        // The photo beside it is untouched.
        XCTAssertEqual(store.loadVisualMoments().map(\.id), [photo.id])
        XCTAssertNotNil(store.visualMomentImageData(for: photo))
    }

    func testAClipThatCannotBeSavedLeavesNothingBehind() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        // No poster: the clip is not kept, and neither is its movie.
        let moment = clip()
        let movie = try makeMovie()
        XCTAssertFalse(store.addVisualMoment(moment, posterJPEG: Data(), movieAt: movie))
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(store.visualMomentVideoURL(for: moment)).path))
        XCTAssertTrue(store.loadVisualMoments().isEmpty)

        // A moment that is not a clip is not saved as one.
        let other = try makeMovie()
        XCTAssertFalse(store.addVisualMoment(YapVisualMoment(kind: .slide), posterJPEG: jpeg, movieAt: other))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(store.loadVisualMoments().isEmpty)
    }

    func testAClipNeverGoesToTheMacAndPhotosStillDo() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let photo = YapVisualMoment(capturedAt: Date().addingTimeInterval(-30), kind: .whiteboard)
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: jpeg))
        let moment = clip()
        XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: try makeMovie()))

        XCTAssertEqual(store.loadVisualMoments().map(\.id), [photo.id, moment.id])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [photo.id])
        // Nothing was sent, so nothing has to be taken back when it is deleted.
        XCTAssertFalse(YapVisualMediaRemoval.macMayHave(moment, wasSent: false))
    }

    func testClearingTheTimelineRemovesClipsToo() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let moment = clip()
        XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: try makeMovie()))
        let movie = try XCTUnwrap(store.visualMomentVideoURL(for: moment))
        store.clearVisualMoments()
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
        XCTAssertTrue(store.loadVisualMoments().isEmpty)
    }

    func testPruningPhotosKeepsAClipsMovie() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let moment = clip(at: Date().addingTimeInterval(-120))
        XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: try makeMovie(bytes: 500_000)))
        let movie = try XCTUnwrap(store.visualMomentVideoURL(for: moment))
        // Every photo saved afterwards prunes the directory. The movie is not a stray file.
        for offset in 0..<3 {
            let photo = YapVisualMoment(capturedAt: Date().addingTimeInterval(Double(offset)), kind: .slide)
            XCTAssertTrue(store.addVisualMoment(photo, jpegData: jpeg))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))
        XCTAssertEqual(store.loadVisualMoments().count, 4)
        // Nor does a movie count against the room photos have: half a megabyte of clip
        // does not push a photo out of a budget of a kilobyte.
        XCTAssertEqual(store.pruneVisualMoments(maxBytes: 1_024), [])
        XCTAssertEqual(store.loadVisualMoments().count, 4)
    }

    func testTheOldestClipsGoWhenThereAreTooMany() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        var clips: [YapVisualMoment] = []
        for index in 0..<4 {
            let moment = clip(at: Date().addingTimeInterval(Double(index) * 10 - 100), bytes: 2_000)
            XCTAssertTrue(store.addVisualMoment(moment, posterJPEG: jpeg, movieAt: try makeMovie(bytes: 2_000)))
            clips.append(moment)
        }
        let photo = YapVisualMoment(capturedAt: Date().addingTimeInterval(-500), kind: .slide)
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: jpeg))

        // Room for two clips: the two oldest go, movie and poster, and the photo stays
        // although it is older than all of them.
        let removed = store.pruneVisualMoments(maxVideoCount: 2)
        XCTAssertEqual(Set(removed), Set(clips.prefix(2).map(\.id)))
        for gone in clips.prefix(2) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(store.visualMomentVideoURL(for: gone)).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(store.visualMomentImageURL(for: gone)).path))
        }
        for kept in clips.suffix(2) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(store.visualMomentVideoURL(for: kept)).path))
        }
        XCTAssertEqual(Set(store.loadVisualMoments().map(\.id)), Set(clips.suffix(2).map(\.id) + [photo.id]))

        // And by size: 2,000 bytes each, room for 3,000.
        XCTAssertEqual(store.pruneVisualMoments(maxVideoBytes: 3_000), [clips[2].id])
    }

    func testARecordFromBeforeClipsIsAPhoto() throws {
        let photo = YapVisualMoment(kind: .slide, caption: "Roadmap")
        let data = try JSONEncoder().encode(photo)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("video"))
        XCTAssertEqual(try JSONDecoder().decode(YapVisualMoment.self, from: data), photo)

        // A clip's record that names a file that is not a clip's is read as its poster.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(clip())) as? [String: Any])
        var video = try XCTUnwrap(object["video"] as? [String: Any])
        video["filename"] = "../../secrets.mov"
        object["video"] = video
        let loaded = try JSONDecoder().decode(YapVisualMoment.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(loaded.video)
        XCTAssertFalse(loaded.isVideo)

        // And one with only its file name keeps the clip.
        object["video"] = ["filename": YapVisualVideo.filename(for: UUID())]
        let bare = try JSONDecoder().decode(YapVisualMoment.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(bare.video?.durationSeconds, 0)
        XCTAssertTrue(bare.isVideo)
    }

    // MARK: - A Clip's Sound

    func testAClipTakesNoMicrophoneWhileYapIsRecording() {
        // Ambient Listening or a meeting has the microphone: the clip is the picture alone.
        XCTAssertEqual(
            YapClipAudio.track(isMicrophoneInUse: true, isMicrophoneAuthorized: true),
            .pictureOnly(.recorderHasMicrophone)
        )
        XCTAssertEqual(
            YapClipAudio.track(isMicrophoneInUse: true, isMicrophoneAuthorized: false),
            .pictureOnly(.recorderHasMicrophone)
        )
        XCTAssertEqual(
            YapClipAudio.track(isMicrophoneInUse: false, isMicrophoneAuthorized: false),
            .pictureOnly(.microphoneDenied)
        )
        XCTAssertEqual(YapClipAudio.track(isMicrophoneInUse: false, isMicrophoneAuthorized: true), .sound)
        XCTAssertNil(YapClipAudio.notice(for: .sound))
        XCTAssertNil(YapClipAudio.explanation(for: .sound))
        XCTAssertEqual(YapClipAudio.notice(for: .pictureOnly(.recorderHasMicrophone)), "Silent")
        XCTAssertEqual(YapClipAudio.notice(for: .pictureOnly(.microphoneDenied)), "No mic")
        // The reason is still there for VoiceOver.
        XCTAssertTrue(YapClipAudio.explanation(for: .pictureOnly(.recorderHasMicrophone))?.contains("already recording") == true)
        XCTAssertTrue(YapClipAudio.explanation(for: .pictureOnly(.microphoneDenied))?.contains("microphone access is off") == true)
    }

    func testTheCameraOnlyGivesBackAnAudioSessionItSwitchedOn() {
        XCTAssertTrue(YapClipAudio.releasesAudioSession(activatedByClip: true, isMicrophoneInUse: false))
        // A meeting started while the clip was running has the session now.
        XCTAssertFalse(YapClipAudio.releasesAudioSession(activatedByClip: true, isMicrophoneInUse: true))
        // A clip without sound never touched it.
        XCTAssertFalse(YapClipAudio.releasesAudioSession(activatedByClip: false, isMicrophoneInUse: false))
        XCTAssertFalse(YapClipAudio.releasesAudioSession(activatedByClip: false, isMicrophoneInUse: true))
    }

    func testCaptureMedia() {
        XCTAssertEqual(YapCaptureMedia.allCases.map(\.title), ["Photo", "Video"])
        XCTAssertGreaterThan(YapClipAudio.maximumSeconds, YapClipAudio.minimumSeconds)
    }

    // MARK: - A Meeting's Audio

    func testAudioRecordedWithoutABreakIsOneStretch() {
        var timeline = YapMeetingAudioTimeline()
        XCTAssertTrue(timeline.isEmpty)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for buffer in 1...50 {
            timeline.append(seconds: 0.1, endingAt: start.addingTimeInterval(Double(buffer) * 0.1))
        }
        XCTAssertEqual(timeline.segments.count, 1)
        XCTAssertEqual(timeline.duration, 5, accuracy: 0.0001)
        XCTAssertEqual(timeline.audioTime(for: start.addingTimeInterval(2)), 2, accuracy: 0.0001)
        XCTAssertEqual(timeline.audioTime(for: start.addingTimeInterval(-9)), 0)
        XCTAssertEqual(timeline.audioTime(for: start.addingTimeInterval(90)), 5, accuracy: 0.0001)
    }

    func testAPausedMeetingHasNoGapInItsAudio() throws {
        var timeline = YapMeetingAudioTimeline()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // A minute recorded, five minutes paused, another half a minute.
        timeline.append(seconds: 60, endingAt: start.addingTimeInterval(60))
        timeline.append(seconds: 30, endingAt: start.addingTimeInterval(390))
        XCTAssertEqual(timeline.segments.count, 2)
        XCTAssertEqual(timeline.duration, 90, accuracy: 0.0001)
        // Something said twenty seconds after the pause is at 1:20 of the audio.
        XCTAssertEqual(timeline.audioTime(for: start.addingTimeInterval(380)), 80, accuracy: 0.0001)
        // A photo taken during the pause sits where the audio picks up again.
        XCTAssertEqual(timeline.audioTime(for: start.addingTimeInterval(200)), 60, accuracy: 0.0001)
        // And back: 1:20 of the audio was recorded twenty seconds after the pause.
        XCTAssertEqual(try XCTUnwrap(timeline.date(forAudioTime: 80)), start.addingTimeInterval(380))
        XCTAssertEqual(try XCTUnwrap(timeline.date(forAudioTime: 30)), start.addingTimeInterval(30))
        XCTAssertEqual(try XCTUnwrap(timeline.date(forAudioTime: 900)), start.addingTimeInterval(390))
        XCTAssertNil(YapMeetingAudioTimeline().date(forAudioTime: 3))

        let data = try JSONEncoder().encode(timeline)
        XCTAssertEqual(try JSONDecoder().decode(YapMeetingAudioTimeline.self, from: data), timeline)
        // Nothing of nothing.
        timeline.append(seconds: 0, endingAt: start.addingTimeInterval(999))
        timeline.append(seconds: .nan, endingAt: start.addingTimeInterval(999))
        XCTAssertEqual(timeline.segments.count, 2)
    }

    func testAudioFilesAreNamedAfterTheirMeeting() {
        let meeting = UUID()
        XCTAssertEqual(YapMeetingAudioFiles.meeting(ofFilename: YapMeetingAudioFiles.audioFilename(for: meeting)), meeting)
        XCTAssertEqual(YapMeetingAudioFiles.meeting(ofFilename: YapMeetingAudioFiles.timelineFilename(for: meeting)), meeting)
        XCTAssertNil(YapMeetingAudioFiles.meeting(ofFilename: "notes.m4a"))
        XCTAssertNil(YapMeetingAudioFiles.meeting(ofFilename: "\(meeting.uuidString).mov"))
        XCTAssertNil(YapMeetingAudioFiles.meeting(ofFilename: ".DS_Store"))
    }

    func testAudioOfDeletedMeetingsGoesAndThenTheOldest() {
        let now = Date()
        let old = UUID(), middle = UUID(), new = UUID(), deleted = UUID()
        let stored = [
            YapMeetingAudioFiles.Stored(meeting: old, bytes: 400, modified: now.addingTimeInterval(-3_000)),
            YapMeetingAudioFiles.Stored(meeting: middle, bytes: 400, modified: now.addingTimeInterval(-2_000)),
            YapMeetingAudioFiles.Stored(meeting: new, bytes: 400, modified: now.addingTimeInterval(-1_000)),
            YapMeetingAudioFiles.Stored(meeting: deleted, bytes: 400, modified: now)
        ]
        let all: Set<UUID> = [old, middle, new]
        // Room for everything: only the audio of the meeting that is gone goes.
        XCTAssertEqual(
            YapMeetingAudioFiles.evictions(stored: stored, meetings: all, recording: nil, budget: 10_000),
            [deleted]
        )
        // Room for two: the oldest goes as well.
        XCTAssertEqual(
            YapMeetingAudioFiles.evictions(stored: stored, meetings: all, recording: nil, budget: 800),
            [deleted, old]
        )
        // The meeting being recorded is never the one that goes, however old its file.
        XCTAssertEqual(
            YapMeetingAudioFiles.evictions(stored: stored, meetings: all, recording: old, budget: 800),
            [deleted, middle]
        )
        // Nor is it taken for a deleted one before it has been saved as a meeting.
        XCTAssertEqual(
            YapMeetingAudioFiles.evictions(stored: stored, meetings: [], recording: deleted, budget: 10_000),
            [old, middle, new]
        )
    }

    func testMeetingAudioIsKeptUntilItIsSwitchedOff() throws {
        XCTAssertTrue(YapSettings().keepMeetingAudio)
        // Switched off, it stays off.
        let off = try JSONDecoder().decode(
            YapSettings.self, from: JSONEncoder().encode(YapSettings(keepMeetingAudio: false))
        )
        XCTAssertFalse(off.keepMeetingAudio)
        let model = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(model.contains("if settings.keepMeetingAudio {\n            YapMeetingAudioRecorder.shared.begin(meeting: meeting.id)"))
    }

    // MARK: - A Meeting's Audio on Disk

    private func makeAudioStore() -> (YapMeetingAudioStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapMeetingAudioTests-\(UUID().uuidString)/meeting-audio", isDirectory: true)
        return (YapMeetingAudioStore(directory: directory), {
            try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
        })
    }

    private var tenSeconds: YapMeetingAudioTimeline {
        var timeline = YapMeetingAudioTimeline()
        timeline.append(seconds: 10, endingAt: Date(timeIntervalSince1970: 1_800_000_010))
        return timeline
    }

    /// Puts a meeting's audio and timeline in `store`, as the recorder leaves them.
    private func keepAudio(of meeting: UUID, in store: YapMeetingAudioStore) throws {
        try store.prepareDirectory()
        try Data("audio".utf8).write(to: store.audioURL(for: meeting))
        try store.protectAudio(for: meeting)
        try store.saveTimeline(tenSeconds, for: meeting)
    }

    private func protection(of url: URL) throws -> FileProtectionType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
    }

    func testAMeetingsAudioIsProtectedOnDisk() throws {
        XCTAssertEqual(YapMeetingAudioStore.protection, .completeUntilFirstUserAuthentication)
        let (store, cleanUp) = makeAudioStore()
        defer { cleanUp() }
        let meeting = UUID()
        let files = [store.directory, store.audioURL(for: meeting), store.timelineURL(for: meeting)]
        // Each starts out in another class, so it is seen to be put in this one and not to
        // have been in it by default.
        let other = FileProtectionType.completeUnlessOpen
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        for file in files.dropFirst() {
            try Data("x".utf8).write(to: file)
        }
        for file in files {
            try FileManager.default.setAttributes([.protectionKey: other], ofItemAtPath: file.path)
        }
        try XCTSkipIf(try protection(of: files[0]) == nil, "this Mac's disk has no protection classes")
        for file in files {
            XCTAssertEqual(try protection(of: file), other, file.lastPathComponent)
        }

        try store.prepareDirectory()
        XCTAssertEqual(try protection(of: files[0]), .completeUntilFirstUserAuthentication)
        XCTAssertEqual(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try store.protectAudio(for: meeting)
        XCTAssertEqual(try protection(of: files[1]), .completeUntilFirstUserAuthentication)
        try store.saveTimeline(tenSeconds, for: meeting)
        XCTAssertEqual(try protection(of: files[2]), .completeUntilFirstUserAuthentication)
        XCTAssertEqual(store.stored(for: meeting)?.timeline, tenSeconds)

        // An audio file that cannot be protected is an error, and not kept without.
        XCTAssertThrowsError(try store.protectAudio(for: UUID()))
        let recorder = try source("Yap/Services/YapMeetingAudio.swift")
        let made = try XCTUnwrap(recorder.range(of: "let created = try AVAudioFile("))
        let protected = try XCTUnwrap(recorder.range(of: "try store.protectAudio(for: meeting)"))
        let used = try XCTUnwrap(recorder.range(of: "file = created"))
        XCTAssertLessThan(made.lowerBound, protected.lowerBound)
        XCTAssertLessThan(protected.lowerBound, used.lowerBound)
    }

    /// A disk whose files are only protected once they have been put under protection, and
    /// which refuses it for some of them.
    private final class StubbornDisk: @unchecked Sendable {
        private let lock = NSLock()
        private var protected: Set<String> = []
        private var refused: Set<String> = []
        /// Refuses by saying nothing: the class is taken, and is not kept.
        private var isSilent = false

        var protector: YapFileProtector {
            YapFileProtector(
                protect: { url in
                    try self.lock.withLock {
                        if self.refused.contains(url.lastPathComponent) {
                            if self.isSilent { return }
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        self.protected.insert(url.lastPathComponent)
                    }
                },
                isProtected: { url in
                    self.lock.withLock { self.protected.contains(url.lastPathComponent) }
                }
            )
        }

        func refuse(_ url: URL, silently: Bool = false) {
            lock.withLock {
                refused.insert(url.lastPathComponent)
                protected.remove(url.lastPathComponent)
                isSilent = silently
            }
        }

        /// As an older Yap left it.
        func forget(_ url: URL) {
            _ = lock.withLock { protected.remove(url.lastPathComponent) }
        }
    }

    private func makeStubbornStore() -> (YapMeetingAudioStore, StubbornDisk, () -> Void) {
        let (plain, cleanUp) = makeAudioStore()
        let disk = StubbornDisk()
        return (YapMeetingAudioStore(directory: plain.directory, protector: disk.protector), disk, cleanUp)
    }

    private func files(of meeting: UUID, in store: YapMeetingAudioStore) -> [Bool] {
        [store.audioURL(for: meeting), store.timelineURL(for: meeting)].map {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    func testATimelineThatCannotBeProtectedGoesWithItsAudio() throws {
        for silently in [false, true] {
            let (store, disk, cleanUp) = makeStubbornStore()
            defer { cleanUp() }
            let meeting = UUID(), other = UUID()
            try keepAudio(of: meeting, in: store)
            try keepAudio(of: other, in: store)

            disk.refuse(store.timelineURL(for: meeting), silently: silently)
            XCTAssertThrowsError(try store.saveTimeline(tenSeconds, for: meeting)) {
                XCTAssertTrue($0 is YapMeetingAudioStore.ProtectionError)
            }
            XCTAssertEqual(files(of: meeting, in: store), [false, false])
            XCTAssertNil(store.stored(for: meeting))
            XCTAssertEqual(files(of: other, in: store), [true, true])

            // The same for the audio itself.
            disk.refuse(store.audioURL(for: other), silently: silently)
            XCTAssertThrowsError(try store.protectAudio(for: other))
            XCTAssertEqual(files(of: other, in: store), [false, false])
        }
        // The recorder then lets go of the file, and writes no more of that meeting.
        let recorder = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertTrue(recorder.contains("""
                } catch is YapMeetingAudioStore.ProtectionError {
                    // The store has deleted the meeting's audio. Nothing more of it is written.
                    file = nil
                    fileMeeting = nil
        """))
        // Nor is the meeting still said to be recorded, by either of the two that find out.
        // `YapMeetingAudioDeviceTests` does it with a disk that refuses.
        XCTAssertTrue(block(in: recorder, from: "    private func open(_ meeting: UUID) {").contains("""
                    fileMeeting = nil
                    giveUp(meeting)
        """))
        XCTAssertTrue(block(in: recorder, from: "    private func saveTimeline() {").contains("giveUp(meeting)"))
        XCTAssertTrue(block(in: recorder, from: "    private func giveUp(_ meeting: UUID) {")
            .contains("if recording == meeting {"))
    }

    func testATimelineThatCannotBeWrittenLeavesTheAudioThatIsThere() throws {
        let (store, cleanUp) = makeAudioStore()
        defer { cleanUp() }
        let meeting = UUID()
        try keepAudio(of: meeting, in: store)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path) }
        XCTAssertThrowsError(try store.saveTimeline(YapMeetingAudioTimeline(), for: meeting)) {
            XCTAssertFalse($0 is YapMeetingAudioStore.ProtectionError)
        }
        XCTAssertEqual(store.stored(for: meeting)?.timeline, tenSeconds)
    }

    func testAudioKeptWithoutProtectionIsGivenItWhenItIsLookedUp() throws {
        let (store, disk, cleanUp) = makeStubbornStore()
        defer { cleanUp() }
        let lookedUp = UUID(), pruned = UUID()
        for meeting in [lookedUp, pruned] {
            try keepAudio(of: meeting, in: store)
            disk.forget(store.audioURL(for: meeting))
            disk.forget(store.timelineURL(for: meeting))
        }
        let isProtected = disk.protector.isProtected
        XCTAssertFalse(isProtected(store.audioURL(for: lookedUp)))

        XCTAssertEqual(store.stored(for: lookedUp)?.timeline, tenSeconds)
        XCTAssertTrue(isProtected(store.audioURL(for: lookedUp)))
        XCTAssertTrue(isProtected(store.timelineURL(for: lookedUp)))
        XCTAssertFalse(isProtected(store.audioURL(for: pruned)))

        // And all of them when the app starts, without any being opened.
        XCTAssertEqual(store.prune(meetings: [lookedUp, pruned], recording: nil), 0)
        XCTAssertTrue(isProtected(store.audioURL(for: pruned)))
        XCTAssertTrue(isProtected(store.timelineURL(for: pruned)))
        XCTAssertEqual(files(of: pruned, in: store), [true, true])
    }

    func testAudioKeptWithoutProtectionThatCannotBeGivenItIsDeleted() throws {
        for silently in [false, true] {
            for refusesAudio in [true, false] {
                let (store, disk, cleanUp) = makeStubbornStore()
                defer { cleanUp() }
                let lookedUp = UUID(), pruned = UUID(), recording = UUID(), fine = UUID()
                for meeting in [lookedUp, pruned, recording, fine] {
                    try keepAudio(of: meeting, in: store)
                }
                for meeting in [lookedUp, pruned, recording] {
                    disk.refuse(
                        refusesAudio ? store.audioURL(for: meeting) : store.timelineURL(for: meeting), silently: silently
                    )
                }
                XCTAssertNil(store.stored(for: lookedUp))
                XCTAssertEqual(files(of: lookedUp, in: store), [false, false])

                XCTAssertEqual(store.prune(meetings: [pruned, recording, fine], recording: recording), 1)
                XCTAssertEqual(files(of: pruned, in: store), [false, false])
                // The one being recorded is the recorder's to end.
                XCTAssertEqual(files(of: recording, in: store), [true, true])
                XCTAssertNotNil(store.stored(for: fine))
            }
        }
    }

    func testAFileInAStricterClassIsLeftInIt() throws {
        let (store, cleanUp) = makeAudioStore()
        defer { cleanUp() }
        let meeting = UUID()
        try store.prepareDirectory()
        try XCTSkipIf(try protection(of: store.directory) == nil, "this Mac's disk has no protection classes")
        try keepAudio(of: meeting, in: store)
        let audio = store.audioURL(for: meeting)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: audio.path)
        XCTAssertNotNil(store.stored(for: meeting))
        XCTAssertEqual(try protection(of: audio), .complete)
        // A file that is not there is not protected.
        XCTAssertFalse(YapFileProtector.disk.isProtected(store.audioURL(for: UUID())))
    }

    func testDeletingAMeetingAndClearingEverythingTakeTheAudioAndTheTimeline() throws {
        let (store, cleanUp) = makeAudioStore()
        defer { cleanUp() }
        let meetings = [UUID(), UUID(), UUID()]
        for meeting in meetings {
            try keepAudio(of: meeting, in: store)
        }
        func names() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: store.directory.path))
        }
        XCTAssertEqual(try names().count, 6)

        // One meeting: both of its files, and nobody else's.
        store.remove(meeting: meetings[0])
        XCTAssertNil(store.stored(for: meetings[0]))
        XCTAssertEqual(try names(), Set(meetings.dropFirst().flatMap {
            [YapMeetingAudioFiles.audioFilename(for: $0), YapMeetingAudioFiles.timelineFilename(for: $0)]
        }))
        // Everything.
        XCTAssertEqual(store.prune(meetings: [], recording: nil, budget: 0), 2)
        XCTAssertEqual(try names(), [])

        // And that is what the app does: with the audio out of any player first.
        let model = try source("Yap/Services/YapDictationBridge.swift")
        for (function, deletes) in [
            ("func deleteMeeting(id: String) {", "YapMeetingAudioRecorder.shared.remove(meeting: uuid)"),
            ("func clearAmbientTurns() {", "YapMeetingAudioRecorder.shared.removeAll()"),
        ] {
            let body = block(in: model, from: function)
            let unloaded = try XCTUnwrap(body.range(of: "YapMeetingPlaybackGate.shared.unloadAll()"), function)
            let deleted = try XCTUnwrap(body.range(of: deletes), function)
            XCTAssertLessThan(unloaded.lowerBound, deleted.lowerBound, function)
        }
        // Forgetting an Ambient moment goes through here.
        XCTAssertTrue(block(in: model, from: "func deleteTurns(_ removing: [YapTranscriptTurn]) {")
            .contains("YapMeetingAudioRecorder.shared.remove(meeting: session)"))
    }

    // MARK: - Privacy Lock

    /// A player as `YapMeetingPlayback` is one: it asks the gate before it loads or plays,
    /// and unloads when the gate says so.
    @MainActor
    private final class TestPlayer {
        let gate: YapMeetingPlaybackGate
        var isLoaded = false
        var isPlaying = false

        init(gate: YapMeetingPlaybackGate) {
            self.gate = gate
            gate.register(self) { [weak self] in
                self?.isPlaying = false
                self?.isLoaded = false
            }
        }

        func load() { isLoaded = !gate.isLocked }
        func play() { isPlaying = !gate.isLocked && isLoaded }
    }

    @MainActor
    func testPrivacyLockStopsAMeetingBeingPlayedAndKeepsItStopped() throws {
        // Shut until the app has read its settings.
        XCTAssertTrue(YapMeetingPlaybackGate().isLocked)
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let player = TestPlayer(gate: gate)
        let other = TestPlayer(gate: gate)
        for player in [player, other] {
            player.load()
            player.play()
            XCTAssertTrue(player.isPlaying)
        }

        // Every one of them, before `setLocked` returns.
        gate.setLocked(true)
        for player in [player, other] {
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoaded)
            player.load()
            player.play()
            XCTAssertFalse(player.isLoaded)
            XCTAssertFalse(player.isPlaying)
        }

        // Off again: what was unloaded is loaded again, and does not start by itself.
        gate.setLocked(false)
        XCTAssertFalse(player.isPlaying)
        player.load()
        player.play()
        XCTAssertTrue(player.isPlaying)
        // Its audio is being deleted.
        gate.unloadAll()
        XCTAssertFalse(player.isLoaded)
        XCTAssertFalse(gate.isLocked)

        // The gate does not keep a player alive.
        weak var gone: TestPlayer?
        do {
            let page = TestPlayer(gate: gate)
            gone = page
        }
        XCTAssertNil(gone)
    }

    func testPrivacyLockReachesTheMeetingPlayer() throws {
        XCTAssertTrue(YapPrivacyLock.effects(wasEnabled: false, isEnabled: true).stopsMeetingPlayback)
        XCTAssertFalse(YapPrivacyLock.effects(wasEnabled: true, isEnabled: false).stopsMeetingPlayback)

        let model = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(model.contains("YapMeetingPlaybackGate.shared.setLocked(loadedSettings.privacyLockEnabled)"))
        let effects = block(in: model, from: "private func applyPrivacyLockEffects(_ effects: YapPrivacyLockEffects) {")
        XCTAssertTrue(effects.contains("YapMeetingPlaybackGate.shared.setLocked(effects.stopsMeetingPlayback)"))

        let player = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertTrue(player.contains("gate.register(self) { [weak self] in\n            self?.unload()"))
        XCTAssertTrue(block(in: player, from: "func load(meeting: UUID?, startedAt: Date, span: Double) {")
            .contains("guard !gate.isLocked else {\n            unload()\n            return"))
        XCTAssertTrue(block(in: player, from: "    func play() {").contains("guard !gate.isLocked, duration > 0, !isPlaying else { return }"))
        let unload = block(in: player, from: "func unload() {")
        XCTAssertTrue(unload.contains("stop()"))
        XCTAssertTrue(unload.contains("player = nil"))

        // The page does it too, and has no deck to press Play on.
        let page = try source("Yap/Views/MeetingDetailView.swift")
        XCTAssertTrue(block(in: page, from: ".onChange(of: isPrivacyLocked) { _, locked in").contains("playback.unload()"))
        XCTAssertTrue(block(in: page, from: "private func showsDeck(_ entry: YapMeetingLibraryEntry) -> Bool {").contains("!isPrivacyLocked"))
    }

    func testPrivacyLockHidesStoredPhotosInTheCamera() throws {
        let newest = YapVisualMoment(kind: .whiteboard)
        XCTAssertEqual(YapPrivacyLock.storedMedia(newest, isLocked: false)?.id, newest.id)
        XCTAssertNil(YapPrivacyLock.storedMedia(newest, isLocked: true))
        XCTAssertNil(YapPrivacyLock.storedMedia(YapVisualMoment?.none, isLocked: false))

        let camera = try source("Yap/Views/YapCameraCaptureView.swift")
        // The deck is given no last capture to show.
        XCTAssertTrue(camera.contains("last: YapPrivacyLock.storedMedia(visual.moments.first, isLocked: isPrivacyLocked),"))
        // Nothing is opened, from the deck or from the pill, but through the one place that
        // refuses; and what is open is closed when the lock comes on.
        XCTAssertTrue(block(in: camera, from: "private func open(_ moment: YapVisualMoment) {")
            .contains("viewing = YapPrivacyLock.storedMedia(moment, isLocked: isPrivacyLocked)"))
        XCTAssertTrue(camera.contains(".onChange(of: isPrivacyLocked, initial: true) { _, locked in\n            if locked { viewing = nil }"))
        XCTAssertEqual(camera.components(separatedBy: "viewing = ").count - 1, 2)
        XCTAssertTrue(block(in: camera, from: "private struct YapCaptureUndoPill: View {").contains("if !isLocked {"))

        // The photo's page shows neither picture nor player under the lock, wherever it was
        // opened from, and lets go of both.
        let viewer = try source("Yap/Views/YapMediaViewerController.swift")
        XCTAssertTrue(viewer.contains("if model.isPrivacyLocked { showLock() } else { build() }"))
        XCTAssertTrue(block(in: try source("Yap/Views/YapMediaViewerChrome.swift"), from: "struct YapViewerLockView: View {")
            .contains("Text(\"Hidden by Privacy Lock\")"))
        let locking = block(in: viewer, from: "func privacyLockChanged(isLocked: Bool) {")
        for line in ["model.letGoForPrivacyLock()", "pager?.letGo()", "pager = nil", "showLock()"] {
            XCTAssertTrue(locking.contains(line), line)
        }
        let model = try source("Yap/Services/YapMediaViewerModel.swift")
        XCTAssertTrue(block(in: model, from: "func letGoForPrivacyLock() {").contains("evict()"))
        XCTAssertTrue(block(in: model, from: "private func evict() {").contains("clip.evict()"))
        let clip = block(in: try source("Yap/Services/YapClipPlayback.swift"), from: "func evict() {")
        for line in ["player.pause()", "player.replaceCurrentItem(with: nil)"] { XCTAssertTrue(clip.contains(line), line) }
        let page = block(in: try source("Yap/Views/YapMediaPager.swift"), from: "    func letGo() {\n        loading?.cancel()")
        for line in ["original = nil", "canvas.letGo()"] { XCTAssertTrue(page.contains(line), line) }
    }

    // MARK: - Meetings Recorder

    func testTheMeetingsTabOpensOnTheRecorderDeck() throws {
        let tab = try source("Yap/Views/MeetingsTabView.swift")
        let library = block(in: tab, from: "private struct MeetingsLibraryView: View {")
        XCTAssertFalse(tab.contains("MeetingRecordComposerCard"))
        // Outside the lazy stack, or a quick scroll could leave the bar in the housing's
        // colour over the list.
        let deck = try XCTUnwrap(library.range(of: "YapMeetingsRecorderDeckView(path: $path"))
        let list = try XCTUnwrap(library.range(of: "LazyVStack("))
        XCTAssertLessThan(deck.lowerBound, list.lowerBound)
        XCTAssertTrue(library.contains(".yapDeckHeadBar(deck, isDeckUnderBar: isDeckUnderBar)"))
        // The tab bar has the list behind it, never the deck.
        XCTAssertFalse(library.contains("yapDeckTabBar"))
        XCTAssertFalse(library.contains("yapDeckBars("))
        for id in ["meetings_search_button", "meetings_status_message"] {
            XCTAssertTrue(library.contains("\"\(id)\""), id)
        }
        XCTAssertTrue(tab.contains("\"meetings_segment_picker\""))
    }

    func testTheRecorderDeckIsDrawnInEveryHousingWithItsKeys() throws {
        let view = try source("Yap/Views/YapMeetingsRecorderDeckView.swift")
        let display = block(in: view, from: "private func display(_ deck: YapDeck) -> some View {")
        for style in YapHardwareDeckStyle.allCases {
            XCTAssertTrue(display.contains("case .\(style):"), "\(style)")
        }
        for id in [
            "meetings_title_field", "meeting_toggle_button", "meetings_snap_button", "meetings_open_live_button",
            "meetings_route_caption", "meeting_pause_button", "ambient_mark_moment_button",
        ] {
            XCTAssertTrue(view.contains("\"\(id)\""), id)
        }
        XCTAssertTrue(view.contains("accessibilityReduceMotion"))
        // It has nothing of what was said on it, so there is nothing for Privacy Lock to hide.
        XCTAssertFalse(view.contains("model.turns"))
        XCTAssertFalse(view.contains("yapLog("))
        // In the app, by all four entries of the project.
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(
            project.components(separatedBy: .newlines).filter { $0.contains("/* YapMeetingsRecorderDeckView.swift") }.count, 4)
    }

    /// The Meetings tab stays mounted behind the others, and Ambient Listening keeps the meter
    /// going all day: a recorder nobody is recording with, or looking at, must cost nothing.
    func testTheRecorderDeckIsStillUnlessItIsRecordingInFrontOfSomeone() throws {
        let view = try source("Yap/Views/YapMeetingsRecorderDeckView.swift")
        let canRun = block(in: view, from: "private var canRun: Bool {")
        for condition in [
            "isRecording", "!model.isMeetingPaused", "isTabShown", "isOnScreen", "scenePhase == .active",
            "!visual.isCameraPresented",
        ] {
            XCTAssertTrue(canRun.contains(condition), condition)
        }
        XCTAssertTrue(view.contains("@Environment(\\.yapIsTabShown) private var isTabShown"))
        XCTAssertTrue(block(in: view, from: "private var isRunning: Bool {").contains("isAppeared && canRun"))

        // The meter is told once each way, and let go of when the deck leaves the screen.
        let watch = block(in: view, from: "private func watchMeter(_ watching: Bool) {")
        XCTAssertTrue(watch.contains("guard watching != isWatchingMeter else { return }"))
        XCTAssertEqual(view.components(separatedBy: "YapDeckMeter.shared.watch()").count - 1, 1)
        XCTAssertEqual(view.components(separatedBy: "YapDeckMeter.shared.unwatch()").count - 1, 1)
        XCTAssertTrue(view.contains(".onChange(of: isRunning) { _, running in watchMeter(running) }"))
        XCTAssertTrue(block(in: view, from: ".onDisappear {").contains("watchMeter(false)"))

        // One timeline, and only while running.
        XCTAssertEqual(view.components(separatedBy: "TimelineView(").count - 1, 1)
        let beat = block(in: view, from: "private struct YapRecorderBeat<Schedule: TimelineSchedule, Content: View>: View {")
        XCTAssertTrue(block(in: beat, from: "if isRunning {").contains("TimelineView(schedule)"))

        // One view hears the meter, and it is only made while running: observing it anywhere
        // else would redraw this deck for as long as Ambient's is watching.
        XCTAssertEqual(view.components(separatedBy: "@ObservedObject private var meter").count - 1, 1)
        XCTAssertEqual(view.components(separatedBy: "YapRecorderMeterReader {").count - 1, 2)
        let level = block(in: view, from: "private struct YapRecorderLevel: View {")
        XCTAssertTrue(block(in: level, from: "if isRunning {").contains("YapRecorderMeterReader {"))
        let halo = block(in: view, from: "private struct YapRecorderHaloPlatter: View {")
        XCTAssertTrue(block(in: halo, from: "if isRunning, !reduceMotion {").contains("YapRecorderMeterReader {"))
    }

    // MARK: - Restraint

    /// What the decks used to say about themselves, and a second and third Play.
    func testTheDecksDoNotExplainOrRepeatThemselves() throws {
        let files = [
            "YapAmbientDeckView", "YapLiveMeetingDeck", "YapPlaybackDeckView", "YapCameraDecks", "YapDeckKit",
            "YapDeckPlatters", "YapDeckStylePicker", "LiveMeetingView", "YapCameraCaptureView", "SettingsTabView",
            "YapMeetingsRecorderDeckView",
        ]
        let all = try files.map { try source("Yap/Views/\($0).swift") }.joined(separator: "\n")
        for phrase in [
            "private to this iPhone", "Outer ring", "Inner ring", "never uploaded\"", "Attached visuals", "this meeting\"",
            "Snap /", "The look of the camera", "Picture only", "N° ", "Session \\(",
        ] {
            XCTAssertFalse(all.contains(phrase), phrase)
        }
        let playback = try source("Yap/Views/YapPlaybackDeckView.swift")
        XCTAssertEqual(playback.components(separatedBy: "playback.toggle()").count - 1, 1)
        // One in each housing.
        XCTAssertEqual(playback.components(separatedBy: " playButton(diameter:").count - 1, 3)
    }

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }
}
