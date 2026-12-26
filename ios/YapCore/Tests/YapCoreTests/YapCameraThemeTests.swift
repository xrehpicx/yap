import Foundation
import XCTest
@testable import YapCore

/// The camera's themes: the catalogue, how the choice is saved, what each housing carries, the
/// picker's arithmetic, and, in the app's sources, that a theme changes only how the camera looks.
final class YapCameraThemeTests: XCTestCase {
    private let shown = YapSettingsCatalog.shown
    private let defaults = YapSettingsState.defaults

    // MARK: - Catalogue

    func testThereAreClassicAndEightMore() {
        XCTAssertEqual(
            YapCameraThemeID.allCases.map(\.rawValue),
            ["classic", "plate", "slipstream", "lightMeter", "limeGrid", "glass", "dataBack", "heritage", "reel"])
        XCTAssertEqual(YapCameraThemeID.default, .classic)
        XCTAssertEqual(YapCameraThemeID.allCases.first, .default, "the rail begins with it")
    }

    func testEveryThemeHasANameAndALineOfItsOwn() {
        let themes = YapCameraThemeID.allCases
        XCTAssertEqual(Set(themes.map(\.displayName)).count, themes.count)
        XCTAssertEqual(Set(themes.map(\.tagline)).count, themes.count)
        for theme in themes {
            XCTAssertFalse(theme.displayName.isEmpty)
            XCTAssertLessThanOrEqual(theme.displayName.count, 12, theme.displayName)
            XCTAssertLessThanOrEqual(theme.tagline.count, 40, "one line: \(theme.tagline)")
            // The marks on the cameras these were drawn after belong to their makers.
            for mark in ["Moment", "MPC", "Autobahn", "VWFNDR", "ILFORD", "Leica", "Fuji"] {
                XCTAssertFalse("\(theme.displayName) \(theme.tagline)".localizedCaseInsensitiveContains(mark), mark)
            }
        }
    }

    // MARK: - Saving

    func testSettingsFromBeforeTheThemesAreClassicAndLoseNothing() throws {
        var saved = YapSettings()
        saved.privacyLockEnabled = true
        saved.hardwareDeckStyle = .alabaster
        saved.soundPack = .walnut
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        XCTAssertEqual(json.removeValue(forKey: "cameraTheme") as? String, "classic")
        let old = try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, saved)
        XCTAssertEqual(old.cameraTheme, .classic)
        XCTAssertEqual(try JSONDecoder().decode(YapSettings.self, from: Data("{}".utf8)).cameraTheme, .classic)
    }

    func testAThemeThatCannotBeReadIsClassicAndCostsNothingElse() throws {
        let unreadable: [Any] = ["from-the-future", "", "Plate", 7, true, NSNull(), ["id": "plate"], ["plate"]]
        for value in unreadable {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(YapSettings(privacyLockEnabled: true, soundPack: .walnut))) as? [String: Any])
            json["cameraTheme"] = value
            let read = try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(read.cameraTheme, .classic, "\(value)")
            XCTAssertTrue(read.privacyLockEnabled)
            XCTAssertEqual(read.soundPack, .walnut)
        }
    }

    func testEveryThemeIsKeptInTheStore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-camera-theme-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = YapSharedStore(customContainerURL: folder, enableDarwinNotifications: false)
        XCTAssertEqual(store.cameraTheme, .classic)
        var settings = store.loadSettings()
        settings.hardwareDeckStyle = .teComposer
        store.saveSettings(settings)
        for theme in YapCameraThemeID.allCases.reversed() {
            store.saveCameraTheme(theme)
            XCTAssertEqual(store.cameraTheme, theme)
            XCTAssertEqual(YapSharedStore(customContainerURL: folder, enableDarwinNotifications: false).loadSettings().cameraTheme, theme, "another process reads it")
            XCTAssertEqual(store.hardwareDeckStyle, .teComposer)
        }
    }

    /// The theme is the camera's alone: it goes with no deck, and takes nothing along.
    func testTheThemeAndTheDeckAreChosenApart() {
        var state = defaults
        state.settings.cameraTheme = .limeGrid
        for deck in YapHardwareDeckStyle.allCases {
            state.selectDeck(deck)
            XCTAssertEqual(state.settings.cameraTheme, .limeGrid)
            XCTAssertEqual(state.hardwareSet, .companion(for: deck))
        }
        state.matchDeck()
        XCTAssertEqual(state.settings.cameraTheme, .limeGrid)
    }

    // MARK: - Settings and Search

    func testTheThemeIsInTheCatalogueAndLeadsToItsPage() throws {
        let setting = try XCTUnwrap(shown.setting(id: "camera.theme"))
        XCTAssertEqual(setting.title, "Camera Theme")
        XCTAssertEqual(setting.page, .lookAndFeel)
        XCTAssertEqual(setting.tier, .primary)
        XCTAssertFalse(setting.isSwitch)
        let target = try XCTUnwrap(YapSettingsCatalog.target(for: "camera.theme"))
        XCTAssertEqual(target.screen, .camera)
        XCTAssertTrue(target.screen.hasRoute)
        XCTAssertNil(target.row, "it is the whole page")
    }

    func testSearchFindsItByNameByThemeAndByWhatItIs() {
        for query in ["camera theme", "camera themes", "camera controls", "viewfinder", "shutter", "camera style"] {
            XCTAssertTrue(shown.search(query: query).contains { $0.id == "camera.theme" }, query)
        }
        XCTAssertEqual(shown.search(query: "camera theme").first?.id, "camera.theme")
        for theme in YapCameraThemeID.allCases {
            XCTAssertTrue(shown.search(query: theme.displayName).contains { $0.id == "camera.theme" }, theme.displayName)
        }
        for theme in [YapCameraThemeID.slipstream, .lightMeter, .limeGrid, .dataBack, .heritage] {
            XCTAssertEqual(shown.search(query: theme.displayName).first?.id, "camera.theme", theme.displayName)
        }
        // The decks are still found by their own names.
        for deck in YapHardwareDeckStyle.allCases {
            XCTAssertEqual(shown.search(query: deck.displayName).first?.id, "look.deck", deck.displayName)
        }
        XCTAssertEqual(shown.search(query: "keyboard theme").first?.id, "keyboard.theme")
    }

    func testAChosenThemeIsOneChangeAndIsNamed() throws {
        XCTAssertEqual(shown.pageSubtitle(for: .lookAndFeel, in: defaults), "Monolith Disc")
        var state = defaults
        state.settings.cameraTheme = .lightMeter
        XCTAssertEqual(shown.pageSubtitle(for: .lookAndFeel, in: state), "Monolith Disc · Light Meter Camera")
        XCTAssertEqual(shown.modifiedSettings(for: .lookAndFeel, in: state, comparedTo: defaults).map(\.id), ["camera.theme"])
        _ = shown.reset(id: "camera.theme", in: &state, to: defaults, at: Date())
        XCTAssertEqual(state, defaults)
    }

    // MARK: - Specs

    func testClassicIsWhatTheCameraWasBeforeTheThemes() {
        for deck in YapHardwareDeckStyle.allCases {
            let spec = YapCameraThemeSpec.spec(for: .classic, deck: deck)
            XCTAssertEqual(spec.look, .chrome)
            XCTAssertEqual(spec.importKey, .chrome)
            XCTAssertFalse(spec.hasLookDial)
            XCTAssertEqual(spec.clipClock, deck == .monolith ? .island : .housing, "\(deck)")
        }
    }

    func testOnlyClassicChangesWithTheDeck() {
        for theme in YapCameraThemeID.allCases where theme != .classic {
            let specs = YapHardwareDeckStyle.allCases.map { YapCameraThemeSpec.spec(for: theme, deck: $0) }
            XCTAssertTrue(specs.allSatisfy { $0 == specs[0] }, "\(theme)")
            if specs[0].hasLookDial { XCTAssertEqual(specs[0].look, .housing, "\(theme)") }
        }
    }

    func testOnlyHeritageHasTheOpticsOnIt() {
        for theme in YapCameraThemeID.allCases {
            for deck in YapHardwareDeckStyle.allCases {
                XCTAssertEqual(YapCameraThemeSpec.spec(for: theme, deck: deck).optics, theme == .heritage ? .housing : .chrome, "\(theme)")
            }
        }
        for theme in [YapCameraThemeID.heritage, .reel] {
            let spec = YapCameraThemeSpec.spec(for: theme, deck: .monolith)
            XCTAssertEqual(spec.look, .chrome, "\(theme)")
            XCTAssertEqual(spec.importKey, .chrome, "\(theme)")
            XCTAssertEqual(spec.clipClock, .housing, "\(theme)")
            XCTAssertFalse(spec.hasLookDial, "\(theme)")
        }
    }

    /// Yap from before these two reads them as Classic, and this one keeps them for the locked camera.
    func testTheLockedCameraIsToldOfTheNewThemes() throws {
        for theme in [YapCameraThemeID.heritage, .reel] {
            let said = YapCameraCaptureContext(selectedThemeID: theme)
            let read = try JSONDecoder().decode(YapCameraCaptureContext.self, from: JSONEncoder().encode(said))
            XCTAssertEqual(read.selectedThemeID, theme)
        }
    }

    // MARK: - Feel

    func testTheSevenFromBeforeFeelAsTheyDid() {
        let before = YapCameraThemeID.allCases.filter { ![.heritage, .reel].contains($0) }
        XCTAssertEqual(before.count, 7)
        for theme in before {
            let feel = YapCameraThemeFeel.feel(for: theme)
            XCTAssertEqual(feel.key, .init(.light, 1), "\(theme)")
            XCTAssertEqual(feel.shutter, .init(.light, 1), "\(theme)")
            XCTAssertEqual(feel.transport, .init(.medium, 1), "\(theme)")
            XCTAssertEqual(feel.texture, "Standard", "\(theme)")
        }
    }

    func testHeritageAndReelFeelLikeNothingElse() {
        let heritage = YapCameraThemeFeel.feel(for: .heritage), reel = YapCameraThemeFeel.feel(for: .reel)
        XCTAssertEqual(heritage.key, .init(.rigid, 0.75))
        XCTAssertEqual(heritage.shutter, .init(.rigid, 1))
        XCTAssertEqual(heritage.transport, .init(.medium, 1))
        XCTAssertEqual(reel.key, .init(.soft, 0.85))
        XCTAssertEqual(reel.shutter, .init(.medium, 0.9))
        XCTAssertEqual(reel.transport, .init(.heavy, 0.9))
        XCTAssertNotEqual(heritage, .feel(for: .classic))
        XCTAssertNotEqual(reel, .feel(for: .classic))
        XCTAssertNotEqual(heritage, reel)
        for theme in YapCameraThemeID.allCases {
            let feel = YapCameraThemeFeel.feel(for: theme)
            XCTAssertFalse(feel.texture.isEmpty)
            for tap in [feel.key, feel.shutter, feel.transport] {
                XCTAssertGreaterThan(tap.intensity, 0, "\(theme)")
                XCTAssertLessThanOrEqual(tap.intensity, 1, "\(theme)")
            }
        }
    }

    /// What the camera does is felt as the theme says, wherever it is done.
    func testTheCameraAndTheLockedOneFeelAsTheThemeDoes() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        for (part, feel) in [
            ("private func show(surface wanted: YapCameraSurface) {", "feel.key"), ("            flip: {", "feel.key"),
            ("private func toggleSound() {", "feel.key"), ("private func openRecipes() {", "feel.key"),
            ("private func shoot() {", "feel.shutter"), ("private func startClip() {", "feel.transport")
        ] {
            XCTAssertTrue(try block(part, in: camera).contains("YapHaptics.camera(\(feel))"), part)
        }
        let perform = try block("private func perform(_ action: YapShutterPress.Action?) {", in: camera)
        XCTAssertEqual(perform.components(separatedBy: "YapHaptics.camera(feel.transport)").count - 1, 2)
        XCTAssertFalse(perform.contains("YapHaptics.medium()"))
        let kit = try code("Yap/Views/YapCameraThemeKit.swift")
        XCTAssertTrue(try block("struct YapCameraLensKey<Face: View>: View {", in: kit).contains("if state.hapticsEnabled { YapHaptics.camera(state.feel.key) }"))
        let taps = try block("static func camera(_ tap: YapCameraThemeFeel.Tap) {", in: kit)
        for weight in YapCameraThemeFeel.Weight.allCases { XCTAssertTrue(taps.contains("case .\(weight.rawValue): style = .\(weight.rawValue)"), "\(weight)") }
        XCTAssertTrue(taps.contains("impactOccurred(intensity: tap.intensity)"))

        let locked = try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        try assertInOrder(
            ["guard context?.hapticsEnabled != false else { return }", "YapHaptics.camera(tap)"],
            in: block("private func feel(_ tap: YapCameraThemeFeel.Tap) {", in: locked))
        XCTAssertTrue(try block("private func blink() {", in: locked).contains("feel(themeFeel.shutter)"))
        XCTAssertEqual(try block("private func perform(_ action: YapShutterPress.Action?) {", in: locked).components(separatedBy: "feel(themeFeel.transport)").count - 1, 3)
    }

    // MARK: - Tape

    func testTheTapeRunsFromItsLeaderToTheReel() {
        let leader = YapCameraReelTape.leader
        for length in [leader, 60, 131.5, 400] {
            XCTAssertEqual(YapCameraReelTape.recorded(progress: 0, length: length), leader, accuracy: 1e-9)
            XCTAssertEqual(YapCameraReelTape.recorded(progress: 1, length: length), length, accuracy: 1e-9)
            XCTAssertEqual(YapCameraReelTape.remaining(progress: 0, length: length), length, accuracy: 1e-9)
            XCTAssertEqual(YapCameraReelTape.remaining(progress: 1, length: length), 0, accuracy: 1e-9)
            var recorded = 0.0, remaining = Double.infinity
            for step in 0...360 {
                let progress = Double(step) / 360
                let on = YapCameraReelTape.recorded(progress: progress, length: length)
                let left = YapCameraReelTape.remaining(progress: progress, length: length)
                XCTAssertGreaterThanOrEqual(on, recorded)
                XCTAssertLessThanOrEqual(left, remaining)
                XCTAssertTrue((0...length + 1e-9).contains(on))
                XCTAssertTrue((0...length + 1e-9).contains(left))
                (recorded, remaining) = (on, left)
            }
        }
        XCTAssertEqual(YapCameraReelTape.recorded(progress: 0.5, length: 110), 60, accuracy: 1e-9)
        XCTAssertEqual(YapCameraReelTape.remaining(progress: 0.25, length: 200), 150, accuracy: 1e-9)
    }

    func testTheTapeIsALengthWhateverItIsTold() {
        let wild = [Double.nan, .infinity, -.infinity, -4, 7]
        for progress in wild + [0, 0.5, 1] {
            for length in wild + [0, 3, 100] {
                for tape in [YapCameraReelTape.recorded(progress: progress, length: length), YapCameraReelTape.remaining(progress: progress, length: length)] {
                    XCTAssertTrue(tape.isFinite, "\(progress), \(length)")
                    XCTAssertGreaterThanOrEqual(tape, 0, "\(progress), \(length)")
                    XCTAssertLessThanOrEqual(tape, length.isFinite ? max(0, length) : 0, "\(progress), \(length)")
                }
            }
        }
        // Nothing to go by is a clip that has not begun, and too much is one that is over.
        XCTAssertEqual(YapCameraReelTape.recorded(progress: .nan, length: 100), YapCameraReelTape.leader)
        XCTAssertEqual(YapCameraReelTape.recorded(progress: 7, length: 100), 100)
        XCTAssertEqual(YapCameraReelTape.recorded(progress: 0, length: 3), 3, "shorter than its leader")
    }

    // MARK: - Shape

    func testTheShapeKeyGoesRoundEveryShape() {
        let all = YapCameraAspectRatio.allCases
        var ratio = YapCameraAspectRatio.native, seen: [YapCameraAspectRatio] = []
        for _ in all {
            seen.append(ratio)
            ratio = ratio.next
        }
        XCTAssertEqual(seen, all)
        XCTAssertEqual(ratio, .native)
        XCTAssertEqual(all.map(\.spoken), ["4 to 3", "35 millimeter, 3 to 2", "16 to 9", "1 to 1", "Panorama, 65 to 24"])
    }

    // MARK: - Island HUD

    func testTheHUDNeverReachesClose() {
        for width in [320.0, 375, 390, 393, 402, 420, 430, 440, 744, 1024] {
            let widest = YapCameraIsland.maximumWidth(screenWidth: width)
            let left = (width - widest) / 2
            XCTAssertGreaterThanOrEqual(left, YapCameraIsland.margin + YapCameraIsland.closeWidth + YapCameraIsland.gap - 0.001, "\(width)")
            // `● 12:05 · 1.4×` with the stop key, without the rulers.
            XCTAssertGreaterThanOrEqual(widest, 170, "\(width)")
        }
        XCTAssertEqual(YapCameraIsland.maximumWidth(screenWidth: 393), 249)
        XCTAssertEqual(YapCameraIsland.maximumWidth(screenWidth: 60), 0)
        XCTAssertEqual(YapCameraIsland.height, YapCameraIsland.closeWidth, "the row keeps its height as a clip begins")
    }

    // MARK: - Stage

    private struct Device {
        let name: String, width: Double, height: Double, top: Double, bottom: Double
    }

    private let devices = [
        Device(name: "SE", width: 375, height: 667, top: 20, bottom: 0),
        Device(name: "mini", width: 375, height: 812, top: 50, bottom: 34),
        Device(name: "17", width: 402, height: 874, top: 62, bottom: 34),
        Device(name: "Air", width: 420, height: 912, top: 68, bottom: 34),
        Device(name: "Pro Max", width: 440, height: 956, top: 62, bottom: 34),
        Device(name: "iPad", width: 1032, height: 1376, top: 24, bottom: 20)
    ]

    func testNothingOnTheStageIsOverAnythingElse() {
        for device in devices {
            for caption in [104.0, 122, 160] {
                for header in [0.0, 52] {
                    let stage = YapCameraStageLayout(
                        screenWidth: device.width, screenHeight: device.height, containerWidth: device.width, containerHeight: device.height,
                        topInset: device.top, bottomInset: device.bottom, header: header, caption: caption)
                    let name = "\(device.name), \(caption), \(header)"
                    let top = stage.centreY - stage.phoneHeight / 2, bottom = stage.centreY + stage.phoneHeight / 2
                    XCTAssertGreaterThanOrEqual(top, device.top + header, name)
                    XCTAssertLessThanOrEqual(bottom, stage.captionTop, name)
                    XCTAssertLessThanOrEqual(stage.captionTop + stage.captionHeight, stage.railTop + 0.001, name)
                    XCTAssertLessThanOrEqual(stage.railTop + YapCameraStageLayout.railHeight, device.height - device.bottom + 0.001, name)
                    XCTAssertLessThanOrEqual(stage.phoneWidth, device.width - 48 + 0.001, name)
                    XCTAssertEqual(stage.centreX, device.width / 2, name)
                    XCTAssertEqual(stage.panelLeading, 0, name)
                    // The same shape as the screen it is a picture of.
                    XCTAssertEqual(stage.phoneWidth / stage.phoneHeight, device.width / device.height, accuracy: 0.0001, name)
                }
            }
        }
    }

    func testAPhoneIsAlwaysSeen() {
        // A small one, with the largest text.
        let low = YapCameraStageLayout(
            screenWidth: 375, screenHeight: 667, containerWidth: 375, containerHeight: 667, topInset: 64, bottomInset: 0, header: 52, caption: 330)
        XCTAssertEqual(low.scale, YapCameraStageLayout.minimumScale)
        let nothing = YapCameraStageLayout(
            screenWidth: 0, screenHeight: 0, containerWidth: 0, containerHeight: 0, topInset: 0, bottomInset: 0, header: 0, caption: 0)
        XCTAssertTrue(nothing.scale.isFinite && nothing.scale > 0)
        let huge = YapCameraStageLayout(
            screenWidth: 393, screenHeight: 852, containerWidth: 2_000, containerHeight: 3_000, topInset: 0, bottomInset: 0, header: 0, caption: 100)
        XCTAssertEqual(huge.scale, YapCameraStageLayout.maximumScale)
    }

    /// On its side the phone is on the left, and the caption and the rail are beside it: as the drawn
    /// phone of Settings, and as the camera's own screen, which is on its side as well.
    func testOnItsSideThePhoneIsBesideTheCaption() {
        for (width, height) in [(667.0, 375.0), (852, 393), (932, 430)] {
            for (screenWidth, screenHeight) in [(393.0, 852.0), (width, height)] {
                for header in [0.0, 52] {
                    let stage = YapCameraStageLayout(
                        screenWidth: screenWidth, screenHeight: screenHeight, containerWidth: width, containerHeight: height,
                        topInset: header == 0 ? 44 : 0, bottomInset: 21, header: header, caption: 122)
                    let name = "\(width), \(screenWidth), \(header)"
                    XCTAssertGreaterThanOrEqual(stage.centreX - stage.phoneWidth / 2, 16, name)
                    XCTAssertLessThanOrEqual(stage.centreX + stage.phoneWidth / 2, stage.panelLeading, name)
                    XCTAssertGreaterThanOrEqual(stage.centreY - stage.phoneHeight / 2, header, name)
                    XCTAssertLessThanOrEqual(stage.centreY + stage.phoneHeight / 2, height - 21, name)
                    XCTAssertGreaterThanOrEqual(stage.captionTop, header, name)
                    XCTAssertGreaterThan(stage.phoneHeight, 90, name)
                }
            }
        }
    }

    func testAClosedStageIsTheCameraItself() {
        let stage = YapCameraStageLayout(
            screenWidth: 402, screenHeight: 874, containerWidth: 402, containerHeight: 874, topInset: 62, bottomInset: 34, header: 52, caption: 116)
        XCTAssertEqual(stage.scale(openness: 0), 1)
        XCTAssertEqual(stage.scale(openness: 1), stage.scale, accuracy: 1e-12)
        XCTAssertLessThan(stage.scale, 1)
    }

    // MARK: - Curves

    func testAPageIsWholeInTheMiddleAndTheSameOnBothSides() {
        let curves: [(String, (Double) -> Double)] = [
            ("presence", YapCameraStageCurve.presence), ("deck scale", YapCameraStageCurve.deckScale),
            ("deck opacity", YapCameraStageCurve.deckOpacity), ("caption", YapCameraStageCurve.captionOpacity),
            ("rail scale", YapCameraStageCurve.railScale), ("rail opacity", YapCameraStageCurve.railOpacity)
        ]
        for (name, curve) in curves {
            XCTAssertEqual(curve(0), 1, accuracy: 1e-12, name)
            var previous = 1.0
            for step in 0...200 {
                let distance = Double(step) / 100
                let value = curve(distance)
                XCTAssertEqual(value, curve(-distance), accuracy: 1e-12, name)
                XCTAssertTrue((0...1).contains(value), name)
                XCTAssertLessThanOrEqual(value, previous + 1e-12, "\(name) at \(distance)")
                previous = value
            }
            for wild in [Double.nan, .infinity, -.infinity] { XCTAssertTrue(curve(wild).isFinite, name) }
        }
        // At every point of a swipe the discs of the rail add up to one.
        for step in 0...100 {
            let t = Double(step) / 100
            XCTAssertEqual(YapCameraStageCurve.presence(t) + YapCameraStageCurve.presence(t - 1), 1, accuracy: 1e-12)
        }
        XCTAssertEqual(YapCameraStageCurve.captionOpacity(0.5), 0, "two names are never over each other")
    }

    func testTheNearestPageIsTheOneShownAndASwipeAcrossTicksOnceForEach() {
        let count = YapCameraThemeID.allCases.count
        XCTAssertEqual(YapCameraStageCurve.page(at: -0.4, count: count), 0)
        XCTAssertEqual(YapCameraStageCurve.page(at: 40, count: count), count - 1)
        XCTAssertEqual(YapCameraStageCurve.page(at: .nan, count: count), 0)
        XCTAssertEqual(YapCameraStageCurve.page(at: 3, count: 0), 0)
        var page = 0, ticks = 0
        for step in 0...((count - 1) * 100) {
            let next = YapCameraStageCurve.page(at: Double(step) / 100, count: count)
            if next != page { ticks += 1 }
            page = next
        }
        XCTAssertEqual(page, count - 1)
        XCTAssertEqual(ticks, count - 1)
        XCTAssertTrue(YapCameraStageCurve.isSettled(2.004))
        XCTAssertFalse(YapCameraStageCurve.isSettled(2.4))
        XCTAssertFalse(YapCameraStageCurve.isSettled(.nan))
    }

    // MARK: - Look Dial

    func testTheLookDialClicksFromOneLookToTheNextAndStopsAtBothEnds() {
        for count in 2...12 {
            let spacing = YapCameraLookDial.spacing(count: count)
            XCTAssertLessThanOrEqual(spacing * Double(count - 1), 330.001, "never round twice")
            XCTAssertLessThanOrEqual(spacing, YapCameraLookDial.widestSpacing)
            for start in 0..<count {
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: 0, count: count), start)
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: spacing * 0.4, count: count), start)
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: -spacing, count: count), min(start + 1, count - 1))
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: spacing, count: count), max(start - 1, 0))
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: 1e300, count: count), 0)
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: -1e300, count: count), count - 1)
                XCTAssertEqual(YapCameraLookDial.index(from: start, turnedBy: .nan, count: count), start)
            }
        }
        XCTAssertEqual(YapCameraLookDial.index(from: 3, turnedBy: 10, count: 0), 0)
    }

    func testADayIsEngravedInThreeLetters() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(YapCameraLookDial.engraving(forDay: "2026-12-23", calendar: calendar, locale: locale), "WED")
        XCTAssertEqual(YapCameraLookDial.engraving(forDay: "2026-12-20", calendar: calendar, locale: locale), "SUN")
        XCTAssertEqual(YapCameraLookDial.engraving(forDay: "someday", calendar: calendar, locale: locale), "someday")
    }

    // MARK: - In the App

    private static let housings = [
        "YapCameraPlateDeck", "YapCameraLightMeterDeck", "YapCameraGridDeck", "YapCameraGlassDeck", "YapCameraDataBackDeck",
        "YapCameraHeritageDeck", "YapCameraReelDeck"
    ]

    /// A housing is given the camera's state and actions, and has no other way to the camera, to
    /// what is stored, or to the settings.
    func testAHousingOnlyDrawsWhatItIsGiven() throws {
        for file in Self.housings {
            let text = try code("Yap/Views/\(file).swift")
            for other in [
                "YapAppModel", "YapVisualCaptureService", "YapSharedStore", "AVFoundation", "YapVisualImageLoader", "imageFilename",
                "YapDeckVisualThumb", "UIImage", "@EnvironmentObject", "@ObservedObject", "state.last", "onTapGesture", "DragGesture"
            ] {
                XCTAssertFalse(text.contains(other), "\(other) in \(file)")
            }
        }
    }

    /// Every housing has every control, through the wrapper that says what it does. What the row at
    /// the top has is not on the housing as well.
    func testEveryHousingHasEveryControlOnce() throws {
        let plates = try code("Yap/Views/YapCameraPlateDeck.swift").components(separatedBy: "struct YapCameraSlipstreamDeck: View {")
        XCTAssertEqual(plates.count, 2)
        let housings: [YapCameraThemeID: String] = [
            .plate: plates[0], .slipstream: plates[1],
            .lightMeter: try code("Yap/Views/YapCameraLightMeterDeck.swift"), .limeGrid: try code("Yap/Views/YapCameraGridDeck.swift"),
            .glass: try code("Yap/Views/YapCameraGlassDeck.swift"), .dataBack: try code("Yap/Views/YapCameraDataBackDeck.swift"),
            .heritage: try code("Yap/Views/YapCameraHeritageDeck.swift"), .reel: try code("Yap/Views/YapCameraReelDeck.swift")
        ]
        XCTAssertEqual(Set(housings.keys).union([.classic]), Set(YapCameraThemeID.allCases))
        func count(_ part: String, in text: String) -> Int { text.components(separatedBy: part).count - 1 }
        for (theme, text) in housings {
            let spec = YapCameraThemeSpec.spec(for: theme, deck: .monolith)
            for part in ["YapCameraShutter(state:", "YapCameraFlipKey(state:"] {
                XCTAssertEqual(count(part, in: text), 1, "\(part) in \(theme)")
            }
            XCTAssertGreaterThanOrEqual(count("YapCameraLastCapture(", in: text) + count("YapCameraTile(state:", in: text), 1, "\(theme)")
            XCTAssertEqual(count("YapCameraSurfaceKeys(state:", in: text) + count("YapCameraSurfaceKey(state:", in: text), 1, "\(theme)")
            XCTAssertGreaterThanOrEqual(count("YapCameraZoomControl(", in: text) + count("YapCameraLensKey(", in: text), 1, "\(theme)")
            XCTAssertEqual(count("YapCameraImportKey(state:", in: text), spec.importKey == .housing ? 1 : 0, "\(theme)")
            let looks = count("YapCameraLookPair(state:", in: text) + count("YapCameraLookDialControl(state:", in: text)
                + (theme == .plate ? 0 : count("YapCameraLookKey(state:", in: text))
            XCTAssertEqual(looks, spec.look == .housing ? 1 : 0, "\(theme)")
            XCTAssertEqual(count("YapCameraClipClock(", in: text) > 0, spec.clipClock == .housing, "\(theme)")
            for part in ["YapCameraNaturalKey(state:", "YapCameraShapeKey(state:", "YapCameraFilmKey(state:"] {
                XCTAssertEqual(count(part, in: text), spec.optics == .housing ? 1 : 0, "\(part) in \(theme)")
            }
            // It is asked for through the keys, which know of the lock, and never by the housing itself.
            for part in ["state.craft", "actions.craft", "actions.recordHandsFree"] { XCTAssertFalse(text.contains(part), "\(part) in \(theme)") }
            XCTAssertEqual(count("YapCameraRecordKey(state:", in: text), [.dataBack, .reel].contains(theme) ? 1 : 0, "\(theme)")
        }
    }

    func testTheCameraDrawsAtTheTopWhatTheHousingLeavesThere() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("if !isLookInHousing { lookLamp }"))
        XCTAssertTrue(camera.contains("if !isImportInHousing { libraryButton }"))
        XCTAssertTrue(camera.contains("if camera.isRecording, themeSpec.clipClock == .island {"))
        // The deck of Scan has neither.
        XCTAssertTrue(camera.contains("surface == .capture && themeSpec.look == .housing"))
        XCTAssertTrue(camera.contains("surface == .capture && themeSpec.importKey == .housing"))
        XCTAssertTrue(camera.contains("surface == .capture && themeSpec.optics == .housing"))
        // Import is the one picker, from whichever key it is asked for.
        XCTAssertEqual(camera.components(separatedBy: "isPickingPhotos = true").count - 1, 1)
        // The looks a housing is given are the service's, which has none under Privacy Lock.
        XCTAssertTrue(camera.contains("look: lookState,"))
        let kit = try code("Yap/Views/YapCameraThemeKit.swift")
        XCTAssertTrue(kit.contains("guard !looks.isEmpty else { return nil }"))
    }

    /// Heritage has Natural, the shape and the film on it, and the row under the button at the top does not
    /// have them again. The focus and the long exposure are on no housing: their button stays.
    func testTheFocusAndTheLongExposureAreReachedInEveryTheme() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("if surface == .capture { craftButton }"))
        XCTAssertTrue(camera.contains("if craft.isOpen, surface == .capture, !isPrivacyLocked, !camera.isRecording { craftStrip }"))
        let strip = try block("private var craftStrip: some View {", in: camera)
        XCTAssertTrue(try block("if !isOpticsInHousing {", in: strip).contains("YapCameraCraftStrip("))
        XCTAssertFalse(try block("if !isOpticsInHousing {", in: strip).contains("YapCameraAssistStrip("))
        XCTAssertTrue(strip.contains("YapCameraAssistStrip("))
        // Its mark is for what is behind it.
        XCTAssertTrue(camera.contains("craft.state(showsName: false).isAnythingOn && !isOpticsInHousing || !isPrivacyLocked && assist.isAnythingOn"))
        // The locked camera has neither, and there the button is not needed.
        let locked = try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(locked.contains("if !isOpticsInHousing { opticsButton }"))
        XCTAssertTrue(locked.contains("if isOpticsOpen, !isOpticsInHousing, mode == .snap"))
        XCTAssertTrue(locked.contains("craft: mode == .snap ? craftState : nil,\n            hasRecipes: false,"))
        XCTAssertTrue(try code("Yap/Views/YapCameraHeritageDeck.swift").contains("if state.hasRecipes {"))
    }

    /// The stage shows the camera's own picture, without a second preview or a touch of the session,
    /// and nothing on the phone in it takes a photo.
    func testTheStageLeavesTheSessionAloneAndTakesNoPhotos() throws {
        let picker = try code("Yap/Views/YapCameraThemePicker.swift")
        for part in ["AVCapture", "previewLayer", "YapCameraController", "camera.start", "camera.stop", "YapVisualCaptureService", "moments"] {
            XCTAssertFalse(picker.contains(part), part)
        }
        XCTAssertTrue(picker.contains("YapCameraDeckView(state: state(theme), actions: .none)"))
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let clear = try XCTUnwrap(camera.range(of: "private var isViewfinderClear: Bool {"))
        XCTAssertTrue(camera[clear.upperBound...].prefix(250).contains("!isChoosingTheme"), "the volume buttons are no shutter there")
        XCTAssertTrue(camera.contains(".yapCameraOnStage(stage, openness: stageOpenness, container: screen)"))
        // In Settings there is no camera and nobody's photo.
        XCTAssertTrue(picker.contains("last: nil, sampleLast: sample"))
        XCTAssertTrue(picker.contains("accessibilityReduceMotion"))
    }

    func testBothWaysInLeadToTheSameStage() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("\"camera_theme_button\""))
        XCTAssertTrue(camera.contains("YapCameraThemeStage("))
        let settings = try code("Yap/Views/SettingsTabView.swift")
        XCTAssertTrue(settings.contains("identifier: \"settings_camera_theme\""))
        XCTAssertTrue(settings.contains("case .camera:\n            YapCameraThemeSettingsView()"))
        let picker = try code("Yap/Views/YapCameraThemePicker.swift")
        XCTAssertTrue(picker.contains("YapCameraThemeStage("))
        for id in ["camera_theme_rail", "camera_theme_name", "camera_theme_apply", "camera_theme_done", "camera_theme_\\(theme.rawValue)"] {
            XCTAssertTrue(picker.contains("\"\(id)\""), id)
        }
    }

    /// The housings are drawn by the app and by the locked camera, from the same files. The picker is the
    /// app's, and the other extensions have the catalogue from YapCore and draw none of it.
    func testTheThemesAreDrawnByTheAppAndItsLockedCameraAlone() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        for file in Self.housings + ["YapCameraThemeKit"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 4, file)
        }
        XCTAssertEqual(project.components(separatedBy: "/* YapCameraThemePicker.swift in Sources */").count - 1, 2)
        let phase = try XCTUnwrap(project.range(of: "D9A100000000000000000021 /* Sources */ = {"))
        let end = try XCTUnwrap(project.range(of: "\n\t\t};", range: phase.upperBound..<project.endIndex))
        for file in Self.housings + ["YapCameraThemeKit"] {
            XCTAssertTrue(project[phase.upperBound..<end.lowerBound].contains("/* \(file).swift in Sources */"), file)
        }
        XCTAssertTrue(try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift").contains("YapCameraDeck(state: deckState("))
        XCTAssertFalse(try source("YapLiveActivity/YapCameraControl.swift").contains("YapCameraTheme"))
    }

    // MARK: - Privacy Lock

    /// The camera, the themes and a clip each ask the lock as the app has it and as it is saved.
    func testNothingInTheCameraBeginsUnderPrivacyLock() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let now = try block("private func isLockedNow() -> Bool {", in: camera)
        XCTAssertTrue(now.contains("visual.refreshPrivacyLock()"), "the saved settings are read again")
        XCTAssertTrue(now.contains("return isPrivacyLocked"))
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertTrue(try block("func refreshPrivacyLock(enabled: Bool? = nil) {", in: service).contains("!store.isPrivacyLockConfirmedOff()"))

        XCTAssertTrue(try block("private var isViewfinderClear: Bool {", in: camera).contains("!isPrivacyLocked"))
        // One way to start the camera, and it asks first.
        XCTAssertEqual(camera.components(separatedBy: "camera.start()").count - 1, 1)
        try assertInOrder(
            ["isHeldByPrivacyLock = isLockedNow()", "guard !isHeldByPrivacyLock else { return }", "camera.start()"],
            in: block("private func startCamera() {", in: camera))
        try assertInOrder(["!isLockedNow() else { return }", "isChoosingTheme = true"], in: block("private func openThemes() {", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "isChoosingTheme = true").count - 1, 1)
        try assertInOrder(["!isLockedNow() else { return }", "press.startLocked()"], in: block("private func recordHandsFree() {", in: camera))
        try assertInOrder(["!isLockedNow() else { return }", "press.began("], in: block("private func shutter(_ event: YapShutterEvent) {", in: camera))
        try assertInOrder(["!isLockedNow(), let permit = visual.lookPermit() else {", "camera.startRecording {"], in: block("private func startClip() {", in: camera))
        // The last picture is not left standing behind the deck.
        try assertInOrder(["} else if isPrivacyLocked {", "YapCameraPreview("], in: block("private var viewfinder: some View {", in: camera))

        let record = try block("struct YapCameraRecordKey<Face: View>: View {", in: code("Yap/Views/YapCameraThemeKit.swift"))
        assertInOrder(["} else if !state.isPrivacyLocked {", "actions.recordHandsFree()", ".disabled(!state.isOperable || state.isPrivacyLocked"], in: record)
    }

    /// A housing is not hidden under the lock, as the row at the top is: its keys are off and say nothing
    /// of what is on, and what they would do asks the saved lock again.
    func testTheOpticsOnAHousingAreOffAndSayNothingUnderPrivacyLock() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("craft: isPrivacyLocked ? nil : craft.state(showsName: false),"))
        let now = try block("private func canCraftNow() -> Bool {", in: camera)
        for part in ["!camera.isRecording", "camera.exposure == nil", "!isLockedNow()"] { XCTAssertTrue(now.contains(part), part) }
        let actions = try block("private var craftActions: YapCameraCraftActions {", in: camera)
        assertInOrder(
            ["guard canCraftNow() else { return }", "craft.isNatural.toggle()", "guard canCraftNow() else { return }", "craft.ratio = ratio"], in: actions)
        XCTAssertEqual(camera.components(separatedBy: "craft.isNatural.toggle()").count - 1, 1)
        XCTAssertEqual(camera.components(separatedBy: "craft.ratio = ratio").count - 1, 1)

        let kit = try code("Yap/Views/YapCameraThemeKit.swift")
        XCTAssertTrue(kit.contains("var shownCraft: YapCameraCraftState? { isPrivacyLocked ? nil : craft }"))
        XCTAssertTrue(kit.contains("var canCraft: Bool { shownCraft != nil && isOperable && !isRecording }"))
        for name in ["Natural", "Shape", "Film"] {
            let key = try block("struct YapCamera\(name)Key<Face: View>: View {", in: kit)
            XCTAssertTrue(key.contains(".disabled(!state.canCraft)"), name)
            XCTAssertTrue(key.contains("state.shownCraft?."), name)
            XCTAssertFalse(key.contains("state.craft"), "\(name) goes by what may be shown")
            XCTAssertFalse(key.contains("recipeName"), name)
        }
        // VoiceOver's way to another shape is not switched off with the key.
        try assertInOrder(["guard state.canCraft", "actions.craft?.setRatio("], in: block("private func step(_ by: Int) {", in: block("struct YapCameraShapeKey<Face: View>: View {", in: kit)))
        // The leader on Reel's tape is dim, and nothing else on either of them knows of the lock.
        XCTAssertTrue(try code("Yap/Views/YapCameraReelDeck.swift").contains("state.isPrivacyLocked ? 0.4 : 1"))
    }

    func testTheLockComingOnThrowsTheClipAwayAndStopsTheCamera() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let changed = try block(".onChange(of: isPrivacyLocked, initial: true) { _, locked in", in: camera)
        for line in [
            "if locked { viewing = nil }", "if locked { flattening = nil }", "if locked { isChoosingLook = false }",
            "if locked { closeForPrivacyLock() } else { reopenAfterPrivacyLock() }"
        ] {
            XCTAssertTrue(changed.contains(line), line)
        }
        // Thrown away before the session is stopped, which would hand the clip over.
        try assertInOrder(
            ["camera.discardRecording()", "isChoosingTheme = false", "stageOpenness = 0", "isHeldByPrivacyLock = true", "camera.stop()"],
            in: block("private func closeForPrivacyLock() {", in: camera))
        try assertInOrder(
            ["guard isHeldByPrivacyLock, surface == .capture, !isScanningPages else { return }", "startCamera()"],
            in: block("private func reopenAfterPrivacyLock() {", in: camera))
        XCTAssertTrue(try block(".onDisappear {", in: camera).contains("isHeldByPrivacyLock = false"), "a closed camera stays closed")

        // Its file is gone before anybody hears of it.
        try assertInOrder(["clips.discardsClip = true", "stopRecording()"], in: block("func discardRecording() {", in: camera))
        XCTAssertTrue(try block("func startRecording(_ completion: @escaping (YapRecordedClip?) -> Void) {", in: camera).contains("clips.discardsClip = false"))
        try assertInOrder(
            ["guard isWhole, !self.discardsClip else {", "removeItem(at: outputFileURL)", "completion?(nil)", "return", "completion?(YapRecordedClip("],
            in: code("Yap/Services/YapClipRecorder.swift"))
        // One that had ended already is asked about before it is saved, and before it is stored.
        try assertInOrder(
            [
                "let permit = visual.lookPermit()", "camera.startRecording {", "guard !isLockedNow(), visual.lookPermit() == permit else {",
                "removeItem(at: clip.url)", "return", "save(clip,", "permit: permit"
            ],
            in: block("private func startClip() {", in: camera))
    }

    /// What `startRunning()` waits for can take as long as the user does: the permission prompt, or a
    /// call. The lock is read from the disk again after it, on every way to a running session.
    func testTheSessionAsksTheSavedLockRightBeforeItRuns() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertEqual(camera.components(separatedBy: "session.startRunning()").count - 1, 2, "a start that nobody checked")
        try assertInOrder(
            ["configure(position:", "guard self.lifecycle.isCurrent(ticket) else { return }", "guard !self.isRefusedByPrivacyLock(ticket) else { return }", "self.session.startRunning()"],
            in: block("private func configureAndRun(_ ticket: Int) {", in: camera))
        try assertInOrder(
            ["clips.reattach(", "guard !isRefusedByPrivacyLock(ticket) else { return }", "session.startRunning()"],
            in: block("private func resume(_ ticket: Int, zoom: CGFloat, track: YapClipAudio.Track) {", in: camera))
        // The prompt's answer goes the same way.
        XCTAssertTrue(try block("func start() {", in: camera).contains("case .run: self.configureAndRun(ticket)"))

        try assertInOrder(
            ["guard !YapSharedStore.shared.isPrivacyLockConfirmedOff() else { return false }", "session.stopRunning()", "guard self.lifecycle.isCurrent(ticket) else { return }", "self.lockRefusals += 1", "return true"],
            in: block("private func isRefusedByPrivacyLock(_ ticket: Int) -> Bool {", in: camera))
        // The viewfinder is held as for any lock, and is not left on "starting" when it is off again.
        try assertInOrder(
            ["closeForPrivacyLock()", "reopenAfterPrivacyLock()"], in: block(".onChange(of: camera.lockRefusals) {", in: camera))
    }

    /// A clip is kept by the permit from before it began, until it is in the store.
    func testAClipIsKeptOnlyWhenTheLockWasOffFromItsStartUntilItIsStored() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        try assertInOrder(
            ["guard app?.settings.privacyLockEnabled == false else { return nil }", "store.lookPermit(locksSeen: locksSeen)"],
            in: block("func lookPermit() -> YapLookPermit? {", in: service))
        let start = try XCTUnwrap(service.range(of: "        clip: YapRecordedClip,"))
        let end = try XCTUnwrap(service.range(of: "static func clipKind(", range: start.upperBound..<service.endIndex))
        let capture = String(service[start.upperBound..<end.lowerBound])
        assertInOrder(
            [
                "permit: YapLookPermit?\n", "YapVisualVideoProcessor.prepare(", "guard let permit, lookPermit() == permit else {",
                "removeItem(at: clip.url)", "return nil", "store.addVisualMoment(", "guard lookPermit() == permit else {",
                "store.deleteVisualMoment(id: id)", "return nil", "return moment"
            ], in: capture)
        XCTAssertFalse(capture.contains("permit = lookPermit()"), "one from after the clip says nothing of it")

        // The permit itself, on a store that another process saves to as well.
        let suite = "yap-camera-lock-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            saved.removePersistentDomain(forName: suite)
        }
        let app = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        let keyboard = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        XCTAssertTrue(app.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let began = try XCTUnwrap(app.lookPermit(locksSeen: 0))
        XCTAssertEqual(app.lookPermit(locksSeen: 0), began)
        XCTAssertNotEqual(app.lookPermit(locksSeen: 1), began, "a lock the app saw and could not save")

        let clip = folder.appendingPathComponent("clip.mov")
        try Data("clip".utf8).write(to: clip)
        let id = UUID()
        let moment = YapVisualMoment(
            id: id, capturedAt: Date(), kind: .ambientPhoto,
            video: YapVisualVideo(
                filename: YapVisualVideo.filename(for: id), durationSeconds: 2, pixelWidth: 4, pixelHeight: 3,
                hasAudio: false, byteCount: 4))
        XCTAssertTrue(app.addVisualMoment(moment, posterJPEG: Data("poster".utf8), movieAt: clip))
        XCTAssertTrue(keyboard.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertNil(app.lookPermit(locksSeen: 0), "locked while it was being stored")
        XCTAssertTrue(app.deleteVisualMoment(id: id))
        XCTAssertTrue(app.loadVisualMoments().isEmpty)
        let left = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.lastPathComponent } ?? []
        XCTAssertFalse(left.contains { moment.filenames.contains($0) }, "neither the clip nor its first frame is left")

        XCTAssertTrue(keyboard.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertNotNil(app.lookPermit(locksSeen: 0))
        XCTAssertNotEqual(app.lookPermit(locksSeen: 0), began, "on and off again while it was recorded")
    }

    /// The shutter goes down before the lock and comes up after it: no photo.
    func testThePhotoAsksTheLockAsTheShutterIsLetGoAndBeforeItIsSaved() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        try assertInOrder(
            [
                "guard !isLockedNow(), let permit = visual.lookPermit() else { return }", "camera.capturePhoto {", "} _: { data in",
                "guard !isLockedNow(), visual.lookPermit() == permit else {", "return", "guard let data else {", "save(data,"
            ], in: block("private func shoot() {", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "camera.capturePhoto {").count - 1, 1)
    }

    // MARK: - Something to Press

    /// Heritage's row over the shutter: five lenses, or three keys beside each other, on the narrowest
    /// iPhone there is. The numbers are the housing's own.
    func testTheKeysOfHeritageAreClearOfEachOther() throws {
        let deck = try code("Yap/Views/YapCameraHeritageDeck.swift")
        XCTAssertTrue(deck.contains(".frame(width: min(146, inner - 203))"))
        XCTAssertTrue(deck.contains("private static let shutterRoom: CGFloat = 96"))
        XCTAssertTrue(deck.contains("let pills = min(1, (inner - Self.shutterRoom - 112) / 160)"))
        for width in [375.0, 390, 393, 402, 420, 430, 440, 460] {
            let inner = width - 32
            let optics = min(146, inner - 203)
            // Three points at each end of the capsule, and a point and a half between two cells.
            let lens = (inner - 10 - optics - 6 - 4 * 1.5) / 5
            XCTAssertGreaterThanOrEqual(lens, 36, "\(width)")
            // The keys with the shape and the film on them, beside the 44 points of the reading.
            XCTAssertGreaterThanOrEqual((optics - 6 - 3 - 44) / 2, 41, "\(width)")
            let pills = min(1, (inner - 96 - 112) / 160)
            XCTAssertGreaterThanOrEqual(82 * pills, 44, "\(width)")
            // The last capture in its rim, 10, Flip: up to the shutter's well, 84 across.
            let left = 78 * pills + 4 + 10 + 44, right = 44 + 10 + 82 * pills
            XCTAssertLessThanOrEqual(max(left, right), inner / 2 - 42 - 4, "\(width)")
        }
        // 34 and 5 on either side, 40 and 2, 36 and 4.
        XCTAssertEqual(deck.components(separatedBy: ".padding(.vertical, 5)\n").count - 1, 2)
        XCTAssertTrue(deck.contains("touchOutset: EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)"))
    }

    func testTheKeysOfReelAreClearOfEachOther() throws {
        let deck = try code("Yap/Views/YapCameraReelDeck.swift")
        XCTAssertTrue(deck.contains("static let bar = CGSize(width: 150, height: 64)"))
        XCTAssertTrue(deck.contains(".frame(width: 58, height: Size.bar.height, alignment: .trailing)"))
        XCTAssertGreaterThanOrEqual(deck.components(separatedBy: ".frame(width: 44, height: 44)").count - 1, 2)
        for width in [375.0, 390, 393, 402, 420, 430, 440, 460] {
            // Flip, a pill of 62 and four lenses, and the switch for sound, inside 12 on both sides.
            XCTAssertLessThanOrEqual(44 + 62 + 4 * 44 + 44, width - 24, "\(width)")
            // The reel, and the clock, are beside the bar.
            XCTAssertGreaterThanOrEqual(width / 2 - 75 - (16 + 62), 12, "\(width)")
            // There is tape to see on both sides of the needle.
            XCTAssertGreaterThan(width / 2 - 5 - (16 + 31 + 15), 100, "\(width)")
        }
    }

    /// A hold at the largest text sizes shows a key's name in large: the housings are engraved in one size.
    func testTheKeysAreShownLargeAtTheLargestTextSizes() throws {
        let kit = try code("Yap/Views/YapCameraThemeKit.swift"), decks = try code("Yap/Views/YapCameraDecks.swift")
        for name in ["Natural", "Shape", "Film", "Record", "Lens"] {
            XCTAssertTrue(try block("struct YapCamera\(name)Key<Face: View>: View {", in: kit).contains(".accessibilityShowsLargeContentViewer {"), name)
        }
        for name in ["Surface", "Pages"] {
            XCTAssertTrue(try block("struct YapCamera\(name)Key<Face: View>: View {", in: decks).contains(".accessibilityShowsLargeContentViewer {"), name)
        }
        for file in ["YapCameraHeritageDeck", "YapCameraReelDeck"] {
            let deck = try code("Yap/Views/\(file).swift")
            XCTAssertTrue(deck.contains("accessibilityReduceMotion"), file)
            XCTAssertTrue(deck.contains("colorSchemeContrast"), file)
            XCTAssertFalse(deck.contains(".accessibilityLabel("), "\(file): the keys have their names from the kit")
        }
    }

    /// Half of Data Back's shutter, which is touched on a circle.
    private static let dataBackShutter = 49.0

    private func reachesShutter(x: ClosedRange<Double>, y: ClosedRange<Double>) -> Bool {
        let near = (x: min(max(0, x.lowerBound), x.upperBound), y: min(max(0, y.lowerBound), y.upperBound))
        return (near.x * near.x + near.y * near.y).squareRoot() < Self.dataBackShutter
    }

    func testTheLensesOfDataBackAreEachTouchedApart() {
        let half = YapCameraLensFan.target / 2
        XCTAssertGreaterThanOrEqual(YapCameraLensFan.target, 44)
        for count in 1...4 {
            let places = (0..<count).map { YapCameraLensFan.offset($0, of: count) }
            for (index, place) in places.enumerated() {
                XCTAssertFalse(
                    reachesShutter(x: (place.x - half)...(place.x + half), y: (place.y - half)...(place.y + half)), "\(index) of \(count)")
                // Clear of the keys over the row, and of the zoom's knob, 60 points in from the edge.
                XCTAssertLessThanOrEqual(abs(place.y) + half, YapCameraLensFan.rowHeight / 2 + YapCameraLensFan.overhang)
                XCTAssertLessThanOrEqual(place.x + half, (375.0 - 28) / 2 - 60, "\(index) of \(count)")
                for other in places[(index + 1)...] {
                    XCTAssertTrue(abs(place.x - other.x) >= 44 || abs(place.y - other.y) >= 44, "\(index) of \(count)")
                }
            }
        }
    }

    /// The three surfaces are 132 points wide, at the top of a column 142 tall.
    func testTheSurfacesOfDataBackAreClearOfItsShutter() {
        for width in [375.0, 390, 393, 402, 430, 460] {
            let leading = -(width - 28) / 2
            XCTAssertFalse(reachesShutter(x: leading...(leading + 3 * 44), y: -71...(-27)), "\(width)")
        }
    }

    func testEveryCompactKeyIsAtLeast44PointsToTouch() throws {
        let target = ".frame(minWidth: 44, minHeight: 44)\n"
        let back = try code("Yap/Views/YapCameraDataBackDeck.swift")
        for part in ["private var surfaces: some View {", "private var shutter: some View {"] {
            let keys = try block(part, in: back)
            assertInOrder([target, ".contentShape(Rectangle())"], in: keys)
        }
        XCTAssertTrue(back.contains("YapCameraLensFan.offset(index, of: state.lenses.count)"))
        XCTAssertTrue(back.contains(".frame(height: YapCameraLensFan.rowHeight)"))
        XCTAssertTrue(back.contains("VStack(alignment: .leading, spacing: 54) {"))
        // 40 and 2 on either side.
        XCTAssertTrue(back.contains("touchOutset: EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)"))

        let meter = try code("Yap/Views/YapCameraLightMeterDeck.swift")
        try assertInOrder(
            [target, ".contentShape(Rectangle())"],
            in: block("private func named<Cap: View>(_ name: String, @ViewBuilder _ cap: () -> Cap) -> some View {", in: meter))
        // LAST is a button inside its name: 32 and 12 both ways.
        XCTAssertTrue(meter.contains("touchOutset: EdgeInsets(top: 11, leading: 6, bottom: 1, trailing: 6)"))
        XCTAssertTrue(meter.contains(".padding(.vertical, 11)"), "all of it is inside the name")
        let last = try block("struct YapCameraLastCapture<Shape: InsettableShape>: View {", in: code("Yap/Views/YapCameraLastCapture.swift"))
        assertInOrder([".modifier(YapCameraZoomSource(", ".padding(touchOutset)", ".contentShape(touchOutset", ".padding(EdgeInsets("], in: last)
    }

    private func assertInOrder(_ parts: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("\(part) is missing or out of order", file: file, line: line)
            }
            from = found.upperBound
        }
    }

    /// From `opening` to the brace that closes it.
    private func block(_ opening: String, in code: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex, depth > 0 {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            index = code.index(after: index)
        }
        return String(code[start.lowerBound..<index])
    }

    private func source(_ path: String) throws -> String {
        let ios = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ path: String) throws -> String {
        try source(path).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
