import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

// What Yap offers in Shortcuts, Spotlight and Siri. All of it runs in Yap without bringing it to the
// front, and goes through `SystemSurface`, which asks both locks every time.
//
// `scripts/build-native.mjs` reads these types out of the compiler's output, so titles and
// descriptions have to be literals.

// MARK: - A meeting

struct MeetingEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Meeting"
    static let defaultQuery = MeetingQuery()

    let id: String
    let title: String
    let detail: String
    let created: Date

    init(_ card: MeetingCard) {
        id = card.id
        title = card.title
        detail = card.detail
        created = card.created
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(detail)")
    }
}

/// What Spotlight is given: the title and when it was. Not what was said, nor who was there.
@available(macOS 15, *)
extension MeetingEntity: IndexedEntity {
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.displayName = title
        attributes.title = title
        attributes.contentDescription = detail
        attributes.contentCreationDate = created
        return attributes
    }
}

struct MeetingQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [MeetingEntity] {
        try await SystemSurface.ready().meetings(identifiers).map { MeetingEntity($0) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [MeetingEntity] {
        try await SystemSurface.ready().search(string).map { MeetingEntity($0) }
    }

    @MainActor
    func suggestedEntities() async throws -> [MeetingEntity] {
        try await SystemSurface.ready().search("").map { MeetingEntity($0) }
    }
}

// MARK: - Recording

struct StartMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Meeting"
    static let description = IntentDescription("Starts recording a meeting in Yap. Everything stays on this Mac.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().startMeeting()
        return .result()
    }
}

struct StopMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Meeting"
    static let description = IntentDescription("Ends the meeting being recorded. Yap then writes its transcript.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().stopMeeting()
        return .result()
    }
}

struct MarkMomentIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark Moment"
    static let description = IntentDescription("Bookmarks this second of the meeting being recorded.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().markMoment()
        return .result()
    }
}

struct PinNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Pin Note to Meeting"
    static let description = IntentDescription("Pins text to this second of the meeting being recorded.")
    static let openAppWhenRun = false

    @Parameter(title: "Note")
    var note: String

    static var parameterSummary: some ParameterSummary { Summary("Pin \(\.$note) to the meeting") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().pin(note)
        return .result()
    }
}

struct QuickCatchUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick Catch-Up"
    static let description = IntentDescription("Shows what was said in the last few minutes, or hides it again.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().catchUp()
        return .result()
    }
}

// MARK: - Text and files

struct RewriteTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Rewrite Text"
    static let description = IntentDescription(
        "Tidies up text with the model on this Mac. Text comes back unchanged when a rewrite would change what it says.")
    static let openAppWhenRun = false

    @Parameter(title: "Text")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Rewrite \(\.$text)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let rewritten = try await SystemSurface.ready().rewrite(text)
        return .result(value: rewritten)
    }
}

struct TranscribeFileIntent: AppIntent {
    static let title: LocalizedStringResource = "Transcribe Audio File"
    static let description = IntentDescription("Turns the speech in an audio file into text, on this Mac.")
    static let openAppWhenRun = false

    // The spelling with content types needs macOS 15.
    @Parameter(title: "File", supportedTypeIdentifiers: ["public.audio"])
    var file: IntentFile

    static var parameterSummary: some ParameterSummary { Summary("Transcribe \(\.$file)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let surface = try await SystemSurface.ready()
        // A file that is refused under its own name is not taken by its contents instead.
        let text: String
        if let url = file.fileURL {
            text = try await surface.transcribe(url)
        } else {
            text = try await surface.transcribe(file.data)
        }
        return .result(value: text)
    }
}

// MARK: - The library

struct SearchMeetingsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Meetings"
    static let description = IntentDescription(
        "Finds meetings by their title, people, words or date. Ambient moments, encrypted sessions and meetings where somebody muted themselves are never included.")
    static let openAppWhenRun = false

    @Parameter(title: "Search For")
    var query: String

    static var parameterSummary: some ParameterSummary { Summary("Search meetings for \(\.$query)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[MeetingEntity]> {
        let found = try await SystemSurface.ready().search(query)
        return .result(value: found.map { MeetingEntity($0) })
    }
}

struct OpenMeetingIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Meeting"
    static let description = IntentDescription("Opens a meeting in Yap.")
    static let openAppWhenRun = false

    @Parameter(title: "Meeting")
    var target: MeetingEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SystemSurface.ready().open(target.id)
        return .result()
    }
}

// MARK: - Ready to use

struct YapShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartMeetingIntent(), phrases: ["Start a meeting in \(.applicationName)"],
            shortTitle: "Start Meeting", systemImageName: "record.circle")
        AppShortcut(
            intent: StopMeetingIntent(), phrases: ["Stop the meeting in \(.applicationName)"],
            shortTitle: "Stop Meeting", systemImageName: "stop.circle")
        AppShortcut(
            intent: MarkMomentIntent(), phrases: ["Mark this moment in \(.applicationName)"],
            shortTitle: "Mark Moment", systemImageName: "bookmark")
        AppShortcut(
            intent: QuickCatchUpIntent(), phrases: ["Catch me up in \(.applicationName)"],
            shortTitle: "Quick Catch-Up", systemImageName: "clock.arrow.circlepath")
        AppShortcut(
            intent: SearchMeetingsIntent(), phrases: ["Search meetings in \(.applicationName)"],
            shortTitle: "Search Meetings", systemImageName: "magnifyingglass")
    }
}
