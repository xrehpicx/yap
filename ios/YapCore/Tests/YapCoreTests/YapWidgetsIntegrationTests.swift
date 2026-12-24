import XCTest
@testable import YapCore

/// The seven widgets put together: registered, compiled into the right target, told when
/// what they show changes, and opened by Yap when they are tapped.
///
/// What each widget shows is tested with the widget. Here it is what joins them to the
/// rest: where a `yap://` link leads is decided in YapCore and tested as it is, and the
/// rest (the bundle, the project file, and the app's calls to `YapWidgetReloader`) is
/// compiled where no test target reaches, so it is read from the source.
final class YapWidgetsIntegrationTests: XCTestCase {
    // MARK: - Helpers

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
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

    private func count(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// Asserts `first` comes before `second` in `text`, and that both are there.
    private func assertOrder(
        _ first: String, _ second: String, in text: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let a = text.range(of: first) else {
            return XCTFail("\(first) is missing", file: file, line: line)
        }
        guard let b = text.range(of: second) else {
            return XCTFail("\(second) is missing", file: file, line: line)
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) comes after \(second)", file: file, line: line)
    }

    /// Every Swift file in `ios/YapLiveActivity/Widgets/`, whoever added it.
    private func widgetFiles() throws -> [String] {
        try FileManager.default
            .contentsOfDirectory(atPath: ios.appendingPathComponent("YapLiveActivity/Widgets", isDirectory: true).path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
    }

    /// The first capture group of `pattern`, for each match.
    private func matches(of pattern: String, in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// What is registered in `text`, in order: `YapVibesWidget()`, `YapControlsWidgetBundle().body`.
    private func registrations(in text: String) -> [String] {
        matches(of: #"^\s+(Yap\w+)\(\)(?:\.body)?$"#, in: text)
    }

    /// What a bundle's body registers.
    private func children(of bundle: String) -> [String] {
        registrations(in: block(in: bundle, from: "var body: some Widget {"))
    }

    private static let widgets = [
        "YapLaunchpadWidget", "YapQuickCatchUpWidget", "YapDictationWidget", "YapVibesWidget",
        "YapVoiceRhythmWidget", "YapVisualNotesWidget", "YapComputeStatusWidget",
    ]
    private static let controls = ["YapDictateControl", "YapMeetingControl", "YapAmbientControl", "YapCameraControl", "YapGhostControl"]

    // MARK: - Where A Link Leads

    func testALinkIsReadBackAsThePlaceItNames() throws {
        let id = UUID()
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.vibes), .vibes(day: nil, focus: nil))
        XCTAssertEqual(
            YapWidgetLink.destination(for: YapWidgetLink.vibes(day: "2027-01-15")), .vibes(day: "2027-01-15", focus: nil)
        )
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.vibes(focus: .persona)), .vibes(day: nil, focus: .persona))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.vibes(focus: .trends)), .vibes(day: nil, focus: .trends))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.history), .history(id: nil))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.history(id: id)), .history(id: id))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.ambient), .ambient)
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.visualNote(id: nil)), .visualNotes(id: nil))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.visualNote(id: id)), .visualNotes(id: id))
        XCTAssertEqual(YapWidgetLink.destination(for: YapWidgetLink.compute), .compute)

        // The links as they are written out.
        XCTAssertEqual(YapWidgetLink.vibes(day: "2027-01-15").absoluteString, "yap://vibes?day=2027-01-15")
        XCTAssertEqual(YapWidgetLink.vibes(focus: .trends).absoluteString, "yap://vibes?focus=trends")
        XCTAssertEqual(YapWidgetLink.history(id: id).absoluteString, "yap://history?id=\(id.uuidString)")
        XCTAssertEqual(YapWidgetLink.visualNote(id: id).absoluteString, "yap://ambient?section=visuals&id=\(id.uuidString)")
        XCTAssertEqual(YapWidgetLink.compute.absoluteString, "yap://compute")
    }

    func testAPhotoIsNamedByVisualAsWell() throws {
        let id = UUID()
        let visual = try XCTUnwrap(URL(string: "yap://ambient?visual=\(id.uuidString)"))
        XCTAssertEqual(YapWidgetLink.destination(for: visual), .visualNotes(id: id))
        let both = try XCTUnwrap(URL(string: "yap://ambient?section=visuals&visual=\(id.uuidString)"))
        XCTAssertEqual(YapWidgetLink.destination(for: both), .visualNotes(id: id))
        // An id with no section is not a photo's: it is the Ambient tab.
        let stray = try XCTUnwrap(URL(string: "yap://ambient?id=\(id.uuidString)"))
        XCTAssertEqual(YapWidgetLink.destination(for: stray), .ambient)
        let other = try XCTUnwrap(URL(string: "yap://ambient?section=turns"))
        XCTAssertEqual(YapWidgetLink.destination(for: other), .ambient)
    }

    func testAQueryThatNamesNothingIsDroppedAndTheRestStillCounts() throws {
        func destination(_ text: String) throws -> YapWidgetLink.Destination? {
            YapWidgetLink.destination(for: try XCTUnwrap(URL(string: text)))
        }
        XCTAssertEqual(try destination("yap://vibes?day=tomorrow"), .vibes(day: nil, focus: nil))
        XCTAssertEqual(try destination("yap://vibes?day=2027-1-5"), .vibes(day: nil, focus: nil))
        XCTAssertEqual(try destination("yap://vibes?focus=everything"), .vibes(day: nil, focus: nil))
        XCTAssertEqual(try destination("yap://vibes?day=2027-01-15&focus=persona"), .vibes(day: "2027-01-15", focus: .persona))
        XCTAssertEqual(try destination("yap://history?id=not-an-id"), .history(id: nil))
        XCTAssertEqual(try destination("yap://ambient?section=visuals&id=not-an-id"), .visualNotes(id: nil))
        XCTAssertEqual(try destination("yap://compute?anything=1"), .compute)
        // The scheme and the host in any case, as the app reads every other link.
        XCTAssertEqual(try destination("YAP://Vibes?focus=trends"), .vibes(day: nil, focus: .trends))
        XCTAssertEqual(try destination("yap://COMPUTE"), .compute)
    }

    func testALinkThatStartsSomethingIsNotAPlace() throws {
        let starters = [
            YapWidgetLink.liveSession, YapWidgetLink.dictate, YapWidgetLink.quickDictate, YapWidgetLink.camera,
            YapWidgetLink.keyboard, YapWidgetLink.markMoment, YapWidgetLink.catchUp,
            YapWidgetLink.catchUp(window: .tenMinutes),
        ]
        for url in starters {
            XCTAssertNil(YapWidgetLink.destination(for: url), url.absoluteString)
        }
        XCTAssertNil(YapWidgetLink.destination(for: try XCTUnwrap(URL(string: "https://vibes"))))
        XCTAssertNil(YapWidgetLink.destination(for: try XCTUnwrap(URL(string: "yap://"))))
        XCTAssertNil(YapWidgetLink.destination(for: try XCTUnwrap(URL(string: "yap://nowhere"))))
    }

    // MARK: - Yap Opens Every Link A Widget Has

    func testYapHandlesEveryLinkAWidgetOpens() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let handler = block(in: model, from: "func handleIncomingURL(_ url: URL) {")

        // Each host a widget links to has its own case.
        let hosts = [
            YapWidgetLink.liveSession, YapWidgetLink.dictate, YapWidgetLink.quickDictate, YapWidgetLink.camera,
            YapWidgetLink.keyboard, YapWidgetLink.markMoment, YapWidgetLink.compute, YapWidgetLink.ambient,
            YapWidgetLink.vibes, YapWidgetLink.history, YapWidgetLink.catchUp,
        ].compactMap(\.host)
        XCTAssertEqual(hosts.count, 11)
        XCTAssertEqual(YapLiveActivityAction.markMoment.rawValue, "mark-moment")
        for host in hosts {
            let handled = host == YapLiveActivityAction.markMoment.rawValue
                ? handler.contains("case YapLiveActivityAction.markMoment.rawValue:")
                : handler.contains("\"\(host)\"")
            XCTAssertTrue(handled, host)
        }

        // The four that name a place are read back in YapCore and opened in one place.
        let places = block(in: handler, from: #"case "vibes", "history", "ambient", "compute":"# + "\n            if let destination")
        XCTAssertTrue(places.contains("YapWidgetLink.destination(for: url)"))
        XCTAssertTrue(handler.contains("open(destination)"))

        // The 5m, 10m and 15m pills are the windows Yap has.
        let catchUp = try XCTUnwrap(handler.range(of: #"case "catchup":"#))
        XCTAssertTrue(handler[catchUp.upperBound...].contains(
            #"value("window").flatMap(Int.init), let window = YapCatchUpWindow(rawValue: minutes)"#
        ))
        for minutes in [5, 10, 15] {
            let window = try XCTUnwrap(YapCatchUpWindow(rawValue: minutes))
            XCTAssertEqual(YapWidgetLink.catchUp(window: window).absoluteString, "yap://catchup?window=\(minutes)")
        }
    }

    func testAPlaceBringsItsTabForwardAndLeavesTheRestToThatTab() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(model.contains("@Published var widgetDestination: YapWidgetLink.Destination? = nil"))
        let open = block(in: model, from: "func open(_ destination: YapWidgetLink.Destination) {")
        for (place, tab) in [
            ("case .vibes:", "selectedTab = .vibes"), ("case .history:", "showMeetingsTab(.dictation)"),
            ("case .ambient, .visualNotes:", "showAmbientTab()"), ("case .compute:", "selectedTab = .settings"),
        ] {
            assertOrder(place, tab, in: open)
        }
        // Dictations are the second half of the Meetings tab: the link brings that half up,
        // from the top of the tab, as the Ambient tab is brought up from its top.
        XCTAssertTrue(open.contains("case .history:\n            showMeetingsTab(.dictation)"))
        XCTAssertTrue(block(in: model, from: "func showMeetingsTab(_ segment: YapMeetingsSegment, route: YapMeetingsRoute? = nil) {")
            .contains("selectedTab = .meetings\n        meetingsSegment = segment"))
        XCTAssertTrue(block(in: model, from: "func showAmbientTab() {").contains("selectedTab = .ambient"))
        // Quick Catch-Up's sheet is not left covering what was asked for.
        XCTAssertTrue(open.contains("isShowingCatchUpSheet = false"))
        XCTAssertTrue(open.contains("widgetDestination = destination == .ambient ? nil : destination"))

        // Each tab takes what is meant for it, once, and also when it is first drawn: a
        // link that launched Yap arrives before the tab has been.
        //
        // Dictation and Ambient watch the link together with their tab being asked for
        // from its top (`YapTabNavigation.rootResetToken`), in one handler: a link that
        // names a dictation or a photo also clears the tab, and the two must not race.
        let plain = ".onChange(of: model.widgetDestination, initial: true) { _, destination in"
        let withReset = "), initial: true) { before, request in"
        let takers: [(file: String, watches: String, takes: String, shows: String)] = [
            ("Yap/Views/VibesTabView.swift", plain, "guard case .vibes(let day, let focus) = destination else { return }", "open(day: day, focus: focus)"),
            ("Yap/Views/DictateTabView.swift", withReset, "guard case .history(let id) = request.destination else {", "openedDictationID = id.flatMap"),
            ("Yap/Views/AmbientTabView.swift", withReset, "guard case .visualNotes(let id) = request.destination else {", "open(photo: id, scroller: scroller)"),
            ("Yap/Views/SettingsTabView.swift", plain, "guard destination == .compute else { return }", "isShowingCompute = true"),
        ]
        for taker in takers {
            let view = code(try source(taker.file))
            let taking = block(in: view, from: taker.watches)
            assertOrder(taker.takes, "model.widgetDestination = nil", in: taking)
            assertOrder("model.widgetDestination = nil", taker.shows, in: taking)
            // One place in each file takes the link.
            XCTAssertEqual(count(of: "model.widgetDestination = nil", in: view), 1, taker.file)
            XCTAssertEqual(count(of: "initial: true)", in: view), 1, taker.file)
            if taker.watches == withReset {
                XCTAssertTrue(view.contains("destination: model.widgetDestination, reset: model."), taker.file)
            }
        }

        // A day, a dictation or a photo that is gone opens the tab without it.
        let vibes = code(try source("Yap/Views/VibesTabView.swift"))
        let day = block(in: vibes, from: "private func open(day: String?, focus: YapWidgetLink.VibesFocus?) {")
        XCTAssertTrue(day.contains("if let day, snapshot.days.contains(where: { $0.date == day }) {\n            path = [.day(day)]"))
        XCTAssertTrue(day.contains("requestedAnchor = focus == .persona && snapshot.persona != nil ? .persona : .trends"))
        XCTAssertTrue(vibes.contains(".id(VibeAnchor.persona)"))
        XCTAssertTrue(vibes.contains(".id(VibeAnchor.trends)"))
        let dictate = code(try source("Yap/Views/DictateTabView.swift"))
        XCTAssertTrue(dictate.contains("model.history.contains(where: { $0.id == id }) ? id : nil"))
        XCTAssertTrue(dictate.contains(".navigationDestination(item: $openedDictationID) { id in"))
        let ambient = code(try source("Yap/Views/AmbientTabView.swift"))
        let photo = block(in: ambient, from: "private func open(photo id: UUID?, scroller: ScrollViewProxy) {")
        assertOrder("if let moment = visual.moment(id) {", "openedPhoto = OpenedPhoto(id: moment.id)", in: photo)
        assertOrder("openedPhoto = nil", "if let newest = visual.moments.first {", in: photo)
        // A photo this tab opened is not left covering a link that leads to another tab.
        XCTAssertTrue(ambient.contains(
            ".onChange(of: model.selectedTab) { _, tab in\n                if tab != .ambient {\n                    openedPhoto = nil"
        ))
        XCTAssertTrue(ambient.contains(".yapMediaViewer(photoRequest, model: model)"))
        let settings = code(try source("Yap/Views/SettingsTabView.swift"))
        XCTAssertTrue(settings.contains(".navigationDestination(isPresented: $isShowingCompute) {\n                ComputeSettingsView()"))
    }

    // MARK: - The Bundle

    func testTheBundleNestsTheControlsAndTheWidgets() throws {
        let file = code(try source("YapLiveActivity/YapLiveActivityWidget.swift"))
        XCTAssertEqual(count(of: "@main", in: file), 1)
        XCTAssertTrue(file.contains("@main\nstruct YapLiveActivityWidgetBundle: WidgetBundle {"))

        let main = block(in: file, from: "struct YapLiveActivityWidgetBundle: WidgetBundle {")
        XCTAssertEqual(children(of: main), ["YapLiveActivityWidget", "YapControlsWidgetBundle", "YapHomeAndLockWidgetsBundle"])
        XCTAssertTrue(main.contains("YapControlsWidgetBundle().body"))
        XCTAssertTrue(main.contains("YapHomeAndLockWidgetsBundle().body"))
        // Controls are newer than the app's deployment target; the widgets are not.
        let guarded = block(in: main, from: "if #available(iOS 18.0, *) {")
        XCTAssertEqual(registrations(in: guarded), ["YapControlsWidgetBundle"])
        XCTAssertTrue(file.contains("@available(iOS 18.0, *)\nstruct YapControlsWidgetBundle: WidgetBundle {"))
        XCTAssertFalse(file.contains("@available(iOS 18.0, *)\nstruct YapHomeAndLockWidgetsBundle"))

        let controls = block(in: file, from: "struct YapControlsWidgetBundle: WidgetBundle {")
        XCTAssertEqual(children(of: controls), Self.controls)
        let widgets = block(in: file, from: "struct YapHomeAndLockWidgetsBundle: WidgetBundle {")
        XCTAssertEqual(children(of: widgets), Self.widgets)

        // A bundle's body takes ten children at most, on either SDK. None comes near it,
        // and none holds a condition the builder would have to count twice.
        XCTAssertEqual(count(of: ": WidgetBundle {", in: file), 3)
        for bundle in [main, controls, widgets] {
            XCTAssertLessThanOrEqual(children(of: bundle).count, 10)
        }
        XCTAssertFalse(controls.contains("#available"))
        XCTAssertFalse(widgets.contains("#available"))

        // Registered once each, and nowhere but here.
        for name in Self.widgets + Self.controls + ["YapLiveActivityWidget"] {
            XCTAssertEqual(count(of: "\(name)()", in: file), 1, name)
        }
    }

    func testEveryWidgetInTheFolderIsRegistered() throws {
        let bundle = code(try source("YapLiveActivity/YapLiveActivityWidget.swift"))
        let registered = children(of: block(in: bundle, from: "struct YapHomeAndLockWidgetsBundle: WidgetBundle {"))
        var declared: [String] = []
        for name in try widgetFiles() {
            declared += matches(of: #"^struct (\w+): Widget \{$"#, in: code(try source("YapLiveActivity/Widgets/\(name)")))
        }
        XCTAssertEqual(declared.sorted(), Self.widgets.sorted())
        XCTAssertEqual(registered.sorted(), declared.sorted())

        // Each under the kind Yap reloads it by.
        XCTAssertEqual(YapWidgetKind.allKinds.count, Self.widgets.count)
        XCTAssertEqual(Set(YapWidgetKind.allKinds).count, Self.widgets.count)
    }

    // MARK: - Setting A Widget Up

    func testAWidgetsSettingsAreAnIntentAsTheSystemExpectsOne() throws {
        var settings: [String] = []
        for name in try widgetFiles() {
            let file = code(try source("YapLiveActivity/Widgets/\(name)"))
            for intent in matches(of: #"^struct (\w+): WidgetConfigurationIntent \{$"#, in: file) {
                settings.append(intent)
                let body = block(in: file, from: "struct \(intent): WidgetConfigurationIntent {")
                // Hidden from the system, the sheet that edits a widget has nothing to
                // open. The default is what a widget's settings are written with.
                XCTAssertFalse(body.contains("isDiscoverable"), intent)
                // They are settings: nothing runs, nothing is opened.
                XCTAssertFalse(body.contains("func perform()"), intent)
                XCTAssertFalse(body.contains("openAppWhenRun"), intent)
                XCTAssertTrue(body.contains("static let title: LocalizedStringResource = \"Configure "), intent)
                XCTAssertTrue(body.contains("static let description = IntentDescription("), intent)
                XCTAssertTrue(body.contains("@Parameter(title: "), intent)
            }
        }
        XCTAssertEqual(settings.sorted(), [
            "YapCatchUpConfigIntent", "YapComputeConfigIntent", "YapDictationConfigIntent", "YapLaunchpadConfigIntent",
            "YapVibesConfigIntent", "YapVisualNotesConfigIntent", "YapVoiceRhythmConfigIntent",
        ])

        // The buttons are the other way round: they do something, and only on a widget.
        let buttons = code(try source("YapLiveActivity/Widgets/YapWidgetIntents.swift"))
        XCTAssertEqual(count(of: ": AppIntent {", in: buttons), 5)
        XCTAssertEqual(count(of: "static let isDiscoverable: Bool = false", in: buttons), 5)
        XCTAssertEqual(count(of: ": WidgetConfigurationIntent {", in: buttons), 0)
    }

    // MARK: - The Project File

    /// The files each target compiles, by a file only that target has.
    private func sourcesPhases() throws -> (app: String, keyboard: String, tests: String, widgets: String) {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let phases = project.components(separatedBy: "isa = PBXSourcesBuildPhase;").dropFirst().map {
            $0.components(separatedBy: "runOnlyForDeploymentPostprocessing").first ?? ""
        }
        // The app, the keyboard, the tests, the widgets, since Build 9 the locked camera, and the
        // share extension.
        XCTAssertEqual(phases.count, 6)
        func phase(with file: String) throws -> String {
            let found = phases.filter { $0.contains("/* \(file) in Sources */") }
            XCTAssertEqual(found.count, 1, file)
            return try XCTUnwrap(found.first, file)
        }
        return (
            try phase(with: "YapDictationBridge.swift"), try phase(with: "KeyboardViewController.swift"),
            try phase(with: "YapCoreTests.swift"), try phase(with: "YapLiveActivityWidget.swift")
        )
    }

    func testTheWidgetFilesAreCompiledIntoTheExtensionOnly() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let phases = try sourcesPhases()
        let files = try widgetFiles()
        XCTAssertEqual(files, [
            "YapComputeStatusWidget.swift", "YapDictationWidget.swift", "YapLaunchpadWidget.swift",
            "YapQuickCatchUpWidget.swift", "YapVibesWidget.swift", "YapVisualNotesWidget.swift",
            "YapVoiceRhythmWidget.swift", "YapWidgetImageLoader.swift", "YapWidgetIntents.swift",
            "YapWidgetSharedViews.swift",
        ])
        for name in files {
            XCTAssertTrue(phases.widgets.contains("/* \(name) in Sources */,"), name)
            for other in [phases.app, phases.keyboard, phases.tests] {
                XCTAssertFalse(other.contains("/* \(name) in Sources */"), name)
            }
            // One file, one reference, one build file.
            XCTAssertEqual(count(of: "/* \(name) in Sources */,", in: project), 1, name)
            XCTAssertEqual(count(of: "/* \(name) in Sources */ = {isa = PBXBuildFile;", in: project), 1, name)
            XCTAssertEqual(count(of: "path = \"YapLiveActivity/Widgets/\(name)\";", in: project), 1, name)
        }
        // With the Live Activity, the controls and what they share with the app.
        for neighbour in ["YapAmbientControl.swift", "YapCameraControl.swift", "YapLiveActivityAttributes.swift"] {
            XCTAssertTrue(phases.widgets.contains("/* \(neighbour) in Sources */,"), neighbour)
        }
        // Nothing the extension compiles is the app's own: no speech, no models, no camera.
        for heavy in ["YapSpeechService.swift", "YapNeuralPipeline.swift", "YapVisualCaptureService.swift",
                      "YapDictationBridge.swift", "YapWidgetReloader.swift"] {
            XCTAssertFalse(phases.widgets.contains("/* \(heavy) in Sources */"), heavy)
        }
    }

    func testTheReloaderIsCompiledIntoTheAppOnly() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let phases = try sourcesPhases()
        let name = "YapWidgetReloader.swift"
        XCTAssertTrue(phases.app.contains("/* \(name) in Sources */,"))
        for other in [phases.widgets, phases.keyboard, phases.tests] {
            XCTAssertFalse(other.contains("/* \(name) in Sources */"))
        }
        XCTAssertEqual(count(of: "/* \(name) in Sources */,", in: project), 1)
        XCTAssertEqual(count(of: "path = \"Yap/Services/\(name)\";", in: project), 1)
    }

    func testTheWidgetTestsAreInTheTestTarget() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let phases = try sourcesPhases()
        for name in [
            "YapShortcutsAndAmbientControlTests.swift", "YapWidgetFoundationTests.swift",
            "YapWidgetsCaptureSuiteTests.swift", "YapWidgetsVibesRhythmTests.swift",
            "YapWidgetsVisualComputeTests.swift", "YapWidgetsIntegrationTests.swift",
        ] {
            XCTAssertTrue(phases.tests.contains("/* \(name) in Sources */,"), name)
            XCTAssertEqual(count(of: "/* \(name) in Sources */,", in: project), 1, name)
            XCTAssertEqual(count(of: "path = \"YapCore/Tests/YapCoreTests/\(name)\";", in: project), 1, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: ios.appendingPathComponent("YapCore/Tests/YapCoreTests/\(name)").path), name)
        }
    }

    // MARK: - Yap Tells The Widgets

    func testEveryKindOfChangeIsToldToTheWidgets() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        for event in YapWidgetReloadEvent.allCases {
            switch event {
            case .privacyLockChanged:
                XCTAssertEqual(count(of: "YapWidgetReloader.shared.privacyLockChanged()", in: model), 1)
            case .unpaired:
                XCTAssertEqual(count(of: "YapWidgetReloader.shared.unpaired()", in: model), 1)
            default:
                XCTAssertGreaterThanOrEqual(
                    count(of: "YapWidgetReloader.shared.note(.\(event.rawValue))", in: model), 1, event.rawValue
                )
            }
        }
        // The two that reload everything at once are only ever asked for by name.
        XCTAssertFalse(model.contains("note(.privacyLockChanged)"))
        XCTAssertFalse(model.contains("note(.unpaired)"))
    }

    func testADictationATurnAndAMarkAreToldOnceTheyAreSaved() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))

        let deliver = block(in: model, from: "private func deliverDictation(")
        assertOrder("store.appendDictation(item)", "YapWidgetReloader.shared.note(.dictationsChanged)", in: deliver)
        let delete = block(in: model, from: "func deleteHistoryItem(_ item: YapDictationItem) {")
        assertOrder("store.deleteDictation(id: item.id)", "YapWidgetReloader.shared.note(.dictationsChanged)", in: delete)

        let turn = block(in: model, from: "private func recordTurn(")
        assertOrder("store.appendTurn(turn)", "YapWidgetReloader.shared.note(.turnPersisted)", in: turn)
        let deleteTurn = block(in: model, from: "func deleteTurn(_ turn: YapTranscriptTurn) {")
        assertOrder("store.deleteTurn(id: turn.id)", "YapWidgetReloader.shared.note(.turnPersisted)", in: deleteTurn)

        let mark = block(in: model, from: "func markMoment() -> YapMomentBookmark? {")
        assertOrder("store.appendBookmark(bookmark)", "YapWidgetReloader.shared.note(.bookmarksChanged)", in: mark)
        let deleteMark = block(in: model, from: "func deleteBookmark(_ bookmark: YapMomentBookmark) {")
        assertOrder("store.deleteBookmark(id: bookmark.id)", "YapWidgetReloader.shared.note(.bookmarksChanged)", in: deleteMark)

        let clear = block(in: model, from: "func clearAmbientTurns() {")
        assertOrder("store.clearTurns()", "YapWidgetReloader.shared.note(.turnPersisted)", in: clear)
        assertOrder("store.clearBookmarks()", "YapWidgetReloader.shared.note(.bookmarksChanged)", in: clear)

        // What a sync, the keyboard or a widget's button wrote is told when it is not what
        // Yap already had, and only then: the store says it changed on every save.
        let adopt = block(in: model, from: "private func adoptStoredTimeline() {")
        for (changed, event) in [
            ("YapStoredValue.adopt(store.loadTurns(), over: turns) {", "turnPersisted"),
            ("YapStoredValue.adopt(store.loadHistory(), over: history) {", "dictationsChanged"),
            ("YapStoredValue.adopt(store.loadBookmarks(), over: bookmarks) {", "bookmarksChanged"),
        ] {
            XCTAssertTrue(adopt.contains("\(changed)\n            YapWidgetReloader.shared.note(.\(event))"), event)
        }
        XCTAssertTrue(block(in: model, from: "func reloadFromStore() {").contains("adoptStoredTimeline()"))
        // The store saying it changed leads to the same place, a burst of notices at a time.
        XCTAssertTrue(
            block(in: model, from: "YapDarwinNotifier.shared.observe(.storeUpdated) { [weak self] in")
                .contains("self?.adoptStoreUpdate()")
        )
        XCTAssertTrue(block(in: model, from: "private func adoptStoreUpdate() {").contains("adoptStoredTimeline()"))
    }

    func testASessionIsToldWhenItStartsStopsPausesAndCarriesOn() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        // Started and stopped: where the shared container is told, which is what a
        // widget reads, and only when its answer changed. The flag is also written once
        // a minute to keep it fresh, and that is not a change.
        let publishers: [(function: String, store: String)] = [
            ("private func publishDictationActivity(_ isDictating: Bool, forcesReload: Bool = false) {",
             "let changed = store.setDictationActive(isDictating)"),
            ("private func publishMeetingActivity(_ isRecording: Bool, forcesReload: Bool = false) {",
             "let changed = store.setMeetingActive(isRecording)"),
            ("private func publishAmbientActivity(_ isListening: Bool, forcesReload: Bool = false) {",
             "let changed = store.setAmbientActive(isListening)"),
        ]
        for publisher in publishers {
            let body = block(in: model, from: publisher.function)
            XCTAssertTrue(body.contains(
                "\(publisher.store)\n        if changed {\n            YapWidgetReloader.shared.note(.sessionChanged)\n        }"
            ), publisher.function)
        }
        // Paused and carried on with.
        for function in ["func setMeetingPaused(_ paused: Bool) {", "func setIslandDictationPaused(_ paused: Bool) {"] {
            let body = block(in: model, from: function)
            assertOrder("refreshLiveActivity()", "YapWidgetReloader.shared.note(.sessionChanged)", in: body)
        }
        // A session is shown at once.
        XCTAssertEqual(YapWidgetReloadEvent.sessionChanged.timing, .now)
    }

    func testPrivacyLockReloadsEveryWidgetBeforeAnythingElse() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let effects = block(in: model, from: "private func applyPrivacyLockEffects(_ effects: YapPrivacyLockEffects) {")
        XCTAssertTrue(effects.contains(
            "guard effects.changed else { return }\n        if effects.refreshesWidgets {\n            YapWidgetReloader.shared.privacyLockChanged()\n        }"
        ))
        assertOrder("YapWidgetReloader.shared.privacyLockChanged()", "speechService.stopReadAloud()", in: effects)
        assertOrder("YapWidgetReloader.shared.privacyLockChanged()", "refreshLiveActivity()", in: effects)

        // The setting is in the shared container by then, wherever it was switched: a
        // widget drawn again reads it there.
        // Since the Settings pages were merged in, it is saved inside the gate the copies
        // to Photos go through (`setPrivacyLock`), still before anything is redrawn.
        let toggle = block(in: model, from: "func setPrivacyLockEnabled(_ enabled: Bool) {")
        assertOrder("YapVisualCaptureService.shared.setPrivacyLock(enabled) {", "store.saveSettings(next, explicitUnlock: !enabled)", in: toggle)
        assertOrder("store.saveSettings(next, explicitUnlock: !enabled)", "applyPrivacyLockEffects(effects)", in: toggle)
        let adopt = block(in: model, from: "private func adoptStoredSettings() {")
        assertOrder("let stored = store.loadSettingsWithSource()", "applyPrivacyLockEffects(", in: adopt)

        XCTAssertTrue(YapPrivacyLock.effects(wasEnabled: false, isEnabled: true).refreshesWidgets)
        XCTAssertTrue(YapPrivacyLock.effects(wasEnabled: true, isEnabled: false).refreshesWidgets)
        XCTAssertFalse(YapPrivacyLock.effects(wasEnabled: true, isEnabled: true).refreshesWidgets)
        XCTAssertEqual(YapWidgetReloadEvent.privacyLockChanged.timing, .everythingNow)
    }

    func testARemovedComputerLeavesEveryWidgetAtOnce() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let setup = block(in: model, from: "private func setupWidgetReloads() {")
        XCTAssertTrue(setup.contains("widgetComputerIDs = Set(sync.state.macs.map(\\.id))"))
        let state = block(in: setup, from: "sync.$state")
        XCTAssertTrue(state.contains("self?.pairedComputersChanged(to: state)"))
        // Not the first value, which is what was there at launch.
        XCTAssertEqual(count(of: ".dropFirst()", in: setup), 4)

        let changed = block(in: model, from: "private func pairedComputersChanged(to state: YapSyncState) {")
        XCTAssertTrue(changed.contains("let wasRemoved = !widgetComputerIDs.isSubset(of: ids)"))
        XCTAssertTrue(changed.contains(
            "if wasRemoved {\n            YapWidgetReloader.shared.unpaired()\n        } else {\n            YapWidgetReloader.shared.note(.computeChanged)"
        ))
        XCTAssertEqual(YapWidgetReloadEvent.unpaired.timing, .everythingNow)

        // That reload reads the shared container in the same turn: the computers are
        // saved before they are published, and the Vibes they sent are gone by then.
        let sync = code(try source("Yap/Services/YapSyncManager.swift"))
        let commit = block(in: sync, from: "private func commit(_ next: YapSyncState) {")
        assertOrder("store.saveSyncState(next)", "state = next", in: commit)
        let unpair = block(in: sync, from: "func unpair(macID: UUID) {")
        assertOrder("forgetMacVibes(keepingPrivateCovers: false)", "commit(next)", in: unpair)
        let forget = block(in: sync, from: "private func forgetMacVibes(keepingPrivateCovers: Bool) {")
        assertOrder("store.forgetMacVibes()", "macVibes = nil", in: forget)
    }

    func testVibesComputeAndPhotosAreToldFromWhereTheyAreKept() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let setup = block(in: model, from: "private func setupWidgetReloads() {")
        let followed: [(publisher: String, event: String)] = [
            ("sync.$computePreference", "computeChanged"), ("sync.$macVibes", "vibesChanged"),
            ("YapVisualCaptureService.shared.$moments", "visualMomentsChanged"),
        ]
        for item in followed {
            let start = try XCTUnwrap(setup.range(of: item.publisher), item.publisher)
            let chain = String(setup[start.lowerBound...]).components(separatedBy: ".store(in: &widgetObservations)").first ?? ""
            XCTAssertTrue(chain.contains(".removeDuplicates()"), item.publisher)
            XCTAssertTrue(chain.contains("YapWidgetReloader.shared.note(.\(item.event))"), item.publisher)
        }
        XCTAssertEqual(count(of: ".store(in: &widgetObservations)", in: setup), 4)
        XCTAssertTrue(block(in: model, from: "init(store: YapSharedStore = .shared) {").contains("setupWidgetReloads()"))
        // None of them is shown before it is saved: each waits to be gathered up.
        for event in [YapWidgetReloadEvent.computeChanged, .vibesChanged, .visualMomentsChanged] {
            guard case .coalesced(let wait) = event.timing else {
                XCTFail("\(event.rawValue) is not gathered up")
                continue
            }
            XCTAssertGreaterThanOrEqual(wait, 1)
        }

        // The route button on the Compute & Sync widget saves the choice without opening
        // Yap. Yap takes it over, or the next dictation would go where it used to.
        XCTAssertTrue(
            block(in: model, from: "private func adoptStoreUpdate() {").contains("sync.adoptStoredComputePreference()")
        )
        let sync = code(try source("Yap/Services/YapSyncManager.swift"))
        let adopt = block(in: sync, from: "func adoptStoredComputePreference() {")
        XCTAssertTrue(adopt.contains("var stored = store.loadComputePreference()"))
        XCTAssertTrue(adopt.contains("stored.prune(to: state.computeNodes)"))
        assertOrder("guard stored != computePreference else { return }", "computePreference = stored", in: adopt)
        // It takes over and does not write back.
        XCTAssertFalse(adopt.contains("saveComputePreference"))
    }

    func testTheButtonOnAWidgetIsWhatYapTakesOver() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapWidgetsIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.widgets.integration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)

        // No computer paired: nothing to switch between, and nothing is written.
        XCTAssertNil(store.toggleWidgetComputeRoute())

        var state = YapSyncState()
        let computer = YapPairedMac(macName: "Studio")
        state.upsertPairedMac(computer, makePrimary: true, now: Date())
        store.saveSyncState(state)
        let before = store.loadComputePreference()
        let chosen = try XCTUnwrap(store.toggleWidgetComputeRoute())
        // What Yap reads when the store says it changed is what the button chose.
        var adopted = store.loadComputePreference()
        adopted.prune(to: [computer])
        XCTAssertEqual(adopted.mode, chosen)
        XCTAssertNotEqual(adopted.mode, before.mode)
        XCTAssertEqual(chosen, YapWidgetSnapshotBuilder.toggledComputeMode(before.mode))
    }

    func testTheVoiceBridgeIsToldWhenItWarmsOrCoolsAndNotInBetween() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let note = block(in: model, from: "private func noteVoiceBridge(isWarm: Bool) {")
        assertOrder("guard isWarm != widgetBridgeIsWarm else { return }", "YapWidgetReloader.shared.note(.computeChanged)", in: note)
        XCTAssertTrue(note.contains("widgetBridgeIsWarm = isWarm"))

        // The heartbeat, every second or two, goes through that check and reloads nothing
        // by itself. Neither does the microphone's level.
        let tick = block(in: model, from: "private func bridgeTick() {")
        assertOrder("store.writeBridgeHeartbeat(", "noteVoiceBridge(isWarm: true)", in: tick)
        XCTAssertTrue(tick.contains("store.clearBridgeStatus()\n            noteVoiceBridge(isWarm: false)"))
        XCTAssertFalse(tick.contains("YapWidgetReloader"))
        for function in [
            "private func meterIslandLevel(_ level: Double) {", "private func meterMeetingLevel() {",
            "private func renewAmbientActivity(force: Bool = false) {", "private func renewDictationActivity(force: Bool = false) {",
        ] {
            XCTAssertFalse(block(in: model, from: function).contains("YapWidgetReloader"), function)
        }
        for function in ["func stopVoiceBridge() {", "private func bridgeDidCool() {"] {
            assertOrder("store.clearBridgeStatus()", "noteVoiceBridge(isWarm: false)", in: block(in: model, from: function))
        }
    }
}
