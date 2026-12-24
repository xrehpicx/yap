import XCTest
@testable import YapCore

/// The three widgets that capture: Yap Launchpad, Quick Catch-Up and Recent Dictations.
///
/// They are compiled into the widget extension, where no test target reaches, so they are
/// tested from both ends. What they are handed is asked of YapCore exactly as their
/// timeline providers ask it, out of a store: what is running, a window that runs out,
/// speakers' names taken off, a source filter, a Copied checkmark that lasts three and a
/// half seconds, and Privacy Lock. What they do with it is read from their source: the
/// kind, the name and the families each is configured with, the settings each offers, the
/// buttons each wires up, and that the words exported with a build name no product or
/// feature of the platform's maker (ITMS-90626).
final class YapWidgetsCaptureSuiteTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000) // Friday 2027-01-15 08:00:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func makeStore() -> (store: YapSharedStore, cleanUp: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapWidgetsCaptureSuiteTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.widgets.capture.\(UUID().uuidString)"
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

    private func setPrivacyLock(_ isOn: Bool, in store: YapSharedStore) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = isOn
        store.saveSettings(settings, explicitUnlock: !isOn)
    }

    /// Everything a snapshot holds, written out: what a leak would show up in.
    private func contents<T>(of value: T) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    /// A conversation of the last quarter of an hour. Whole seconds: the store writes
    /// dates as ISO 8601.
    private func turns() -> [YapTranscriptTurn] {
        [
            YapTranscriptTurn(
                speaker: "Sam", text: "Earlier we talked about the offsite agenda in some detail.",
                timestamp: now.addingTimeInterval(-14 * 60)
            ),
            YapTranscriptTurn(
                speaker: "Sam", text: "Let's review the Parakeet latency numbers next week.",
                timestamp: now.addingTimeInterval(-8 * 60)
            ),
            YapTranscriptTurn(
                speaker: "Maya", text: "I will follow up with design tomorrow about the icons.",
                timestamp: now.addingTimeInterval(-200), soundTags: [.actionItem]
            ),
            YapTranscriptTurn(
                speaker: "Sam", text: "Can you confirm the budget for the launch party?",
                timestamp: now.addingTimeInterval(-120), soundTags: [.question]
            ),
            YapTranscriptTurn(
                speaker: "Maya", text: "We decided to ship the keyboard update on Friday.",
                timestamp: now.addingTimeInterval(-60), source: .meeting, soundTags: [.decision]
            ),
        ]
    }

    /// Five dictations, newest first: two made in Yap, one with Yap Keyboard, one with
    /// Quick Dictate and one on a paired computer. The last was made yesterday.
    private func history() -> [YapDictationItem] {
        let made: [(YapDictationSource, TimeInterval, String)] = [
            (.keyboard, -180, "Reply that the secret roadmap ships on Friday."),
            (.app, -1_500, "Note to self about the secret roadmap and the budget."),
            (.mac, -3_700, "Typed on the computer: the secret roadmap again."),
            (.actionButton, -7_300, "Quick thought about the secret roadmap."),
            (.app, -10 * 3_600, "Yesterday evening's secret roadmap note."),
        ]
        return made.map { source, offset, text in
            YapDictationItem(rawText: text.lowercased(), formattedText: text, createdAt: now.addingTimeInterval(offset), source: source)
        }
    }

    private func pair(_ name: String, in store: YapSharedStore) {
        var sync = store.loadSyncState()
        sync.upsertPairedMac(
            YapPairedMac(
                macName: name, pairedAt: now.addingTimeInterval(-2_000), lastSyncedAt: now.addingTimeInterval(-240),
                isPrimarySync: true, computeEnabled: true
            ),
            makePrimary: true,
            now: now
        )
        store.saveSyncState(sync)
    }

    // MARK: - Reading The Widgets' Source

    private static let launchpadFile = "YapLaunchpadWidget.swift"
    private static let catchUpFile = "YapQuickCatchUpWidget.swift"
    private static let dictationFile = "YapDictationWidget.swift"
    private static let captureFiles = [launchpadFile, catchUpFile, dictationFile]

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// A widget's source without its comments: they explain, among other things, which
    /// words may not be used, and are not exported with a build.
    private func widget(_ name: String) throws -> String {
        try source("YapLiveActivity/Widgets/\(name)").components(separatedBy: .newlines)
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

    /// What is between double quotes: titles, descriptions, labels, symbol names.
    private func stringLiterals(in code: String) -> [String] {
        matches(of: #""((?:[^"\\\n]|\\.)*)""#, in: code)
    }

    /// The first capture group of every match.
    private func matches(of pattern: String, in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }

    private func count(of needle: String, in code: String) -> Int {
        code.components(separatedBy: needle).count - 1
    }

    /// Products and features of the platform's maker. App Store Connect turns a build down
    /// when an intent, a parameter, an option or a widget's name or description has one.
    private static let forbiddenWords = [
        "Apple", "iPhone", "iPad", "Mac", "MacBook", "iMac", "Siri", "Dynamic Island", "Lock Screen",
        "Home Screen", "Control Center", "Action Button", "StandBy", "Watch", "AirPods", "iOS", "macOS",
        "watchOS", "visionOS", "Spotlight", "Shortcuts", "Safari", "iCloud",
    ]

    /// The forbidden words in `text`, as whole words in any case: "Mac", not "machine".
    private func forbiddenWords(in text: String) -> [String] {
        Self.forbiddenWords.filter { word in
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    // MARK: - No Platform Trademarks (ITMS-90626)

    func testTheCaptureWidgetsNameNoProductOrFeatureOfThePlatform() throws {
        XCTAssertEqual(Self.forbiddenWords.count, 23)
        // The check finds what it is for, in any case, and leaves ordinary words alone.
        XCTAssertEqual(forbiddenWords(in: "Dictations from your Mac"), ["Mac"])
        XCTAssertEqual(forbiddenWords(in: "on the lock screen, in standby"), ["Lock Screen", "StandBy"])
        XCTAssertEqual(forbiddenWords(in: "macbook"), ["MacBook"])
        XCTAssertEqual(forbiddenWords(in: "desktopcomputer · Paired Computer · This Device · On-Device"), [])

        let files = try FileManager.default.contentsOfDirectory(
            atPath: ios.appendingPathComponent("YapLiveActivity/Widgets", isDirectory: true).path
        )
        for name in Self.captureFiles {
            XCTAssertTrue(files.contains(name), "\(name) is missing")
            let literals = stringLiterals(in: try widget(name))
            // A file with a title, a description, a parameter and labels has many.
            XCTAssertGreaterThan(literals.count, 30, name)
            for literal in literals {
                XCTAssertEqual(forbiddenWords(in: literal), [], "\(name): \"\(literal)\"")
            }
        }

        // The words these widgets take from YapCore instead of writing themselves.
        let rows = YapWidgetSnapshotBuilder.dictations(
            history: history(), privacyLockEnabled: false, now: now, calendar: utc, limit: 10
        ).items
        let shared = rows.flatMap { [$0.sourceLabel, $0.sourceSymbol] }
            + YapCatchUpWindow.allCases.flatMap { [$0.shortLabel, $0.displayTitle] }
            + YapWidgetBulletTag.allCases.flatMap { [$0.label, $0.symbolName] }
            + [YapWidgetPrivacy.lockedTitle, YapWidgetPrivacy.computerLabel]
            + [YapComputeWidgetSnapshot.automaticLabel, YapComputeWidgetSnapshot.onDeviceLabel]
        for text in shared {
            XCTAssertEqual(forbiddenWords(in: text), [], text)
        }
    }

    // MARK: - How Each Widget Is Configured

    func testEachCaptureWidgetHasItsKindItsNameAndItsFamilies() throws {
        struct Expected {
            let file: String
            let widget: String
            let kind: String
            let intent: String
            let provider: String
            let name: String
            let description: String
            let families: String
        }
        let expected = [
            Expected(
                file: Self.launchpadFile, widget: "YapLaunchpadWidget", kind: "YapWidgetKind.launchpad",
                intent: "YapLaunchpadConfigIntent", provider: "YapLaunchpadProvider", name: "Yap Launchpad",
                description: "Start dictation, Ambient Listening, meeting notes, or visual capture with live status.",
                families: "[.accessoryInline, .accessoryCircular, .accessoryRectangular, .systemSmall, .systemMedium]"
            ),
            Expected(
                file: Self.catchUpFile, widget: "YapQuickCatchUpWidget", kind: "YapWidgetKind.catchUp",
                intent: "YapCatchUpConfigIntent", provider: "YapCatchUpProvider", name: "Quick Catch-Up",
                description: "See a concise recap of the last 5, 10, or 15 minutes of captured conversation and visual notes.",
                families: "[.accessoryInline, .accessoryRectangular, .systemSmall, .systemMedium, .systemLarge]"
            ),
            Expected(
                file: Self.dictationFile, widget: "YapDictationWidget", kind: "YapWidgetKind.dictation",
                intent: "YapDictationConfigIntent", provider: "YapDictationProvider", name: "Recent Dictations",
                description: "Glance at your latest dictation, copy it in one tap, or start dictating right away.",
                families: "[.accessoryInline, .accessoryRectangular, .systemSmall, .systemMedium, .systemLarge]"
            ),
        ]
        for item in expected {
            let code = try widget(item.file)
            let body = block(in: code, from: "struct \(item.widget): Widget {")
            XCTAssertTrue(body.contains("AppIntentConfiguration("), item.widget)
            XCTAssertTrue(body.contains("kind: \(item.kind),"), item.widget)
            XCTAssertTrue(body.contains("intent: \(item.intent).self,"), item.widget)
            XCTAssertTrue(body.contains("provider: \(item.provider)()"), item.widget)
            XCTAssertTrue(body.contains(".configurationDisplayName(\"\(item.name)\")"), item.widget)
            XCTAssertTrue(body.contains(".description(\"\(item.description)\")"), item.widget)
            XCTAssertTrue(body.contains(".supportedFamilies(\(item.families))"), item.widget)

            // One widget a file, configured through an intent and nothing older.
            XCTAssertEqual(count(of: ": Widget {", in: code), 1, item.file)
            XCTAssertFalse(code.contains("StaticConfiguration"), item.file)
            XCTAssertFalse(code.contains("IntentConfiguration(kind"), item.file)
            XCTAssertTrue(code.contains("struct \(item.intent): WidgetConfigurationIntent {"), item.file)
            XCTAssertTrue(code.contains("struct \(item.provider): AppIntentTimelineProvider {"), item.file)
            // Registering the widgets is not this file's to do.
            XCTAssertFalse(code.contains("@main"), item.file)
            XCTAssertFalse(code.contains("WidgetBundle"), item.file)
        }

        // The kinds are the ones Yap reloads by.
        XCTAssertEqual(YapWidgetKind.launchpad, "com.yap-dictate.ios.widget.launchpad")
        XCTAssertEqual(YapWidgetKind.catchUp, "com.yap-dictate.ios.widget.catchup")
        XCTAssertEqual(YapWidgetKind.dictation, "com.yap-dictate.ios.widget.dictation")
    }

    func testEachCaptureWidgetLaysOutEveryFamilyItSupports() throws {
        let families: [(file: String, view: String, cases: [String])] = [
            (Self.launchpadFile, "struct YapLaunchpadWidgetView: View {",
             [".accessoryInline", ".accessoryCircular", ".accessoryRectangular", ".systemMedium"]),
            (Self.catchUpFile, "struct YapCatchUpWidgetView: View {",
             [".accessoryInline", ".accessoryRectangular", ".systemMedium", ".systemLarge"]),
            (Self.dictationFile, "struct YapDictationWidgetView: View {",
             [".accessoryInline", ".accessoryRectangular", ".systemMedium", ".systemLarge"]),
        ]
        for item in families {
            let view = block(in: try widget(item.file), from: item.view)
            XCTAssertTrue(view.contains("@Environment(\\.widgetFamily) private var family"), item.file)
            for family in item.cases {
                XCTAssertTrue(view.contains("case \(family):"), "\(item.file): \(family)")
            }
            // The small square is what is left.
            XCTAssertTrue(view.contains("default:"), item.file)
            // One background for every family, the one the system takes away where a
            // widget has none, and one link for a tap that lands on no button.
            XCTAssertEqual(count(of: ".yapWidgetCardBackground()", in: view), 1, item.file)
            XCTAssertTrue(view.contains(".widgetURL("), item.file)
        }
    }

    func testTheSettingsOfEachCaptureWidgetAreTheOnesItWasGiven() throws {
        let launchpad = try widget(Self.launchpadFile)
        let launchpadIntent = block(in: launchpad, from: "struct YapLaunchpadConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(launchpadIntent.contains("static let title: LocalizedStringResource = \"Configure Launchpad\""))
        XCTAssertTrue(launchpadIntent.contains(
            "IntentDescription(\"Choose the default capture action and status details.\")"
        ))
        XCTAssertTrue(launchpadIntent.contains(
            "@Parameter(title: \"Primary Action\", default: .dictate)\n    var primaryAction: YapLaunchpadActionOption"
        ))
        XCTAssertTrue(launchpadIntent.contains("@Parameter(title: \"Show Live Status\", default: true)\n    var showLiveStatus: Bool"))
        XCTAssertTrue(launchpadIntent.contains(
            "@Parameter(title: \"Show Paired Computer\", default: true)\n    var showComputerStatus: Bool"
        ))
        let actions = block(in: launchpad, from: "enum YapLaunchpadActionOption: String, AppEnum {")
        XCTAssertTrue(actions.contains("static let typeDisplayRepresentation: TypeDisplayRepresentation = \"Action\""))
        let actionTitles = [
            ("dictate", "Dictate", "mic.fill"), ("ambient", "Ambient Listening", "waveform"),
            ("meeting", "Meeting Notes", "record.circle"), ("snap", "Snap Note", "camera.viewfinder"),
            ("catchUp", "Quick Catch-Up", "sparkles"), ("markMoment", "Mark Moment", "bookmark"),
        ]
        for (name, title, symbol) in actionTitles {
            XCTAssertTrue(actions.contains("case \(name)\n"), name)
            XCTAssertTrue(
                actions.contains(".\(name): DisplayRepresentation(title: \"\(title)\", image: .init(systemName: \"\(symbol)\")),"),
                name
            )
        }

        let catchUp = try widget(Self.catchUpFile)
        let catchUpIntent = block(in: catchUp, from: "struct YapCatchUpConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(catchUpIntent.contains("static let title: LocalizedStringResource = \"Configure Quick Catch-Up\""))
        XCTAssertTrue(catchUpIntent.contains("IntentDescription(\"Choose the recap time window and display options.\")"))
        XCTAssertTrue(catchUpIntent.contains(
            "@Parameter(title: \"Time Window\", default: .auto)\n    var window: YapWidgetCatchUpWindowOption"
        ))
        XCTAssertTrue(catchUpIntent.contains(
            "@Parameter(title: \"Include Visual Notes\", default: true)\n    var includeVisualNotes: Bool"
        ))
        XCTAssertTrue(catchUpIntent.contains("@Parameter(title: \"Show Speaker Names\", default: true)\n    var showSpeakers: Bool"))
        let windows = block(in: catchUp, from: "enum YapWidgetCatchUpWindowOption: String, AppEnum {")
        XCTAssertTrue(windows.contains("static let typeDisplayRepresentation: TypeDisplayRepresentation = \"Time Window\""))
        for line in [
            ".auto: \"Default (Interactive)\",", ".five: \"Last 5 minutes\",",
            ".ten: \"Last 10 minutes\",", ".fifteen: \"Last 15 minutes\",",
        ] {
            XCTAssertTrue(windows.contains(line), line)
        }
        // Left on its default the widget follows its pills; anything else pins it.
        let pinned = block(in: windows, from: "var pinnedWindow: YapCatchUpWindow? {")
        for line in [
            "case .auto: return nil", "case .five: return .fiveMinutes",
            "case .ten: return .tenMinutes", "case .fifteen: return .fifteenMinutes",
        ] {
            XCTAssertTrue(pinned.contains(line), line)
        }

        let dictation = try widget(Self.dictationFile)
        let dictationIntent = block(in: dictation, from: "struct YapDictationConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(dictationIntent.contains("static let title: LocalizedStringResource = \"Configure Dictations\""))
        XCTAssertTrue(dictationIntent.contains(
            "IntentDescription(\"Filter dictation sources and choose whether text previews are shown.\")"
        ))
        XCTAssertTrue(dictationIntent.contains(
            "@Parameter(title: \"Source Filter\", default: .all)\n    var sourceFilter: YapDictationSourceFilterOption"
        ))
        XCTAssertTrue(dictationIntent.contains("@Parameter(title: \"Show Text Preview\", default: true)\n    var showPreview: Bool"))
        XCTAssertTrue(dictationIntent.contains("@Parameter(title: \"Show Word Count\", default: true)\n    var showWordCount: Bool"))
        let sources = block(in: dictation, from: "enum YapDictationSourceFilterOption: String, AppEnum {")
        XCTAssertTrue(sources.contains("static let typeDisplayRepresentation: TypeDisplayRepresentation = \"Source\""))
        for line in [
            ".all: \"All Sources\",", ".thisDevice: \"This Device\",",
            ".computer: \"Paired Computer\",", ".keyboard: \"Keyboard\",",
        ] {
            XCTAssertTrue(sources.contains(line), line)
        }
        // Each choice is the same choice in YapCore, where what it lets through is tested.
        let filter = block(in: sources, from: "var filter: YapWidgetDictationSourceFilter {")
        for name in ["all", "thisDevice", "computer", "keyboard"] {
            XCTAssertTrue(filter.contains("case .\(name): return .\(name)"), name)
            XCTAssertNotNil(YapWidgetDictationSourceFilter(rawValue: name), name)
        }

        // A widget's settings are an intent as the system expects one. Hidden from the
        // system, the sheet that edits a widget has nothing to open.
        for (code, name) in [(launchpadIntent, "Launchpad"), (catchUpIntent, "Catch-Up"), (dictationIntent, "Dictations")] {
            XCTAssertFalse(code.contains("isDiscoverable"), name)
        }
    }

    // MARK: - What The Buttons Do

    func testTheCaptureWidgetsPressOnlyButtonsThatExist() throws {
        func intents(in name: String) throws -> Set<String> {
            Set(matches(of: #"Button\(\s*intent:\s*([A-Za-z0-9_]+)\("#, in: try widget(name)))
        }
        XCTAssertEqual(try intents(in: Self.launchpadFile), [
            "YapQuickDictateIntent", "YapToggleAmbientIntent", "YapToggleMeetingIntent",
            "YapCaptureVisualNoteIntent", "YapMarkMomentIntent", "YapStopSessionIntent",
        ])
        XCTAssertEqual(try intents(in: Self.catchUpFile), [
            "YapWidgetSelectCatchUpWindowIntent", "YapWidgetCopyCatchUpIntent", "YapMarkMomentIntent",
        ])
        XCTAssertEqual(try intents(in: Self.dictationFile), ["YapWidgetCopyDictationIntent", "YapQuickDictateIntent"])

        // Each of them is compiled into the widget extension: the ones that run in Yap
        // from the file the app shares with it, the rest from the widgets' own.
        let session = try source("Shared/YapLiveActivityAttributes.swift")
        for name in [
            "YapQuickDictateIntent", "YapToggleAmbientIntent", "YapToggleMeetingIntent",
            "YapMarkMomentIntent", "YapStopSessionIntent",
        ] {
            XCTAssertTrue(session.contains("struct \(name): LiveActivityIntent {"), name)
        }
        XCTAssertTrue(session.contains("init(action: YapToggleActionOption) {"))
        XCTAssertTrue(try source("Shared/YapCameraCaptureIntent.swift").contains("struct YapCaptureVisualNoteIntent: AppIntent {"))
        let own = try source("YapLiveActivity/Widgets/YapWidgetIntents.swift")
        XCTAssertTrue(own.contains("init(minutes: Int) {"))
        XCTAssertTrue(own.contains("init(minutes: Int, includeVisualNotes: Bool = true) {"))
        XCTAssertTrue(own.contains("init(dictationID: UUID) {"))

        // The widgets declare no button of their own, and only their settings are intents.
        for name in Self.captureFiles {
            let code = try widget(name)
            XCTAssertEqual(count(of: ": WidgetConfigurationIntent {", in: code), 1, name)
            XCTAssertFalse(code.contains(": AppIntent {"), name)
            XCTAssertFalse(code.contains("func perform()"), name)
            // A press toggles; it is never told to start or to stop.
            XCTAssertFalse(code.contains("action: .start"), name)
            XCTAssertFalse(code.contains("action: .stop"), name)
            // Nothing here reaches the clipboard: the Copy intents do, after asking
            // about Privacy Lock.
            XCTAssertFalse(code.contains("UIPasteboard"), name)
            XCTAssertFalse(code.contains("YapWidgetClipboard"), name)
        }

        let launchpad = try widget(Self.launchpadFile)
        XCTAssertTrue(launchpad.contains("Button(intent: YapToggleAmbientIntent(action: .toggle)) { label }"))
        XCTAssertTrue(launchpad.contains("Button(intent: YapToggleMeetingIntent(action: .toggle)) { label }"))
        // Mark is only a button while there is a conversation to mark a moment in.
        let tile = block(in: launchpad, from: "private struct YapLaunchpadTileButton: View {")
        let canMark = try XCTUnwrap(tile.range(of: "if state.snapshot.canMarkMoment {"))
        let mark = try XCTUnwrap(tile.range(of: "Button(intent: YapMarkMomentIntent()) { label }"))
        XCTAssertLessThan(canMark.lowerBound, mark.lowerBound)
        // A dictation is finished by the button that started it; Stop is for the rest.
        let stop = block(in: tile, from: "case .stop:")
        let isDictation = try XCTUnwrap(stop.range(of: "if state.liveMode == .dictating {"))
        let finish = try XCTUnwrap(stop.range(of: "Button(intent: YapQuickDictateIntent()) { label }"))
        let stopSession = try XCTUnwrap(stop.range(of: "Button(intent: YapStopSessionIntent()) { label }"))
        XCTAssertLessThan(isDictation.lowerBound, finish.lowerBound)
        XCTAssertLessThan(finish.lowerBound, stopSession.lowerBound)

        let catchUp = try widget(Self.catchUpFile)
        XCTAssertTrue(catchUp.contains("Button(intent: YapWidgetSelectCatchUpWindowIntent(minutes: window.minutes)) {"))
        XCTAssertTrue(catchUp.contains("ForEach(YapCatchUpWindow.allCases) { window in"))
        // The pills are there only for a widget left on its interactive window.
        let picker = block(in: catchUp, from: "private struct YapCatchUpWindowPicker: View {")
        XCTAssertTrue(picker.contains("if snapshot.isWindowInteractive {"))
        // Copy copies the window on screen, with or without the photos as the widget is set.
        let copy = block(in: catchUp, from: "private struct YapCatchUpCopyButton: View {")
        XCTAssertTrue(copy.contains("if entry.snapshot.canCopy {"))
        XCTAssertTrue(copy.contains("minutes: entry.snapshot.window.minutes,"))
        XCTAssertTrue(copy.contains("includeVisualNotes: entry.includeVisualNotes"))
        XCTAssertTrue(copy.contains("isCopied ? \"Copied\" : title"))
        XCTAssertTrue(copy.contains("isCopied ? \"checkmark\" : \"doc.on.doc\""))
        XCTAssertTrue(block(in: catchUp, from: "private struct YapCatchUpMarkButton: View {")
            .contains("if snapshot.canMarkMoment {"))

        let dictation = try widget(Self.dictationFile)
        let rowCopy = block(in: dictation, from: "private struct YapDictationCopyButton: View {")
        XCTAssertTrue(rowCopy.contains("Button(intent: YapWidgetCopyDictationIntent(dictationID: row.id)) {"))
        XCTAssertTrue(rowCopy.contains("row.isCopied ? \"checkmark\" : \"doc.on.doc\""))
        XCTAssertTrue(rowCopy.contains("row.isCopied ? \"Copied\" : \"Copy\""))
        XCTAssertTrue(rowCopy.contains(".frame(width: 28, height: 28)"))
    }

    // MARK: - Privacy

    func testTheCaptureWidgetsDrawTheLockAndHideWhatWasSaid() throws {
        // Quick Catch-Up: the lock before anything else, in every family.
        let catchUp = try widget(Self.catchUpFile)
        let catchUpView = block(in: catchUp, from: "struct YapCatchUpWidgetView: View {")
        let catchUpLocked = try XCTUnwrap(catchUpView.range(of: "if snapshot.isPrivacyLocked {"))
        let catchUpFamilies = try XCTUnwrap(catchUpView.range(of: "switch family {"))
        XCTAssertLessThan(catchUpLocked.lowerBound, catchUpFamilies.lowerBound)
        XCTAssertTrue(catchUpView.contains("YapWidgetLockedView("))
        XCTAssertTrue(catchUpView.contains("\"Turn off Privacy Lock to view Catch-Up\""))
        XCTAssertTrue(catchUpView.contains("\"Privacy Lock is active\""))
        XCTAssertTrue(catchUpView.contains("inlineTitle: \"Catch-Up locked\""))
        XCTAssertEqual(count(of: "YapWidgetLockedView(", in: catchUp), 1)
        // Every bullet goes through the one list, which the system's own setting hides
        // on a locked device.
        XCTAssertTrue(block(in: catchUp, from: "private struct YapCatchUpBulletList: View {").contains(".privacySensitive()"))
        XCTAssertEqual(count(of: "ForEach(Array(bullets.enumerated())", in: catchUp), 1)
        XCTAssertEqual(count(of: ".privacySensitive()", in: catchUp), 2)
        XCTAssertTrue(block(in: catchUp, from: "private struct YapCatchUpInlineView: View {").contains(".privacySensitive()"))

        // Recent Dictations: the lock, with Dictate under it, which gives nothing away.
        let dictation = try widget(Self.dictationFile)
        let dictationView = block(in: dictation, from: "struct YapDictationWidgetView: View {")
        let dictationLocked = try XCTUnwrap(dictationView.range(of: "if snapshot.isPrivacyLocked {"))
        let dictationLatest = try XCTUnwrap(dictationView.range(of: "} else if let latest = snapshot.latest {"))
        XCTAssertLessThan(dictationLocked.lowerBound, dictationLatest.lowerBound)
        let locked = block(in: dictation, from: "private struct YapDictationLockedView: View {")
        XCTAssertTrue(locked.contains(
            "YapWidgetLockedView(detail: \"Dictation history is protected.\", inlineTitle: \"Dictations locked\")"
        ))
        XCTAssertTrue(locked.contains("YapDictationDictateButton(title: \"Dictate\")"))
        XCTAssertFalse(locked.contains("YapDictationCopyButton"))
        XCTAssertEqual(count(of: "YapWidgetLockedView(", in: dictation), 1)
        // The words of a dictation are drawn in two places, both hidden on a locked device.
        XCTAssertEqual(count(of: ".preview)", in: dictation), 2)
        XCTAssertEqual(count(of: ".privacySensitive()", in: dictation), 2)
        XCTAssertTrue(block(in: dictation, from: "private struct YapDictationPreview: View {").contains(".privacySensitive()"))
        XCTAssertTrue(block(in: dictation, from: "private struct YapDictationRectangularView: View {").contains(".privacySensitive()"))
        // The one-line family never carries what was said, only when and how much.
        XCTAssertTrue(dictationView.contains("Label(entry.caption(latest), systemImage: \"mic.fill\")"))
        // With nothing dictated there is a button to change that.
        let empty = block(in: dictation, from: "private struct YapDictationEmptyView: View {")
        XCTAssertTrue(empty.contains("title: \"No Dictations Yet\""))
        XCTAssertTrue(empty.contains("YapDictationDictateButton(title: \"Start Dictating\")"))
        XCTAssertTrue(empty.contains("Label(\"Tap to dictate\", systemImage: \"mic\")"))

        // Yap Launchpad shows nothing that was said and counts nothing, so it is never
        // replaced by a lock. The one thing the lock takes from it is a name, and it
        // only ever draws the name the snapshot hands it.
        let launchpad = try widget(Self.launchpadFile)
        XCTAssertFalse(launchpad.contains("YapWidgetLockedView"))
        XCTAssertFalse(launchpad.contains("macName"))
        XCTAssertTrue(launchpad.contains("Text(state.snapshot.computeLine)"))
        for reads in ["loadPairedMacs", "loadSyncState", "loadTurns", "loadHistory", "loadVisualMoments", "loadBookmarks"] {
            for name in Self.captureFiles {
                XCTAssertFalse(try widget(name).contains(reads), "\(name) reads \(reads)")
            }
        }
    }

    func testPrivacyLockLeavesTheCaptureWidgetsNothingToShow() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let all = history()
        store.saveTurns(turns())
        store.saveHistory(all)
        pair("Mayank's Workstation", in: store)
        store.setMeetingActive(true, now: now)
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.dictationKey(all[0].id), now: now)
        XCTAssertEqual(store.widgetDictationCopyText(id: all[0].id), "Reply that the secret roadmap ships on Friday.")

        // Open, there is plenty.
        XCTAssertEqual(YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: now).turnCount, 5)
        XCTAssertEqual(YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc).items.count, 4)
        XCTAssertEqual(YapWidgetSnapshotBuilder.launchpad(store: store, now: now).computeLine, "Mayank's Workstation · Auto")

        setPrivacyLock(true, in: store)
        XCTAssertTrue(store.loadPrivacyLockEnabled())

        let catchUp = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: now)
        XCTAssertTrue(catchUp.isPrivacyLocked)
        XCTAssertEqual(catchUp.bullets, [])
        XCTAssertEqual(catchUp.turnCount, 0)
        XCTAssertEqual(catchUp.speakerCount, 0)
        XCTAssertFalse(catchUp.canCopy)
        // Mark is not a word that was said: a meeting is still being recorded.
        XCTAssertTrue(catchUp.canMarkMoment)
        XCTAssertNil(catchUp.oldestEventExpiresAt)
        XCTAssertNil(store.widgetCatchUpCopyText(minutes: 15, now: now))

        let dictations = YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc)
        XCTAssertTrue(dictations.isPrivacyLocked)
        XCTAssertEqual(dictations.items, [])
        XCTAssertEqual(dictations.todayCount, 0)
        XCTAssertNil(dictations.latest)
        // Locked is not empty: the widget draws its lock, not "No Dictations Yet".
        XCTAssertFalse(dictations.isEmpty)
        XCTAssertNil(dictations.copyFeedbackExpiresAt)
        XCTAssertNil(store.widgetDictationCopyText(id: all[0].id))

        let launchpad = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertTrue(launchpad.isPrivacyLocked)
        XCTAssertEqual(launchpad.computerLabel, "Paired computer")
        // The lock sends nothing out until that is allowed, so this is where a dictation runs.
        XCTAssertEqual(launchpad.computeLine, "Paired computer · On-Device")
        // Still a launchpad: what is running is not what the lock hides.
        XCTAssertEqual(launchpad.activeMode, .meeting)
        XCTAssertTrue(launchpad.canMarkMoment)

        let everything = contents(of: catchUp) + contents(of: dictations) + contents(of: launchpad)
        for word in ["roadmap", "budget", "ship", "Maya", "Sam", "Parakeet", "Workstation", "Mayank"] {
            XCTAssertFalse(everything.contains(word), word)
        }

        // Off again, it is all back.
        setPrivacyLock(false, in: store)
        XCTAssertEqual(YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc).items.count, 4)
        XCTAssertEqual(YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: now).turnCount, 5)
    }

    // MARK: - Every Appearance

    func testTheCaptureWidgetsDrawInOneColorWhereThereIsOnlyOne() throws {
        for name in Self.captureFiles {
            let code = try widget(name)
            // Glyphs and what is selected take the tint in the tinted and clear appearances.
            XCTAssertGreaterThanOrEqual(count(of: ".widgetAccentable(", in: code), 3, name)
            // Orange and red come from the theme and nowhere else.
            for color in ["Color.red", "Color.orange", ".foregroundColor(", "Color(red:", "Color(uiColor:", ".tint("] {
                XCTAssertFalse(code.contains(color), "\(name): \(color)")
            }
            // Nothing newer than the oldest system Yap runs on, so nothing to guard, and
            // nothing that moves.
            for newer in ["#available(", "@available(", "MeshGradient", "widgetAccentedRenderingMode", "symbolEffect", "withAnimation"] {
                XCTAssertFalse(code.contains(newer), "\(name): \(newer)")
            }
            // No picture is decoded here at all.
            for picture in ["UIImage(", "CGImageSource", "Image(uiImage:"] {
                XCTAssertFalse(code.contains(picture), "\(name): \(picture)")
            }
            let imported = Set(matches(of: #"(?m)^import ([A-Za-z]+)$"#, in: code))
            XCTAssertEqual(imported, ["AppIntents", "SwiftUI", "WidgetKit", "YapCore"], name)
        }

        // A color is only ever chosen after asking whether there are colors to draw in.
        let launchpad = try widget(Self.launchpadFile)
        let tileLabel = block(in: launchpad, from: "private struct YapLaunchpadTileLabel: View {")
        XCTAssertTrue(tileLabel.contains("@Environment(\\.widgetRenderingMode) private var renderingMode"))
        XCTAssertTrue(tileLabel.contains("guard renderingMode == .fullColor else { return AnyShapeStyle(.primary) }"))
        XCTAssertTrue(tileLabel.contains("case .primary, .selected: return AnyShapeStyle(YapWidgetTheme.accent)"))
        XCTAssertTrue(tileLabel.contains("case .recording: return AnyShapeStyle(YapWidgetTheme.recording)"))
        XCTAssertTrue(tileLabel.contains("YapWidgetTileBackground(isRecording: emphasis == .recording)"))
        XCTAssertEqual(
            count(of: "YapWidgetTheme.accent", in: launchpad) + count(of: "YapWidgetTheme.recording", in: launchpad),
            count(of: "YapWidgetTheme.accent", in: tileLabel) + count(of: "YapWidgetTheme.recording", in: tileLabel)
        )
        // Red is a recording somebody started. Ambient Listening, which listens all day,
        // is a selection.
        XCTAssertTrue(launchpad.contains("if isOn(tile) { return tile == .ambient ? .selected : .recording }"))

        // On the small round family a capture is a ring, where there is no red to say so.
        let circular = block(in: launchpad, from: "private struct YapLaunchpadCircularView: View {")
        XCTAssertTrue(circular.contains("AccessoryWidgetBackground()"))
        XCTAssertTrue(circular.contains(".font(.title3.weight(.semibold))"))
        XCTAssertTrue(circular.contains(".strokeBorder(.primary, lineWidth: 2)"))

        let dictation = try widget(Self.dictationFile)
        let copy = block(in: dictation, from: "private struct YapDictationCopyButton: View {")
        XCTAssertTrue(copy.contains(
            "return renderingMode == .fullColor ? AnyShapeStyle(YapWidgetTheme.accent) : AnyShapeStyle(.primary)"
        ))
        XCTAssertEqual(count(of: "YapWidgetTheme.", in: dictation), count(of: "YapWidgetTheme.", in: copy))

        // Quick Catch-Up leaves its colors to the shared pill and the shared dot.
        let catchUp = try widget(Self.catchUpFile)
        XCTAssertFalse(catchUp.contains("YapWidgetTheme."))
        XCTAssertTrue(catchUp.contains("YapWidgetLiveDot()"))
        XCTAssertTrue(catchUp.contains("isSelected: window == snapshot.window,"))
    }

    // MARK: - Timelines

    func testTheCaptureWidgetsTakeWhatTheyShowAndWhenFromYapCore() throws {
        let builders = [
            (Self.launchpadFile, "struct YapLaunchpadProvider: AppIntentTimelineProvider {",
             "YapWidgetSnapshotBuilder.launchpad(store: YapSharedStore.shared, now: date)"),
            (Self.catchUpFile, "struct YapCatchUpProvider: AppIntentTimelineProvider {",
             "YapWidgetSnapshotBuilder.catchUp("),
            (Self.dictationFile, "struct YapDictationProvider: AppIntentTimelineProvider {",
             "YapWidgetSnapshotBuilder.dictations("),
        ]
        for (name, opening, builder) in builders {
            let code = try widget(name)
            let provider = block(in: code, from: opening)
            XCTAssertEqual(count(of: builder, in: provider), 1, name)
            XCTAssertEqual(count(of: "YapWidgetSnapshotBuilder.", in: code), 1, name)
            XCTAssertEqual(count(of: "YapSharedStore.shared", in: code), 1, name)
            XCTAssertTrue(provider.contains(".snapshot.refreshPlan(now: now)"), name)
            XCTAssertTrue(provider.contains("plan.entryDates.map {"), name)
            // The gallery never shows what was really said or dictated.
            XCTAssertTrue(provider.contains("context.isPreview"), name)
            for required in ["func placeholder(in context: Context)", "func snapshot(for configuration:", "func timeline(for configuration:"] {
                XCTAssertTrue(provider.contains(required), "\(name): \(required)")
            }
        }

        // Idle, Yap Launchpad is not drawn again until Yap says something changed.
        let launchpad = block(in: try widget(Self.launchpadFile), from: builders[0].1)
        XCTAssertTrue(launchpad.contains("plan.reloadAfter.map { .after($0) } ?? .never"))

        // Quick Catch-Up hands its settings on as they are.
        let catchUp = block(in: try widget(Self.catchUpFile), from: builders[1].1)
        for argument in [
            "configuredWindow: configuration.window.pinnedWindow,",
            "includeVisualNotes: configuration.includeVisualNotes,",
            "showSpeakers: configuration.showSpeakers,",
        ] {
            XCTAssertTrue(catchUp.contains(argument), argument)
        }

        let dictation = block(in: try widget(Self.dictationFile), from: builders[2].1)
        XCTAssertTrue(dictation.contains("filter: configuration.sourceFilter.filter,"))
        XCTAssertTrue(dictation.contains("showPreview: configuration.showPreview,"))
        XCTAssertTrue(dictation.contains("Timeline(entries: entries, policy: .after(reloadAt))"))
        // "4m ago" is counted from the entry on screen, not from when the timeline was made.
        XCTAssertTrue(try widget(Self.dictationFile).contains("YapWidgetFormat.ago(row.createdAt, now: date)"))
    }

    func testLaunchpadShowsWhatIsRunningAsTheStoreSaysIt() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }

        let idle = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertNil(idle.activeMode)
        XCTAssertFalse(idle.isCapturing)
        XCTAssertNil(idle.computerLabel)
        XCTAssertEqual(idle.computeLine, "On-Device")
        // Nothing changes by itself while idle.
        XCTAssertEqual(idle.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: nil))

        // Ambient Listening is read from the flag its own control goes by.
        XCTAssertTrue(store.setControlActive(YapControlKind.ambient, true, now: now))
        let ambient = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertEqual(ambient.activeMode, .ambient)
        XCTAssertTrue(ambient.isAmbientOn)
        XCTAssertTrue(ambient.isCapturing)
        XCTAssertTrue(ambient.canMarkMoment)

        // A meeting on top of it is what is running, and Ambient Listening is still on.
        store.setMeetingActive(true, now: now)
        let meeting = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertEqual(meeting.activeMode, .meeting)
        XCTAssertTrue(meeting.isAmbientOn)
        XCTAssertTrue(meeting.isMeetingOn)

        // A dictation comes before both, and there is still a conversation to mark.
        store.setDictationActive(true, now: now)
        let dictating = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertEqual(dictating.activeMode, .dictating)
        XCTAssertTrue(dictating.canMarkMoment)

        store.setDictationActive(false, now: now)
        store.setMeetingActive(false, now: now)
        store.setControlActive(YapControlKind.ambient, false, now: now)

        // A dictation alone has nothing to mark a moment in.
        store.setDictationActive(true, now: now)
        let alone = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertTrue(alone.isCapturing)
        XCTAssertFalse(alone.canMarkMoment)
        store.setDictationActive(false, now: now)

        // A warm keyboard voice bridge is standing by, not capturing, and cools at a
        // time that is known: that is when the widget is drawn again.
        let warmUntil = now.addingTimeInterval(240)
        store.writeBridgeHeartbeat(now: now, warmUntil: warmUntil)
        let warm = YapWidgetSnapshotBuilder.launchpad(store: store, now: now)
        XCTAssertEqual(warm.activeMode, .voiceBridge)
        XCTAssertTrue(warm.isBridgeWarm)
        XCTAssertFalse(warm.isCapturing)
        XCTAssertEqual(warm.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: warmUntil))

        pair("Studio", in: store)
        XCTAssertEqual(YapWidgetSnapshotBuilder.launchpad(store: store, now: now).computeLine, "Studio · Auto")
    }

    // MARK: - Links

    func testTheCaptureWidgetsOpenYapWhereTheyPoint() throws {
        XCTAssertEqual(YapWidgetLink.liveSession.absoluteString, "yap://live-session")
        XCTAssertEqual(YapWidgetLink.quickDictate.absoluteString, "yap://quick-dictate")
        XCTAssertEqual(YapWidgetLink.ambient.absoluteString, "yap://ambient")
        XCTAssertEqual(YapWidgetLink.camera.absoluteString, "yap://camera")
        XCTAssertEqual(YapWidgetLink.catchUp.absoluteString, "yap://catchup")
        XCTAssertEqual(YapWidgetLink.markMoment.absoluteString, "yap://mark-moment")
        XCTAssertEqual(YapWidgetLink.history.absoluteString, "yap://history")
        for window in YapCatchUpWindow.allCases {
            XCTAssertEqual(YapWidgetLink.catchUp(window: window).absoluteString, "yap://catchup?window=\(window.minutes)")
        }
        let id = UUID()
        XCTAssertEqual(YapWidgetLink.history(id: id).absoluteString, "yap://history?id=\(id.uuidString)")
        XCTAssertEqual(YapWidgetLink.history(id: nil), YapWidgetLink.history)

        // What Yap Launchpad's primary action opens when a tap lands on no button.
        let launchpad = try widget(Self.launchpadFile)
        let url = block(in: launchpad, from: "var url: URL {")
        for line in [
            "case .dictate: return YapWidgetLink.quickDictate", "case .ambient: return YapWidgetLink.ambient",
            "case .meeting: return YapWidgetLink.liveSession", "case .snap: return YapWidgetLink.camera",
            "case .catchUp: return YapWidgetLink.catchUp", "case .markMoment: return YapWidgetLink.markMoment",
        ] {
            XCTAssertTrue(url.contains(line), line)
        }
        // While something is running a tap opens the session.
        XCTAssertTrue(launchpad.contains("isLive ? YapWidgetLink.liveSession : entry.primaryAction.url"))

        let catchUp = try widget(Self.catchUpFile)
        XCTAssertTrue(catchUp.contains(".widgetURL(YapWidgetLink.catchUp(window: snapshot.window))"))

        let dictation = try widget(Self.dictationFile)
        XCTAssertTrue(dictation.contains("return YapWidgetLink.history(id: snapshot.latest?.id)"))
        XCTAssertTrue(dictation.contains("Link(destination: YapWidgetLink.history(id: row.id)) {"))
        XCTAssertTrue(dictation.contains("if snapshot.isEmpty, isAccessory { return YapWidgetLink.quickDictate }"))

        // No link is spelled out by hand.
        for name in Self.captureFiles {
            let code = try widget(name)
            XCTAssertFalse(code.contains("yap://"), name)
            XCTAssertFalse(code.contains("URL(string:"), name)
        }
    }

    // MARK: - Quick Catch-Up

    func testCatchUpGoesQuietByItselfAsItsWindowRunsOut() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveTurns(turns())

        // The widget is drawn again when its oldest turn leaves the window, and again
        // for the next, until there is nothing left: Yap is never woken for any of it.
        var date = now
        var counts: [Int] = []
        var reloads: [TimeInterval] = []
        var snapshot = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fiveMinutes, now: date)
        while !snapshot.isEmpty {
            counts.append(snapshot.turnCount)
            let plan = snapshot.refreshPlan(now: date)
            XCTAssertEqual(plan.entryDates, [date])
            let next = try XCTUnwrap(plan.reloadAfter)
            XCTAssertEqual(next, snapshot.oldestEventExpiresAt)
            XCTAssertGreaterThan(next, date)
            reloads.append(next.timeIntervalSince(now))
            date = next
            snapshot = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fiveMinutes, now: date)
            XCTAssertLessThan(counts.count, 10)
        }
        // Three turns in the last five minutes, said 200, 120 and 60 seconds ago; each
        // leaves one second after it is five minutes old.
        XCTAssertEqual(counts, [3, 2, 1])
        XCTAssertEqual(reloads, [101, 181, 241])

        XCTAssertTrue(snapshot.isEmpty)
        XCTAssertEqual(snapshot.bullets, [])
        XCTAssertEqual(snapshot.turnCount, 0)
        XCTAssertFalse(snapshot.canCopy)
        XCTAssertEqual(snapshot.headline, "Quiet last 5 min")
        XCTAssertNil(snapshot.oldestEventExpiresAt)
        // Quiet, it is looked at again in half an hour.
        XCTAssertEqual(
            snapshot.refreshPlan(now: date),
            YapWidgetRefreshPlan(entryDates: [date], reloadAfter: date.addingTimeInterval(30 * 60))
        )
        XCTAssertNil(store.widgetCatchUpCopyText(minutes: 5, now: date))

        // A wider window still has them: the same moment, pinned to fifteen minutes.
        XCTAssertEqual(YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: date).turnCount, 4)
    }

    func testCatchUpFollowsItsPillsUnlessItIsPinnedToAWindow() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveTurns(turns())

        // Nobody has pressed a pill: the window is the one set in Yap.
        let untouched = YapWidgetSnapshotBuilder.catchUp(store: store, now: now)
        XCTAssertEqual(untouched.window, store.loadSettings().defaultCatchUpWindow)
        XCTAssertTrue(untouched.isWindowInteractive)

        XCTAssertEqual(store.selectWidgetCatchUpWindow(minutes: 15), .fifteenMinutes)
        let wide = YapWidgetSnapshotBuilder.catchUp(store: store, now: now)
        XCTAssertEqual(wide.window, .fifteenMinutes)
        XCTAssertEqual(wide.turnCount, 5)
        XCTAssertTrue(wide.isWindowInteractive)

        XCTAssertEqual(store.selectWidgetCatchUpWindow(minutes: 5), .fiveMinutes)
        XCTAssertEqual(YapWidgetSnapshotBuilder.catchUp(store: store, now: now).turnCount, 3)
        // Not a window: nothing changes.
        XCTAssertNil(store.selectWidgetCatchUpWindow(minutes: 7))
        XCTAssertEqual(YapWidgetSnapshotBuilder.catchUp(store: store, now: now).window, .fiveMinutes)

        // A widget pinned to ten minutes shows ten minutes whatever was pressed on another.
        let pinned = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .tenMinutes, now: now)
        XCTAssertEqual(pinned.window, .tenMinutes)
        XCTAssertFalse(pinned.isWindowInteractive)
        XCTAssertEqual(pinned.turnCount, 4)

        // A window has a pill, a link and a minute count, and there are three of them.
        XCTAssertEqual(YapCatchUpWindow.allCases.map(\.shortLabel), ["5m", "10m", "15m"])
        XCTAssertEqual(YapCatchUpWindow.allCases.map(\.minutes), [5, 10, 15])
    }

    func testCatchUpTakesTheSpeakersOffEveryBulletAndKeepsWhatItIsAbout() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        // Enough said for more than two quotes.
        let story = YapTranscriptTurn(
            speaker: "Maya",
            text: "So I was telling them about the trip, and how we walked along the river for hours and hours without seeing anybody at all, only a few ducks and "
                + "an old man with a red bicycle who waved at us from the other side, and then it began to rain and we ran back to the car as fast as our legs would carry us.",
            timestamp: now.addingTimeInterval(-9.5 * 60)
        )
        store.saveTurns([story] + turns())
        store.setMeetingActive(true, now: now)

        let named = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .tenMinutes, now: now)
        XCTAssertEqual(named.speakerCount, 2)
        XCTAssertTrue(named.isLiveListening)
        XCTAssertTrue(named.canMarkMoment)
        XCTAssertTrue(named.bullets.contains { $0.contains("Maya") })
        XCTAssertTrue(named.bullets.contains { $0.contains("Sam") })

        let anonymous = YapWidgetSnapshotBuilder.catchUp(
            store: store, configuredWindow: .tenMinutes, showSpeakers: false, now: now
        )
        XCTAssertEqual(anonymous.bullets.count, named.bullets.count)
        XCTAssertEqual(anonymous.speakerCount, 0)
        // The same number of turns: only who said them is gone.
        XCTAssertEqual(anonymous.turnCount, named.turnCount)
        for bullet in anonymous.bullets {
            XCTAssertFalse(bullet.contains("Maya"), bullet)
            XCTAssertFalse(bullet.contains("Sam"), bullet)
            XCTAssertFalse(bullet.contains("("), bullet)
        }

        // The large widget leads a bullet with what it is about. With the names on, the
        // speaker moves into the text; with them off there is none to move.
        let namedTags = named.bullets.map { YapWidgetBulletTag.parse($0) }
        let anonymousTags = anonymous.bullets.map { YapWidgetBulletTag.parse($0) }
        XCTAssertEqual(namedTags.map(\.tag), anonymousTags.map(\.tag))
        XCTAssertTrue(anonymousTags.contains { $0.tag == .decision && $0.body == "We decided to ship the keyboard update on Friday." })
        XCTAssertTrue(namedTags.contains { $0.tag == .decision && $0.body == "Maya: We decided to ship the keyboard update on Friday." })
        XCTAssertTrue(anonymousTags.contains { $0.tag == .action })
        XCTAssertTrue(anonymousTags.contains { $0.tag == .openQuestion })
        for parsed in anonymousTags {
            XCTAssertFalse(parsed.body.isEmpty)
            // The label is drawn once, in front, and not again in the text.
            if let tag = parsed.tag {
                XCTAssertFalse(parsed.body.hasPrefix(tag.label), parsed.body)
            }
        }

        // What Copy puts on the clipboard is the summary itself, names and all, whatever
        // the widget is set to draw.
        XCTAssertTrue(store.widgetCatchUpCopyText(minutes: 10, now: now)?.contains("ship the keyboard update") ?? false)
    }

    func testCatchUpShowsItsCopiedCheckmarkForThreeAndAHalfSeconds() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveTurns(turns())
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.catchUpKey, now: now)

        let pressed = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .tenMinutes, now: now)
        XCTAssertTrue(pressed.isCopiedFeedbackActive)
        let gone = now.addingTimeInterval(YapWidgetCopyFeedback.lifetime)
        XCTAssertEqual(YapWidgetCopyFeedback.lifetime, 3.5)
        // Two entries: the checkmark now, and the widget without it when it is over.
        let plan = pressed.refreshPlan(now: now)
        XCTAssertEqual(plan, YapWidgetRefreshPlan(entryDates: [now, gone], reloadAfter: gone))

        let entries = plan.entryDates.map {
            YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .tenMinutes, now: $0)
        }
        XCTAssertEqual(entries.map(\.isCopiedFeedbackActive), [true, false])
        // The bullets are the same in both: only the button changes back.
        XCTAssertEqual(entries[0].bullets, entries[1].bullets)
        XCTAssertTrue(YapWidgetSnapshotBuilder.catchUp(
            store: store, configuredWindow: .tenMinutes, now: now.addingTimeInterval(3.4)
        ).isCopiedFeedbackActive)

        // A dictation's Copy is another button.
        XCTAssertNil(YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc).copyFeedbackExpiresAt)
    }

    // MARK: - Recent Dictations

    func testRecentDictationsShowsOnlyWhatItsSourceFilterLetsThrough() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let all = history()
        store.saveHistory(all)

        func snapshot(_ filter: YapWidgetDictationSourceFilter) -> YapDictationWidgetSnapshot {
            YapWidgetSnapshotBuilder.dictations(store: store, filter: filter, now: now, calendar: utc)
        }
        // Four at most, newest first.
        XCTAssertEqual(snapshot(.all).items.map(\.id), all.prefix(4).map(\.id))
        XCTAssertEqual(snapshot(.all).latest?.id, all[0].id)
        // Everything said into this device, Yap Keyboard and Quick Dictate included.
        XCTAssertEqual(snapshot(.thisDevice).items.map(\.id), [all[0].id, all[1].id, all[3].id, all[4].id])
        XCTAssertEqual(snapshot(.computer).items.map(\.id), [all[2].id])
        XCTAssertEqual(snapshot(.keyboard).items.map(\.id), [all[0].id])

        // "Today" counts what passes the filter and was made since midnight: the last
        // of the five was made at ten in the evening the day before.
        XCTAssertEqual(snapshot(.all).todayCount, 4)
        XCTAssertEqual(snapshot(.thisDevice).todayCount, 3)
        XCTAssertEqual(snapshot(.computer).todayCount, 1)
        XCTAssertEqual(snapshot(.keyboard).todayCount, 1)

        // A row says where it was made without naming a product.
        XCTAssertEqual(snapshot(.all).items.map(\.sourceLabel), ["Keyboard", "Yap", "Computer", "Quick Dictate"])
        XCTAssertEqual(snapshot(.all).items.map(\.sourceSymbol), ["keyboard", "mic", "desktopcomputer", "mic.badge.plus"])
        XCTAssertEqual(snapshot(.all).items.map(\.wordCount), [8, 10, 8, 6])
        // What the widget writes next to it.
        XCTAssertEqual(snapshot(.all).items.map { YapWidgetFormat.ago($0.createdAt, now: now) }, ["3m ago", "25m ago", "1h ago", "2h ago"])
        XCTAssertEqual(YapWidgetFormat.count(8, "word"), "8 words")
        XCTAssertEqual(YapWidgetFormat.count(1, "word"), "1 word")

        // A source nothing was made with is an empty widget, not a locked one.
        store.saveHistory(all.filter { $0.source != .mac })
        let none = snapshot(.computer)
        XCTAssertTrue(none.isEmpty)
        XCTAssertFalse(none.isPrivacyLocked)
        XCTAssertNil(none.latest)
        XCTAssertEqual(none.todayCount, 0)
    }

    func testRecentDictationsHandsOverNoWordsForAWidgetSetNotToShowThem() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let all = history()
        store.saveHistory(all)

        let shown = YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc)
        XCTAssertEqual(shown.items.first?.preview, "Reply that the secret roadmap ships on Friday.")

        let hidden = YapWidgetSnapshotBuilder.dictations(store: store, showPreview: false, now: now, calendar: utc)
        XCTAssertEqual(hidden.items.map(\.preview), ["", "", "", ""])
        // "Snippet hidden", with how much there was and when.
        XCTAssertEqual(hidden.items.map(\.wordCount), shown.items.map(\.wordCount))
        XCTAssertEqual(hidden.items.map(\.createdAt), shown.items.map(\.createdAt))
        XCTAssertFalse(contents(of: hidden).contains("roadmap"))
        // Copy still copies the dictation: hiding a preview is not Privacy Lock.
        XCTAssertEqual(store.widgetDictationCopyText(id: all[0].id), "Reply that the secret roadmap ships on Friday.")

        // A long dictation is clipped before it reaches the widget.
        let long = YapDictationItem(
            rawText: "", formattedText: Array(repeating: "word", count: 200).joined(separator: " "),
            createdAt: now.addingTimeInterval(-30)
        )
        store.saveHistory([long])
        let clipped = YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc)
        XCTAssertLessThanOrEqual(clipped.items[0].preview.count, YapWidgetDictationRow.previewLimit)
        XCTAssertEqual(YapWidgetDictationRow.previewLimit, 240)
        XCTAssertTrue(clipped.items[0].preview.hasSuffix("…"))
        XCTAssertEqual(clipped.items[0].wordCount, 200)
    }

    func testADictationsCopiedCheckmarkLastsThreeAndAHalfSecondsOnItsOwnRow() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let all = history()
        store.saveHistory(all)
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.dictationKey(all[1].id), now: now)

        func rows(at date: Date, filter: YapWidgetDictationSourceFilter = .all) -> YapDictationWidgetSnapshot {
            YapWidgetSnapshotBuilder.dictations(store: store, filter: filter, now: date, calendar: utc)
        }
        // The row that was pressed, and no other.
        let pressed = rows(at: now)
        XCTAssertEqual(pressed.items.map(\.isCopied), [false, true, false, false])
        let gone = now.addingTimeInterval(3.5)
        XCTAssertEqual(pressed.copyFeedbackExpiresAt, gone)

        // Two entries: the checkmark now, and the row without it when it is over.
        let plan = pressed.refreshPlan(now: now)
        XCTAssertEqual(plan, YapWidgetRefreshPlan(entryDates: [now, gone], reloadAfter: gone))
        let entries = plan.entryDates.map { rows(at: $0) }
        XCTAssertEqual(entries[0].items.map(\.isCopied), [false, true, false, false])
        XCTAssertEqual(entries[1].items.map(\.isCopied), [false, false, false, false])
        XCTAssertNil(entries[1].copyFeedbackExpiresAt)

        XCTAssertTrue(rows(at: now.addingTimeInterval(3.49)).items[1].isCopied)
        XCTAssertFalse(rows(at: now.addingTimeInterval(3.5)).items[1].isCopied)
        // With the checkmark gone the widget is drawn again within the hour.
        XCTAssertEqual(
            entries[1].refreshPlan(now: gone),
            YapWidgetRefreshPlan(entryDates: [gone], reloadAfter: gone.addingTimeInterval(3_600))
        )

        // A widget that does not show that row has no checkmark to take away.
        XCTAssertNil(rows(at: now, filter: .computer).copyFeedbackExpiresAt)
        XCTAssertEqual(rows(at: now, filter: .computer).items.map(\.isCopied), [false])

        // Pressing another row moves it: there is one checkmark at a time.
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.dictationKey(all[3].id), now: now.addingTimeInterval(1))
        XCTAssertEqual(rows(at: now.addingTimeInterval(1)).items.map(\.isCopied), [false, false, false, true])
        // Quick Catch-Up's Copy is not a dictation's.
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.catchUpKey, now: now.addingTimeInterval(2))
        XCTAssertEqual(rows(at: now.addingTimeInterval(2)).items.map(\.isCopied), [false, false, false, false])

        // A clock that was set back does not leave a checkmark showing for hours.
        store.noteWidgetCopy(targetKey: YapWidgetCopyFeedback.dictationKey(all[0].id), now: now.addingTimeInterval(3_600))
        XCTAssertEqual(rows(at: now).items.map(\.isCopied), [false, false, false, false])
        XCTAssertNil(rows(at: now).copyFeedbackExpiresAt)
    }

    func testRecentDictationsKeepsItsTimesMovingBetweenReloads() throws {
        // The widget shows the same snapshot again at each minute its newest dictation
        // turns a minute older, and counts the age from the entry on screen.
        let dictation = try widget(Self.dictationFile)
        let ticks = block(in: dictation, from: "static func minuteTicks(newest: Date?, after start: Date, until end: Date) -> [Date] {")
        XCTAssertTrue(ticks.contains("guard let newest else { return [] }"))
        XCTAssertTrue(ticks.contains("while minute <= 60 {"))
        XCTAssertTrue(ticks.contains("guard date < end else { break }"))
        let timeline = block(in: dictation, from: "func timeline(for configuration: YapDictationConfigIntent, in context: Context) async -> Timeline<YapDictationEntry> {")
        XCTAssertTrue(timeline.contains("Self.minuteTicks(newest: last.snapshot.latest?.createdAt, after: last.date, until: reloadAt)"))
        XCTAssertTrue(timeline.contains("snapshot: last.snapshot,"))

        // What those entries then say, a minute apart, up to the hour.
        let made = now.addingTimeInterval(-200)
        XCTAssertEqual(YapWidgetFormat.ago(made, now: now), "3m ago")
        XCTAssertEqual(YapWidgetFormat.ago(made, now: made.addingTimeInterval(4 * 60)), "4m ago")
        XCTAssertEqual(YapWidgetFormat.ago(made, now: made.addingTimeInterval(59 * 60)), "59m ago")
        XCTAssertEqual(YapWidgetFormat.ago(made, now: made.addingTimeInterval(60 * 60)), "1h ago")
        XCTAssertEqual(YapWidgetFormat.ago(made, now: made.addingTimeInterval(30)), "now")
        // From there on the age is written in hours, which the hourly reload keeps right.
        XCTAssertEqual(YapDictationWidgetSnapshot.idleRefresh, 3_600)
    }
}
