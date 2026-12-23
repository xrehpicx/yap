import AppIntents
import Foundation

/// Why an intent did nothing. Shortcuts shows the sentence, and it says nothing of any meeting.
enum SystemSurfaceRefusal: String, Error, Equatable, CustomLocalizedStringResourceConvertible {
    case notReady = "Yap is still starting. Try again in a moment."
    case yapIsOff = "Yap is switched off."
    case macLocked = "This Mac is locked."
    case privacyLocked = "Privacy Lock is on."
    case vaultLocked = "The Ambient Vault is on."
    case takenBack = "Something was locked or forgotten meanwhile, so the result was thrown away."
    case cannotStart = "The meeting could not be started."
    case noMeeting = "No meeting is being recorded."
    case notFound = "That meeting is not available."
    case empty = "There is no text."
    case tooLong = "That is too much text."
    case noAnswer = "The model on this Mac gave no answer."
    case notAllowed = "Yap cannot use that file."
    case busy = "Yap is already transcribing a file."
    case noSpeech = "There is no speech in that file."
    case notTranscribed = "That file could not be transcribed."

    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: rawValue) }
}

/// What the intents do, apart from App Intents. Every one of them begins with `begin`, which
/// refuses while Privacy Lock, the Ambient Vault or the screen lock is on, and nothing is handed
/// back once any of them came on in between.
@MainActor
final class SystemSurface {
    /// Long enough for a model that has to be loaded, short of what Shortcuts puts up with.
    nonisolated static let rewriteDeadline: TimeInterval = 25

    /// The one in the running app. Nil until it has launched.
    private(set) static var current: SystemSurface?

    private let actions: MacSystemActions
    private let library: MeetingSurfaceLibrary
    private let transcriber: MacFileTranscriber
    private let deadline: TimeInterval
    var isOff: Bool

    init(
        _ actions: MacSystemActions, library: MeetingSurfaceLibrary, transcriber: MacFileTranscriber = MacFileTranscriber(),
        isOff: Bool = false, deadline: TimeInterval = SystemSurface.rewriteDeadline
    ) {
        self.actions = actions
        self.library = library
        self.transcriber = transcriber
        self.isOff = isOff
        self.deadline = deadline
    }

    static func use(_ surface: SystemSurface?) { current = surface }

    /// macOS starts Yap to run an intent, and can ask before it has launched.
    static func ready(patience: TimeInterval = 15) async throws -> SystemSurface {
        let end = Date().addingTimeInterval(patience)
        while true {
            if let current { return current }
            guard Date() < end else { throw SystemSurfaceRefusal.notReady }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func begin() throws -> MacPrivacyPass {
        if isOff { throw SystemSurfaceRefusal.yapIsOff }
        let now = actions.privacy()
        if now.macLocked { throw SystemSurfaceRefusal.macLocked }
        if now.privacyLocked { throw SystemSurfaceRefusal.privacyLocked }
        if now.vaultLocked { throw SystemSurfaceRefusal.vaultLocked }
        guard let pass = actions.privacyPass() else { throw SystemSurfaceRefusal.privacyLocked }
        return pass
    }

    private func check(_ pass: MacPrivacyPass) throws {
        guard !isOff, pass.isValid else { throw SystemSurfaceRefusal.takenBack }
    }

    /// Something was locked or forgotten.
    func privacyClosed() { transcriber.cancel() }

    // MARK: Meetings

    func startMeeting() throws {
        _ = try begin()
        guard actions.startMeeting() else { throw SystemSurfaceRefusal.cannotStart }
    }

    func stopMeeting() throws {
        try beginInMeeting()
        actions.stopMeeting()
    }

    func markMoment() throws {
        try beginInMeeting()
        guard actions.markMoment() else { throw SystemSurfaceRefusal.noMeeting }
    }

    func pin(_ text: String) throws {
        try beginInMeeting()
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { throw SystemSurfaceRefusal.empty }
        guard note.count <= MacServices.longestNote else { throw SystemSurfaceRefusal.tooLong }
        guard actions.pinNote(note) else { throw SystemSurfaceRefusal.noMeeting }
    }

    private func beginInMeeting() throws {
        _ = try begin()
        guard actions.isRecordingMeeting() else { throw SystemSurfaceRefusal.noMeeting }
    }

    func catchUp() throws {
        _ = try begin()
        actions.openQuickCatchUp()
    }

    // MARK: The library

    func open(_ id: String) throws {
        _ = try begin()
        guard library.meeting(id) != nil else { throw SystemSurfaceRefusal.notFound }
        actions.openMeeting(id)
    }

    func search(_ query: String) async throws -> [MeetingCard] {
        try await read { $0.search(query) }
    }

    /// The ones of `ids` that may be shown.
    func meetings(_ ids: [String]) async throws -> [MeetingCard] {
        try await read { library in ids.compactMap { library.meeting($0)?.card } }
    }

    /// Off the main thread: it reads a file of every meeting.
    private func read(_ work: @escaping @Sendable (MeetingSurfaceLibrary) -> [MeetingCard]) async throws -> [MeetingCard] {
        let pass = try begin()
        let library = library
        let found = await Task.detached(priority: .userInitiated) { work(library) }.value
        try check(pass)
        // One of them can have been sealed while the others were read.
        let shown = found.filter { library.meeting($0.id)?.card == $0 }
        try check(pass)
        return shown
    }

    // MARK: Text and files

    /// Past the same guard as the Services menu. Text the guard turns the answer down for comes
    /// back as it was.
    func rewrite(_ text: String) async throws -> String {
        let pass = try begin()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SystemSurfaceRefusal.empty }
        guard DictationRewriter.shouldPolish(text, formattingRaw: true) else { throw SystemSurfaceRefusal.tooLong }
        let rewriteText = actions.rewriteText
        let answer = await FirstAnswer.within(deadline) { await rewriteText(text, nil) }
        try check(pass)
        guard let answer else { throw SystemSurfaceRefusal.noAnswer }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let outcome = DictationRewriter.guarded(
            response: answer, for: text, formattingRaw: words < DictationRewriter.minimumPolishWords)
        guard outcome.verdict == .accept else { return text }
        return SelectionRewriteCapsule.keepingEdges(of: text, around: outcome.text)
    }

    func transcribe(_ file: URL) async throws -> String {
        let pass = try begin()
        let result: Result<String, MacFileTranscriber.Failure> = await withCheckedContinuation { continuation in
            transcriber.transcribe(file, pass: pass) { continuation.resume(returning: $0) }
        }
        try check(pass)
        switch result {
        case .success(let text): return text
        case .failure(.busy): throw SystemSurfaceRefusal.busy
        case .failure(.empty): throw SystemSurfaceRefusal.noSpeech
        case .failure(.notAllowed): throw SystemSurfaceRefusal.notAllowed
        case .failure(.locked): throw SystemSurfaceRefusal.takenBack
        case .failure(.cannotStart), .failure(.failed): throw SystemSurfaceRefusal.notTranscribed
        }
    }

    /// The same for sound that came without a file of its own.
    func transcribe(_ sound: Data) async throws -> String {
        _ = try begin()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("yap-intent-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: sound, attributes: [.posixPermissions: 0o600]) else {
            throw SystemSurfaceRefusal.notTranscribed
        }
        defer { try? FileManager.default.removeItem(at: file) }
        return try await transcribe(file)
    }
}
