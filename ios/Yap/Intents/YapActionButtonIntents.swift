import AppIntents
import Foundation
import YapCore

/// Hands the App Intents that open Yap over to the running app. `openAppWhenRun` brings Yap
/// forward first, so by the time `perform()` runs the app model can take the microphone.
///
/// `YapQuickDictateIntent`, the one that records from the Dynamic Island without opening
/// Yap, lives in `Shared/YapLiveActivityAttributes.swift`: the Dictate control in the
/// widget extension needs it too. So do `YapToggleAmbientIntent` and
/// `YapToggleMeetingIntent`, which never open Yap either.
@MainActor
final class YapIntentRouter {
    static let shared = YapIntentRouter()

    enum Request: Equatable {
        case quickDictate
        case catchUp(YapCatchUpWindow?)
    }

    private weak var model: YapAppModel?
    private var pending: Request?

    private init() {}

    /// Called once the app model exists. Delivers a request that arrived during a cold launch.
    func attach(_ model: YapAppModel) {
        self.model = model
        if let pending {
            self.pending = nil
            deliver(pending, to: model)
        }
    }

    func handle(_ request: Request) {
        switch request {
        case .quickDictate:
            yapLog(.app, "intent.open_dictation", ["has_model": model != nil])
        case .catchUp(let window):
            yapLog(.app, "intent.catch_up", ["window": window?.minutes, "has_model": model != nil])
        }
        if let model {
            deliver(request, to: model)
        } else {
            pending = request
        }
    }

    private func deliver(_ request: Request, to model: YapAppModel) {
        switch request {
        case .quickDictate:
            model.beginQuickDictate()
        case .catchUp(let window):
            model.showCatchUp(window: window)
        }
    }
}

/// "Dictate in App": the same dictation, for anyone who would rather see Yap's full-screen
/// listening sheet than the Dynamic Island.
///
/// The names here are short and say what the action does. The system lists every one of
/// them under Yap already, so none repeats the app's name, and none names a product or
/// feature of the platform (ITMS-90626).
struct YapOpenDictationScreenIntent: AppIntent {
    static let title: LocalizedStringResource = "Dictate in App"
    static let description = IntentDescription(
        "Opens the app and starts listening on its dictation screen. The cleaned-up text is copied, saved to history, and pasted on your paired computer when it's in reach.",
        categoryName: "Dictation"
    )
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        YapIntentRouter.shared.handle(.quickDictate)
        return .result()
    }
}

enum YapCatchUpWindowOption: Int, AppEnum {
    case five = 5
    case ten = 10
    case fifteen = 15

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Catch-Up Window"
    static let caseDisplayRepresentations: [YapCatchUpWindowOption: DisplayRepresentation] = [
        .five: "Last 5 minutes",
        .ten: "Last 10 minutes",
        .fifteen: "Last 15 minutes"
    ]

    var window: YapCatchUpWindow? {
        YapCatchUpWindow(rawValue: rawValue)
    }
}

/// "Catch Up": opens the summary of what was just said.
struct YapQuickCatchUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Catch Up"
    static let description = IntentDescription(
        "Shows a short summary of the last few minutes of conversation that was captured.",
        categoryName: "Catch-Up"
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Window")
    var window: YapCatchUpWindowOption?

    static var parameterSummary: some ParameterSummary {
        Summary("Catch up on \(\.$window)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        YapIntentRouter.shared.handle(.catchUp(window?.window))
        return .result()
    }
}

/// "Get Latest Meeting Summary": the last meeting as text, for a shortcut to file away. Refused
/// under Privacy Lock, which is asked before anything is read and again when it is ready.
struct YapLatestMeetingSummaryIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Latest Meeting Summary"
    static let description = IntentDescription(
        "Returns the title, decisions and action items of the last recorded meeting as text.",
        categoryName: "Meetings"
    )

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let store = YapSharedStore.shared
        let outcome = YapShortcutsGate.perform(
            YapGetLatestMeetingSummary(), isPrivacyLocked: { store.loadSettings().privacyLockEnabled }
        ) { _ in
            guard let meeting = store.loadMeetings().filter({ $0.endedAt != nil }).max(by: { $0.startedAt < $1.startedAt }) else {
                throw YapShortcutsRefusal.nothingFound
            }
            return YapMeetingNote(session: meeting, turns: store.loadTurns(), bookmarks: store.loadBookmarks(), summary: [])
        }
        switch outcome {
        case .success(let note):
            return .result(value: try YapMarkdownNoteExporter.markdown(
                for: note, isPrivacyLocked: store.loadSettings().privacyLockEnabled
            ))
        case .refused(let reason): throw YapShortcutsIntentError(reason: reason)
        }
    }
}

/// A refusal in the words Shortcuts shows. They say nothing about what was asked.
struct YapShortcutsIntentError: Error, CustomLocalizedStringResourceConvertible {
    var reason: YapShortcutsRefusal
    var localizedStringResource: LocalizedStringResource { "\(reason.message)" }
}

/// Makes the intents show up without any setup: in Shortcuts, Spotlight, Siri, and under
/// Settings → Action Button → Shortcut.
struct YapAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: YapQuickDictateIntent(),
            phrases: [
                "Quick Dictate with \(.applicationName)",
                "Dictate with \(.applicationName)",
                "Dictate and copy with \(.applicationName)"
            ],
            shortTitle: "Quick Dictate",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: YapOpenDictationScreenIntent(),
            phrases: [
                "Dictate in \(.applicationName)",
                "Open \(.applicationName) dictation"
            ],
            shortTitle: "Dictate in App",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: YapQuickCatchUpIntent(),
            phrases: [
                "Catch Up with \(.applicationName)",
                "Catch me up with \(.applicationName)"
            ],
            shortTitle: "Catch Up",
            systemImageName: "sparkles"
        )
        // Both run in the background with only a Live Activity showing. The phrases
        // take the action as it is named in the picker: "Toggle", "Start" or "Stop".
        AppShortcut(
            intent: YapToggleAmbientIntent(),
            phrases: [
                "\(\.$action) Ambient Listening with \(.applicationName)",
                "\(\.$action) \(.applicationName) Ambient Listening",
                "Ambient Listening with \(.applicationName)"
            ],
            shortTitle: "Ambient Listening",
            systemImageName: "waveform.circle"
        )
        AppShortcut(
            intent: YapToggleMeetingIntent(),
            phrases: [
                "\(\.$action) Meeting Recording with \(.applicationName)",
                "\(\.$action) \(.applicationName) Meeting Recording",
                "Record Meeting with \(.applicationName)"
            ],
            shortTitle: "Record Meeting",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: YapCaptureVisualNoteIntent(),
            phrases: [
                "Snap Whiteboard with \(.applicationName)",
                "Snap a whiteboard with \(.applicationName)",
                "Open \(.applicationName) camera"
            ],
            shortTitle: "Snap Whiteboard",
            systemImageName: "camera"
        )
    }

    static let shortcutTileColor: ShortcutTileColor = .orange
}
